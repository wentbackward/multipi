import { execFileSync, spawn } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync, unlinkSync, readdirSync } from "node:fs";
import path from "node:path";
import { DEFAULT_TRAIN_MAX, DEFAULT_NUDGE_INTERVAL_MS } from "./config.ts";
import { parseReviewVerdict } from "./brief.ts";
import { readReviewOverrules, reviewOverruled } from "./stages.ts";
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

/** The tracker facts the shared issue builder reads (issues.ts's Issue fits). */
export interface IssueFacts {
	number: number;
	labels?: string[];
}

/** The dispatch-state facts the shared issue builder reads (state.ts's DispatchEntry fits). */
export type DispatchFacts = Record<string, { role?: string; status?: IssueInfo["implementer"] } | undefined>;

/**
 * A spawned one-shot child session (ticket #472): EITHER environment marker names it —
 * `MULTIPI_CHILD` (spawnPi stamps "1") or `MULTIPI_CHILD_ROLE` (the role name, stamped
 * next to it). An empty or whitespace value counts as unset (the decision-cli discipline).
 * The settle gate is orchestrator-only: a child session settles freely — its completion is
 * governed by its own report, never by the loop gate. The guard sits at the settle boundary
 * (evaluateSettle), one layer below the loader-level child isolation in index.ts.
 */
export function isChildSession(env: Record<string, string | undefined>): boolean {
	return Boolean(env.MULTIPI_CHILD?.trim()) || Boolean(env.MULTIPI_CHILD_ROLE?.trim());
}

/**
 * Build the gate's issue facts from the tracker issues and the dispatch state — the ONE
 * mapping the settle gate and devloop_status share (ticket #317). Both read the same issue
 * shape. A divergent edit cannot make the status attribute the quiet gate clause to a fill
 * the gate never applies. Pure: the caller supplies the dependency reader.
 */
export function buildIssueInfos<T extends IssueFacts>(issues: T[], state: DispatchFacts, depsOf: (issue: T) => number[]): IssueInfo[] {
	return issues.map((i) => {
		const impl = state[String(i.number)];
		return {
			number: i.number,
			blocked: (i.labels ?? []).includes("dl/blocked"),
			deps: depsOf(i),
			labels: i.labels,
			implementer: impl?.role === "implementer" ? impl.status : undefined,
			reviewRunning: state[`review-${i.number}`]?.status === "running",
		};
	});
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
	/** Numbers of closed issues — the HOLD-EXPIRY axis only (#164: a hold expires when its
	 * blocker is closed). Dependency satisfaction does NOT read this list: done = merged. */
	closed: number[];
	/** Subset of `closed` carrying `dl/merged` — the merged-dependency rule (ticket #186,
	 * spec §6): a dependency counts as done only when MERGED (closed + `dl/merged`), or its
	 * implementer is in flight (the stacking allowance, unchanged). */
	merged: number[];
	/** Numbers of issues with a child running (also satisfy dependencies, for loop drive). */
	inFlight: number[];
	/** Children currently running. */
	running: number;
	cap: number;
	/** Scenario store on? (dark-factory spec §4: startability requires a covering scenario). */
	scenariosOn?: boolean;
	/** Ticket numbers covered by at least one valid `t<n>-` scenario (only effective when scenariosOn). */
	covered?: number[];
	/** Nudges already given for each drive clause (ticket #184): clause key → count. The key
	 * of a clause is made from its OWN tickets (`clauseKey`), so a change in another clause or
	 * in the running count does not start the count again. Persisted by the caller. */
	clauseBlocks?: Record<string, number>;
	/** Epoch ms of each clause key's last DELIVERED nudge (ticket #472): the interval
	 * breaker's input. Persisted by the caller next to the counts (`devloop-stop-fires`).
	 * Absent/empty = no clause has fired in the persisted state. */
	clauseFires?: Record<string, number>;
	/** Minimum ms between fires of the SAME clause key (ticket #472): a fire that arrives
	 * within the interval of the key's last fire is suppressed — audited, not delivered,
	 * count not advanced. Absent = DEFAULT_NUDGE_INTERVAL_MS. The interval SPACES fires;
	 * DRIVE_REPEAT_LIMIT bounds them — the two breakers stay distinct. */
	nudgeIntervalMs?: number;
	/** Epoch ms, for the time in the nudge text (absent = no time shown). */
	now?: number;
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
	/** gate.train_max (ticket #286): the most branches in one train — the fill rule holds an
	 * approved branch while a related ticket is dl/in-review and fewer branches wait than this.
	 * Absent = DEFAULT_TRAIN_MAX. */
	trainMax?: number;
	/** The plan loop (spec 2026-12-09 §4.3): present while a ticket plan is DRAFTED (not
	 * approved). No ticket is dispatched to an implementer meanwhile, so the dispatch clause
	 * is withheld; `next` (when set) is the next plan step the orchestrator owes. `next` is
	 * absent while a plan child runs, and when the round budget is spent (stop and ask). */
	planWork?: PlanWork;
	/** The next-slice drive (spec-ledger §4, ticket #191): present when `docs.prd` is set
	 * and the base ledger parses. `spec` is the first `docs.prd` entry (the analyst dispatch
	 * the clause instructs); `gapRows` is the ledger's un-ticketed row count. The clause
	 * fires when the ledger holds gap rows, the startable tickets are FEWER than the free
	 * implementer slots, and the plan loop owes nothing (`planWork` absent): the analyst
	 * plans the next slice while the queue runs low. */
	nextSlice?: { spec: string; gapRows: number };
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
	/** dl/approved not yet dl/gated, every dependency gate-ready — owned by the gate clause. */
	approved: number[];
	/** dl/approved, but a dependency is open (or closed without `dl/merged`) and not itself
	 * gate-ready (ticket #184): the branch is built on work that is not approved, so no
	 * clause drives it. */
	waiting: number[];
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
	/** `"closed"` (ticket #184): the hold withholds its tickets from EVERY drive clause and
	 * expires only when the blocker ticket is closed. Absent: the #164 hold — the dispatch
	 * clause only, expiry also on the blocker's terminal dispatch entry. */
	until?: "closed";
}

export type StopGateDecision =
	| {
			action: "pass";
			gaveUp?: boolean;
			/** Audit line for the release / held / waiting settle (console, not the counter file). */
			audit?: string;
			/** The clause keys that exist now (absent on a gaveUp pass: the drive was not read).
			 * The caller keeps the stored counts of these keys and drops the others. */
			liveKeys?: string[];
	  }
	| {
			action: "block";
			message: string;
			bumpCounter: boolean;
			/** Present on drive blocks: the keys of the clauses in this message (count + 1 each). */
			keys?: string[];
			/** Present on a drive block where a clause was spaced: the suppression audit line
			 * for the console (ticket #472 — every suppression leaves a trace, pass or block).
			 * Absent when nothing was suppressed. */
			audit?: string;
			/** Present on drive blocks: every clause key that exists now (see the pass shape). */
			liveKeys?: string[];
	  };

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
 *
 * The merged-dependency rule (ticket #186): a dependency counts as done only when its ticket
 * is MERGED (`merged`: closed AND carrying `dl/merged`) or its implementer is in flight
 * (`inFlight`, the stacking allowance) — a ticket closed by hand without the label holds its
 * dependents exactly like an open one. The gate chain (#184) reads the same set: `ready`
 * starts from `merged` (plus the gated/approved chain), never from the raw closed list.
 */
export function classifyDrive(
	issues: IssueInfo[],
	merged: number[],
	inFlight: number[],
	store: StoreCoverage = { on: false, covered: [] },
): DriveClasses {
	const done = new Set([...merged, ...inFlight]);
	const covered = new Set(store.covered);
	const cls: DriveClasses = { dispatchable: [], pending: [], approved: [], gated: [], waiting: [] };
	// Gate-ready (ticket #184, merged-only per #186): merged, or gated, or approved with every
	// dependency gate-ready (a chain is followed to its end). An approved ticket on a dependency
	// that is not gate-ready cannot go to the gate: its branch holds work that is not approved.
	const ready = new Set(merged);
	const live = issues.filter((i) => !i.blocked);
	for (const i of live) if ((i.labels ?? []).includes("dl/gated")) ready.add(i.number);
	for (let grew = true; grew; ) {
		grew = false;
		for (const i of live) {
			if (ready.has(i.number) || !(i.labels ?? []).includes("dl/approved")) continue;
			if (i.deps.every((d) => ready.has(d))) {
				ready.add(i.number);
				grew = true;
			}
		}
	}
	for (const i of issues) {
		if (i.blocked) continue;
		const labels = i.labels ?? [];
		if (labels.includes("dl/gated")) {
			cls.gated.push(i.number);
		} else if (labels.includes("dl/approved")) {
			(ready.has(i.number) ? cls.approved : cls.waiting).push(i.number);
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
	merged: number[],
	inFlight: number[] = [],
	store: StoreCoverage = { on: false, covered: [] },
): number {
	return classifyDrive(issues, merged, inFlight, store).dispatchable.length;
}

/** Two tickets are RELATED (ticket #286) when they share a NAMED `dl/area/*` label or one
 * depends on the other — the fill rule's pairing. A ticket is never related to itself, and a
 * bare `dl/area/` label (no area name, ticket #317) is not a shared area: it relates nothing. */
export function areRelated(a: IssueInfo, b: IssueInfo): boolean {
	if (a.number === b.number) return false;
	const areas = new Set((a.labels ?? []).filter((l) => l.startsWith("dl/area/") && l.length > "dl/area/".length));
	if ([...areas].some((l) => (b.labels ?? []).includes(l))) return true;
	return a.deps.includes(b.number) || b.deps.includes(a.number);
}

/** One fill hold (ticket #286): an approved branch the gate clause withholds while a related
 * review runs, so the related branch can ride the same train instead of a solo one. */
export interface TrainFill {
	/** The approved (gate-ready) ticket the gate clause holds. */
	ticket: number;
	/** The related ticket whose dl/in-review review ends the hold. */
	waitingOn: number;
}

/**
 * The fill rule (ticket #286): the gate clause holds each approved branch that has a RELATED
 * ticket in dl/in-review, while fewer branches wait approved than gate.train_max — a full
 * train never waits. The hold ends with the related review: APPROVE brings the branch into
 * the approved set (both ride the train), CHANGES sends it back to its implementer (the
 * approved branch gates alone — an in-progress ticket never holds). A blocked related ticket
 * never holds: its review does not end on its own. Deterministic: the named waiting-on
 * ticket is the SMALLEST related in-review number.
 */
export function trainFills(approved: number[], issues: IssueInfo[], trainMax: number = DEFAULT_TRAIN_MAX): TrainFill[] {
	if (approved.length >= trainMax) return [];
	const byNum = new Map(issues.map((i) => [i.number, i]));
	const out: TrainFill[] = [];
	for (const a of approved) {
		const ai = byNum.get(a);
		if (!ai) continue;
		let waitOn = -1;
		for (const b of issues) {
			if (b.number === a || b.blocked) continue;
			if (!(b.labels ?? []).includes("dl/in-review")) continue;
			if (!areRelated(ai, b)) continue;
			if (waitOn === -1 || b.number < waitOn) waitOn = b.number;
		}
		if (waitOn > 0) out.push({ ticket: a, waitingOn: waitOn });
	}
	return out;
}

/** The fill state as ONE line (the settle audit and devloop_status share it):
 * `train: filling #a (waiting on review of #b)` — one segment per held branch. An EMPTY fill
 * set renders EMPTY, never a bare `train: ` (ticket #317): both callers guard, and so does
 * the renderer itself. */
export function renderTrainFills(fills: TrainFill[]): string {
	if (fills.length === 0) return "";
	return `train: ${fills.map((f) => `filling #${f.ticket} (waiting on review of #${f.waitingOn})`).join("; ")}`;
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
		// `until`: absent, or exactly "closed" (ticket #184). Any other value is malformed.
		if (h.until !== undefined && h.until !== "closed") continue;
		out.push({ tickets: [...(h.tickets as number[])], reason: h.reason, heldAt: h.heldAt, blocker: h.blocker as number, ...(h.until === "closed" ? { until: "closed" as const } : {}) });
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
 * The #164 hold-expiry facts from the dispatch state: every TICKET whose entry exists and
 * is not running (done/crashed/interrupted/blocked/no-status). Review and ad-hoc keys
 * (`review-<n>`, `<role>-<ts>`) are not ticket keys and never count. Shared by the settle
 * gate and the status fill line (ticket #317).
 */
export function terminalBlockersFrom(state: Record<string, { status?: string }>): number[] {
	return Object.keys(state)
		.filter((k) => /^\d+$/.test(k) && state[k].status !== "running")
		.map(Number);
}

/**
 * The active-hold view (tickets #164/#184): expiry runs FIRST. A hold whose blocker is
 * closed has expired. A plain #164 hold has ALSO expired when its blocker's dispatch entry
 * is terminal; an until-"closed" hold has not. `holds` = the surviving declarations;
 * `dispatch` = the tickets every active hold withholds from the DISPATCH clause;
 * `all` = the tickets the until-"closed" holds withhold from EVERY clause. The settle gate
 * and the status fill line share this one step (ticket #317): neither surface can show a
 * fill the other withholds.
 */
export function resolveActiveHolds(
	holds: LoopHold[] | undefined,
	closed: number[],
	terminalBlockers: number[] | undefined,
): { holds: LoopHold[]; dispatch: Set<number>; all: Set<number> } {
	const term = new Set(terminalBlockers ?? []);
	const active = (holds ?? []).filter(
		(h) => !closed.includes(h.blocker) && (h.until === "closed" || !term.has(h.blocker)),
	);
	const dispatch = new Set<number>();
	const all = new Set<number>();
	for (const h of active) {
		for (const t of h.tickets) {
			dispatch.add(t);
			if (h.until === "closed") all.add(t);
		}
	}
	return { holds: active, dispatch, all };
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
	const overrules = readReviewOverrules(stateDir);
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
		// An overruled review (ticket #185) counts as passed, like an APPROVE.
		if (parseReviewVerdict(body) === "APPROVE" || reviewOverruled(stateDir, Number(m[1]), body, overrules)) tickets.add(Number(m[1]));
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
 * K for the drive repeat breaker: a drive clause gives the SAME instruction at most K times,
 * then it is quiet until its own tickets change. K=3: three identical messages are enough for
 * the instruction to be understood, and they bound the context pollution; K=1–2 would release
 * before the model had a full turn to act on a merely confusing instruction, and a larger K
 * buys nothing — after three identical nudges the instruction was read and cannot be done.
 * The count BOUNDS the delivered fires; the nudge interval (#472) SPACES them — a fire inside
 * the interval of the key's last fire is suppressed without burning a count. Keep the two
 * breakers distinct: do not merge spacing into the limit.
 */
export const DRIVE_REPEAT_LIMIT = 3;

/** The key of one drive clause (ticket #184): the clause name and its OWN tickets. The
 * repeat count is kept for each key, so only a change of the clause's tickets starts the
 * count again — not the running count, the cap, or another clause. */
export function clauseKey(clause: string, items: readonly (number | string)[]): string {
	const sorted = items.every((x) => typeof x === "number")
		? (items as number[]).slice().sort((a, b) => a - b).map(String)
		: items.map(String).sort();
	return `${clause}:${sorted.join("/")}`;
}

/** The way out, appended to every drive nudge (ticket #184). A nudge that the orchestrator
 * cannot follow must not push it to act against its judgement, or to repeat itself. */
function driveFooter(now: number | undefined): string {
	const at = now === undefined ? "" : ` Time now: ${new Date(now).toISOString().slice(0, 16).replace("T", " ")} UTC.`;
	return (
		`[n/${DRIVE_REPEAT_LIMIT}] = how many times the loop gave this same instruction; after ${DRIVE_REPEAT_LIMIT} it stops asking until the named tickets change.${at}\n` +
		`If you cannot do an instruction now, do NOT act against your own judgement to satisfy it. Record a hold in the loop state's loop-holds.json (add "until": "closed" for a ticket that is past dispatch), or set dl/blocked with the question for the operator — cite a LOOP-RULES.md rule ID, or tag the question "ruleless — genuine uncertainty" (#452). Give the reason in a few lines, one time, and end the turn. Do not repeat an earlier answer.`
	);
}

/** The ONE spaced-clause segment (ticket #472): the pass audit and the block decision's
 * carried audit share it — every suppression leaves the SAME trace, pass or block. */
function spacedSegment(keys: string[], intervalMs: number): string {
	return `spaced within ${intervalMs / 1000}s of the last identical nudge, fires again after the interval: ${keys.join(", ")}`;
}

/**
 * Pure evaluation of the stop gate.
 * Priority: (1) red fast check, (2) dirty tree, (3) phased loop drive (ticket #147):
 * plan / dispatchable / delivered-awaiting-review / stage / approved-awaiting-gate /
 * gated-awaiting-merge / next-slice (ticket #191). (1) and (2) are bounded by maxBlocks
 * (bump the counter); the drive
 * never bumps the bounded counter. Each drive clause has its OWN repeat count (ticket #184):
 * the same instruction is given at most K times, then the clause is quiet until its tickets
 * change. The identical nudge is further SPACED by the nudge interval (ticket #472): a fire
 * inside the interval of the clause key's last DELIVERED fire is suppressed — audited, not
 * delivered, its count does not advance. The interval spaces fires; the count bounds them —
 * the two breakers stay distinct. When every clause that could nudge is quiet or spaced,
 * the gate passes with an audit line; when a spaced clause sits beside a fresh one the gate
 * blocks on the fresh one and the spaced clause's audit rides the decision (#472 review:
 * every suppression leaves a trace, pass or block).
 * Declared orchestrator holds (ticket #164) sit INSIDE clause (3): a hold withholds its
 * tickets from the dispatch class — a hold `until: "closed"` (ticket #184) from every class —
 * before the clauses are built, and an all-held settle passes with one informational line.
 * The fill rule (ticket #286) sits in the gate clause: while a related ticket is dl/in-review
 * and fewer branches wait approved than gate.train_max, the approved branches are held from
 * the clause and the settle names the fill (`train: filling #a (waiting on review of #b)`).
 * The gate pipeline (ticket #176) sits alongside: pipeline tickets leave the REVIEW class by
 * the same mechanism. An approved ticket on a dependency that is not gate-ready is in no
 * clause (ticket #184); the settle line names what it waits on.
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
	const cls = classifyDrive(i.issues, i.merged, i.inFlight, {
		on: i.scenariosOn === true,
		covered: i.covered ?? [],
	});
	// Declared holds: expiry runs BEFORE suppression. A #164 hold expires when its blocker
	// closed or the blocker's dispatch entry is terminal, and withholds from the DISPATCH
	// clause only. A hold `until: "closed"` (#184) expires only when the blocker closed, and
	// withholds from every clause — the terminal-entry rule does not fit a ticket that is
	// past dispatch (its blocker's child is usually terminal already).
	const holdView = resolveActiveHolds(i.holds, i.closed, i.holdBlockersTerminal);
	const activeHolds = holdView.holds;
	const heldDispatch = holdView.dispatch;
	const heldAll = holdView.all;
	// The gate pipeline (ticket #176): train-record riders and APPROVE'd reviews leave the
	// REVIEW class only — the dispatch clause (red-train fix work) and the label-owned
	// clauses stay untouched, so a pipeline fact can never mask work that still needs a hand.
	const pipeline = new Set(i.gatePipeline ?? []);
	const free = (n: number): boolean => !heldAll.has(n);
	const clsEff: DriveClasses = {
		...cls,
		dispatchable: i.planWork ? [] : cls.dispatchable.filter((n) => !heldDispatch.has(n)),
		pending: cls.pending.filter((n) => !pipeline.has(n) && free(n)),
		approved: cls.approved.filter(free),
		gated: cls.gated.filter(free),
	};
	const stageWork = (i.stageWork ?? []).filter((w) => free(w.ticket));
	// The fill rule (ticket #286): while a related ticket (shared dl/area/* or a dependency
	// edge) is dl/in-review and fewer branches wait approved than gate.train_max, the gate
	// clause holds the approved branches — the related review may approve into the same train.
	// A full train never waits; the hold ends with the related review either way.
	const fills = trainFills(clsEff.approved, i.issues, i.trainMax ?? DEFAULT_TRAIN_MAX);
	const filling = new Set(fills.map((f) => f.ticket));
	// The loop drive. Every clause names the tickets it counts — an unnamed count is the
	// 2026-11-25 livelock shape. `emit` false = the clause exists (its count is kept) but it
	// does not nudge now (no free slot).
	const name = (xs: number[]): string => xs.map((n) => `#${n}`).join(", ");
	const clauses: { key: string; text: string; emit: boolean }[] = [];
	if (i.planWork?.next) {
		clauses.push({
			key: `plan:${i.planWork.fp}`,
			emit: true,
			text: `A ticket plan is drafted and not approved (no implementer starts until it is): ${i.planWork.next}`,
		});
	}
	if (clsEff.dispatchable.length > 0) {
		// The satisfaction basis must be truthful (ticket #238): a dependency satisfied only
		// by the stacking allowance (in flight, not merged) is disclosed by number — the line
		// never claims "dependencies merged" while an unmerged dependency still flies.
		const inFlightSet = new Set(i.inFlight);
		const mergedSet = new Set(i.merged);
		const flying = [
			...new Set(clsEff.dispatchable.flatMap((n) => i.issues.find((x) => x.number === n)?.deps ?? [])),
		]
			.filter((d) => inFlightSet.has(d) && !mergedSet.has(d))
			.sort((a, b) => a - b);
		const basis =
			flying.length > 0
				? `(unblocked; deps merged or in flight: ${name(flying)} running)`
				: "(unblocked, dependencies merged)";
		clauses.push({
			key: clauseKey("dispatch", clsEff.dispatchable),
			emit: i.running < i.cap,
			text: `${clsEff.dispatchable.length} ticket(s) are startable ${basis} and a dispatch slot is free (running ${i.running}/${i.cap}): ${name(clsEff.dispatchable)}. Keep going: dispatch them with devloop_dispatch, gate and merge what is dl/gated.`,
		});
	}
	if (clsEff.pending.length > 0) {
		clauses.push({
			key: clauseKey("review", clsEff.pending),
			emit: true,
			text: `${clsEff.pending.length} delivered branch(es) await the reviewer (the implementer child finished, but no review has been dispatched): ${name(clsEff.pending)}. Keep going: dispatch the code-reviewer for each (devloop_dispatch), then gate and merge what is dl/gated.`,
		});
	}
	const stagePending = stageWork.filter((w) => w.state === "pending");
	const stageChanges = stageWork.filter((w) => w.state === "changes");
	if (stagePending.length > 0) {
		clauses.push({
			key: clauseKey("stage", stagePending.map((w) => `${w.ticket}.${w.stage}`)),
			emit: true,
			text: `${stagePending.length} required stage(s) await a run on a ticket whose code review is APPROVE: ${stagePending.map((w) => `#${w.ticket} awaiting stage ${w.stage}`).join(", ")}. Keep going: ${stagePending.map((w) => `devloop_dispatch {stage: "${w.stage}", ticket: ${w.ticket}}`).join("; ")}. A stage that keeps ending with no parsable verdict line will re-run forever — waive it instead: ${stagePending.map((w) => `devloop_overrule {ticket: ${w.ticket}, stage: "${w.stage}", reason, waive: true}`).join("; ")} (ticket #478). The gate refuses a branch until its required stages are satisfied.`,
		});
	}
	if (stageChanges.length > 0) {
		clauses.push({
			key: clauseKey("stage-changes", stageChanges.map((w) => `${w.ticket}.${w.stage}`)),
			emit: true,
			text: `${stageChanges.length} required stage(s) asked for changes: ${stageChanges.map((w) => `#${w.ticket} (stage ${w.stage})`).join(", ")}. Keep going: re-dispatch the implementer for each ticket (the stage findings are its mission), then the code-reviewer, then the stage again. If the findings give no path forward, or are not critical, overrule the stage: devloop_overrule {ticket, stage, reason}. If the stage's role emits no parsable verdict line, waive it: devloop_overrule {ticket, stage, reason, waive: true} (ticket #478).`,
		});
	}
	if (clsEff.approved.length > 0) {
		const gateReady = clsEff.approved.filter((n) => !filling.has(n));
		if (gateReady.length > 0) {
			clauses.push({
				key: clauseKey("gate", gateReady),
				emit: true,
				text: `${gateReady.length} ticket(s) are dl/approved and await the gate: ${name(gateReady)}. Keep going: run the batch gate for them (devloop_gate), then merge what is dl/gated.`,
			});
		}
	}
	if (clsEff.gated.length > 0) {
		clauses.push({
			key: clauseKey("merge", clsEff.gated),
			emit: true,
			text: `${clsEff.gated.length} ticket(s) are dl/gated and await the merge: ${name(clsEff.gated)}. Keep going: merge them in gate order (devloop_merge).`,
		});
	}
	// The next-slice drive (spec-ledger §4, ticket #191): the ledger has gap rows, the queue
	// is running low (fewer startable tickets than free implementer slots), and the plan
	// loop owes nothing — the ANALYST plans the next slice, not an implementer. The clause
	// key carries the gap count: a new count is progress, and the repeat breaker re-arms.
	if (i.nextSlice && i.nextSlice.gapRows > 0 && !i.planWork) {
		const freeSlots = i.cap - i.running;
		if (clsEff.dispatchable.length < freeSlots) {
			clauses.push({
				key: clauseKey("slice", [i.nextSlice.gapRows]),
				emit: true,
				text: `The ledger holds ${i.nextSlice.gapRows} un-ticketed gap row(s), but only ${clsEff.dispatchable.length} startable ticket(s) for ${freeSlots} free implementer slot(s): the queue runs low. Keep going: devloop_dispatch {role: "analyst", spec: "${i.nextSlice.spec}"} — the analyst plans the NEXT slice of the ledger (its brief names the ledger).`,
			});
		}
	}
	const liveKeys = clauses.map((c) => c.key);
	const counts = i.clauseBlocks ?? {};
	const fires = i.clauseFires ?? {};
	const interval = i.nudgeIntervalMs ?? DEFAULT_NUDGE_INTERVAL_MS;
	const eligible = clauses.filter((c) => c.emit);
	// The two breakers stay DISTINCT (ticket #472): the interval SPACES fires — a clause whose
	// last delivered fire sits within the interval is suppressed this settle (audited, its
	// count does not advance); the count BOUNDS them — K delivered fires per clause key, then
	// quiet until the key's tickets change. Without a clock (now absent) nothing is spaced:
	// the gate fails open toward delivering the nudge.
	const spaced = (c: { key: string }): boolean =>
		i.now !== undefined && fires[c.key] !== undefined && i.now - fires[c.key] < interval;
	const spacedOut = eligible.filter((c) => (counts[c.key] ?? 0) < DRIVE_REPEAT_LIMIT && spaced(c));
	const fresh = eligible.filter((c) => (counts[c.key] ?? 0) < DRIVE_REPEAT_LIMIT && !spaced(c));
	if (fresh.length > 0) {
		return {
			action: "block",
			bumpCounter: false,
			message: `${fresh.map((c) => `[${(counts[c.key] ?? 0) + 1}/${DRIVE_REPEAT_LIMIT}] ${c.text}`).join("\n")}\n\n${driveFooter(i.now)}`,
			keys: fresh.map((c) => c.key),
			liveKeys,
			// Every suppression leaves a trace, pass or block (#472 review): on a mixed
			// board the spaced clauses ride the block decision; the caller emits the line.
			audit: spacedOut.length > 0 ? `devloop stop-gate AUDIT: ${spacedSegment(spacedOut.map((c) => c.key), interval)}` : undefined,
		};
	}
	// Nothing nudges. Say why in ONE line (the console channel): the clauses that are quiet
	// after K nudges, the clauses spaced within the nudge interval, the tickets a hold
	// withholds, the review work in the gate pipeline, and the approved tickets that wait on
	// a dependency.
	const segs: string[] = [];
	const quiet = eligible.filter((c) => (counts[c.key] ?? 0) >= DRIVE_REPEAT_LIMIT);
	if (quiet.length > 0) {
		segs.push(`quiet after ${DRIVE_REPEAT_LIMIT} identical nudges, until its tickets change: ${quiet.map((c) => c.key).join(", ")}`);
	}
	if (spacedOut.length > 0) {
		segs.push(spacedSegment(spacedOut.map((c) => c.key), interval));
	}
	const driven = new Set<number>([...cls.pending, ...cls.approved, ...cls.gated, ...(i.stageWork ?? []).map((w) => w.ticket)]);
	const heldParts = activeHolds
		.map((h) => {
			const ts = h.tickets.filter((t) => (!i.planWork && cls.dispatchable.includes(t)) || (h.until === "closed" && driven.has(t)));
			return ts.length > 0 ? `${name(ts)} — ${h.reason}` : "";
		})
		.filter(Boolean);
	// The #164 line names a dispatch hold only when the WHOLE startable set is held (a
	// partly-held set with no free slot is the plain capacity settle).
	const anyAllHold = activeHolds.some((h) => h.until === "closed" && h.tickets.some((t) => driven.has(t)));
	if (heldParts.length > 0 && (anyAllHold || (cls.dispatchable.length > 0 && clsEff.dispatchable.length === 0))) {
		segs.push(`held: ${heldParts.join("; ")}`);
	}
	const piped = cls.pending.filter((n) => pipeline.has(n));
	if (piped.length > 0 && clsEff.pending.length === 0) {
		segs.push(`in gate pipeline: ${name(piped)} — review landed or rides a train record`);
	}
	if (fills.length > 0) {
		segs.push(renderTrainFills(fills));
	}
	if (cls.waiting.length > 0) {
		const byNum = new Map(i.issues.map((x) => [x.number, x]));
		const mergedSet = new Set(i.merged);
		segs.push(
			`approved, waiting on a dependency that is not approved: ${cls.waiting
				.map((n) => `#${n} (needs ${name((byNum.get(n)?.deps ?? []).filter((d) => !mergedSet.has(d)))})`)
				.join(", ")}`,
		);
	}
	if (segs.length > 0) {
		return { action: "pass", audit: `devloop stop-gate${eligible.length > 0 ? " AUDIT" : ""}: ${segs.join("; ")} — settling`, liveKeys };
	}
	return { action: "pass", liveKeys };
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

/** Per-repo drive-repeat state, stored next to the counter (never committed): a JSON object,
 * clause key → nudges given (ticket #184). */
export function driveStatePath(repoRoot: string): string {
	const common = execFileSync("git", ["rev-parse", "--git-common-dir"], { cwd: repoRoot, stdio: "pipe" })
		.toString()
		.trim();
	return path.isAbsolute(common) ? path.join(common, "devloop-stop-drive") : path.join(repoRoot, common, "devloop-stop-drive");
}

/** Read the clause counts. A missing, corrupt or old-format file reads as no counts. */
export function readClauseBlocks(p: string): Record<string, number> {
	try {
		const raw = JSON.parse(readFileSync(p, "utf8")) as unknown;
		if (typeof raw !== "object" || raw === null || Array.isArray(raw)) return {};
		const out: Record<string, number> = {};
		for (const [k, v] of Object.entries(raw)) if (Number.isInteger(v) && (v as number) > 0) out[k] = v as number;
		return out;
	} catch {
		return {};
	}
}

/** Write the clause counts; no counts = no file. */
export function writeClauseBlocks(p: string, counts: Record<string, number>): void {
	if (Object.keys(counts).length === 0) {
		resetDriveState(p);
		return;
	}
	mkdirSync(path.dirname(p), { recursive: true });
	writeFileSync(p, `${JSON.stringify(counts)}\n`);
}

/** Clears the drive-repeat state (best effort; no-op when the file is absent). A new
 * orchestrator session calls it: a new session gets every instruction again. A gaveUp pass
 * (exhausted red-fast-check or dirty clause) gave up BEFORE the drive was read and LEAVES
 * THE STATE INTACT. */
export function resetDriveState(p: string): void {
	try {
		unlinkSync(p);
	} catch {
		/* best effort */
	}
}

/** Per-repo last-fire stamps, stored next to the drive counts (never committed): a JSON
 * object, clause key → epoch ms of the last DELIVERED nudge (ticket #472). The interval
 * breaker reads them; a suppressed fire never advances its stamp. */
export function firesStatePath(repoRoot: string): string {
	const common = execFileSync("git", ["rev-parse", "--git-common-dir"], { cwd: repoRoot, stdio: "pipe" })
		.toString()
		.trim();
	return path.isAbsolute(common) ? path.join(common, "devloop-stop-fires") : path.join(repoRoot, common, "devloop-stop-fires");
}

/** Read the last-fire stamps. A missing, corrupt or malformed file reads as NO stamps
 * (fail-open toward delivering: a broken file may not suppress a nudge). */
export function readClauseFires(p: string): Record<string, number> {
	try {
		const raw = JSON.parse(readFileSync(p, "utf8")) as unknown;
		if (typeof raw !== "object" || raw === null || Array.isArray(raw)) return {};
		const out: Record<string, number> = {};
		for (const [k, v] of Object.entries(raw)) if (typeof v === "number" && Number.isFinite(v) && v >= 0) out[k] = v;
		return out;
	} catch {
		return {};
	}
}

/** Write the last-fire stamps; no stamps = no file. */
export function writeClauseFires(p: string, fires: Record<string, number>): void {
	if (Object.keys(fires).length === 0) {
		resetClauseFires(p);
		return;
	}
	mkdirSync(path.dirname(p), { recursive: true });
	writeFileSync(p, `${JSON.stringify(fires)}\n`);
}

/** Clears the last-fire stamps (best effort; no-op when the file is absent). The new-session
 * reset rides with resetDriveState (ticket #472). */
export function resetClauseFires(p: string): void {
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
