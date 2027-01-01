import assert from "node:assert/strict";
import test from "node:test";
import { mkdtempSync, mkdirSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { evaluateStopGate, countStartable, readLoopHolds, readGatePipeline, classifyDrive, clauseKey, parseLoopHolds, areRelated, renderTrainFills, buildIssueInfos, resolveActiveHolds, terminalBlockersFrom, isChildSession, DRIVE_REPEAT_LIMIT } from "../../extension/src/stopgate.ts";
import { DEFAULT_TRAIN_MAX } from "../../extension/src/config.ts";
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
	merged: [] as number[],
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
	const d2 = evaluateStopGate({ ...base, issues: [{ number: 9, blocked: false, deps: [7] }], closed: [7], merged: [7] });
	assert.equal(d2.action, "block");
	// A dep that is merely in flight satisfies the loop-drive definition of startable.
	const d3 = evaluateStopGate({ ...base, issues: [{ number: 9, blocked: false, deps: [7] }], inFlight: [7] });
	assert.equal(d3.action, "block");
	// (#186) Closed WITHOUT dl/merged is NOT done — it holds the dependent exactly like an open one.
	const d4 = evaluateStopGate({ ...base, issues: [{ number: 9, blocked: false, deps: [7] }], closed: [7] });
	assert.equal(d4.action, "pass", "a closed-not-merged dependency must not make its dependent startable");
});

test("merged-dependency rule (#186): a closed-not-merged dependency makes a ticket neither dispatchable nor gate-chain-ready; merged or in-flight does not", () => {
	const dependent: IssueInfo = { number: 9, blocked: false, deps: [7] };
	// Dispatch class: merged (closed + dl/merged) frees the ticket; closed-not-merged does not;
	// in flight still does (the stacking allowance is unchanged).
	assert.equal(evaluateStopGate({ ...base, issues: [dependent], closed: [7], merged: [7] }).action, "block");
	assert.equal(evaluateStopGate({ ...base, issues: [dependent], closed: [7] }).action, "pass");
	assert.equal(evaluateStopGate({ ...base, issues: [dependent], inFlight: [7] }).action, "block");
	// Gate chain (#184 rule, merged-only): an approved ticket on a closed-not-merged dependency
	// is in NO clause — the settle line names what it waits on.
	const approved: IssueInfo = { number: 238, blocked: false, deps: [237], labels: ["dl/approved"], implementer: "done" };
	const chainClosed = evaluateStopGate({ ...base, issues: [approved], closed: [237] });
	assert.equal(chainClosed.action, "pass");
	assert.match(chainClosed.audit!, /#238 \(needs #237\)/);
	assert.deepEqual(classifyDrive([approved], [], []).waiting, [238]);
	// Merged: the chain is ready — the gate clause claims it.
	const chainMerged = evaluateStopGate({ ...base, issues: [approved], closed: [237], merged: [237] });
	assert.equal(chainMerged.action, "block");
	assert.match(chainMerged.message, /await the gate: #238/);
	// In flight is a DISPATCH allowance only (#184): the gate chain still waits.
	const chainInflight = evaluateStopGate({ ...base, issues: [approved], inFlight: [237] });
	assert.equal(chainInflight.action, "pass");
	assert.match(chainInflight.audit!, /#238 \(needs #237\)/);
});

test("classifyDrive (#186): a dependency counts as done only when merged or in flight", () => {
	const dep9: IssueInfo = { number: 9, blocked: false, deps: [7] };
	assert.deepEqual(classifyDrive([dep9], [], []).dispatchable, [], "#7 neither merged nor in flight: #9 waits");
	assert.deepEqual(classifyDrive([dep9], [7], []).dispatchable, [9], "#7 merged (closed + dl/merged): #9 starts");
	assert.deepEqual(classifyDrive([dep9], [], [7]).dispatchable, [9], "#7 in flight: the stacking allowance stands");
});

// Ticket #238: the nudge's parenthetical must state the ACTUAL satisfaction basis. The
// dispatch rule counts a dep as done when merged OR in flight, so the line may never claim
// "dependencies merged" while an unmerged dependency still flies. (The unsatisfied branch —
// an open, not-in-flight dep and the hand-closed shape — keeps its silence: pinned above by
// "ticket waiting on an open dependency is not startable" and the #186 test.)

test("#238 startable nudge keeps 'dependencies merged' when every dependency is merged", () => {
	const d = evaluateStopGate({ ...base, issues: [{ number: 9, blocked: false, deps: [7] }], closed: [7], merged: [7] });
	assert.equal(d.action, "block");
	assert.match(d.message, /\(unblocked, dependencies merged\)/);
	assert.match(d.message, /: #9\. Keep going/);
	assert.doesNotMatch(d.message, /in flight/);
});

test("#238 startable nudge discloses an in-flight dependency instead of claiming it merged", () => {
	const d = evaluateStopGate({ ...base, issues: [{ number: 9, blocked: false, deps: [7] }], inFlight: [7] });
	assert.equal(d.action, "block");
	assert.match(d.message, /deps merged or in flight: #7 running/);
	assert.match(d.message, /: #9\. Keep going/);
	assert.doesNotMatch(d.message, /dependencies merged/);
});

test("#238 startable nudge lists every unmerged in-flight dep once, merged deps stay out of the list", () => {
	const issues: IssueInfo[] = [
		{ number: 9, blocked: false, deps: [7, 8] },
		{ number: 10, blocked: false, deps: [8, 11] },
	];
	const d = evaluateStopGate({ ...base, issues, inFlight: [7, 8], merged: [11] });
	assert.equal(d.action, "block");
	assert.match(d.message, /: #9, #10\. Keep going/);
	assert.match(d.message, /deps merged or in flight: #7, #8 running/);
	assert.doesNotMatch(d.message, /#11 running/);
	assert.doesNotMatch(d.message, /dependencies merged/);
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

test("countStartable counts unblocked issues whose deps are all merged", () => {
	const issues: IssueInfo[] = [
		{ number: 1, blocked: false, deps: [] },
		{ number: 2, blocked: true, deps: [] },
		{ number: 3, blocked: false, deps: [2] },
		{ number: 4, blocked: false, deps: [1] },
	];
	assert.equal(countStartable(issues, []), 1); // only #1
	assert.equal(countStartable(issues, [2]), 2); // #3 unblocks (dep #2 merged)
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

function mustBlock(d: import("../../extension/src/stopgate.ts").StopGateDecision): { message: string; bumpCounter: boolean; keys?: string[]; liveKeys?: string[] } {
	if (d.action !== "block") throw new Error(`expected a block, got: ${JSON.stringify(d)}`);
	return d;
}

/** Apply a block to the stored counts the way the caller (evaluateSettle) does. */
function bump(counts: Record<string, number>, d: { keys?: string[]; liveKeys?: string[] }): Record<string, number> {
	const next = Object.fromEntries(Object.entries(counts).filter(([k]) => (d.liveKeys ?? []).includes(k)));
	for (const k of d.keys ?? []) next[k] = (next[k] ?? 0) + 1;
	return next;
}

test("drive repeat breaker: the same clause blocks 3 times, the 4th settle passes with an audit line, and it stays quiet", () => {
	let counts: Record<string, number> = {};
	const attempt = () => evaluateStopGate({ ...base, issues: incidentIssues, running: 0, cap: 2, clauseBlocks: counts });
	for (const n of [1, 2, 3]) {
		const b = mustBlock(attempt());
		assert.ok(b.message.includes(`[${n}/3] `), `nudge ${n} shows its count: ${b.message}`);
		counts = bump(counts, b);
	}
	const p4 = attempt();
	assert.equal(p4.action, "pass");
	assert.match(p4.audit!, /quiet after 3 identical nudges/);
	assert.equal(attempt().action, "pass", "the release is sticky while the clause's tickets stay the same");
});

test("drive repeat breaker (#184): a quiet clause stays quiet when the running count, the cap or ANOTHER clause changes", () => {
	const approved: IssueInfo = { number: 238, blocked: false, deps: [], labels: ["dl/approved"], implementer: "done" };
	const quiet = { [clauseKey("gate", [238])]: DRIVE_REPEAT_LIMIT };
	// The oneshot shape: a child starts or ends — the gate clause for #238 must not come back.
	for (const extra of [{ running: 0 }, { running: 1 }, { running: 2, cap: 2 }, { cap: 5 }]) {
		const d = evaluateStopGate({ ...base, issues: [approved], clauseBlocks: quiet, ...extra });
		assert.equal(d.action, "pass", `still quiet with ${JSON.stringify(extra)}`);
	}
	// Another clause appears: only that clause is in the message.
	const d = mustBlock(evaluateStopGate({ ...base, issues: [approved, { number: 7, blocked: false, deps: [] }], clauseBlocks: quiet }));
	assert.match(d.message, /#7/);
	assert.ok(!d.message.includes("#238"), `the quiet gate clause is not repeated: ${d.message}`);
	assert.deepEqual(d.keys, [clauseKey("dispatch", [7])]);
	assert.ok(d.liveKeys!.includes(clauseKey("gate", [238])), "the quiet clause is still live, so its count is kept");
});

test("drive repeat breaker: a change of the clause's own tickets nudges again from 1", () => {
	const a = (n: number): IssueInfo => ({ number: n, blocked: false, deps: [], labels: ["dl/approved"], implementer: "done" });
	const quiet = { [clauseKey("gate", [238])]: DRIVE_REPEAT_LIMIT };
	const d = mustBlock(evaluateStopGate({ ...base, issues: [a(238), a(239)], clauseBlocks: quiet }));
	assert.ok(d.message.includes("[1/3] "), d.message);
	assert.ok(!d.liveKeys!.includes(clauseKey("gate", [238])), "the old key is gone — the caller drops its count");
});

test("drive nudge (#184): the message gives the way out and the time", () => {
	const d = mustBlock(evaluateStopGate({ ...base, issues: [{ number: 7, blocked: false, deps: [] }], now: Date.UTC(2026, 11, 12, 4, 46) }));
	assert.match(d.message, /loop-holds\.json/);
	assert.match(d.message, /dl\/blocked/);
	assert.match(d.message, /do NOT act against your own judgement/);
	assert.match(d.message, /2026-12-12 04:46 UTC/);
});

// --- #472: the orchestrator-only settle guard and the interval-spaced nudges ------

test("#472 isChildSession: either env marker names a child session; an empty value counts as unset", () => {
	assert.equal(isChildSession({ MULTIPI_CHILD_ROLE: "implementer" }), true, "the role marker names a child");
	assert.equal(isChildSession({ MULTIPI_CHILD: "1" }), true, "the spawn marker names a child");
	assert.equal(isChildSession({ MULTIPI_CHILD: "1", MULTIPI_CHILD_ROLE: "verifier" }), true);
	assert.equal(isChildSession({}), false, "an orchestrator env carries neither marker");
	assert.equal(isChildSession({ MULTIPI_CHILD: "" }), false, "an empty MULTIPI_CHILD counts as unset (the decision-cli discipline)");
	assert.equal(isChildSession({ MULTIPI_CHILD_ROLE: "  " }), false, "a whitespace role counts as unset");
});

test("#472 interval breaker: a settle inside the interval of the clause key's last fire is suppressed — not delivered, count unchanged", () => {
	const issues: IssueInfo[] = [{ number: 7, blocked: false, deps: [], labels: ["dl/gated"] }];
	const key = clauseKey("merge", [7]);
	const t0 = Date.UTC(2026, 11, 14, 10, 0, 0);
	// The first fire: delivered while the clause is fresh.
	const first = mustBlock(evaluateStopGate({ ...base, issues, now: t0 }));
	assert.deepEqual(first.keys, [key]);
	// The caller books the delivered fire the way evaluateSettle does: count +1, stamp.
	let counts = bump({}, first);
	let fires: Record<string, number> = { [key]: t0 };
	// 30 s later, board unchanged: inside the 60 s interval — suppressed, one spaced audit line.
	const second = evaluateStopGate({ ...base, issues, now: t0 + 30_000, clauseBlocks: counts, clauseFires: fires, nudgeIntervalMs: 60_000 });
	assert.equal(second.action, "pass", "the inside-window settle is not delivered");
	assert.match(second.audit!, /spaced/);
	assert.ok(second.audit!.includes(key), `the audit line names the suppressed clause: ${second.audit}`);
	assert.deepEqual(second.liveKeys, [key], "the suppressed clause is still live — its count and stamp stay");
	assert.deepEqual(counts, { [key]: 1 }, "the suppressed settle does not advance the count");
	// At the interval boundary the same clause fires again — the stamp moves only on a delivered fire.
	const third = mustBlock(evaluateStopGate({ ...base, issues, now: t0 + 60_000, clauseBlocks: counts, clauseFires: fires, nudgeIntervalMs: 60_000 }));
	assert.deepEqual(third.keys, [key]);
	assert.match(third.message, /\[2\/3\] /);
	fires = { [key]: t0 + 60_000 };
	counts = bump(counts, third);
	assert.deepEqual(counts, { [key]: 2 });
});

test("#472 interval breaker: a changed ticket set is a new key — the interval starts fresh", () => {
	const t0 = Date.UTC(2026, 11, 14, 10, 0, 0);
	const keyA = clauseKey("merge", [7]);
	const keyAB = clauseKey("merge", [7, 8]);
	const a: IssueInfo = { number: 7, blocked: false, deps: [], labels: ["dl/gated"] };
	const first = mustBlock(evaluateStopGate({ ...base, issues: [a], now: t0 }));
	assert.deepEqual(first.keys, [keyA]);
	// 10 s later the merge set grows: the clause key carries the new ticket — it has no stamp
	// and fires at once, even though keyA fired 10 s ago.
	const second = mustBlock(evaluateStopGate({
		...base,
		issues: [a, { ...a, number: 8 }],
		now: t0 + 10_000,
		clauseBlocks: { [keyA]: 1 },
		clauseFires: { [keyA]: t0 },
		nudgeIntervalMs: 60_000,
	}));
	assert.deepEqual(second.keys, [keyAB]);
	assert.match(second.message, /\[1\/3\] /);
	assert.ok(!second.liveKeys!.includes(keyA), "the old key is gone — the caller drops its count and stamp");
});

test("#472 interval breaker: the count still bounds — K delivered fires total; spacing never revives a spent clause", () => {
	const issues: IssueInfo[] = [{ number: 7, blocked: false, deps: [], labels: ["dl/gated"] }];
	const key = clauseKey("merge", [7]);
	const t0 = Date.UTC(2026, 11, 14, 10, 0, 0);
	let counts: Record<string, number> = {};
	let fires: Record<string, number> = {};
	for (let i = 0; i < DRIVE_REPEAT_LIMIT; i++) {
		const d = mustBlock(evaluateStopGate({ ...base, issues, now: t0 + i * 60_000, clauseBlocks: counts, clauseFires: fires, nudgeIntervalMs: 60_000 }));
		assert.ok(d.message.includes(`[${i + 1}/3] `), d.message);
		counts = bump(counts, d);
		fires = { ...fires, [key]: t0 + i * 60_000 };
	}
	// The count is spent: even far past the interval the clause stays quiet, and the audit
	// line credits the count — not the spacing.
	const p = evaluateStopGate({ ...base, issues, now: t0 + 10 * 60_000, clauseBlocks: counts, clauseFires: fires, nudgeIntervalMs: 60_000 });
	assert.equal(p.action, "pass");
	assert.match(p.audit!, /quiet after 3 identical nudges/);
	assert.ok(!p.audit!.includes("spaced"), p.audit!);
});

test("#472 interval breaker: an absent nudgeIntervalMs falls to the 60 s default", () => {
	const issues: IssueInfo[] = [{ number: 7, blocked: false, deps: [], labels: ["dl/gated"] }];
	const key = clauseKey("merge", [7]);
	const t0 = Date.UTC(2026, 11, 14, 10, 0, 0);
	const suppressed = evaluateStopGate({ ...base, issues, now: t0 + 59_999, clauseFires: { [key]: t0 } });
	assert.equal(suppressed.action, "pass", "59 999 ms is inside the default 60 000 ms window");
	const fired = mustBlock(evaluateStopGate({ ...base, issues, now: t0 + 60_000, clauseFires: { [key]: t0 } }));
	assert.deepEqual(fired.keys, [key], "60 000 ms is the boundary — the fire lands");
});

test("#472 block path: a mixed board — a spaced clause beside a fresh one — blocks on the fresh clause and carries the spaced clause's audit", () => {
	// The review finding: a spaced fire was ledgered only when the settle PASSED. On a mixed
	// board the gate blocked on the fresh clause and the suppressed clause left no trace
	// anywhere. Every suppression leaves a trace, pass or block.
	const t0 = Date.UTC(2026, 11, 14, 10, 0, 0);
	const issues: IssueInfo[] = [
		{ number: 7, blocked: false, deps: [], labels: ["dl/gated"] },
		{ number: 9, blocked: false, deps: [] },
	];
	const mergeKey = clauseKey("merge", [7]);
	// The merge clause fired 10 s ago — inside the 60 s window. The dispatch clause (#9)
	// carries no stamp: it is fresh.
	const d = evaluateStopGate({ ...base, issues, now: t0 + 10_000, clauseBlocks: { [mergeKey]: 1 }, clauseFires: { [mergeKey]: t0 }, nudgeIntervalMs: 60_000 });
	assert.equal(d.action, "block");
	assert.deepEqual(d.keys, [clauseKey("dispatch", [9])], "the block names the fresh clause only — the spaced clause never delivers");
	assert.match(d.audit!, /spaced/);
	assert.ok(d.audit!.includes(mergeKey), `the carried audit names the suppressed clause: ${d.audit}`);
	assert.ok(d.liveKeys!.includes(mergeKey), "the suppressed clause stays live — its count and stamp survive the block");
});

test("gate clause obeys dependencies (#184): an approved ticket on an open, unapproved dependency is not named — the settle line names what it waits on", () => {
	const a238: IssueInfo = { number: 238, blocked: false, deps: [237], labels: ["dl/approved"], implementer: "done" };
	const a239: IssueInfo = { number: 239, blocked: false, deps: [238], labels: ["dl/approved"], implementer: "done" };
	const blocked237: IssueInfo = { number: 237, blocked: true, deps: [], labels: ["dl/blocked"], implementer: "blocked" };
	const d = evaluateStopGate({ ...base, issues: [blocked237, a238, a239] });
	assert.equal(d.action, "pass", "the oneshot shape: no gate nudge for #238");
	assert.match(d.audit!, /#238 \(needs #237\)/);
	assert.match(d.audit!, /#239 \(needs #238\)/, "the rule follows the chain");
	assert.deepEqual(classifyDrive([blocked237, a238, a239], [], []).waiting, [238, 239]);
	// The dependency is itself approved: both ride one train.
	const a237: IssueInfo = { ...blocked237, blocked: false, labels: ["dl/approved"], implementer: "done" };
	const both = mustBlock(evaluateStopGate({ ...base, issues: [a237, a238] }));
	assert.match(both.message, /#237, #238/);
	// The dependency is merged (closed + dl/merged).
	assert.match(mustBlock(evaluateStopGate({ ...base, issues: [a238], closed: [237], merged: [237] })).message, /await the gate: #238/);
	// (#186) Closed WITHOUT dl/merged does NOT make it ready — the ticket waits.
	const closedOnly = evaluateStopGate({ ...base, issues: [a238], closed: [237] });
	assert.equal(closedOnly.action, "pass");
	assert.match(closedOnly.audit!, /#238 \(needs #237\)/);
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
	// dependency logic still applies ON TOP of coverage (done = merged)
	const depIssues: IssueInfo[] = [{ number: 9, blocked: false, deps: [7] }, { number: 7, blocked: false, deps: [] }];
	assert.equal(countStartable(depIssues, [], [], { on: true, covered: [7, 9] }), 1); // #9 waits on #7
	assert.equal(countStartable(depIssues, [7], [], { on: true, covered: [7, 9] }), 2); // #7 merged frees #9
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
	const deep = evaluateStopGate({ ...base, issues: hotPair, holds: [hold([169, 170], 168)], clauseBlocks: { [clauseKey("dispatch", [169, 170])]: 99 } });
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

test("declared hold: the clause key sees the withheld set — the count of the pre-hold set never quiets the set that remains", () => {
	// Mutation pin (review round 1 SHOULD FIX 2): the key must be computed over the
	// HOLD-ADJUSTED class. If it were computed over the unfiltered class, a hold declared
	// mid-cycle would inherit the pre-hold count and go quiet while an unheld startable
	// ticket still waits.
	const issues = [...hotPair, { number: 8, blocked: false, deps: [] }];
	const d = evaluateStopGate({ ...base, issues, holds: [hold([169], 168)], clauseBlocks: { [clauseKey("dispatch", [8, 169, 170])]: DRIVE_REPEAT_LIMIT } });
	assert.equal(d.action, "block", "the hold changed the clause's tickets — it nudges again");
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

test("gate pipeline: the clause key sees the suppressed set — the count of the pre-suppression set never quiets the set that remains", () => {
	const issues = [delivered(166), delivered(167)];
	const d = evaluateStopGate({ ...base, issues, gatePipeline: [166], clauseBlocks: { [clauseKey("review", [166, 167])]: DRIVE_REPEAT_LIMIT } });
	assert.equal(d.action, "block", "the suppression changed the clause's tickets — it nudges again");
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
	// The dead-end escape (ticket #478): a stage whose role emits no verdict line re-runs
	// forever — the nudge names the waiver beside the dispatch.
	assert.match(d.message, /devloop_overrule \{ticket: 7, stage: "design", reason, waive: true\}/);
});

test("stage work: a stage that asked for changes sends the implementer back, not the stage", () => {
	const d = evaluateStopGate({ ...base, stageWork: [{ ticket: 7, stage: "design", state: "changes" }] });
	assert.equal(d.action, "block");
	assert.match(d.message, /#7 \(stage design\)/);
	assert.match(d.message, /re-dispatch the implementer/);
	assert.match(d.message, /waive: true/, "the waiver rides the changes clause too (#478)");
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
	// plan progress (a new fp) is a new clause key: the repeat breaker re-arms
	const k = (fp: string) => mustBlock(evaluateStopGate({ ...open, planWork: { next: "x", fp } })).keys;
	assert.notDeepEqual(k("1:a"), k("2:b"));
});

// ---- ticket #191: the next-slice drive (spec 2026-12-12 §4) ---------------------------
//
// With docs.prd set and the base ledger holding gap rows, a queue running low drives the
// ANALYST (the next slice), not an implementer. The regressions these tests guard: a slice
// nudge with nothing to slice (no gap rows), with no slot to fill (slots full), on top of a
// queue that already fills the slots, or over a plan loop that already owes work.

test("next slice (#191): gap rows + a low queue + a free slot -> the analyst is instructed", () => {
	const d = mustBlock(evaluateStopGate({ ...base, cap: 3, running: 0, nextSlice: { spec: "docs/PRD.md", gapRows: 5 } }));
	assert.equal(d.bumpCounter, false, "a drive clause never bumps the bounded counter");
	assert.match(d.message, /devloop_dispatch \{role: "analyst", spec: "docs\/PRD\.md"\}/);
	assert.match(d.message, /5 un-ticketed gap row/, "the clause names its fuel");
	assert.deepEqual(d.keys, ["slice:5"], "the clause key carries the gap count: a new count re-arms the breaker");
});

test("next slice (#191): no gap rows, full slots, a full queue or an owed plan loop each suppress the instruction", () => {
	const slice = { spec: "docs/PRD.md", gapRows: 5 };
	const noSlice = (d: ReturnType<typeof evaluateStopGate>): boolean => d.action !== "block" || !/role: "analyst"/.test(d.message);
	// No gap rows: the ledger holds nothing to slice.
	assert.equal(evaluateStopGate({ ...base, nextSlice: { spec: "docs/PRD.md", gapRows: 0 } }).action, "pass");
	// Slots full: two implementers running in a cap of two — no slot is free for a slice.
	assert.ok(noSlice(evaluateStopGate({ ...base, cap: 2, running: 2, issues: [{ number: 7, blocked: false, deps: [] }], nextSlice: slice })), "full slots: no slice nudge");
	// The startable set fills the queue: two startable, cap two, none running — not fewer.
	const queued = evaluateStopGate({ ...base, cap: 2, running: 0, issues: [{ number: 7, blocked: false, deps: [] }, { number: 8, blocked: false, deps: [] }], nextSlice: slice });
	assert.ok(noSlice(queued), "a full queue: no slice nudge");
	// The plan loop owes work: a drafted plan drives its own step instead.
	const owed = mustBlock(evaluateStopGate({ ...base, nextSlice: slice, planWork: { next: 'devloop_dispatch {stage: "ticket-review"}', fp: "1:a" } }));
	assert.match(owed.message, /A ticket plan is drafted and not approved/);
	assert.ok(!/role: "analyst"/.test(owed.message), "an owed plan loop suppresses the slice nudge");
	// A plan child running or a spent budget (planWork without `next`) also owes the loop.
	assert.ok(noSlice(evaluateStopGate({ ...base, nextSlice: slice, planWork: { fp: "1:a" } })), "a busy plan loop suppresses the slice nudge");
});

test("stage work: absent or empty, the gate passes; a state change is a new clause key", () => {
	assert.equal(evaluateStopGate({ ...base, stageWork: [] }).action, "pass");
	const p = mustBlock(evaluateStopGate({ ...base, stageWork: [{ ticket: 7, stage: "design", state: "pending" }] }));
	const c = mustBlock(evaluateStopGate({ ...base, stageWork: [{ ticket: 7, stage: "design", state: "changes" }] }));
	assert.notDeepEqual(p.keys, c.keys, "a state change is a clause change (the repeat breaker re-arms)");
});

test("stage work: the repeat breaker still releases", () => {
	const inputs = { ...base, stageWork: [{ ticket: 7, stage: "design", state: "pending" as const }] };
	const key = mustBlock(evaluateStopGate(inputs)).keys![0];
	assert.equal(evaluateStopGate({ ...inputs, clauseBlocks: { [key]: DRIVE_REPEAT_LIMIT } }).action, "pass");
});

test("hold until closed (#184): it withholds from the gate, merge, review and stage clauses, and only a CLOSED blocker ends it", () => {
	const approved: IssueInfo = { number: 41, blocked: false, deps: [], labels: ["dl/approved"], implementer: "done" };
	const h: LoopHold = { tickets: [41], reason: "built on #9, which is not approved", heldAt: 1700000000000, blocker: 9, until: "closed" };
	const held = evaluateStopGate({ ...base, issues: [approved], holds: [h] });
	assert.equal(held.action, "pass");
	assert.match(held.audit!, /held: #41 — built on #9/);
	// The blocker's child entry is terminal: a dispatch hold would end; this one does not.
	assert.equal(evaluateStopGate({ ...base, issues: [approved], holds: [h], holdBlockersTerminal: [9] }).action, "pass");
	// The blocker is closed: the hold is over.
	assert.match(mustBlock(evaluateStopGate({ ...base, issues: [approved], holds: [h], closed: [9] })).message, /#41/);
	// The other clauses.
	const gated: IssueInfo = { ...approved, labels: ["dl/gated"] };
	assert.equal(evaluateStopGate({ ...base, issues: [gated], holds: [h] }).action, "pass");
	const pending: IssueInfo = { ...approved, labels: ["dl/in-review"] };
	assert.equal(evaluateStopGate({ ...base, issues: [pending], holds: [h] }).action, "pass");
	assert.equal(evaluateStopGate({ ...base, stageWork: [{ ticket: 41, stage: "design", state: "changes" }], holds: [h] }).action, "pass");
	// The registry: "closed" is the only value.
	const raw = { tickets: [41], reason: "r", heldAt: 1, blocker: 9 };
	assert.equal(parseLoopHolds([{ ...raw, until: "closed" }])[0].until, "closed");
	assert.equal(parseLoopHolds([raw])[0].until, undefined);
	assert.deepEqual(parseLoopHolds([{ ...raw, until: "never" }]), [], "an unknown until value is malformed: the hold is dropped");
});

// --- Ticket #286: filling a gate train with related approved branches ------------
//
// The gate clause holds an approved branch while a RELATED ticket (shares a dl/area/*
// label or a dependency edge) is dl/in-review and fewer branches wait approved than
// gate.train_max — the related review may approve into the same train. The regressions
// these tests guard: a solo train escaping mid-review, a hold sticking after the review
// ended, an unrelated review freezing the train, an in-progress or blocked related ticket
// freezing it forever, and a FULL train still waiting.

const tk = (n: number, labels: string[], extra: Partial<IssueInfo> = {}): IssueInfo => ({ number: n, blocked: false, deps: [], labels, ...extra });

test("#286 areRelated: a shared area label or a dependency edge relates two tickets, never self", () => {
	const a = tk(1, ["dl/approved", "dl/area/x"]);
	assert.ok(areRelated(a, tk(2, ["dl/in-review", "dl/area/x"])), "a shared area label relates");
	assert.ok(areRelated(a, tk(3, ["dl/in-review"], { deps: [1] })), "a dependency edge relates, either direction");
	assert.ok(areRelated(tk(3, ["dl/in-review"], { deps: [1] }), a));
	assert.ok(!areRelated(a, tk(4, ["dl/in-review", "dl/area/y"])), "a different area and no dependency is unrelated");
	assert.ok(!areRelated(a, a), "a ticket is never related to itself");
});

test("#317 a bare `dl/area/` label (no area name) relates nothing; a dependency edge still does", () => {
	assert.ok(!areRelated(tk(5, ["dl/approved", "dl/area/"]), tk(6, ["dl/in-review", "dl/area/"])), "a nameless area label is not a shared area");
	assert.ok(areRelated(tk(7, ["dl/approved", "dl/area/"], { deps: [8] }), tk(8, ["dl/in-review", "dl/area/"])), "a dependency edge relates regardless of the area labels");
});

test("#317 renderTrainFills([]) renders empty, never a bare `train: `", () => {
	assert.equal(renderTrainFills([]), "");
	assert.equal(renderTrainFills([{ ticket: 1, waitingOn: 2 }]), "train: filling #1 (waiting on review of #2)");
});

// --- Ticket #317: one shared issue builder, and a hold-aware fill set ---------------------
//
// The settle gate and devloop_status must never disagree on WHAT the fill is: both build
// their issue facts with buildIssueInfos and resolve declared holds with resolveActiveHolds.
// The regressions these tests guard: a divergent mapping drifting the status away from the
// nudge, and a held approved ticket still shown as filling while the gate withholds it.

test("#317 buildIssueInfos maps the shared facts: blocked, deps, the implementer status and a running review", () => {
	const issues = [
		{ number: 1, labels: ["dl/approved", "dl/blocked"] },
		{ number: 2, labels: ["dl/in-review"] },
		{ number: 3, labels: [] },
	];
	const state = {
		"1": { role: "implementer", status: "done" as const },
		"review-2": { role: "code-reviewer", status: "running" as const },
		"3": { role: "analyst", status: "running" as const },
	};
	const built = buildIssueInfos(issues, state, (i) => (i.number === 2 ? [1] : []));
	assert.deepEqual(built, [
		{ number: 1, blocked: true, deps: [], labels: ["dl/approved", "dl/blocked"], implementer: "done", reviewRunning: false },
		{ number: 2, blocked: false, deps: [1], labels: ["dl/in-review"], implementer: undefined, reviewRunning: true },
		{ number: 3, blocked: false, deps: [], labels: [], implementer: undefined, reviewRunning: false },
	]);
});

test("#317 terminalBlockersFrom: numeric non-running entries are the expiry facts; review and ad-hoc keys never are", () => {
	const state = {
		"1": { status: "done" },
		"2": { status: "running" },
		"review-1": { status: "running" },
		"verifier-99": { status: "done" },
	};
	assert.deepEqual(terminalBlockersFrom(state), [1]);
});

test("#317 resolveActiveHolds: expiry runs first — a closed blocker ends any hold, a terminal blocker ends only a plain #164 hold", () => {
	const h = (until?: "closed"): LoopHold => ({ tickets: [41], reason: "r", heldAt: 1, blocker: 9, ...(until ? { until } : {}) });
	const both = resolveActiveHolds([h(), h("closed")], [], []);
	assert.equal(both.holds.length, 2);
	assert.deepEqual([...both.dispatch], [41]);
	assert.deepEqual([...both.all], [41]);
	// A terminal blocker expires the plain hold only; the until-closed hold survives.
	const term = resolveActiveHolds([h(), h("closed")], [], [9]);
	assert.deepEqual(term.holds.map((x) => x.until ?? "plain"), ["closed"]);
	assert.deepEqual([...term.all], [41]);
	// A closed blocker ends both.
	const closed = resolveActiveHolds([h(), h("closed")], [9], [9]);
	assert.deepEqual(closed.holds, []);
	assert.equal(closed.all.size, 0);
});

test("#317 an active until-closed hold drops the held approved ticket from the fill set; a plain hold does not", () => {
	const issues = [
		tk(1, ["dl/approved", "dl/area/x"], { implementer: "done" }),
		tk(2, ["dl/in-review", "dl/area/x"], { implementer: "done", reviewRunning: true }),
	];
	// An until-closed hold withholds #1 from EVERY clause: the gate never fills it, so the
	// audit names the hold instead — never a fill the gate does not apply.
	const held = evaluateStopGate({ ...base, issues, holds: [{ tickets: [1], reason: "operator hold", heldAt: 1, blocker: 7, until: "closed" }] });
	assert.equal(held.action, "pass");
	assert.doesNotMatch(held.audit ?? "", /filling/);
	assert.match(held.audit ?? "", /held: #1 — operator hold/);
	// A plain #164 hold withholds from the DISPATCH clause only: the fill line stands.
	const plain = evaluateStopGate({ ...base, issues, holds: [{ tickets: [1], reason: "same-hot-file", heldAt: 1, blocker: 7 }] });
	assert.equal(plain.action, "pass");
	assert.match(plain.audit ?? "", /train: filling #1 \(waiting on review of #2\)/);
});

test("#286 the gate clause holds an approved branch while a related review runs; the settle names the fill", () => {
	const d = evaluateStopGate({
		...base,
		issues: [
			tk(1, ["dl/approved", "dl/area/x"], { implementer: "done" }),
			tk(2, ["dl/in-review", "dl/area/x"], { implementer: "done", reviewRunning: true }),
		],
	});
	assert.equal(d.action, "pass", "the held approved branch must not nudge the gate");
	assert.match(d.audit ?? "", /train: filling #1 \(waiting on review of #2\)/);
});

test("#286 when the related review ends APPROVE both approved branches ride the one gate nudge", () => {
	const d = mustBlock(evaluateStopGate({
		...base,
		issues: [
			tk(1, ["dl/approved", "dl/area/x"], { implementer: "done" }),
			tk(2, ["dl/approved", "dl/area/x"], { implementer: "done" }),
		],
	}));
	assert.match(d.message, /await the gate: #1, #2\./);
	assert.doesNotMatch(d.message, /filling/);
});

test("#286 a related ticket back in progress never holds: the approved branch gates alone after CHANGES", () => {
	const d = mustBlock(evaluateStopGate({
		...base,
		issues: [
			tk(1, ["dl/approved", "dl/area/x"], { implementer: "done" }),
			tk(2, ["dl/in-progress", "dl/area/x"], { implementer: "running" }),
		],
	}));
	assert.match(d.message, /await the gate: #1\./);
	assert.doesNotMatch(d.message, /#2|filling/);
});

test("#286 no hold for an unrelated review: a different area and no dependency gates at once", () => {
	const d = mustBlock(evaluateStopGate({
		...base,
		issues: [
			tk(1, ["dl/approved", "dl/area/x"], { implementer: "done" }),
			tk(2, ["dl/in-review", "dl/area/y"], { implementer: "done", reviewRunning: true }),
		],
	}));
	assert.match(d.message, /await the gate: #1\./);
	assert.doesNotMatch(d.message, /filling/);
});

test("#286 a blocked related review never holds the train", () => {
	const d = mustBlock(evaluateStopGate({
		...base,
		issues: [
			tk(1, ["dl/approved", "dl/area/x"], { implementer: "done" }),
			tk(2, ["dl/in-review", "dl/area/x", "dl/blocked"], { blocked: true }),
		],
	}));
	assert.match(d.message, /await the gate: #1\./);
	assert.doesNotMatch(d.message, /filling/);
});

test("#286 no hold at gate.train_max: a full train gates at once (explicit and default bound)", () => {
	const explicit = mustBlock(evaluateStopGate({
		...base,
		trainMax: 2,
		issues: [
			tk(1, ["dl/approved", "dl/area/x"], { implementer: "done" }),
			tk(2, ["dl/approved", "dl/area/x"], { implementer: "done" }),
			tk(3, ["dl/in-review", "dl/area/x"], { implementer: "done", reviewRunning: true }),
		],
	}));
	assert.match(explicit.message, /await the gate: #1, #2\./);
	assert.doesNotMatch(explicit.message, /filling/);
	// The default bound is 3: three waiting branches fill the train, a fourth review holds nothing.
	const def = mustBlock(evaluateStopGate({
		...base,
		issues: [
			tk(1, ["dl/approved", "dl/area/x"], { implementer: "done" }),
			tk(2, ["dl/approved", "dl/area/x"], { implementer: "done" }),
			tk(3, ["dl/approved", "dl/area/x"], { implementer: "done" }),
			tk(4, ["dl/in-review", "dl/area/x"], { implementer: "done", reviewRunning: true }),
		],
	}));
	assert.match(def.message, /await the gate: #1, #2, #3\./);
	assert.equal(DEFAULT_TRAIN_MAX, 3);
});

test("#286 the fill follows a dependency edge too: an approved ticket whose dependent is in review waits", () => {
	const d = evaluateStopGate({
		...base,
		issues: [
			tk(1, ["dl/approved"], { implementer: "done" }),
			tk(2, ["dl/in-review"], { deps: [1], implementer: "done", reviewRunning: true }),
		],
	});
	assert.equal(d.action, "pass");
	assert.match(d.audit ?? "", /train: filling #1 \(waiting on review of #2\)/);
});
