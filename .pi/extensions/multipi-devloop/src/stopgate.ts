import { execFileSync, spawn } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync, unlinkSync, readdirSync } from "node:fs";
import path from "node:path";
import { parseReviewVerdict } from "./brief.ts";
import { collectStream } from "./streamcap.ts";

export interface IssueInfo {
	number: number;
	blocked: boolean;
	/** Issue numbers the ticket depends on (`Depends on #n` in the body). */
	deps: number[];
	/** The ticket's phase labels (dl/in-progress, dl/in-review, dl/approved, dl/gated, …). */
	labels?: string[];
	/** Status of the ticket's implementer entry in the loop state; absent = no entry. */
	implementer?: "running" | "done" | "crashed" | "no-status" | "interrupted" | "blocked";
	/** True when the ticket's code-reviewer entry (review-<n>) is currently running. */
	reviewRunning?: boolean;
}

export interface StopGateInputs {
	/** false when the fast check failed (or timed out / errored). */
	fastCheckPassed: boolean;
	/** Tail of the fast-check output for the continuation message. */
	fastCheckTail: string;
	/** Working tree of the main branch (git status --porcelain). */
	dirty: boolean;
	requireCleanTree: boolean;
	maxBlocks: number;
	/** Consecutive forced continuations already given THIS session. */
	currentBlocks: number;
	/** Open issues (closed ones excluded by the caller). */
	issues: IssueInfo[];
	/** Numbers of closed issues (dependency satisfaction). */
	closed: number[];
	/** Numbers of issues with a child running (also satisfy dependencies, for loop drive). */
	inFlight: number[];
	/** Children currently running. */
	running: number;
	cap: number;
	/** Scenario store on? (dark-factory spec §4: startability requires a covering scenario). */
	scenariosOn?: boolean;
	/** Ticket numbers covered by at least one valid `t<n>-` scenario (only effective when scenariosOn). */
	covered?: number[];
	/** The fingerprint (driveFingerprint) of the drive state the gate last BLOCKED on, if any —
	 * the repeat breaker's comparison key (ticket #147). Computed/persisted by the caller. */
	lastDriveFingerprint?: string;
	/** Blocks already emitted against that fingerprint (0 = first). */
	driveBlocks?: number;
	/** Declared orchestrator holds (ticket #164) — the raw read of `<state>/loop-holds.json`
	 * (see readLoopHolds: missing/corrupt reads as []). Expiry is evaluated HERE, before any
	 * suppression — the caller supplies the raw facts, never a pre-filtered list. */
	holds?: LoopHold[];
	/** Ticket numbers whose DISPATCH ENTRY has reached a terminal state (done/crashed/
	 * interrupted/blocked) — a hold whose blocker is among these, or in `closed`, has expired. */
	holdBlockersTerminal?: number[];
	/** Ticket numbers IN THE GATE PIPELINE (ticket #176): the latest stored review verdict is
	 * APPROVE (the review-report ledger) or the ticket's branch rides the current/last train
	 * record. The raw read is supplied by the caller (readGatePipeline: missing/corrupt reads
	 * as []); the gate applies it ONLY to the review clause — such a ticket is not "awaiting
	 * reviewer", it is in the gate's hands. */
	gatePipeline?: number[];
	/** Required review stages that still owe work on a ticket whose code review is APPROVE
	 * (spec 2026-12-09 §3.2). Computed by the caller from the stage records and the branch's
	 * current content fingerprint; absent or [] = no stage configured or nothing owed. */
	stageWork?: StageWork[];
	/** The plan loop (spec 2026-12-09 §4.3): present while a ticket plan is DRAFTED (not
	 * approved). No ticket is dispatched to an implementer meanwhile, so the dispatch clause
	 * is withheld; `next` (when set) is the next plan step the orchestrator owes. `next` is
	 * absent while a plan child runs, and when the round budget is spent (stop and ask). */
	planWork?: PlanWork;
}

/** A drafted ticket plan, as the stop gate sees it. */
export interface PlanWork {
	/** The instruction for the next plan step; absent = nothing owed right now. */
	next?: string;
	/** Changes whenever the plan loop makes progress (the K-repeat breaker's input). */
	fp: string;
}

/** One required review stage that owes work on one ticket. */
export interface StageWork {
	ticket: number;
	stage: string;
	/** `pending`: the stage must run. `changes`: it asked for changes on the current content —
	 * the implementer owes a fix round. */
	state: "pending" | "changes";
}

/** One open ticket's drive class (the loop-drive classification, ticket #147). */
export interface DriveClasses {
	/** Dispatchable: no pipeline phase in flight, no live/delivered implementer entry, deps satisfied, scenario-covered when the store is on. */
	dispatchable: number[];
	/** Delivered (implementer `done`) with no RUNNING review — owned by the review clause. */
	pending: number[];
	/** dl/approved not yet dl/gated — owned by the gate clause. */
	approved: number[];
	/** dl/gated — owned by the merge clause. */
	gated: number[];
}

/** Store state for the startability rule (spec §4); omitted store means off. */
export interface StoreCoverage {
	on: boolean;
	/** Ticket numbers with at least one valid `t<n>-` scenario in the store. */
	covered: number[];
}

/** A declared orchestrator hold (ticket #164): startable tickets the orchestrator
 * LEGITIMATELY withholds — same-hot-file pairing, rule-capacity, operator instruction —
 * recorded in `<state>/loop-holds.json`. `blocker` is the ticket whose terminal
 * transition releases the hold: the blocker's ticket closing, or the blocker's own
 * dispatch entry reaching a terminal state, auto-expires the hold at gate-read time
 * (the anti-masking invariant — a stale hold never masks a startable ticket). */
export interface LoopHold {
	tickets: number[];
	reason: string;
	/** Epoch ms of the declaration (the board's age axis). */
	heldAt: number;
	blocker: number;
}

export type StopGateDecision =
	| { action: "pass"; gaveUp?: boolean; /** Audit line for the K-repeat release (console, not the counter file). */ audit?: string }
	| { action: "block"; message: string; bumpCounter: boolean; /** Present on drive blocks: the fingerprint to persist for the repeat breaker. */ fingerprint?: string };

/**
 * Classify every open, non-blocked ticket into exactly one drive clause (ticket #147).
 *
 * The 2026-11-25 livelock: `countStartable` conflated *dispatchable now* with *open and
 * unblocked*, so the drive clause counted in-pipeline tickets (#110 under review) and named
 * nothing — an identical impossible instruction re-injected on every settle. The phases:
 *   dl/gated                                  → merge clause
 *   dl/approved (not dl/gated)                → gate clause
 *   implementer entry running                 → none (child in flight)
 *   running review                            → none (review in flight — the incident shape)
 *   implementer entry done                    → review clause (any/absent label — a label
 *                                               anomaly must not re-dispatch the implementer)
 *   otherwise (no entry, or terminal entry)   → dispatch clause (re-dispatch/resume),
 *                                               deps + scenario coverage gating stays HERE ONLY
 */
export function classifyDrive(
	issues: IssueInfo[],
	closed: number[],
	inFlight: number[],
	store: StoreCoverage = { on: false, covered: [] },
): DriveClasses {
	const done = new Set([...closed, ...inFlight]);
	const covered = new Set(store.covered);
	const cls: DriveClasses = { dispatchable: [], pending: [], approved: [], gated: [] };
	for (const i of issues) {
		if (i.blocked) continue;
		const labels = i.labels ?? [];
		if (labels.includes("dl/gated")) {
			cls.gated.push(i.number);
		} else if (labels.includes("dl/approved")) {
			cls.approved.push(i.number);
		} else if (i.implementer === "running") {
			// The child in flight IS the work — nothing to drive.
		} else if (i.reviewRunning) {
			// The review in flight IS the work — nothing to drive (the incident shape).
		} else if (i.implementer === "done") {
			cls.pending.push(i.number);
		} else if (i.deps.every((d) => done.has(d)) && (!store.on || covered.has(i.number))) {
			cls.dispatchable.push(i.number);
		}
	}
	return cls;
}

/** Backwards-compatible count of the dispatch class (spec §4 wording; the gate uses classifyDrive). */
export function countStartable(
	issues: IssueInfo[],
	closed: number[],
	inFlight: number[] = [],
	store: StoreCoverage = { on: false, covered: [] },
): number {
	return classifyDrive(issues, closed, inFlight, store).dispatchable.length;
}

/**
 * Validate one parsed hold-registry value (ticket #164): a hold is usable ONLY when it
 * carries a non-empty list of positive ticket numbers, a string reason, a finite
 * non-negative heldAt and a POSITIVE blocker — a hold without a verifiable blocker can
 * never expire, so "held forever by mistake" would be possible; the strict parse refuses
 * such an entry instead (a refused hold surfaces as the ordinary nudge, never as a mask).
 * Anything malformed is dropped, never repaired.
 */
export function parseLoopHolds(raw: unknown): LoopHold[] {
	if (!Array.isArray(raw)) return [];
	const out: LoopHold[] = [];
	for (const e of raw) {
		if (typeof e !== "object" || e === null) continue;
		const h = e as Record<string, unknown>;
		if (!Array.isArray(h.tickets) || h.tickets.length === 0) continue;
		if (!h.tickets.every((t) => Number.isInteger(t) && (t as number) > 0)) continue;
		if (typeof h.reason !== "string") continue;
		if (typeof h.heldAt !== "number" || !Number.isFinite(h.heldAt) || h.heldAt < 0) continue;
		if (!Number.isInteger(h.blocker) || (h.blocker as number) <= 0) continue;
		out.push({ tickets: [...(h.tickets as number[])], reason: h.reason, heldAt: h.heldAt, blocker: h.blocker as number });
	}
	return out;
}

/** Path of the hold registry inside the loop state dir (ticket #164). */
export function loopHoldsPath(stateDir: string): string {
	return path.join(stateDir, "loop-holds.json");
}

/** Read the hold registry; missing or corrupt reads as NO holds (fail-open in the honest
 * direction: a broken file may not suppress a nudge — it simply does not withhold). */
export function readLoopHolds(stateDir: string): LoopHold[] {
	try {
		return parseLoopHolds(JSON.parse(readFileSync(loopHoldsPath(stateDir), "utf8")));
	} catch {
		return [];
	}
}

/**
 * The ticket number a loop branch carries, or null: the loop's branch vocabulary is
 * `feat/<n>` / `feat/<n>-<slug>` (tools.ts builds exactly those); anything else maps to no
 * ticket and drops out of the pipeline set.
 */
export function ticketFromBranch(branch: string): number | null {
	const m = /^feat\/(\d+)(?:-.*)?$/.exec(branch.trim());
	return m ? Number(m[1]) : null;
}

/** The `branches=` field of a gate-last.txt line (ticket #176; additive since the ticket):
 * comma-separated branch names, mapped to ticket numbers. Absent field ⇒ []. */
export function parseGateLastBranches(line: string): number[] {
	const m = /(?:^|\s)branches=(\S*)/.exec(line);
	if (!m || m[1] === "") return [];
	return m[1].split(",").map((b) => ticketFromBranch(b)).filter((n): n is number => n !== null);
}

/**
 * The GATE PIPELINE (ticket #176): ticket numbers whose work is in the gate's hands —
 *  - the review-report ledger: `<reports dir>/review-<n>.md` (the SESSION's reports folder,
 *    spec 2026-12-10-state-dir-variables §4.1; default `<state>/reports`) whose LAST parsable verdict
 *    is APPROVE (the shared parser, brief.ts — an unparsable or CHANGES report does not qualify);
 *  - the train records: the `branches=` field of `<state>/gate-last.txt` (red OR green — the
 *    field is written at every terminal path) and the branch column of `<state>/train-green.txt`.
 * Missing/corrupt/binary artifacts contribute NOTHING (fail-honest in the #164 direction: a
 * broken file may not suppress a nudge). The caller hands the set to evaluateStopGate as the
 * `gatePipeline` input; the gate applies it to the review clause only.
 */
export function readGatePipeline(stateDir: string, reportsDir: string = path.join(stateDir, "reports")): number[] {
	const tickets = new Set<number>();
	const add = (xs: number[]) => {
		for (const n of xs) tickets.add(n);
	};
	// The review-report ledger: one file per review, keyed by the ticket.
	let reports: string[];
	try {
		reports = readdirSync(reportsDir);
	} catch {
		reports = [];
	}
	for (const f of reports) {
		const m = /^review-(\d+)\.md$/.exec(f);
		if (!m) continue;
		let body: string;
		try {
			body = readFileSync(path.join(reportsDir, f), "utf8");
		} catch {
			continue;
		}
		if (/[\u0000-\u0008\u000b\u000c\u000e-\u001f]/.test(body)) continue; // binary garbage: not a report
		if (parseReviewVerdict(body) === "APPROVE") tickets.add(Number(m[1]));
	}
	// The train records: last-gate artifact (any result) + the green train file.
	try {
		add(parseGateLastBranches(readFileSync(path.join(stateDir, "gate-last.txt"), "utf8")));
	} catch {
		/* missing: no last-gate record */
	}
	try {
		for (const line of readFileSync(path.join(stateDir, "train-green.txt"), "utf8").split("\n")) {
			const n = ticketFromBranch(line.split(/\s+/)[0] ?? "");
			if (n !== null) tickets.add(n);
		}
	} catch {
		/* missing: no green train recorded */
	}
	return [...tickets].sort((a, b) => a - b);
}

/**
 * K for the drive repeat breaker: consecutive settles against an UNCHANGED drive state block
 * at most K times, then the gate passes with an audit line. K=3: three identical messages are
 * enough for the instruction to be unmistakably understood, and they bound the context pollution
 * to three injections instead of unbounded; K=1–2 would release before the model had a full
 * turn to act on a merely confusing (not impossible) instruction, and any larger K buys nothing
 * — after three identical blocks the state has demonstrably been acted on and cannot be.
 */
export const DRIVE_REPEAT_LIMIT = 3;

/** Stable fingerprint over the drive clause inputs (ticket #147): a change in any of them is a
 * new drive state and resets the repeat count. */
export function driveFingerprint(i: StopGateInputs, cls: DriveClasses): string {
	const nums = (xs: number[]): string => xs.slice().sort((a, b) => a - b).map(String).join("/");
	return [
		nums(cls.dispatchable),
		nums(cls.pending),
		nums(cls.approved),
		nums(cls.gated),
		i.running,
		i.cap,
		i.fastCheckPassed ? "green" : "red",
		i.dirty ? "dirty" : "clean",
		// Appended only when stages owe work, so a loop without stages keeps its fingerprint.
		...((i.stageWork ?? []).length > 0
			? [(i.stageWork ?? []).map((w) => `${w.ticket}:${w.stage}:${w.state}`).sort().join("/")]
			: []),
		...(i.planWork ? [`plan:${i.planWork.fp}`] : []),
	].join("|");
}

/**
 * Pure evaluation of the stop gate.
 * Priority: (1) red fast check, (2) dirty tree, (3) phased loop drive (ticket #147):
 * dispatchable / delivered-awaiting-review / approved-awaiting-gate / gated-awaiting-merge.
 * (1) and (2) are bounded by maxBlocks (bump the counter); the drive is unbounded (harness
 * invariant) and never bumps the bounded counter, EXCEPT the K-repeat release: an unchanged
 * drive state blocked K times consecutively passes with an audit line (console, not the
 * bounded-counter file) — an identical repeated message must not livelock the session.
 * Declared orchestrator holds (ticket #164) sit INSIDE clause (3): held tickets leave the
 * dispatch class before the clauses, the fingerprint and the breaker are computed, and an
 * all-held settle passes with one informational line — the hold is the primary signal, the
 * K-repeat release stays the backstop for undeclared stalls. The gate pipeline (ticket #176)
 * sits alongside: pipeline tickets leave the REVIEW class by the same mechanism (a branch
 * whose review already landed or rides the train record is not "awaiting reviewer"), and the
 * suppressed settle carries the same #164-style one-line audit.
 */
export function evaluateStopGate(i: StopGateInputs): StopGateDecision {
	if (!i.fastCheckPassed) {
		if (i.currentBlocks >= i.maxBlocks) {
			return { action: "pass", gaveUp: true };
		}
		return {
			action: "block",
			bumpCounter: true,
			message: `The fast check is RED — finish the work, then re-run it. Output:\n${i.fastCheckTail}`,
		};
	}
	if (i.dirty && i.requireCleanTree) {
		if (i.currentBlocks >= i.maxBlocks) return { action: "pass", gaveUp: true };
		return {
			action: "block",
			bumpCounter: true,
			message:
				"The main-branch working tree has UNCOMMITTED CHANGES. Stage, commit (or discard), then settle.",
		};
	}
	const cls = classifyDrive(i.issues, i.closed, i.inFlight, {
		on: i.scenariosOn === true,
		covered: i.covered ?? [],
	});
	// Declared holds (ticket #164): expiry runs BEFORE suppression — a hold whose blocker
	// has closed or whose blocker's dispatch entry is terminal is expired and masks
	// nothing. Surviving holds withhold their tickets from the DISPATCH clause only (the
	// other clauses own pipeline work and stay untouched), so the drive state, its
	// fingerprint and the K-repeat breaker all see the withheld set as the dispatch class.
	const termBlockers = new Set(i.holdBlockersTerminal ?? []);
	const activeHolds = (i.holds ?? []).filter((h) => !termBlockers.has(h.blocker) && !i.closed.includes(h.blocker));
	const heldTickets = new Set<number>();
	for (const h of activeHolds) for (const t of h.tickets) heldTickets.add(t);
	// The gate pipeline (ticket #176): train-record riders and APPROVE'd reviews leave the
	// REVIEW class only — the dispatch clause (red-train fix work) and the label-owned
	// clauses stay untouched, so a pipeline fact can never mask work that still needs a hand.
	const pipeline = new Set(i.gatePipeline ?? []);
	const clsEff: DriveClasses = {
		...cls,
		dispatchable: i.planWork ? [] : cls.dispatchable.filter((n) => !heldTickets.has(n)),
		pending: cls.pending.filter((n) => !pipeline.has(n)),
	};
	// The loop drive: work that is dispatchable, delivered-but-unreviewed, approved-but-
	// ungated, or gated-but-unmerged. Every clause is unbounded (the harness invariant) and
	// names the tickets it counts — an unnamed count is the 2026-11-25 livelock shape.
	const name = (xs: number[]): string => xs.map((n) => `#${n}`).join(", ");
	const drive: string[] = [];
	if (i.planWork?.next) {
		drive.push(`A ticket plan is drafted and not approved (no implementer starts until it is): ${i.planWork.next}`);
	}
	if (clsEff.dispatchable.length > 0 && i.running < i.cap) {
		drive.push(
			`${clsEff.dispatchable.length} ticket(s) are startable (unblocked, dependencies closed) and a dispatch slot is free (running ${i.running}/${i.cap}): ${name(clsEff.dispatchable)}. Keep going: dispatch them with devloop_dispatch, gate and merge what is dl/gated.`,
		);
	}
	if (clsEff.pending.length > 0) {
		drive.push(
			`${clsEff.pending.length} delivered branch(es) await the reviewer (the implementer child finished, but no review has been dispatched): ${name(clsEff.pending)}. Keep going: dispatch the code-reviewer for each (devloop_dispatch), then gate and merge what is dl/gated.`,
		);
	}
	const stagePending = (i.stageWork ?? []).filter((w) => w.state === "pending");
	const stageChanges = (i.stageWork ?? []).filter((w) => w.state === "changes");
	if (stagePending.length > 0) {
		drive.push(
			`${stagePending.length} required stage(s) await a run on a ticket whose code review is APPROVE: ${stagePending.map((w) => `#${w.ticket} awaiting stage ${w.stage}`).join(", ")}. Keep going: ${stagePending.map((w) => `devloop_dispatch {stage: "${w.stage}", ticket: ${w.ticket}}`).join("; ")}. The gate refuses a branch until its required stages are satisfied.`,
		);
	}
	if (stageChanges.length > 0) {
		drive.push(
			`${stageChanges.length} required stage(s) asked for changes: ${stageChanges.map((w) => `#${w.ticket} (stage ${w.stage})`).join(", ")}. Keep going: re-dispatch the implementer for each ticket (the stage findings are its mission), then the code-reviewer, then the stage again.`,
		);
	}
	if (cls.approved.length > 0) {
		drive.push(
			`${cls.approved.length} ticket(s) are dl/approved and await the gate: ${name(cls.approved)}. Keep going: run the batch gate for them (devloop_gate), then merge what is dl/gated.`,
		);
	}
	if (cls.gated.length > 0) {
		drive.push(
			`${cls.gated.length} ticket(s) are dl/gated and await the merge: ${name(cls.gated)}. Keep going: merge them in gate order (devloop_merge).`,
		);
	}
	if (drive.length > 0) {
		const fp = driveFingerprint(i, clsEff);
		if (i.lastDriveFingerprint === fp && (i.driveBlocks ?? 0) >= DRIVE_REPEAT_LIMIT) {
			return {
				action: "pass",
				audit: `devloop stop-gate AUDIT: the drive state has been identical for ${DRIVE_REPEAT_LIMIT + 1} consecutive settles (startable ${name(clsEff.dispatchable) || "—"}; awaiting review ${name(clsEff.pending) || "—"}; awaiting gate ${name(cls.approved) || "—"}; awaiting merge ${name(cls.gated) || "—"}; running ${i.running}/${i.cap}) — releasing after ${DRIVE_REPEAT_LIMIT} identical blocks. Any change to the drive state re-blocks.`,
			};
		}
		return { action: "block", bumpCounter: false, message: drive.join("\n"), fingerprint: fp };
	}
	// Every startable/review-pending ticket is held or in the gate pipeline and no other
	// clause drives (#164 + #176): settle — but name the withheld set ONCE (informational
	// lines on the console channel, the K-release audit's ride) so the absence of a dispatch
	// nudge is explained, not silent. The pass shape carries no fingerprint, so the caller's
	// drive-repeat state clears as usual — the K-repeat backstop is never burned by a
	// legitimately-held settle.
	const heldSeg =
		cls.dispatchable.length > 0 && clsEff.dispatchable.length === 0
			? `held: ${activeHolds
					.filter((h) => h.tickets.some((t) => cls.dispatchable.includes(t)))
					.map((h) => `${name(h.tickets.filter((t) => cls.dispatchable.includes(t)))} — ${h.reason}`)
					.join("; ")}`
			: "";
	const pipeSeg =
		cls.pending.length > 0 && clsEff.pending.length === 0
			? `in gate pipeline: ${name(cls.pending)} — review landed or rides a train record`
			: "";
	const segs = [heldSeg, pipeSeg].filter(Boolean);
	if (segs.length > 0) return { action: "pass", audit: `devloop stop-gate: ${segs.join("; ")} — settling` };
	return { action: "pass" };
}

// --- IO helpers (thin, tested indirectly via the tools) ---

const FAST_CHECK_TIMEOUT_MS = 10 * 60_000;
const FAST_CHECK_MAX_BUFFER = 2 * 1024 * 1024;

/** Per-repo counter file, stored next to the repo's git dir (never committed). */
export function counterPath(repoRoot: string): string {
	const common = execFileSync("git", ["rev-parse", "--git-common-dir"], { cwd: repoRoot, stdio: "pipe" })
		.toString()
		.trim();
	return path.isAbsolute(common) ? path.join(common, "devloop-stop-count") : path.join(repoRoot, common, "devloop-stop-count");
}

export function readCounter(p: string): number {
	try {
		const n = Number.parseInt(readFileSync(p, "utf8").trim(), 10);
		return Number.isFinite(n) && n > 0 ? n : 0;
	} catch {
		return 0;
	}
}

export function writeCounter(p: string, n: number): void {
	mkdirSync(path.dirname(p), { recursive: true });
	writeFileSync(p, String(n));
}

export function resetCounter(p: string): void {
	try {
		writeFileSync(p, "0");
	} catch {
		/* best effort */
	}
}

/** Per-repo drive-repeat state, stored next to the counter (never committed): line 1 = the
 * fingerprint of the last BLOCKED drive state, line 2 = blocks emitted against it. */
export function driveStatePath(repoRoot: string): string {
	const common = execFileSync("git", ["rev-parse", "--git-common-dir"], { cwd: repoRoot, stdio: "pipe" })
		.toString()
		.trim();
	return path.isAbsolute(common) ? path.join(common, "devloop-stop-drive") : path.join(repoRoot, common, "devloop-stop-drive");
}

export interface DriveRepeat {
	fp: string;
	n: number;
}

export function readDriveState(p: string): DriveRepeat | null {
	try {
		const lines = readFileSync(p, "utf8").trim().split("\n");
		const n = Number.parseInt(lines[1] ?? "", 10);
		if ((lines[0] ?? "").length > 0 && Number.isFinite(n) && n > 0) return { fp: lines[0], n };
		return null;
	} catch {
		return null;
	}
}

export function writeDriveState(p: string, fp: string, n: number): void {
	mkdirSync(path.dirname(p), { recursive: true });
	writeFileSync(p, `${fp}\n${n}\n`);
}

/** Clears the drive-repeat state (best effort; no-op when the file is absent). The gate calls
 * it only on the passed settles that evaluated the drive — the K-cycle release and the settle
 * where no clause drives: a drive state that vanishes and later RETURNS under the same
 * fingerprint must restart the K-cycle from block 1 — the stale (fingerprint, K) must not ride
 * a passed settle (ticket #147 review follow-up). A gaveUp pass (exhausted red-fast-check or
 * dirty clause) gave up BEFORE the drive classification and therefore LEAVES THE STATE INTACT:
 * the identical fingerprint that returns continues the cycle (n=K → release), it does not
 * re-burn the full 3-block cycle (ticket #147 review round 2). A zero count has no file
 * representation (readDriveState requires n > 0), so the clear is an unlink, not a write. */
export function resetDriveState(p: string): void {
	try {
		unlinkSync(p);
	} catch {
		/* best effort */
	}
}

/** Run the configured fast check; timeout/error count as RED (fail safe). */
export function runFastCheck(command: string | null, cwd: string): Promise<{ passed: boolean; tail: string }> {
	if (!command) return Promise.resolve({ passed: true, tail: "(fast check not configured)" });
	return new Promise((resolve) => {
		// Spawning (rather than execFile, whose options ignore `stdio` in Node 24) with stdin
		// "ignore": a check that reads stdin (REPL, `read`) must see immediate EOF, never a pipe
		// the parent holds open for the entire run — that hung devloop_gate (see #48/#41).
		const child = spawn("bash", ["-c", command], { cwd, stdio: ["ignore", "pipe", "pipe"] });
		// As in execFile: maxBuffer is enforced per stream; the tail combines stdout then stderr.
		const out = collectStream(child.stdout!, FAST_CHECK_MAX_BUFFER, () => child.kill("SIGTERM"));
		const err = collectStream(child.stderr!, FAST_CHECK_MAX_BUFFER, () => child.kill("SIGTERM"));
		let spawnErr = "";
		const timer = setTimeout(() => child.kill("SIGTERM"), FAST_CHECK_TIMEOUT_MS);
		child.on("error", (e: Error) => {
			// spawn failure: "close" still follows and maps to RED — keep the message for the tail.
			spawnErr = e.message;
		});
		child.on("close", (code) => {
			clearTimeout(timer);
			const combined =
				Buffer.concat(out).toString() +
				Buffer.concat(err).toString() +
				(spawnErr ? `\nspawn error: ${spawnErr}\n` : "");
			// code===0 alone is the fail-safe: signal kills (code=null) and spawn failures
			// (negative errno) are not 0, so they land RED just like non-zero exits.
			resolve({
				passed: code === 0,
				tail: combined.split("\n").filter((l) => l.trim()).slice(-30).join("\n"),
			});
		});
	});
}

/** True when the main-branch working tree has unstaged/untracked changes. */
export function isDirty(repoRoot: string): boolean {
	try {
		return execFileSync("git", ["status", "--porcelain", "--untracked-files=normal"], {
			cwd: repoRoot,
			stdio: ["ignore", "pipe", "pipe"],
		}).toString().trim().length > 0;
	} catch {
		return false;
	}
}
