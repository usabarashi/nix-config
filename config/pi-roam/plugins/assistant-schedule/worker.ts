// The assistant schedule on a session's worker: one extension in every conversation of the session, carrying the
// `wake` task and its agent tools. A wake is a Durable task that sleeps until its time (`sleepUntil`) — Pi Roam's own
// scheduler wakes it then, across restarts — and at that hour places an input in the conversation that scheduled it,
// waking the session's agent to act on it. The tools let the session's agents schedule their own wakes.

import { defineFacet, obj, opt, str } from "@earendil-works/pi-roam/v1";
import { inputDraft } from "@earendil-works/pi-roam/v1/harness";
import {
	defineExtension,
	defineTask,
	defineTool,
	type TaskId,
	type TaskRuntime,
	type ToolExecutionApi,
} from "@earendil-works/pi-roam/v1/worker";
import { answered, HarnessPlugins } from "@earendil-works/pi-roam/v1/worker/harness";
import { assistantSchedulePlugin } from "./plugin.ts";

/** What a wake carries: when ( epoch ms), the words placed at that time, and an optional repeat (`daily`/`weekly`). */
type WakeInput = { readonly at: number; readonly text: string; readonly repeat?: "daily" | "weekly" };

/** The next occurrence of `at`'s local hour:minute (and weekday for weekly) after `now`. Sleeping only delays it. */
export function nextOccurrence(at: number, repeat: NonNullable<WakeInput["repeat"]>, now: number): number {
	const source = new Date(at);
	const hour = source.getHours();
	const minute = source.getMinutes();
	const candidate = new Date(now);
	if (repeat === "weekly") {
		const days = (source.getDay() - candidate.getDay() + 7) % 7;
		candidate.setDate(candidate.getDate() + days);
	}
	candidate.setHours(hour, minute, 0, 0);
	if (candidate.getTime() <= now) {
		candidate.setDate(candidate.getDate() + (repeat === "weekly" ? 7 : 1));
		candidate.setHours(hour, minute, 0, 0);
	}
	return candidate.getTime();
}

/** Checks an ISO 8601 date-time with explicit timezone and a real calendar day (Date.parse rolls over impossible dates). */
function isValidIsoWakeTime(at: string): boolean {
	const match =
		/^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2})(?:\.\d{1,9})?)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)$/.exec(
			at,
		);
	if (match === null) return false;
	const year = Number(match[1]);
	const month = Number(match[2]);
	const day = Number(match[3]);
	const hour = Number(match[4]);
	const minute = Number(match[5]);
	const second = match[6] === undefined ? 0 : Number(match[6]);
	const date = new Date(Date.UTC(year, month - 1, day));
	return (
		date.getUTCFullYear() === year &&
		date.getUTCMonth() === month - 1 &&
		date.getUTCDate() === day &&
		hour <= 23 &&
		minute <= 59 &&
		second <= 59
	);
}

/** Reads a wake time and checks that it is a valid zoned ISO date-time or epoch ms, representable, and in the future. */
export function parseWakeTime(at: string, now = Date.now()): number {
	let when: number;
	if (/^\d+$/.test(at)) {
		when = Number(at);
	} else {
		if (!isValidIsoWakeTime(at)) throw new Error(`cannot read a time from ${JSON.stringify(at)}`);
		when = Date.parse(at);
	}
	const date = new Date(when);
	if (!Number.isFinite(when) || !Number.isFinite(date.getTime())) {
		throw new Error(`cannot read a time from ${JSON.stringify(at)}`);
	}
	if (when <= now) throw new Error(`wake time must be in the future: ${JSON.stringify(at)}`);
	return when;
}

/** A wake's state: `arm` sleeps until the hour, `fire` places the input and ends or re-arms. */
type WakeState = { phase: "arm" } | { phase: "fire"; scheduledAt?: number };

/** The scheduled firing time, with a fallback for checkpoints written before scheduledAt existed. */
export function scheduledAtForWake(inputAt: number, checkpoint: WakeState): number {
	return checkpoint.phase === "fire" && checkpoint.scheduledAt !== undefined ? checkpoint.scheduledAt : inputAt;
}

/** The request ID that deduplicates one firing across retries and restarts. */
export function wakeRequestId(taskId: string, scheduledAt: number): string {
	return `wake:${taskId}:${scheduledAt}`;
}

/** A task phase's context (Durable's `Context`). */
type PhaseContext = Parameters<TaskRuntime<WakeInput, WakeState, null, object>["commit"]>[1];

/** The plugin's name as an input's author: a plugin's server code speaking for no person. */
const AUTHOR = { kind: "plugin", plugin: assistantSchedulePlugin.name, name: "assistant schedule" } as const;

/** A scheduled wake: sleeps until `at`, then places its input in the scheduling conversation and ends. */
const Wake = defineTask<WakeInput, WakeState, null>({
	name: assistantSchedulePlugin.id("wake"),
	version: 1,
	initial: () => ({ phase: "arm" }),
	phases: {
		// First run: commit the sleep. The harness arms its timer for `at` and wakes the task then.
		arm: (task, runtime, context) =>
			runtime.commit(
				() => ({
					status: "sleeping",
					until: task.input.at,
					checkpoint: { phase: "fire", scheduledAt: task.input.at },
				}),
				context,
			),
		// Woken at the hour: place the input in this task's conversation under a requestId (a restart resubmits once).
		// `followUp`: it joins after any run under way, never interrupting it. A repeating wake re-arms itself for its
		// Next occurrence from the original input time, preserving local wall time across DST changes. The checkpoint's
		// scheduledAt keeps the dedup key stable across retries.
		fire: async (task, runtime, context) => {
			const conversation = await runtime.conversation(runtime.conversationId, context);
			if (conversation === undefined) {
				return runtime.commit(
					() => ({
						status: "terminal",
						outcome: {
							status: "failed",
							error: { message: "assistant schedule: conversation is no longer available" },
						},
					}),
					context,
				);
			}
			const scheduledAt = scheduledAtForWake(task.input.at, task.state.checkpoint);
			const repeat = task.input.repeat;
			const next = repeat === undefined ? 0 : nextOccurrence(task.input.at, repeat, runtime.now());
			return runtime.commit(async (tx) => {
				await conversation.admit(tx, {
					...inputDraft(AUTHOR, task.input.text, []),
					whenBusy: "followUp" as const,
					requestId: wakeRequestId(String(runtime.taskId), scheduledAt),
				});
				if (repeat === undefined) return { status: "terminal", outcome: { status: "completed", result: null } };
				return {
					status: "sleeping",
					until: next,
					checkpoint: { phase: "fire", scheduledAt: next },
				};
			}, context);
		},
	},
	abort: (_task, runtime, context) =>
		runtime.commit(() => ({ status: "terminal", outcome: { status: "aborted" } }), context),
});

/** `wake`: schedules a wake at `at` (ISO 8601 or epoch milliseconds) carrying `text`. */
function wakeTool() {
	return defineTool({
		name: "gen__assistant_schedule__schedule",
		description:
			"Schedules a wake: at `at` (an ISO 8601 date-time with an explicit timezone like 2026-12-28T09:00:00+09:00, or epoch " +
			"milliseconds; date-only and timezone-less values are rejected) the text `text` is placed in this conversation as an " +
			'input from the assistant schedule, waking the agent to act on it. With `repeat` ("daily" or "weekly") it re-arms ' +
			"itself for each next occurrence, read from the current time when it fires: a long sleep skips the missed days and the " +
			"rhythm recovers. Durable: it survives restarts. Answers `{ id, at }`.",
		parameters: obj({ at: str(), text: str(), repeat: opt(str()) }),
		structuredOutputSchema: obj({ id: str(), at: str() }),
		execute: async (
			{ at, text, repeat }: { at: string; text: string; repeat?: string },
			api: ToolExecutionApi,
			context: PhaseContext,
		) => {
			const when = parseWakeTime(at);
			const atIso = new Date(when).toISOString();
			if (repeat !== undefined && repeat !== "daily" && repeat !== "weekly")
				throw new Error(`repeat must be "daily" or "weekly", got ${JSON.stringify(repeat)}`);
			const id: TaskId = await api.commit(
				async (tx) =>
					tx.createTask(
						Wake,
						{ at: when, text, ...(repeat === undefined ? {} : { repeat: repeat as "daily" | "weekly" }) },
						{ ownership: { kind: "conversation" }, conversationId: api.conversationId },
					),
				context,
			);
			return answered({ id: String(id), at: atIso });
		},
	});
}

export default defineFacet((_host, self) => {
	// One extension in every conversation of the session: its tools behind code mode, its tasks resolved by name for
	// every task, so a pending wake resumes after a restart wherever it was made.
	self.contribute(HarnessPlugins, [
		defineExtension({
			name: assistantSchedulePlugin.id("wake"),
			namespace: {
				name: "gen__assistant_schedule",
				description: "The assistant's own schedule: wakes at times you set.",
			},
			tasks: [Wake],
			tools: [wakeTool()],
		}),
	]);
});
