import assert from "node:assert/strict";
import test from "node:test";
import { mkdtempSync, mkdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { evaluateStopGate, countStartable, readLoopHolds, readGatePipeline, classifyDrive, driveFingerprint, DRIVE_REPEAT_LIMIT } from "../../extension/src/stopgate.ts";
import type { IssueInfo, LoopHold } from "../../extension/src/stopgate.ts";

const base = {
	fastCheckPassed: true,
	fastCheckTail: "",
	dirty: false,
	requireCleanTree: true,
	maxBlocks: 5,
	currentBlocks: 0,
	issues: [] as IssueInfo[],
	closed: [] as number[],
	inFlight: [] as number[],
	running: 0,
	cap: 3,
};

test("all clean, nothing open -> pass", () => {
	const d = evaluateStopGate(base);
	assert.equal(d.action, "pass");
});

test("red fast check -> bounded block, counter bumps", () => {
	const d = evaluateStopGate({ ...base, fastCheckPassed: false, fastCheckTail: "2 tests failed" });
	assert.equal(d.action, "block");
	assert.equal(d.bumpCounter, true);
	assert.match(d.message, /2 tests failed/);
});

test("red fast check at max blocks -> give up (pass, counter reset)", () => {
	const d = evaluateStopGate({ ...base, fastCheckPassed: false, fastCheckTail: "x", currentBlocks: 5 });
	assert.equal(d.action, "pass");
	assert.equal(d.gaveUp, true);
});

test("dirty tree with requireCleanTree -> bounded block", () => {
	const d = evaluateStopGate({ ...base, dirty: true });
	assert.equal(d.action, "block");
	assert.match(d.message, /uncommitted/i);
});

test("dirty tree with requireCleanTree=false -> pass", () => {
	const d = evaluateStopGate({ ...base, dirty: true, requireCleanTree: false });
	assert.equal(d.action, "pass");
});

test("startable ticket + free slot -> loop-drive block, unbounded, no counter bump", () => {
	const d = evaluateStopGate({ ...base, issues: [{ number: 7, blocked: false, deps: [] }], currentBlocks: 999 });
	assert.equal(d.action, "block");
	assert.equal(d.bumpCounter, false);
	assert.match(d.message, /startable/i);
	assert.match(d.message, /slot/i);
});

test("all open tickets blocked -> pass", () => {
	const d = evaluateStopGate({ ...base, issues: [{ number: 7, blocked: true, deps: [] }] });
	assert.equal(d.action, "pass");
});

test("startable but at capacity -> pass (children will report)", () => {
	const d = evaluateStopGate({ ...base, issues: [{ number: 7, blocked: false, deps: [] }], running: 3 });
	assert.equal(d.action, "pass");
});

test("ticket waiting on an open dependency is not startable", () => {
	const d = evaluateStopGate({ ...base, issues: [{ number: 9, blocked: false, deps: [7] }], closed: [] });
	assert.equal(d.action, "pass");
	const d2 = evaluateStopGate({ ...base, issues: [{ number: 9, blocked: false, deps: [7] }], closed: [7] });
	assert.equal(d2.action, "block");
	// A dep that is merely in flight satisfies the loop-drive definition of startable.
	const d3 = evaluateStopGate({ ...base, issues: [{ number: 9, blocked: false, deps: [7] }], inFlight: [7] });
	assert.equal(d3.action, "block");
});

test("red fast check outranks the loop drive (priority ordering)", () => {
	const d = evaluateStopGate({
		...base,
		fastCheckPassed: false,
		fastCheckTail: "lint exploded",
		issues: [{ number: 7, blocked: false, deps: [] }],
	});
	assert.equal(d.action, "block");
	assert.match(d.message, /lint exploded/);
	assert.equal(d.bumpCounter, true);
});

test("countStartable counts unblocked issues whose deps are all closed", () => {
	const issues: IssueInfo[] = [
		{ number: 1, blocked: false, deps: [] },
		{ number: 2, blocked: true, deps: [] },
		{ number: 3, blocked: false, deps: [2] },
		{ number: 4, blocked: false, deps: [1] },
	];
	assert.equal(countStartable(issues, []), 1); // only #1
	assert.equal(countStartable(issues, [2]), 2); // #3 unblocks
	assert.equal(countStartable(issues, [1, 2]), 3); // #4 unblocks too
	assert.equal(countStartable(issues, [], [2]), 2); // in-flight counts as satisfied
	assert.equal(countStartable(issues, [1], [2]), 3);
});

// ---------------------------------------------------------------------------
// Phased loop drive (ticket #147): the drive classes by ticket facts —
// dispatchable / delivered-awaiting-review / approved-awaiting-gate /
// gated-awaiting-merge — each clause NAMING the tickets it counts. A child
// in flight (implementer or review) drives nothing; the 2026-11-25 livelock
// (an identical unnamed count naming an impossible action) is the incident
// shape pinned below.
// ---------------------------------------------------------------------------

const incidentIssues: IssueInfo[] = [
	// #110: delivered, under review — a RUNNING review entry suppresses every clause.
	{ number: 110, blocked: false, deps: [], labels: ["dl/in-review"], implementer: "done", reviewRunning: true },
	// #146: open, unlabelled, no entries — the one truly dispatchable ticket.
	{ number: 146, blocked: false, deps: [] },
];

test("incident shape: an in-review delivered ticket with a running review drives nothing — the block names only the dispatchable ticket", () => {
	const d = evaluateStopGate({ ...base, issues: incidentIssues, running: 0, cap: 2 });
	assert.equal(d.action, "block");
	assert.equal(d.bumpCounter, false, "the loop drive is unbounded — it never bumps the bounded counter");
	assert.ok((d as { message: string }).message.includes("#146"), "the block names the ticket it counts:");
	assert.ok(!(d as { message: string }).message.includes("#110"), "the in-pipeline ticket is NOT named (no clause applies to it):");
	assert.match(d.message, /running 0\/2/);
});

test("a lone dl/in-progress ticket with a RUNNING implementer entry drives nothing (solo-implementer livelock) — settle passes", () => {
	const d = evaluateStopGate({
		...base,
		issues: [{ number: 110, blocked: false, deps: [], labels: ["dl/in-progress"], implementer: "running" }],
	});
	assert.equal(d.action, "pass", "the child in flight IS the loop's work — the gate must not re-inject a startable count");
});

test("a terminal implementer entry (crashed / interrupted / blocked) drives the dispatch clause (re-dispatch/resume) — unbounded", () => {
	for (const status of ["crashed", "interrupted", "blocked"] as const) {
		const d = evaluateStopGate({
			...base,
			issues: [{ number: 110, blocked: false, deps: [], labels: ["dl/in-progress"], implementer: status }],
		});
		assert.equal(d.action, "block", `implementer ${status}: the ticket must drive the dispatch clause`);
		assert.match(d.message, /startable/i);
		assert.ok((d as { message: string }).message.includes("#110"), "the dispatch clause names the ticket");
	}
});

test("dl/approved (not dl/gated) drives the gate clause, naming the ticket and the concrete tool (devloop_gate) — unbounded", () => {
	const d = evaluateStopGate({
		...base,
		issues: [{ number: 41, blocked: false, deps: [], labels: ["dl/approved"], implementer: "done" }],
	});
	assert.equal(d.action, "block");
	assert.ok(!(d as { message: string }).message.toLowerCase().includes("startable"), "an approved ticket is NOT dispatched");
	assert.ok((d as { message: string }).message.includes("#41"), "the gate clause names the ticket");
	assert.ok((d as { message: string }).message.includes("devloop_gate"), "the gate clause names the concrete tool");
});

test("dl/gated drives the merge clause, naming the ticket and the concrete tool (devloop_merge) — unbounded", () => {
	const d = evaluateStopGate({
		...base,
		issues: [{ number: 42, blocked: false, deps: [], labels: ["dl/gated"], implementer: "done" }],
		currentBlocks: 999, // still unbounded at an absurd bounded-counter count
	});
	assert.equal(d.action, "block");
	assert.ok(!(d as { message: string }).message.toLowerCase().includes("startable"), "a gated ticket is NOT dispatched or re-gated");
	assert.ok((d as { message: string }).message.includes("#42"), "the merge clause names the ticket");
	assert.ok((d as { message: string }).message.includes("devloop_merge"), "the merge clause names the concrete tool");
});

// ---------------------------------------------------------------------------
// Late-report loop drive (ticket #121/#124): a done implementer entry with no
// RUNNING review is work-to-do — owned by the review clause, never the
// dispatch clause (a label anomaly must not re-dispatch the implementer).
// ---------------------------------------------------------------------------

test("pending review: a delivered branch awaiting the reviewer blocks settlement (unbounded, no counter bump)", () => {
	const d = evaluateStopGate({
		...base,
		issues: [{ number: 103, blocked: false, deps: [], labels: ["dl/in-progress"], implementer: "done" }],
	});
	assert.equal(d.action, "block");
	assert.equal(d.bumpCounter, false, "loop drive is unbounded — the harness invariant, not a bounded block");
	assert.match(d.message, /#103/);
	assert.match(d.message, /reviewer/i);
	assert.ok(!(d as { message: string }).message.toLowerCase().includes("startable"), "a delivered ticket is driven by the REVIEW clause, not re-dispatched");
	// even at an absurd block count the drive stands (unbounded)
	const d2 = evaluateStopGate({
		...base,
		issues: [{ number: 103, blocked: false, deps: [], labels: ["dl/in-progress"], implementer: "done" }],
		currentBlocks: 999,
	});
	assert.equal(d2.action, "block");
});

test("pending review: the clause follows the delivered entry, not the label (unlabelled done entry claims the review, not the dispatch)", () => {
	const d = evaluateStopGate({
		...base,
		issues: [{ number: 103, blocked: false, deps: [], implementer: "done" }], // no pipeline label at all
	});
	assert.equal(d.action, "block");
	assert.ok((d as { message: string }).message.includes("await the reviewer"), "the review clause claims the delivered branch:");
	assert.ok(!(d as { message: string }).message.toLowerCase().includes("startable"), "the dispatch clause must not claim it");
});

test("pending review: only a RUNNING review suppresses the clause — a terminal review entry of any kind re-arms it", () => {
	// Terminal review = reviewRunning false (the caller sets it true only for `running`):
	const rearm = evaluateStopGate({
		...base,
		issues: [{ number: 124, blocked: false, deps: [], labels: ["dl/in-review"], implementer: "done", reviewRunning: false }],
	});
	assert.equal(rearm.action, "block");
	assert.ok((rearm as { message: string }).message.includes("await the reviewer"), "the crashed/interrupted reviewer leaves the branch unreviewed:");
	// The live running reviewer is the incident shape: NOTHING drives.
	const live = evaluateStopGate({
		...base,
		issues: [{ number: 124, blocked: false, deps: [], labels: ["dl/in-review"], implementer: "done", reviewRunning: true }],
	});
	assert.equal(live.action, "pass", "delivered + running review = the incident shape: no clause applies");
});

test("pending review: absent facts leave the dispatch decisions byte-identical", () => {
	assert.equal(evaluateStopGate(base).action, "pass");
	const solo = evaluateStopGate({ ...base, issues: [{ number: 7, blocked: false, deps: [] }] });
	const withNoEntry = evaluateStopGate({ ...base, issues: [{ number: 7, blocked: false, deps: [], implementer: undefined, reviewRunning: undefined }] });
	assert.equal(solo.action, "block");
	assert.equal((solo as { message: string }).message, (withNoEntry as { message: string }).message, "the dispatch clause alone is unchanged when no entries exist");
});

test("pending review: dispatchable tickets AND delivered branches both drive, each named once", () => {
	const d = evaluateStopGate({
		...base,
		issues: [
			{ number: 7, blocked: false, deps: [] },
			{ number: 9, blocked: false, deps: [], labels: ["dl/in-progress"], implementer: "done" },
			{ number: 10, blocked: false, deps: [], labels: ["dl/in-review"], implementer: "done" },
		],
	});
	assert.equal(d.action, "block");
	assert.match(d.message, /startable/i);
	assert.match(d.message, /#7/);
	assert.match(d.message, /#9/);
	assert.match(d.message, /#10/);
	assert.match(d.message, /reviewer/i);
});

test("pending review: red fast check and dirty tree outrank the loop drive (priority ordering)", () => {
	const red = evaluateStopGate({
		...base,
		fastCheckPassed: false,
		fastCheckTail: "lint exploded",
		issues: [{ number: 9, blocked: false, deps: [], labels: ["dl/in-progress"], implementer: "done" }],
	});
	assert.equal(red.action, "block");
	assert.equal(red.bumpCounter, true);
	assert.match(red.message, /lint exploded/);
	assert.ok(!red.message.includes("#9"), "the fast-check message is not diluted by the drive clause");
});

// ---------------------------------------------------------------------------
// Drive repeat breaker (ticket #147): consecutive settles against an UNCHANGED
// drive state block at most K times, then the gate passes with an audit line;
// any state change re-blocks (the count restarts).
// ---------------------------------------------------------------------------

function mustBlock(d: import("../../extension/src/stopgate.ts").StopGateDecision): { message: string; bumpCounter: boolean; fingerprint?: string } {
	if (d.action !== "block") throw new Error(`expected a block, got: ${JSON.stringify(d)}`);
	return d;
}

test("drive repeat breaker: identical drive state blocks 3 times, the 4th settle passes with an audit line", () => {
	const attempt = (last: string | undefined, blocks: number) =>
		evaluateStopGate({ ...base, issues: incidentIssues, running: 0, cap: 2, lastDriveFingerprint: last, driveBlocks: blocks });
	// 1st, 2nd, 3rd identical attempt: block, carrying the same fingerprint.
	const b1 = mustBlock(attempt(undefined, 0));
	assert.ok(b1.fingerprint, "a drive block carries its fingerprint");
	const b2 = mustBlock(attempt(b1.fingerprint, 1));
	const b3 = mustBlock(attempt(b1.fingerprint, 2));
	assert.equal(b2.fingerprint, b1.fingerprint, "the unchanged state carries the same fingerprint");
	assert.equal(b3.fingerprint, b1.fingerprint);
	// 4th identical attempt: the gate PASSES with an audit line (console, not the counter file).
	const p4 = attempt(b1.fingerprint, 3);
	assert.equal(p4.action, "pass");
	assert.ok(p4.audit, "the release emits an audit line");
	// The release is sticky while the state stays unchanged: it does not re-block.
	const p5 = attempt(b1.fingerprint, 3);
	assert.equal(p5.action, "pass");
	assert.ok(p5.audit);
});

test("drive repeat breaker: a changed drive state re-blocks — the count restarts at the new state", () => {
	const changed = [...incidentIssues, { number: 148, blocked: false, deps: [] }];
	const attempt = (issues: IssueInfo[], last: string | undefined, blocks: number) =>
		evaluateStopGate({ ...base, issues, running: 0, cap: 2, lastDriveFingerprint: last, driveBlocks: blocks });
	const b1 = mustBlock(attempt(incidentIssues, undefined, 0));
	const b2 = mustBlock(attempt(changed, b1.fingerprint, 3));
	assert.notEqual(b2.fingerprint, b1.fingerprint, "a different state is a FRESH drive state — it blocks again with a fresh fingerprint");
	// Returning to the FIRST state (after the interruption) re-blocks too: the stored
	// fingerprint is the intermediate state's, so the reverted state is new again.
	const b3 = mustBlock(attempt(incidentIssues, b2.fingerprint, 1));
	assert.notEqual(b3.fingerprint, b2.fingerprint, "the reverted state re-blocks — the count restarted at the intermediate state");
});

test("drive fingerprint: running, cap and each clause list flip the fingerprint", () => {
	const gated: IssueInfo = { number: 42, blocked: false, deps: [], labels: ["dl/gated"], implementer: "done" };
	const pending: IssueInfo = { number: 43, blocked: false, deps: [], labels: ["dl/in-progress"], implementer: "done" };
	const fp = (extra: Partial<typeof base> = {}, issues: IssueInfo[] = [gated]): string => {
		const d = evaluateStopGate({ ...base, issues, ...extra });
		if (d.action !== "block") throw new Error("expected a drive block");
		assert.ok(d.fingerprint);
		return d.fingerprint!;
	};
	const ref = fp();
	assert.notEqual(fp({ running: 2 }), ref, "running moves the fingerprint");
	assert.notEqual(fp({ cap: 4 }), ref, "cap moves the fingerprint");
	assert.notEqual(fp({}, [pending]), ref, "the pending clause list moves the fingerprint");
	assert.notEqual(fp({}, [gated, pending]), ref, "adding a clause list moves the fingerprint");
});

// ---------------------------------------------------------------------------
// Startability rule with the scenario store on (dark-factory spec §4):
// a ticket is startable only if the store holds a valid t<ticket>- scenario.
// ---------------------------------------------------------------------------

test("countStartable: store off (absent or explicit false) ignores coverage — identical decisions to today", () => {
	const issues: IssueInfo[] = [
		{ number: 7, blocked: false, deps: [] },
		{ number: 8, blocked: false, deps: [] },
	];
	assert.equal(countStartable(issues, []), 2);
	assert.equal(countStartable(issues, [], [], { on: false, covered: [7] }), 2);
	assert.equal(countStartable(issues, [], [], { on: false, covered: [] }), 2);
});

test("countStartable: store on — only tickets covered by a valid t<n>- scenario count", () => {
	const issues: IssueInfo[] = [
		{ number: 7, blocked: false, deps: [] }, // covered
		{ number: 8, blocked: false, deps: [] }, // uncovered
		{ number: 9, blocked: true, deps: [] }, // blocked, covered — blocked still wins
		{ number: 10, blocked: false, deps: [7] }, // uncovered AND dependent
	];
	assert.equal(countStartable(issues, [], [], { on: true, covered: [7, 9] }), 1); // only #7
	assert.equal(countStartable(issues, [], [], { on: true, covered: [7, 8, 9] }), 2); // #7 and #8
	assert.equal(countStartable(issues, [], [], { on: true, covered: [] }), 0); // nothing covered
	// dependency logic still applies ON TOP of coverage
	const depIssues: IssueInfo[] = [{ number: 9, blocked: false, deps: [7] }, { number: 7, blocked: false, deps: [] }];
	assert.equal(countStartable(depIssues, [], [], { on: true, covered: [7, 9] }), 1); // #9 waits on #7
	assert.equal(countStartable(depIssues, [7], [], { on: true, covered: [7, 9] }), 2); // #7 closed frees #9
});

test("store on + covered ticket + free slot -> loop-drive block (unbounded)", () => {
	const d = evaluateStopGate({
		...base,
		issues: [{ number: 7, blocked: false, deps: [] }],
		currentBlocks: 999,
		scenariosOn: true,
		covered: [7],
	});
	assert.equal(d.action, "block");
	assert.equal(d.bumpCounter, false);
	assert.match(d.message, /startable/i);
});

test("store on + uncovered ticket is not startable — stop-gate passes when nothing else is pending", () => {
	const d = evaluateStopGate({ ...base, issues: [{ number: 7, blocked: false, deps: [] }], scenariosOn: true, covered: [] });
	assert.equal(d.action, "pass");
	const d2 = evaluateStopGate({ ...base, issues: [{ number: 7, blocked: false, deps: [] }], scenariosOn: true, covered: [42] });
	assert.equal(d2.action, "pass"); // a foreign ticket's scenario does not cover #7
});

test("store on: mixed covered/uncovered board blocks only on the covered share", () => {
	const d = evaluateStopGate({
		...base,
		issues: [
			{ number: 7, blocked: false, deps: [] },
			{ number: 8, blocked: false, deps: [] },
		],
		scenariosOn: true,
		covered: [8],
	});
	assert.equal(d.action, "block");
	assert.match(d.message, /1 ticket\(s\) are startable/);
	// at capacity the covered ticket no longer forces continuation
	const d2 = evaluateStopGate({ ...base, issues: [{ number: 8, blocked: false, deps: [] }], scenariosOn: true, covered: [8], running: 3 });
	assert.equal(d2.action, "pass");
});

// ---------------------------------------------------------------------------
// Declared orchestrator holds (ticket #164): a startable ticket the orchestrator
// legitimately withholds (same-hot-file pairing, rule-capacity, operator stop)
// is excluded from the dispatch clause; a hold whose blocker is verifiably
// terminal EXPIRES before suppression (anti-masking — a stale hold never hides
// a startable ticket), and an all-held settle emits ONE informational line
// instead of burning the K-repeat cycle on an impossible dispatch instruction.
// ---------------------------------------------------------------------------

const hold = (tickets: number[], blocker: number, reason = "same-hot-file serialization behind the blocker"): LoopHold =>
	({ tickets, reason, heldAt: 1700000000000, blocker });

const hotPair: IssueInfo[] = [
	{ number: 169, blocked: false, deps: [] },
	{ number: 170, blocked: false, deps: [] },
];

test("declared hold: every startable ticket held -> settle with ONE held info line, no repeat block", () => {
	// Fresh settle AND a settle carrying a deep repeat cycle: the hold settles WITHOUT
	// burning the K-repeat backstop — the primary signal is the hold, not the release.
	const fresh = evaluateStopGate({ ...base, issues: hotPair, holds: [hold([169, 170], 168)] });
	assert.equal(fresh.action, "pass", "an all-held startable set must not force continuation");
	assert.ok(fresh.audit, "the held settle carries ONE informational line");
	assert.match(fresh.audit!, /held/, "the info line says the set is held");
	assert.match(fresh.audit!, /#169/);
	assert.match(fresh.audit!, /#170/);
	assert.match(fresh.audit!, /same-hot-file/, "the info line names the declared reason");
	assert.match(fresh.audit!, /settling/);
	const deep = evaluateStopGate({ ...base, issues: hotPair, holds: [hold([169, 170], 168)], lastDriveFingerprint: "fp", driveBlocks: 99 });
	assert.equal(deep.action, "pass");
	assert.ok(deep.audit);
	// NIT (review round 1): the info line names only the STARTABLE held tickets — a hold
	// list wider than the dispatch class (e.g. also covering a blocked ticket) must not
	// imply blocked work was withheld.
	const wide = evaluateStopGate({ ...base, issues: [...hotPair, { number: 7, blocked: true, deps: [] }], holds: [hold([169, 170, 7], 168)] });
	assert.equal(wide.action, "pass");
	assert.ok(!wide.audit!.includes("#7"), `the info line names only startable tickets: ${wide.audit}`);
	// #176 review MUST FIX: a hold NON-OVERLAPPING with the dispatch class (covering only
	// a ticket in no drive clause) must not contribute a segment at all — otherwise the
	// audit attributes its reason to nothing (an empty-named ` — reason` segment).
	const disjoint = evaluateStopGate({
		...base,
		issues: [...hotPair, { number: 7, blocked: true, deps: [] }],
		holds: [
			hold([169, 170], 168),
			{ tickets: [7], reason: "operator instruction", heldAt: 1700000000000, blocker: 9 },
		],
	});
	assert.equal(disjoint.action, "pass");
	assert.match(disjoint.audit!, /#169/, "the overlapping hold is still named");
	assert.ok(!disjoint.audit!.includes("operator instruction"), `a non-overlapping hold's reason must not appear in the audit: ${disjoint.audit}`);
	assert.ok(!/;\s+—|^devloop stop-gate: held:\s+—/.test(disjoint.audit!), `no empty-named segment in the audit: ${disjoint.audit}`);
});

test("declared hold: the fingerprint sees the withheld set — a stale pre-hold fingerprint never triggers the K-release while a hold is active", () => {
	// Mutation pin (review round 1 SHOULD FIX 2): the fingerprint must be computed over the
	// HOLD-ADJUSTED drive class. If it were computed over the unfiltered class, a hold
	// declared mid-K-cycle would inherit the pre-hold fingerprint and release at block K
	// while an unheld startable ticket still waits.
	const issues = [...hotPair, { number: 8, blocked: false, deps: [] }];
	const i = { ...base, issues, holds: [hold([169], 168)] };
	const preHoldCls = classifyDrive(issues, [], [], { on: false, covered: [] });
	assert.ok(preHoldCls.dispatchable.includes(169) && preHoldCls.dispatchable.includes(8), "precondition: both startable before the hold");
	const d = evaluateStopGate({ ...i, lastDriveFingerprint: driveFingerprint(i, preHoldCls), driveBlocks: DRIVE_REPEAT_LIMIT });
	assert.equal(d.action, "block", "the hold changed the drive state — the K-cycle re-blocks instead of releasing on the stale pre-hold fingerprint");
	assert.match(d.message, /#8/, "the unheld startable still drives");
});

test("declared hold: only the held tickets drop out — the remaining startable still drives, the held one is not named", () => {
	const d = evaluateStopGate({ ...base, issues: [...hotPair, { number: 8, blocked: false, deps: [] }], holds: [hold([169], 168)] });
	assert.equal(d.action, "block", "one unheld startable still drives");
	assert.match(d.message, /#8/);
	assert.match(d.message, /#170/);
	assert.ok(!d.message.includes("#169"), "the held ticket is excluded from the nudge, not named as impossible work");
});

test("hold expiry runs BEFORE suppression: a closed blocker or a terminal dispatch entry returns the nudge the same turn", () => {
	// Closed blocker (the blocker ticket merged/closed): the hold condition is over.
	const closedBlocker = evaluateStopGate({ ...base, issues: hotPair, closed: [168], holds: [hold([169, 170], 168)] });
	assert.equal(closedBlocker.action, "block", "a hold on a closed blocker must not mask the startable tickets");
	assert.match(closedBlocker.message, /#169/);
	// Terminal blocker (the blocker's own dispatch entry is done/crashed/…): likewise.
	const terminalBlocker = evaluateStopGate({ ...base, issues: hotPair, holdBlockersTerminal: [168], holds: [hold([169, 170], 168)] });
	assert.equal(terminalBlocker.action, "block");
	assert.match(terminalBlocker.message, /#170/);
	// Control: the blocker still live -> suppressed (the same input, no expiry fact).
	const live = evaluateStopGate({ ...base, issues: hotPair, holdBlockersTerminal: [999], holds: [hold([169, 170], 168)] });
	assert.equal(live.action, "pass");
});

test("declared hold touches only the dispatch clause: a held dl/approved ticket stays owned by the gate clause", () => {
	// A hold must never silence a clause whose work is already in the pipeline (the
	// #147 regression shape, inverted): the approved ticket drives devloop_gate anyway.
	const d = evaluateStopGate({
		...base,
		issues: [{ number: 41, blocked: false, deps: [], labels: ["dl/approved"], implementer: "done" }],
		holds: [hold([41], 9)],
	});
	assert.equal(d.action, "block");
	assert.match(d.message, /#41/);
	assert.match(d.message, /devloop_gate/);
});

test("readLoopHolds: missing/corrupt file reads as no holds; only fully-valid entries survive (an unverifiable hold can never mask forever)", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "holds-"));
	const f = path.join(dir, "loop-holds.json");
	assert.deepEqual(readLoopHolds(dir), [], "a missing registry reads as no holds");
	writeFileSync(f, "{not json");
	assert.deepEqual(readLoopHolds(dir), [], "a corrupt registry reads as no holds (fail-open: it may not suppress)");
	writeFileSync(f, JSON.stringify([
		hold([169, 170], 168),                                   // the one valid entry
		{ ...hold([1], 2), tickets: [] },                        // empty ticket list
		{ ...hold([1], 2), tickets: ["3"] },                     // non-number ticket
		{ ...hold([1], 2), blocker: 0 },                         // no positive blocker: never expires — refused
		{ ...hold([1], 2), reason: 42 },                         // non-string reason
		{ ...hold([1], 2), heldAt: "yesterday" },                // non-numeric heldAt
		"not an object",
	]));
	const parsed = readLoopHolds(dir);
	assert.equal(parsed.length, 1, `only the fully-valid entry survives: ${JSON.stringify(parsed)}`);
	assert.deepEqual(parsed[0], hold([169, 170], 168));
});

// --- gate pipeline: TRAIN state (ticket #176) ----------------------------------
// The 2026-12-05 shape: a branch rode a train through gate-RED → fix → re-gate while
// its review verdict was already APPROVE, and the stop-gate kept emitting "N delivered
// branch(es) await the reviewer" — the gate's per-ticket view had no representation of
// the train state, so it fell back to the per-ticket heuristic and nagged about work
// that is done or in the gate's hands. A ticket whose latest review verdict is APPROVE,
// or whose branch rides the current/last train record, is IN THE GATE PIPELINE: the
// review clause must not claim it, and an all-suppressed settle passes with ONE
// informational line (the #164 held-line pattern).

const delivered = (n: number, labels: string[] = []): IssueInfo => ({
	number: n,
	blocked: false,
	deps: [],
	labels,
	implementer: "done",
});

test("gate pipeline (#176 defect): a delivered branch whose review verdict is APPROVE settles with ONE info line — no stale 'awaiting reviewer' nudge", () => {
	const d = evaluateStopGate({ ...base, issues: [delivered(164)], gatePipeline: [164] });
	assert.equal(d.action, "pass", "an APPROVE'd delivered branch must not force continuation");
	assert.ok(d.audit, "the suppressed settle carries ONE informational line");
	assert.match(d.audit!, /gate pipeline/);
	assert.match(d.audit!, /#164/);
	assert.match(d.audit!, /settling/);
	// Control: without the pipeline fact the very same input drives the review clause.
	const control = evaluateStopGate({ ...base, issues: [delivered(164)] });
	assert.equal(control.action, "block");
	assert.match(control.message, /await the reviewer/);
});

test("gate pipeline: a branch riding the train record drops out of the review clause and the info line names it", () => {
	const d = evaluateStopGate({ ...base, issues: [delivered(166), delivered(167)], gatePipeline: [166] });
	assert.equal(d.action, "block", "the un-suppressed delivered branch still drives");
	assert.match(d.message, /#167/);
	assert.ok(!d.message.includes("#166"), "the train-riding branch is excluded from the nudge, not named as impossible work");
});

test("gate pipeline touches only the review clause: a startable ticket still drives the dispatch clause, a dl/approved ticket still drives the gate clause", () => {
	// Dispatch clause: red-train fix work must stay dispatchable even while a train record
	// exists — suppression is scoped to "awaiting reviewer", never to re-dispatch.
	const dispatched = evaluateStopGate({
		...base,
		issues: [{ number: 8, blocked: false, deps: [] }],
		gatePipeline: [8],
	});
	assert.equal(dispatched.action, "block");
	assert.match(dispatched.message, /startable/);
	// Gate clause: an approved ticket in the pipeline set is label-owned and stays named.
	const approved = evaluateStopGate({
		...base,
		issues: [delivered(41, ["dl/approved"])],
		gatePipeline: [41],
	});
	assert.equal(approved.action, "block");
	assert.match(approved.message, /devloop_gate/);
	// A settled pipeline-suppressed review PLUS an active hold: one info line naming both.
	const both = evaluateStopGate({
		...base,
		issues: [delivered(164), { number: 8, blocked: false, deps: [] }],
		gatePipeline: [164],
		holds: [{ tickets: [8], reason: "same-hot-file", heldAt: 1700000000000, blocker: 7 }],
	});
	assert.equal(both.action, "pass");
	assert.match(both.audit!, /#164/);
	assert.match(both.audit!, /#8/);
	assert.match(both.audit!, /held/);
	assert.match(both.audit!, /gate pipeline/);
});

test("gate pipeline: the fingerprint sees the suppressed set — a stale pre-suppression fingerprint never triggers the K-release", () => {
	// Mirror of the #164 mutation pin: the fingerprint must be computed over the
	// pipeline-adjusted class, so a suppression landing mid-K-cycle cannot inherit the
	// pre-suppression fingerprint and release at block K while other review work waits.
	const issues = [delivered(166), delivered(167)];
	const i = { ...base, issues, gatePipeline: [166] };
	const prePipeCls = classifyDrive(issues, [], [], { on: false, covered: [] });
	const d = evaluateStopGate({ ...i, lastDriveFingerprint: driveFingerprint(i, prePipeCls), driveBlocks: DRIVE_REPEAT_LIMIT });
	assert.equal(d.action, "block", "the suppression changed the drive state — the K-cycle re-blocks");
	assert.match(d.message, /#167/);
});

test("readGatePipeline: APPROVE reports, gate-last branches= and train-green rows feed the set; missing/corrupt/legacy artifacts read as empty", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "pipeline-"));
	assert.deepEqual(readGatePipeline(dir), [], "a missing state dir reads as an empty pipeline");
	// The review-report ledger: only the LAST parsable APPROVE qualifies; a CHANGES
	// report and an unparsable one do not.
	mkdirSync(path.join(dir, "reports"), { recursive: true });
	writeFileSync(path.join(dir, "reports", "review-3.md"), "body\nVERDICT: APPROVE\nfooter\n");
	writeFileSync(path.join(dir, "reports", "review-4.md"), "VERDICT: CHANGES REQUIRED\n");
	writeFileSync(path.join(dir, "reports", "review-5.md"), "no verdict here\n");
	// The train records: the branches= field of the last-gate artifact (red or green) and
	// the green train file's branch column. feat/<n>[-slug] maps to ticket #n.
	writeFileSync(path.join(dir, "gate-last.txt"), "result=red ts=1 detail=check-a logdir=/logs branches=feat/6-rider,feat/7-sluggy\n");
	writeFileSync(path.join(dir, "train-green.txt"), "feat/8-merged abc123 def456 merged\nfeat/9-pending abc def pending\n");
	assert.deepEqual(
		readGatePipeline(dir).sort((a, b) => a - b),
		[3, 6, 7, 8, 9],
	);
	// A legacy record without the branches field contributes nothing on its own.
	const legacy = mkdtempSync(path.join(tmpdir(), "pipeline-legacy-"));
	writeFileSync(path.join(legacy, "gate-last.txt"), "result=green ts=1 detail=- logdir=/logs\n");
	assert.deepEqual(readGatePipeline(legacy), []);
	// Corrupt artifacts never widen the set (fail-honest: a broken file may not suppress).
	const corrupt = mkdtempSync(path.join(tmpdir(), "pipeline-corrupt-"));
	mkdirSync(path.join(corrupt, "reports"), { recursive: true });
	writeFileSync(path.join(corrupt, "reports", "review-10.md"), "\x00\x01 VERDICT: APPROVE\xfe");
	writeFileSync(path.join(corrupt, "gate-last.txt"), "branches=\x00\x01\n");
	assert.deepEqual(readGatePipeline(corrupt), [], "binary garbage reads as no pipeline");
});

// --- required review stages (spec 2026-12-09 §3.2 rule 2) -----------------------

test("stage work: a pending required stage blocks and names the dispatch call", () => {
	const d = evaluateStopGate({ ...base, stageWork: [{ ticket: 7, stage: "design", state: "pending" }] });
	assert.equal(d.action, "block");
	assert.equal(d.bumpCounter, false, "loop drive never burns the bounded counter");
	assert.match(d.message, /#7 awaiting stage design/);
	assert.match(d.message, /devloop_dispatch \{stage: "design", ticket: 7\}/);
});

test("stage work: a stage that asked for changes sends the implementer back, not the stage", () => {
	const d = evaluateStopGate({ ...base, stageWork: [{ ticket: 7, stage: "design", state: "changes" }] });
	assert.equal(d.action, "block");
	assert.match(d.message, /#7 \(stage design\)/);
	assert.match(d.message, /re-dispatch the implementer/);
	assert.ok(!/devloop_dispatch \{stage/.test(d.message));
});

test("plan work: a drafted plan drives its next step and withholds the startable clause", () => {
	const issue = { number: 5, blocked: false, deps: [] };
	const open = { ...base, issues: [issue], running: 0, cap: 3 };
	assert.match(JSON.stringify(evaluateStopGate(open)), /startable/, "the fixture has a startable ticket");
	const d = evaluateStopGate({ ...open, planWork: { next: 'devloop_dispatch {stage: "ticket-review"}', fp: "1:a" } });
	assert.equal(d.action, "block");
	assert.equal(d.bumpCounter, false);
	assert.match(d.message, /A ticket plan is drafted and not approved/);
	assert.match(d.message, /devloop_dispatch \{stage: "ticket-review"\}/);
	assert.ok(!/startable/.test(d.message), "no implementer is offered while the plan is drafted");
	// nothing owed right now (a plan child runs, or the budget is spent): no drive, still no startable clause
	const idle = evaluateStopGate({ ...open, planWork: { fp: "1:a" } });
	assert.equal(idle.action, "pass", JSON.stringify(idle));
	const cls = classifyDrive([], [], []);
	assert.notEqual(driveFingerprint({ ...base, planWork: { fp: "1:a" } }, cls), driveFingerprint(base, cls));
	assert.notEqual(driveFingerprint({ ...base, planWork: { fp: "1:a" } }, cls), driveFingerprint({ ...base, planWork: { fp: "2:b" } }, cls));
});

test("stage work: absent or empty, the gate and its fingerprint are unchanged", () => {
	assert.equal(evaluateStopGate({ ...base, stageWork: [] }).action, "pass");
	const cls = classifyDrive([], [], []);
	assert.equal(driveFingerprint({ ...base, stageWork: [] }, cls), driveFingerprint(base, cls));
	assert.notEqual(driveFingerprint({ ...base, stageWork: [{ ticket: 7, stage: "design", state: "pending" }] }, cls), driveFingerprint(base, cls));
	assert.notEqual(
		driveFingerprint({ ...base, stageWork: [{ ticket: 7, stage: "design", state: "pending" }] }, cls),
		driveFingerprint({ ...base, stageWork: [{ ticket: 7, stage: "design", state: "changes" }] }, cls),
		"a state change is a drive-state change (the repeat breaker re-arms)",
	);
});

test("stage work: the identical-state repeat breaker still releases", () => {
	const inputs = { ...base, stageWork: [{ ticket: 7, stage: "design", state: "pending" as const }] };
	const fp = driveFingerprint(inputs, classifyDrive([], [], []));
	const d = evaluateStopGate({ ...inputs, lastDriveFingerprint: fp, driveBlocks: DRIVE_REPEAT_LIMIT });
	assert.equal(d.action, "pass");
});
