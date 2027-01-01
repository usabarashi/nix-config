import assert from "node:assert/strict";
import test from "node:test";
import { nextOccurrence, parseWakeTime, scheduledAtForWake, wakeRequestId } from "../worker.ts";

const local = (year: number, month: number, day: number, hour: number, minute = 0) =>
	new Date(year, month - 1, day, hour, minute, 0, 0).getTime();

test("daily keeps the source local time after a later same-day now", () => {
	const source = local(2026, 1, 5, 9);
	assert.equal(nextOccurrence(source, "daily", local(2026, 1, 5, 8)), local(2026, 1, 5, 9));
	assert.equal(nextOccurrence(source, "daily", local(2026, 1, 5, 10)), local(2026, 1, 6, 9));
});

test("daily skips missed days after a long sleep", () => {
	const source = local(2026, 1, 5, 9);
	assert.equal(nextOccurrence(source, "daily", local(2026, 1, 9, 10)), local(2026, 1, 10, 9));
});

test("weekly keeps the source weekday before and after the scheduled hour", () => {
	const monday = local(2026, 1, 5, 9);
	assert.equal(nextOccurrence(monday, "weekly", local(2026, 1, 5, 8)), local(2026, 1, 5, 9));
	assert.equal(nextOccurrence(monday, "weekly", local(2026, 1, 5, 10)), local(2026, 1, 12, 9));
	assert.equal(nextOccurrence(monday, "weekly", local(2026, 1, 6, 8)), local(2026, 1, 12, 9));
});

test("weekly returns to Monday after sleeping into Tuesday", () => {
	const monday = local(2026, 1, 5, 9);
	assert.equal(nextOccurrence(monday, "weekly", local(2026, 1, 6, 10)), local(2026, 1, 12, 9));
});

test("next occurrence crosses month and year boundaries", () => {
	const source = local(2026, 12, 31, 23, 30);
	assert.equal(nextOccurrence(source, "daily", local(2026, 12, 31, 23, 45)), local(2027, 1, 1, 23, 30));
	const monday = local(2026, 12, 28, 9);
	assert.equal(nextOccurrence(monday, "weekly", local(2026, 12, 29, 10)), local(2027, 1, 4, 9));
});

test("parseWakeTime rejects unparsable, out-of-range, and past times", () => {
	const now = Date.parse("2026-12-27T12:00:00+09:00");
	assert.equal(parseWakeTime("2026-12-28T09:00:00+09:00", now), Date.parse("2026-12-28T09:00:00+09:00"));
	assert.doesNotThrow(() => parseWakeTime("2026-12-28T09:00:00+09:00", now));
	assert.throws(() => parseWakeTime("not-a-date", now), /cannot read a time/);
	assert.throws(() => parseWakeTime("9999999999999999", now), /cannot read a time/);
	assert.throws(() => parseWakeTime("2026-12-27T11:00:00+09:00", now), /future/);
});

test("parseWakeTime rejects impossible ISO calendar dates and accepts leap day", () => {
	const now = Date.parse("2027-01-01T00:00:00+09:00");
	assert.throws(() => parseWakeTime("2027-02-29T09:00:00+09:00", now), /cannot read a time/);
	assert.throws(() => parseWakeTime("2027-02-30T09:00:00+09:00", now), /cannot read a time/);
	assert.throws(() => parseWakeTime("2027-13-01T09:00:00+09:00", now), /cannot read a time/);
	const leapNow = Date.parse("2028-02-28T00:00:00+09:00");
	assert.doesNotThrow(() => parseWakeTime("2028-02-29T09:00:00+09:00", leapNow));
});

test("parseWakeTime requires a time and explicit timezone", () => {
	const now = Date.parse("2026-12-27T12:00:00+09:00");
	assert.throws(() => parseWakeTime("2027-01-01", now), /cannot read a time/);
	assert.throws(() => parseWakeTime("2027-01-01T09:00:00", now), /cannot read a time/);
	assert.doesNotThrow(() => parseWakeTime("2027-01-01T09:00:00Z", now));
});

test("scheduled firing time keeps the dedup key across retries and legacy checkpoints", () => {
	const inputAt = local(2026, 1, 5, 9);
	const scheduledAt = local(2026, 1, 6, 9);
	const rearmed = local(2026, 1, 7, 9);
	assert.equal(scheduledAtForWake(inputAt, { phase: "fire", scheduledAt }), scheduledAt);
	assert.equal(scheduledAtForWake(inputAt, { phase: "fire" }), inputAt);
	assert.equal(scheduledAtForWake(inputAt, { phase: "arm" }), inputAt);
	const firstKey = wakeRequestId("task-1", scheduledAtForWake(inputAt, { phase: "fire", scheduledAt }));
	const retryKey = wakeRequestId("task-1", scheduledAtForWake(inputAt, { phase: "fire", scheduledAt }));
	assert.equal(firstKey, retryKey);
	assert.notEqual(firstKey, wakeRequestId("task-1", rearmed));
});

test("daily occurrence restores the original wall time after a DST gap", () => {
	const previous = process.env.TZ;
	process.env.TZ = "America/New_York";
	try {
		const source = new Date(2026, 2, 7, 2, 30).getTime();
		const afterGap = new Date(2026, 2, 8, 3, 30).getTime();
		assert.equal(nextOccurrence(source, "daily", afterGap), new Date(2026, 2, 9, 2, 30).getTime());
	} finally {
		if (previous === undefined) delete process.env.TZ;
		else process.env.TZ = previous;
	}
});
