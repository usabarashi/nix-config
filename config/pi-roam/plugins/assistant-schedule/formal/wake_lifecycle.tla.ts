type TaskStatus = "absent" | "pending_arm" | "sleeping" | "firing" | "terminal";
type Phase = "arm" | "fire";
type Kind = "oneoff" | "repeat";
type Outcome = "none" | "completed" | "aborted" | "failed";

let status: TaskStatus = "absent";
let phase: Phase = "arm";
let kind: Kind = "oneoff";
let outcome: Outcome = "none";
let deliveredThisFire: boolean = false;
let fires: number = 0;
let deliveries: number = 0;

const maxModeledFires = 2;

export const scheduleOneOff = () => {
	if (status !== "absent") return;
	status = "pending_arm";
	phase = "arm";
	kind = "oneoff";
	outcome = "none";
	deliveredThisFire = false;
	fires = 0;
	deliveries = 0;
};

export const scheduleRepeat = () => {
	if (status !== "absent") return;
	status = "pending_arm";
	phase = "arm";
	kind = "repeat";
	outcome = "none";
	deliveredThisFire = false;
	fires = 0;
	deliveries = 0;
};

export const armCommit = () => {
	if (status !== "pending_arm" || phase !== "arm") return;
	status = "sleeping";
	phase = "fire";
};

export const fireStart = () => {
	if (status !== "sleeping" || phase !== "fire" || fires >= maxModeledFires) return;
	status = "firing";
	fires += 1;
};

export const fireAdmit = () => {
	if (status !== "firing" || deliveredThisFire) return;
	deliveredThisFire = true;
	deliveries += 1;
};

export const fireCommitOneOff = () => {
	if (status !== "firing" || kind !== "oneoff" || !deliveredThisFire) return;
	status = "terminal";
	outcome = "completed";
	deliveredThisFire = false;
};

export const fireCommitRepeat = () => {
	if (status !== "firing" || kind !== "repeat" || !deliveredThisFire) return;
	status = "sleeping";
	phase = "fire";
	deliveredThisFire = false;
};

export const abort = () => {
	if (status === "absent" || status === "terminal") return;
	status = "terminal";
	outcome = "aborted";
	deliveredThisFire = false;
};

export const fireConversationMissing = () => {
	if (status !== "firing" || deliveredThisFire) return;
	status = "terminal";
	outcome = "failed";
	deliveredThisFire = false;
};

export const terminalHasOutcome = () => status !== "terminal" || outcome !== "none";

export const nonTerminalHasNoOutcome = () => status === "terminal" || outcome === "none";

export const phasesMatchStatus = () =>
	(status !== "pending_arm" || phase === "arm") &&
	((status !== "sleeping" && status !== "firing") || phase === "fire");

export const onlyFiringHasDeliveryFlag = () => !deliveredThisFire || status === "firing";

export const atMostOneDeliveryPerFire = () => deliveries <= fires;

export const boundedFires = () => fires <= maxModeledFires && deliveries <= maxModeledFires;

export const oneOffNeverRearms = () => kind !== "oneoff" || status !== "sleeping" || fires === 0;

export const abortedStaysTerminal = () => outcome !== "aborted" || status === "terminal";

export const completedStaysTerminal = () => outcome !== "completed" || status === "terminal";

export const failedStaysTerminal = () => outcome !== "failed" || status === "terminal";

export const completedRequiresDelivery = () => outcome !== "completed" || deliveries === 1;
