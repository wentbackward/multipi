import assert from "node:assert/strict";
import test from "node:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { tmpdir } from "node:os";
import { dropPlanRecord, lintPlan, nextPlanStep, nextAnalystPass, foundationComplete, noProgress, owedStreak, planOwes, outstandingPlanFindings, parsePlan, readPlanRecord, sha256, specHeadings, ticketKey, ticketOwedKey, updatePlanRecord, PROSE_FIX_LIMIT, proseFixStuck, PLAN_RECORD_FILE, type LintOptions, type Plan, type PlanRecord, type PlanStages } from "../../extension/src/plan.ts";
import { allStages, defaultProseConfig, loadConfig, parsePlanBlock, proseRules, resolveDocsPaths, BUILTIN_PLAN_STAGES } from "../../extension/src/config.ts";
import { parseLedger } from "../../extension/src/ledger.ts";
import { makeFixture, BASE_CONFIG } from "../fixtures.ts";
import { PROSE_LINT_CHAR_CAP } from "../../extension/src/prose.ts";

const ticket = (title: string, extra = "", deps = "none", visual = "no") =>
	`## Ticket: ${title}\n\nWhy: it is needed.\n\n- [ ] it works\n${extra}\nDepends on: ${deps}\nSize: S\nVisual: ${visual}\n`;

const GOOD = [
	"# Plan",
	"",
	ticket("Store notes"),
	ticket("List notes", "", "Store notes"),
	"## Out of scope",
	"- sync",
	"",
	"## Coverage",
	"- Storage → Store notes",
	"- Listing -> List notes; Store notes",
	"- Future work → out of scope",
	"",
].join("\n");
const HEADS = ["Storage", "Listing", "Future work"];

/** The flat view of the lint (the pre-#416 shape): structural errors and prose findings in
 * one list. The SPLIT itself is pinned by the #416 tests below. */
const lintFlat = (plan: Plan, o: LintOptions = {}) => {
	const r = lintPlan(plan, o);
	return [...r.structural, ...r.prose];
};

test("parsePlan reads tickets, criteria, dependencies, size, visual, coverage and the design direction", () => {
	const p = parsePlan(`${GOOD}\n## Design direction\nCalm and dense.\n`);
	assert.deepEqual(p.tickets.map((t) => t.title), ["Store notes", "List notes"]);
	assert.deepEqual(p.tickets[1].dependsOn, ["Store notes"]);
	assert.deepEqual(p.tickets[0].dependsOn, []);
	assert.equal(p.tickets[0].size, "S");
	assert.equal(p.tickets[0].visual, false);
	assert.deepEqual(p.tickets[0].criteria, ["it works"]);
	assert.match(p.tickets[0].text, /^## Ticket: Store notes/);
	assert.equal(p.hasOutOfScope, true);
	assert.equal(p.coverage?.length, 3);
	assert.deepEqual(p.coverage?.[1].tickets, ["List notes", "Store notes"]);
	assert.equal(p.coverage?.[2].outOfScope, true);
	assert.equal(p.designDirection, "Calm and dense.");
});

test("parsePlan never opens a section inside a code fence; specHeadings reads ## and ### only", () => {
	const p = parsePlan("## Ticket: A\n```\n## Ticket: not one\n```\n- [ ] x\nSize: S\nVisual: no\n");
	assert.equal(p.tickets.length, 1);
	assert.deepEqual(specHeadings("# T\n## One\ntext\n### Two ##\n#### Deep\n```\n## fenced\n```\n"), ["One", "Two"]);
});

test("lintPlan: a well-formed plan is green (spec mode and focus mode)", () => {
	assert.deepEqual(lintFlat(parsePlan(GOOD), { specHeadings: HEADS }), []);
	assert.deepEqual(lintFlat(parsePlan(`${ticket("Only")}\n## Out of scope\n- none\n`)), []);
});

test("lintPlan: each error class is reported and names the ticket or the heading", () => {
	const lint = (text: string, heads: string[] | undefined = HEADS) => lintFlat(parsePlan(text), { specHeadings: heads }).join("\n");
	assert.match(lintFlat(parsePlan("nothing")).join("\n"), /no `## Ticket:` section/);
	// 1: criterion, Size, Visual
	const bare = lint("## Ticket: Bare\nWhy.\n\n## Out of scope\n", undefined);
	assert.match(bare, /ticket "Bare": no acceptance criterion/);
	assert.match(bare, /ticket "Bare": no `Size:` line/);
	assert.match(bare, /ticket "Bare": no `Visual: yes\|no` line/);
	// 2: duplicate
	assert.match(lint(`${ticket("A")}${ticket("a")}## Out of scope\n`, undefined), /ticket "a": duplicate ticket title/);
	// 3: a dependency on a LATER or unknown ticket
	assert.match(lint(`${ticket("A", "", "B")}${ticket("B")}## Out of scope\n`, undefined), /ticket "A": `Depends on` names "B", which is no earlier ticket/);
	// 4: sections
	assert.match(lint(ticket("A"), undefined), /no `## Out of scope` section/);
	assert.match(lint(`${ticket("A")}## Out of scope\n`), /no `## Coverage` section/);
	// 5: a spec heading the coverage omits; a coverage line that names no ticket
	assert.match(lint(GOOD.replace("- Storage → Store notes\n", "")), /spec heading "Storage": the coverage section does not list it/);
	assert.match(lint(GOOD.replace("Storage → Store notes", "Storage → Ghost")), /coverage line "Storage": names "Ghost", which is no ticket of this plan/);
	// 6: a ticket no coverage line names
	assert.match(lint(GOOD.replace("Listing -> List notes; Store notes", "Listing -> Store notes")), /ticket "List notes": no coverage line names it/);
});

test("lintPlan design rules: direction section, foundation first, tokens + literal check, visual tickets depend on it", () => {
	const lint = (text: string) => lintFlat(parsePlan(text), { design: true }).join("\n");
	const tail = "## Out of scope\n- none\n## Design direction\nCalm.\n";
	const foundation = ticket("Design foundation: tokens", "- [ ] the token file is committed\n- [ ] a check fails on a literal colour value outside the token file", "none", "yes");
	assert.equal(lint(`${foundation}${ticket("Page", "", "Design foundation: tokens", "yes")}${ticket("Api")}${tail}`), "");
	assert.equal(lint(`${ticket("Api")}${tail}`), "", "a plan with no visual ticket needs no foundation");
	assert.match(lint(`${ticket("Api")}## Out of scope\n`), /no `## Design direction` section/);
	assert.match(lint(`${ticket("Page", "", "none", "yes")}${tail}`), /ticket "Page": the FIRST ticket must be the design foundation/);
	const weak = lint(`${ticket("Design foundation", "", "none", "yes")}${tail}`);
	assert.match(weak, /no acceptance criterion commits the token file/);
	assert.match(weak, /fails on a literal colour value/);
	assert.match(lint(`${foundation}${ticket("Page", "", "none", "yes")}${tail}`), /ticket "Page": Visual: yes but it does not depend on the design foundation/);
	// a transitive dependency reaches the foundation
	assert.equal(lint(`${foundation}${ticket("Shell", "", "Design foundation: tokens")}${ticket("Page", "", "Shell", "yes")}${tail}`), "");
});

const STAGES: PlanStages = { ticket: [{ name: "ticket-review", required: true }], plan: [{ name: "plan-review", required: true }] };
const rec = (over: Partial<PlanRecord> = {}): PlanRecord => ({ key: "analyst-x", sourceSha: "s", planPath: "/p", planSha: sha256(GOOD), state: "drafted", round: 1, lint: [], tickets: {}, plans: {}, at: 1, ...over });

test("nextPlanStep walks lint → ticket stage → plan stage → approved, and sends the analyst back on changes", () => {
	const plan = parsePlan(GOOD);
	const [a, b] = plan.tickets;
	const mark = (t: typeof a, result: "APPROVE" | "CHANGES") => ({ [ticketKey(t.title)]: { sha: sha256(t.text), result, report: `/r/${t.title}` } });
	assert.deepEqual(nextPlanStep(rec({ lint: ["e"] }), plan, STAGES), { kind: "analyst", reason: "the plan lint is red (1 error(s))" });
	assert.deepEqual(nextPlanStep(rec(), plan, STAGES), { kind: "ticket-stage", stage: "ticket-review", pending: ["Store notes", "List notes"] });
	assert.deepEqual(nextPlanStep(rec({ tickets: { "ticket-review": mark(a, "APPROVE") } }), plan, STAGES), { kind: "ticket-stage", stage: "ticket-review", pending: ["List notes"] });
	const changes = rec({ tickets: { "ticket-review": { ...mark(a, "APPROVE"), ...mark(b, "CHANGES") } } });
	assert.equal(nextPlanStep(changes, plan, STAGES).kind, "analyst");
	assert.deepEqual(outstandingPlanFindings(changes, plan), ["/r/List notes"]);
	const accepted = { "ticket-review": { ...mark(a, "APPROVE"), ...mark(b, "APPROVE") } };
	assert.deepEqual(nextPlanStep(rec({ tickets: accepted }), plan, STAGES), { kind: "plan-stage", stage: "plan-review" });
	const planChanges = rec({ tickets: accepted, plans: { "plan-review": { sha: sha256(GOOD), result: "CHANGES", report: "/r/plan" } } });
	assert.equal(nextPlanStep(planChanges, plan, STAGES).kind, "analyst");
	assert.deepEqual(outstandingPlanFindings(planChanges, plan), ["/r/plan"]);
	assert.deepEqual(nextPlanStep(rec({ tickets: accepted, plans: { "plan-review": { sha: sha256(GOOD), result: "APPROVE" } } }), plan, STAGES), { kind: "approved" });
	// a mark for an OLD text or an old plan sha counts for nothing
	assert.equal(nextPlanStep(rec({ tickets: { "ticket-review": { [ticketKey(a.title)]: { sha: "old", result: "APPROVE" }, ...mark(b, "APPROVE") } } }), plan, STAGES).kind, "ticket-stage");
	assert.equal(nextPlanStep(rec({ tickets: accepted, plans: { "plan-review": { sha: "old", result: "APPROVE" } } }), plan, STAGES).kind, "plan-stage");
	// no stage at all: a green lint is an approved plan
	assert.deepEqual(nextPlanStep(rec(), plan, { ticket: [], plan: [] }), { kind: "approved" });
	// a NON-required stage with CHANGES never sends the analyst back
	const soft: PlanStages = { ticket: [{ name: "ticket-review", required: false }], plan: [] };
	assert.deepEqual(nextPlanStep(changes, plan, soft), { kind: "approved" });
});

test("the plan record: locked update, read, drop; a corrupt file reads as no record", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "plan-"));
	try {
		assert.equal(readPlanRecord(dir), null);
		updatePlanRecord(dir, () => rec());
		assert.equal(readPlanRecord(dir)?.round, 1);
		updatePlanRecord(dir, (r) => ({ ...r!, round: 2 }));
		assert.equal(readPlanRecord(dir)?.round, 2);
		writeFileSync(path.join(dir, PLAN_RECORD_FILE), "{nope");
		assert.equal(readPlanRecord(dir), null);
		dropPlanRecord(dir);
		dropPlanRecord(dir);
		assert.equal(readPlanRecord(dir), null);
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("config plan block: defaults, review off, a project stage replaces the built-in of the same name", () => {
	const d = parsePlanBlock(undefined);
	assert.equal(d.review, true);
	assert.ok(d.maxRounds >= 1);
	assert.equal(d.designDirection, undefined);
	assert.equal(parsePlanBlock({ review: false, max_rounds: 2, design_direction: "docs/design.md" }).designDirection, "docs/design.md");
	assert.equal(d.maxRounds, 15, "the default is the wide backstop (#181)");
	assert.equal(parsePlanBlock({ max_rounds: 2 }).maxRounds, 2, "an explicit value wins");
	assert.deepEqual(BUILTIN_PLAN_STAGES.map((s) => s.maxRounds), [15, 15], "the built-in plan stages share the backstop");
	assert.deepEqual(
		BUILTIN_PLAN_STAGES.map((s) => [s.name, s.rubric, s.threshold]),
		[["ticket-review", undefined, undefined], ["plan-review", undefined, undefined]],
		"the built-in plan stages are de-scored: no rubric, no threshold (#444)",
	);
	const names = (plan: ReturnType<typeof parsePlanBlock>, stages: unknown[] = []) => allStages({ plan, stages } as never).map((s) => s.name);
	assert.deepEqual(names(d), BUILTIN_PLAN_STAGES.map((s) => s.name));
	assert.deepEqual(names(parsePlanBlock({ review: false })), []);
	assert.equal(names(d, [{ name: "ticket-review", role: "mine", at: "ticket", required: true }]).filter((n) => n === "ticket-review").length, 1);
});

test("config plan block (#410): a non-positive max_rounds disables the backstop; a non-integer falls back to 15 with one warning", () => {
	assert.equal(parsePlanBlock({ max_rounds: 0 }).maxRounds, 0, "zero disables the backstop");
	assert.equal(parsePlanBlock({ max_rounds: -3 }).maxRounds, 0, "negative reads the same as zero — one rule: non-positive disables");
	assert.equal(parsePlanBlock({ max_rounds: 2 }).maxRounds, 2, "a positive integer still wins");
	for (const bad of [2.5, "7", null, true, Number.NaN, Number.POSITIVE_INFINITY]) {
		const warns: string[] = [];
		const p = parsePlanBlock({ max_rounds: bad }, (w) => warns.push(w));
		assert.equal(p.maxRounds, 15, "a non-integer value falls back to the default");
		assert.equal(warns.length, 1, "the non-integer value is heard: one warning");
		assert.match(warns[0], /plan\.max_rounds/);
		assert.match(warns[0], /falling back to 15/);
	}
	const quiet: string[] = [];
	parsePlanBlock(undefined, (w) => quiet.push(w));
	parsePlanBlock({}, (w) => quiet.push(w));
	assert.deepEqual(quiet, [], "an absent key keeps the default silently");
});

// ---- ticket #181: format slips and the no-progress stop -----------------------

test("#181 coverage: a leading # marker (and backticks) is not part of the heading; a near-match line is shown in the error", () => {
	const plan = (cov: string) => parsePlan(["# Plan", "", ticket("Store notes"), "## Out of scope", "- x", "", "## Coverage", cov, ""].join("\n"));
	assert.deepEqual(lintFlat(plan("- ## Acceptance Criteria → Store notes"), { specHeadings: ["Acceptance Criteria"] }), []);
	assert.deepEqual(lintFlat(plan("- `### Acceptance Criteria` → Store notes"), { specHeadings: ["Acceptance Criteria"] }), []);
	assert.deepEqual(lintFlat(plan("- 3. Acceptance Criteria: → Store notes"), { specHeadings: ["Acceptance Criteria"] }), [
		'spec heading "Acceptance Criteria": the coverage section does not list it (found "3. Acceptance Criteria:" — write the heading text only, exactly as in the spec)',
	]);
	assert.deepEqual(lintFlat(plan("- Something else entirely → Store notes"), { specHeadings: ["Acceptance Criteria"] }), ['spec heading "Acceptance Criteria": the coverage section does not list it']);
});

test("#181 lint: a ticket title with , or ; fails with the rule's message", () => {
	for (const title of ["Wire the start, pause and help shell", "Store; list"]) {
		const errors = lintFlat(parsePlan(["# Plan", "", ticket(title), "## Out of scope", "- x", ""].join("\n")));
		assert.deepEqual(errors, [`ticket "${title}": a ticket title must not hold \`,\` or \`;\` (they separate titles in Depends on and Coverage)`]);
	}
});

test("#181 noProgress: the same lint set or the same CHANGES set three rounds in a row; anything else is progress", () => {
	const base: PlanRecord = { key: "analyst-x", sourceSha: "s", planPath: "/p", planSha: "p2", state: "drafted", round: 2, lint: ["b", "a"], tickets: {}, plans: {}, at: 0 };
	const stages: PlanStages = { ticket: [{ name: "ticket-review", required: true }], plan: [{ name: "plan-review", required: true }] };
	const plan = parsePlan(GOOD);
	const owes = (r: PlanRecord) => planOwes(r, plan, stages);
	assert.equal(noProgress(base, owes(base)), null, "no snapshot of the round before");
	assert.equal(noProgress({ ...base, owed: { round: 1, lint: ["a", "b"], changes: [] } }, owes(base)), null, "one repeat is not a stop");
	assert.equal(owedStreak({ round: 1, lint: ["a", "b"], changes: [] }, owes(base)), 2, "the same set in another order");
	assert.deepEqual(noProgress({ ...base, owed: { round: 1, streak: 2, lint: ["a", "b"], changes: [] } }, owes(base))?.lint, ["b", "a"], "three rounds in a row stop");
	assert.equal(noProgress({ ...base, owed: { round: 1, streak: 2, lint: ["a"], changes: [] } }, owes(base)), null, "one error more starts again");
	assert.equal(noProgress({ ...base, round: 3, owed: { round: 1, streak: 2, lint: ["a", "b"], changes: [] } }, owes({ ...base, round: 3 })), null, "the snapshot is not of the round before");
	const mark = (t: string, result: "APPROVE" | "CHANGES") => ({ [ticketKey(t)]: { sha: sha256(plan.tickets.find((x) => x.title === t)!.text), result } });
	const changes: PlanRecord = { ...base, lint: [], tickets: { "ticket-review": { ...mark("Store notes", "CHANGES"), ...mark("List notes", "APPROVE") } } };
	const store = plan.tickets.find((x) => x.title === "Store notes")!;
	assert.deepEqual(owes(changes).changes, [ticketOwedKey(store)]);
	assert.match(ticketOwedKey(store), /^ticket:store notes:[0-9a-f]{64}$/);
	assert.equal(ticketOwedKey({ ...store, text: `  ${store.text.toUpperCase()}\n` }), ticketOwedKey(store), "case and white space are not a change");
	assert.ok(noProgress({ ...changes, owed: { round: 1, streak: 2, lint: [], changes: [ticketOwedKey(store)] } }, owes(changes)), "the same ticket text still has CHANGES");
	assert.equal(noProgress({ ...changes, owed: { round: 1, streak: 2, lint: [], changes: [ticketOwedKey({ ...store, text: `${store.text} more` })] } }, owes(changes)), null, "the same title with another text is progress");
	assert.equal(noProgress({ ...changes, owed: { round: 1, streak: 2, lint: [], changes: [ticketOwedKey(store), "ticket:list notes:x"] } }, owes(changes)), null, "one ticket fewer is progress");
	const green: PlanRecord = { ...base, lint: [] };
	assert.equal(noProgress({ ...green, owed: { round: 1, streak: 2, lint: [], changes: [] } }, owes(green)), null, "a plan that owes nothing is not stuck");
});

// ---- ticket #190: `Depends on` may name an open ticket #<n> -------------------

test("#190 lint: a `Depends on #<n>` entry passes with the open set, fails naming the number without it, and passes structurally when the tracker was unreadable", () => {
	const planText = (deps: string) => ["# Plan", "", ticket("Store notes"), ticket("Slice", "", deps), "## Out of scope", "- x", ""].join("\n");
	const plan = parsePlan(planText("#190"));
	assert.deepEqual(plan.tickets[1].dependsOn, ["#190"]);
	// 1: the number is in the open set → the dependency is satisfied, the plan is green
	assert.deepEqual(lintFlat(plan, { openIssues: new Set([190, 7]) }), [], "the number is open on the tracker");
	// 2: neither an earlier ticket of the plan nor open → the error names the number
	const errs = lintFlat(plan, { openIssues: new Set([7]) });
	assert.equal(errs.length, 1);
	assert.match(errs[0], /ticket "Slice": `Depends on` names #190/);
	// 3: the tracker was unreadable at lint time → `#n` passes structurally
	assert.deepEqual(lintFlat(plan, { openIssues: null }), [], "an unreadable tracker accepts #n structurally");
	// edges: no open set supplied, or an empty one, fails closed; a # that is not a number stays a title miss
	assert.match(lintFlat(plan).join("\n"), /names #190/, "no open set supplied fails closed");
	assert.match(lintFlat(plan, { openIssues: new Set() }).join("\n"), /names #190/, "an empty open set fails closed");
	assert.match(lintFlat(parsePlan(planText("#x1"))).join("\n"), /names "#x1", which is no earlier ticket/, "a # that is not a number stays a title miss");
	// an earlier title and an open number mix in one line, in any order
	assert.deepEqual(lintFlat(parsePlan(planText("Store notes, #190")), { openIssues: new Set([190]) }), []);
	assert.deepEqual(lintFlat(parsePlan(planText("#190; Store notes")), { openIssues: new Set([190]) }), []);
});

test("#190 lint: a `Depends on #<n>` entry naming an EARLIER ticket literally titled `#<n>` passes even when the tracker lists no such issue", () => {
	const planText = (deps: string) => ["# Plan", "", ticket("#190"), ticket("Slice", "", deps), "## Out of scope", "- x", ""].join("\n");
	// the degenerate title is still a title: an earlier plan ticket satisfies the dependency
	assert.deepEqual(lintFlat(parsePlan(planText("#190")), { openIssues: new Set([7]) }), [], "an earlier ticket titled #190 satisfies Depends on #190 — no spurious red lint");
	// the tracker state cannot turn a KNOWN earlier ticket into an error: unreadable, or omitted
	assert.deepEqual(lintFlat(parsePlan(planText("#190")), { openIssues: null }), [], "an unreadable tracker keeps the title match green");
	assert.deepEqual(lintFlat(parsePlan(planText("#190"))), [], "a title match needs no tracker read at all");
	// it mixes with other earlier titles in one line
	const mixed = ["# Plan", "", ticket("#190"), ticket("Store notes"), ticket("Slice", "", "#190; Store notes"), "## Out of scope", "- x", ""].join("\n");
	assert.deepEqual(lintFlat(parsePlan(mixed), { openIssues: new Set([7]) }), []);
	// the fix does not widen the pass: a number matching NEITHER stays an error naming the number
	const errs = lintFlat(parsePlan(planText("#191")), { openIssues: new Set([7]) });
	assert.equal(errs.length, 1);
	assert.match(errs[0], /names #191, which is neither an earlier ticket of this plan nor an open ticket/);
});

// ---- ticket #205: the plan lint's prose rule (plain-language spec 2026-12-13 §4.1) -----

// One well-formed ticket block whose Why line carries a 43-word sentence (well past
// the buffered limit of 30) plus a short clean second sentence; the second ticket is
// clean, so every error must name the first.
const BAD_PROSE_PLAN = [
	"# Plan",
	"",
	"## Ticket: Widget",
	"",
	"Why: the service is very robust and it will handle every request that the system receives during a single day of heavy operation without any failures at all, and it will keep serving them for weeks on end without any rest at all.",
	"",
	"- [ ] it works",
	"Depends on: none",
	"Size: S",
	"Visual: no",
	"",
	"## Ticket: Gadget",
	"",
	"Why: it is needed.",
	"",
	"- [ ] it works",
	"Depends on: none",
	"Size: S",
	"Visual: no",
	"",
	"## Out of scope",
	"- sync",
	"",
].join("\n");

test("#205 plan lint: each prose finding of a ticket block is an error naming that ticket, and custom rules shift the findings", () => {
	const rules = proseRules(defaultProseConfig());
	if (rules === false) throw new Error("unreachable: the default prose block is on");
	// the default rules fire ONE finding: the 43-word Why sentence, strictly past the
	// buffered limit (cap 25 + buffer 5 = 30 words)
	const errs = lintPlan(parsePlan(BAD_PROSE_PLAN), { prose: rules }).prose;
	assert.equal(errs.length, 1);
	assert.match(errs[0], /^ticket "Widget": line 3 long-sentence: Why: the service is very robust/);
	assert.ok(errs.every((e) => e.startsWith('ticket "Widget"')), "the clean ticket adds no error");
	// custom rules shift the finding: a ceiling whose buffer covers the sentence lifts it
	const shifted = lintPlan(parsePlan(BAD_PROSE_PLAN), { prose: { ...rules, maxSentenceWords: 40 } }).prose;
	assert.deepEqual(shifted, [], "43 ≤ 40 + 5: the buffered override leaves the plan green");
	// a ceiling whose buffer stays under the sentence still fires
	assert.equal(lintPlan(parsePlan(BAD_PROSE_PLAN), { prose: { ...rules, maxSentenceWords: 30 } }).prose.length, 1, "43 > 30 + 5 fires");
	// a ceiling far above every sentence leaves the plan green
	assert.deepEqual(lintPlan(parsePlan(BAD_PROSE_PLAN), { prose: { ...rules, maxSentenceWords: 100 } }).prose, []);
});

test("#205 plan lint: the prose option absent or false yields no prose error; a clean plan stays green with the rules on", () => {
	const plan = parsePlan(BAD_PROSE_PLAN);
	assert.deepEqual(lintFlat(plan), [], "the option absent: the plan lints exactly as before #205");
	assert.deepEqual(lintFlat(plan, { prose: false }), [], "prose: false is the off-switch: no prose error");
	// the off-switch does not mask the other classes either — they still fire without prose
	assert.match(lintFlat(parsePlan("## Ticket: Bare\nWhy.\n\n## Out of scope\n"), { prose: false }).join("\n"), /no acceptance criterion/);
	// and the rules do not fire spuriously on an ordinary plan
	const rules = proseRules(defaultProseConfig());
	if (rules === false) throw new Error("unreachable: the default prose block is on");
	assert.deepEqual(lintFlat(parsePlan(GOOD), { specHeadings: HEADS, prose: rules }), [], "the GOOD fixture's prose is clean under the configured rules");
});

// review-205 SHOULD FIX 1: the plan lint inherits #209's quadratic engine shape on a
// degenerate block, so the block is linted only to the shared character window, and the
// cut is an error (a silent cap would read as a clean block).
test("#205 plan lint: a ticket block past the 16 KiB window is linted to the cut, and the cut is an error", () => {
	const rules = proseRules(defaultProseConfig());
	if (rules === false) throw new Error("unreachable: the default prose block is on");
	// The filler is one-sentence paragraphs — clean under the rules. An over-limit
	// sentence sits one paragraph PAST the window: the cut must hide it from the engine.
	const fillerPara = "The cache clears nightly.";
	const late = "The late paragraph carries a sentence that runs well past the buffered limit because the linter flags any unit over thirty words and this one keeps going far beyond it indeed now.";
	const fillerCount = Math.ceil(PROSE_LINT_CHAR_CAP / (fillerPara.length + 2)) + 5;
	const filler = Array.from({ length: fillerCount }, () => fillerPara).join("\n\n");
	const plan = parsePlan([
		"# Plan", "",
		"## Ticket: Widget", "",
		"Why: the widget carries a sentence that runs well past the buffered limit because the linter flags any unit over thirty words and this one keeps going far beyond it indeed now.", "",
		filler, "",
		late, "",
		"- [ ] it works",
		"Depends on: none",
		"Size: S",
		"Visual: no",
		"",
		"## Out of scope",
		"- sync",
		"",
	].join("\n"));
	// fixture sanity: the late over-limit sentence really does sit past the window
	assert.ok(plan.tickets[0].text.indexOf(late) > PROSE_LINT_CHAR_CAP, "fixture: the late over-limit sentence sits past the window");
	const errs = lintPlan(plan, { prose: rules }).prose;
	assert.ok(errs.some((e) => e.includes(`only the first ${PROSE_LINT_CHAR_CAP} characters were linted`)), `the cut is an error: ${errs.join(" | ")}`);
	assert.ok(errs.some((e) => e.includes("the widget carries")), "the pre-cut finding still fires");
	assert.ok(!errs.some((e) => e.includes("late paragraph")), "the post-cut over-limit sentence is never linted");
});

// ---- ticket #416: the lint splits structural errors from prose findings --------------
//
// A prose finding must not kill a round. lintPlan separates the two lists; the loop drives
// plan-invalid with STRUCTURAL errors only; a prose-only red dispatches a bounded
// wording-fix pass; PROSE_FIX_LIMIT consecutive passes leaving the SAME findings stop the
// loop on the BLOCKED path.

test("#416 lintPlan splits the two lists: a long-sentence finding is PROSE, a missing section is STRUCTURAL", () => {
	const rules = proseRules(defaultProseConfig());
	if (rules === false) throw new Error("unreachable: the default prose block is on");
	// BAD_PROSE_PLAN is structurally sound: one 43-word Why sentence is the only red.
	const only = lintPlan(parsePlan(BAD_PROSE_PLAN), { prose: rules });
	assert.deepEqual(only.structural, [], "a prose-only red leaves the structural list empty — the round is NOT invalid");
	assert.equal(only.prose.length, 1);
	assert.match(only.prose[0], /^ticket "Widget": line 3 long-sentence:/);
	// add a structural error (no Out of scope): the two lists carry their own class
	const broken = BAD_PROSE_PLAN.replace("## Out of scope\n- sync\n", "");
	const both = lintPlan(parsePlan(broken), { prose: rules });
	assert.deepEqual(both.structural, ["the plan has no `## Out of scope` section"]);
	assert.equal(both.prose.length, 1, "the prose finding stays in the prose list");
	// a config error stays structural-and-unfixable, as today
	const cfgErr = lintPlan(parsePlan(GOOD), { specHeadings: HEADS, unresolved: ["TOKEN"] });
	assert.deepEqual(cfgErr.prose, []);
	assert.match(cfgErr.structural.join("\n"), /cannot resolve `\{\{TOKEN\}\}`/);
});

test("#416 nextPlanStep: prose-only red is a wording-fix step; structural red and stage CHANGES still own the analyst", () => {
	const plan = parsePlan(GOOD);
	const [a] = plan.tickets;
	const mark = { [ticketKey(a.title)]: { sha: sha256(a.text), result: "CHANGES" as const, report: "/r/a" } };
	// prose-only red: no review step runs until the wording is fixed
	assert.deepEqual(nextPlanStep(rec({ prose: ['ticket "Store notes": line 3 long-sentence: x'] }), plan, STAGES), { kind: "prose-fix" });
	// a structural error outranks the prose red
	assert.equal(nextPlanStep(rec({ lint: ["the plan has no `## Out of scope` section"], prose: ["x"] }), plan, STAGES).kind, "analyst");
	// a required stage's CHANGES outranks the prose red: the fix round must carry the findings
	assert.equal(nextPlanStep(rec({ tickets: { "ticket-review": mark }, prose: ["x"] }), plan, STAGES).kind, "analyst");
	// a NON-required stage's CHANGES does not: the prose red still routes to the fix pass
	const soft: PlanStages = { ticket: [{ name: "ticket-review", required: false }], plan: [] };
	assert.deepEqual(nextPlanStep(rec({ tickets: { "ticket-review": mark }, prose: ["x"] }), plan, soft), { kind: "prose-fix" });
	// green prose: the loop walks on to the stages as before
	assert.deepEqual(nextPlanStep(rec({ prose: [] }), plan, STAGES), { kind: "ticket-stage", stage: "ticket-review", pending: ["Store notes", "List notes"] });
});

test("#416 proseFixStuck: two consecutive passes leaving the SAME findings stop the loop; moved findings or green prose do not", () => {
	assert.equal(PROSE_FIX_LIMIT, 2, "the bound is two stubborn passes");
	const red = ['ticket "Widget": line 3 long-sentence: x'];
	assert.equal(proseFixStuck(rec({ prose: [] })), null, "green prose never stops");
	assert.equal(proseFixStuck(rec({ prose: red })), null, "no fix pass has run");
	assert.equal(proseFixStuck(rec({ prose: red, proseFix: { round: 2, findings: red, streak: 1 } })), null, "one stubborn pass is a failed try, not a stop");
	assert.deepEqual(proseFixStuck(rec({ prose: red, proseFix: { round: 3, findings: red, streak: 2 } })), { findings: red, streak: 2 }, "the second pass naming the stubborn units");
	// findings that MOVED are progress, however many passes it took
	assert.equal(proseFixStuck(rec({ prose: ["y"], proseFix: { round: 3, findings: ["y"], streak: 1 } })), null);
});

// ---- ticket #191: the plan loop sliced against the ledger (spec 2026-12-12 §4) ---------
//
// Two lint modes replace the `## Coverage` rule when `docs.prd` is set: the FIRST slice
// (no ledger on the base) demands the plan's own `## Ledger` section; every LATER slice
// validates the tickets' `Ledger:` lines against the base ledger. The regressions these
// tests guard: a heading covered by nothing sailing through, a ticket naming no row, a
// `Ledger:` line naming a row that is not a gap, an unparseable base ledger passing every
// line silently, a later slice smuggling a `## Ledger` section, the focus dispatch (and an
// unresolvable docs path) dragging ledger errors it must not carry.

const PRD_HEADS = ["World generation", "Inventory", "Water", "Multiplayer"];

const FIRST_SLICE_PLAN = [
	"# Plan — the first slice",
	"",
	"## Ledger",
	"",
	"## World generation",
	"- [ ] Terrain is generated from a seed",
	"- [ ] Caves appear below layer 10",
	"",
	"### Water",
	"- [ ] Lakes form in low terrain",
	"",
	"## Inventory",
	"- [ ] Items stack to 64",
	"",
	"## Multiplayer → out of scope: PRD §9 Future",
	"",
	ticket("Build caves", "Ledger: Caves appear below layer 10"),
	ticket("Carve lakes", "Ledger: Lakes form in low terrain\nLedger: Items stack to 64"),
	ticket("Raise the terrain", "Ledger: Terrain is generated from a seed"),
	"## Out of scope",
	"- sync",
	"",
].join("\n");
const FIRST = { specHeadings: PRD_HEADS, ledger: { mode: "first" as const } };

const BASE_LEDGER_TEXT = [
	"# Progress — PRD.md",
	"<!-- multipi:ledger prd=PRD.md -->",
	"",
	"## World generation",
	"- [x] Terrain is generated from a seed — #12",
	"- [ ] Caves appear below layer 10",
	"- [ ] Ores are placed by depth — #13",
	"",
	"## Inventory",
	"- [ ] Items stack to 64",
	"",
].join("\n");
const LATER = { specHeadings: PRD_HEADS, ledger: { mode: "later" as const, base: parseLedger(BASE_LEDGER_TEXT) } };
/** A later slice: the tickets name every base gap row; one carries `Ledger: none`. */
const laterSlicePlan = (buildCaves = "Ledger: Caves appear below layer 10", extra = "") =>
	[
		"# Plan — a later slice",
		"",
		ticket("Build caves", buildCaves),
		ticket("Stock shelves", "Ledger: none"),
		ticket("Stack the items", "Ledger: Items stack to 64"),
		"## Out of scope",
		"- sync",
		extra,
	].join("\n");

test("#191 parsePlan: the ## Ledger section reads as entries with their rows (an out-of-scope entry carries none), and the tickets' Ledger: lines read in order", () => {
	const p = parsePlan(FIRST_SLICE_PLAN);
	assert.ok(p.ledger);
	assert.deepEqual(p.ledger!.entries.map((e) => e.heading), ["World generation", "Water", "Inventory", "Multiplayer"]);
	assert.deepEqual(p.ledger!.entries.map((e) => e.outOfScope), [false, false, false, true]);
	assert.deepEqual(p.ledger!.entries[0].rows, [
		{ text: "Terrain is generated from a seed", state: "gap" },
		{ text: "Caves appear below layer 10", state: "gap" },
	]);
	assert.deepEqual(p.tickets[0].ledgerLines, ["Caves appear below layer 10"]);
	assert.deepEqual(p.tickets[1].ledgerLines, ["Lakes form in low terrain", "Items stack to 64"]);
	// a plan without the section: null, and no ledger lines
	assert.equal(parsePlan(GOOD).ledger, null);
	assert.deepEqual(parsePlan(GOOD).tickets[0].ledgerLines, []);
	// a ` — #<n>` suffix or `- [x]` makes the row "numbered" — never a gap the lint accepts
	const p2 = parsePlan(FIRST_SLICE_PLAN.replace("- [ ] Caves appear below layer 10", "- [ ] Caves appear below layer 10 — #12\n- [x] The sky is blue — #99"));
	assert.deepEqual(p2.ledger!.entries[0].rows, [
		{ text: "Terrain is generated from a seed", state: "gap" },
		{ text: "Caves appear below layer 10", state: "numbered" },
		{ text: "The sky is blue", state: "numbered" },
	]);
});

test("#191 lint mode 1 (first slice): the ledger section covers every PRD heading, an out-of-scope entry counts, and no ## Coverage section is required", () => {
	assert.deepEqual(lintFlat(parsePlan(FIRST_SLICE_PLAN), FIRST), []);
});

test("#191 lint mode 1: a PRD heading expressed ONLY as an out-of-scope line passes, a heading listed nowhere still errors", () => {
	// Multiplayer is covered by its out-of-scope line alone — the happy fixture proves it.
	// Drop the Inventory ENTRY (and the row that named it): the heading must error.
	const noInventory = FIRST_SLICE_PLAN.replace("## Inventory\n- [ ] Items stack to 64\n\n", "").replace("Ledger: Items stack to 64\n", "");
	assert.deepEqual(lintFlat(parsePlan(noInventory), FIRST), ['spec heading "Inventory": the ledger section does not list it']);
	// Drop the out-of-scope line: Multiplayer is listed nowhere and must error too.
	const noMultiplayer = FIRST_SLICE_PLAN.replace("## Multiplayer → out of scope: PRD §9 Future\n\n", "");
	assert.deepEqual(lintFlat(parsePlan(noMultiplayer), FIRST), ['spec heading "Multiplayer": the ledger section does not list it']);
});

test("#191 lint mode 1: a ticket with neither a Ledger: line nor Ledger: none errors", () => {
	const bare = FIRST_SLICE_PLAN.replace("Ledger: Caves appear below layer 10\n", "");
	assert.deepEqual(lintFlat(parsePlan(bare), FIRST), [
		'ticket "Build caves": no `Ledger:` line and no `Ledger: none` — every planned ticket names the ledger rows it covers (`Ledger: <requirement text>`, one line per row) or carries `Ledger: none`',
		'ledger gap row "Caves appear below layer 10": no ticket names it — every GAP row of the plan\'s `## Ledger` section must be claimed by a ticket\'s `Ledger:` line (a row nobody claims is a requirement dropped with the lint green)',
	]);
});

test("#191 lint mode 1: a Ledger: line naming a row absent from the plan's ## Ledger section errors", () => {
	const bad = FIRST_SLICE_PLAN.replace("Ledger: Caves appear below layer 10", "Ledger: No such row anywhere");
	assert.deepEqual(lintFlat(parsePlan(bad), FIRST), [
		'ticket "Build caves": `Ledger:` names "No such row anywhere", which is no row of the plan\'s `## Ledger` section',
		'ledger gap row "Caves appear below layer 10": no ticket names it — every GAP row of the plan\'s `## Ledger` section must be claimed by a ticket\'s `Ledger:` line (a row nobody claims is a requirement dropped with the lint green)',
	]);
});

test("#191 lint mode 1: a Ledger: line naming a ticketed or merged row errors", () => {
	const ticketed = FIRST_SLICE_PLAN.replace("- [ ] Caves appear below layer 10", "- [ ] Caves appear below layer 10 — #12");
	assert.deepEqual(lintFlat(parsePlan(ticketed), FIRST), ['ticket "Build caves": `Ledger:` names "Caves appear below layer 10", which is a ticketed or merged row — a planned ticket names a GAP row only (the plan\'s `## Ledger` section)']);
	const merged = FIRST_SLICE_PLAN.replace("- [ ] Caves appear below layer 10", "- [x] The sky is blue — #99").replace("Ledger: Caves appear below layer 10", "Ledger: The sky is blue");
	assert.deepEqual(lintFlat(parsePlan(merged), FIRST), ['ticket "Build caves": `Ledger:` names "The sky is blue", which is a ticketed or merged row — a planned ticket names a GAP row only (the plan\'s `## Ledger` section)']);
});

test("#191 lint mode 1: a ticket carrying only Ledger: none passes", () => {
	// The none ticket passes its own grammar; the row it stopped naming moves to a sibling
	// ticket so every gap row stays claimed (#446).
	const none = FIRST_SLICE_PLAN.replace("Ledger: Caves appear below layer 10", "Ledger: none").replace("Ledger: Lakes form in low terrain", "Ledger: Caves appear below layer 10\nLedger: Lakes form in low terrain");
	assert.deepEqual(lintFlat(parsePlan(none), FIRST), []);
});

test("#191 lint mode 1: the Ledger: grammar — no checkbox, no — #<n> suffix, no empty value, and none never shares a ticket", () => {
	// The Caves claim rides Carve lakes too, so a refused value on Build caves leaves the
	// row claimed and each shape is its ONE grammar error (#446 keeps the count honest).
	const grammarBase = FIRST_SLICE_PLAN.replace("Ledger: Lakes form in low terrain", "Ledger: Caves appear below layer 10\nLedger: Lakes form in low terrain");
	const grammar = (value: string) => lintFlat(parsePlan(grammarBase.replace("Ledger: Caves appear below layer 10", value)), FIRST);
	assert.match(grammar("Ledger: - [ ] Caves appear below layer 10").join("\n"), /ticket "Build caves": `Ledger:` value .* carries a checkbox/);
	assert.match(grammar("Ledger: Caves appear below layer 10 — #12").join("\n"), /ticket "Build caves": `Ledger:` value .* carries a ticket suffix/);
	assert.match(grammar("Ledger:").join("\n"), /ticket "Build caves": an empty `Ledger:` line/);
	assert.match(grammar("Ledger: none\nLedger: Caves appear below layer 10").join("\n"), /`Ledger: none` is the single exception form/);
	// each shape is its ONE error — the grammar error replaces the row match for that value
	assert.equal(grammar("Ledger: - [ ] Caves appear below layer 10").length, 1);
});

test("#191 lint mode 2 (later slice): Ledger: lines name base-ledger gap rows, Ledger: none passes, ## Coverage is not required, and a ## Ledger section is an error", () => {
	assert.deepEqual(lintFlat(parsePlan(laterSlicePlan()), LATER), []);
	const withSection = lintFlat(parsePlan(laterSlicePlan("Ledger: Caves appear below layer 10", "## Ledger\n")), LATER);
	assert.equal(withSection.length, 1);
	assert.match(withSection[0], /the plan carries a `## Ledger` section/);
	assert.match(lintFlat(parsePlan(laterSlicePlan("Ledger: Terrain is generated from a seed")), LATER).join("\n"), /names "Terrain is generated from a seed", which is a ticketed or merged row/);
	assert.match(lintFlat(parsePlan(laterSlicePlan("Ledger: Ores are placed by depth")), LATER).join("\n"), /names "Ores are placed by depth", which is a ticketed or merged row/);
	assert.deepEqual(lintFlat(parsePlan(laterSlicePlan("Ledger: Caves appear below layer 10\nLedger: No such row")), LATER), ['ticket "Build caves": `Ledger:` names "No such row", which is no row of the base ledger']);
	assert.match(lintFlat(parsePlan(laterSlicePlan("")), LATER).join("\n"), /ticket "Build caves": no `Ledger:` line and no `Ledger: none`/);
});

test("#191 lint mode 2: an unparseable base ledger emits the ledger.sh rc-3 wording as the ONE named error — never a silent skip that lets every Ledger: line pass", () => {
	const bad = parseLedger("## Ok\n- [ ] a row\nprose has no place here\n");
	assert.equal(bad.ok, false);
	assert.deepEqual(lintFlat(parsePlan(laterSlicePlan()), { specHeadings: PRD_HEADS, ledger: { mode: "later", base: bad } }), [
		"multipi: ledger: line 3: not a section, marker, row or bullet",
	]);
});

test("#191 lint mode 2: a base ledger file that exists but holds ZERO rows names the empty state in the row error — the mode stays 'later', nothing passes silently", () => {
	const empty = parseLedger("");
	assert.ok(empty.ok, "fixture: an empty file parses with zero rows");
	const errs = lintFlat(parsePlan(laterSlicePlan()), { specHeadings: PRD_HEADS, ledger: { mode: "later", base: empty } });
	// The `Ledger: none` ticket still passes; the two named rows fail — and the errors
	// say WHY: the file is there but empty, not a mysterious "no row".
	assert.equal(errs.length, 2);
	assert.match(errs[0], /ticket "Build caves": `Ledger:` names "Caves appear below layer 10", which is no row of the base ledger/);
	assert.match(errs[0], /holds no rows/);
	assert.match(errs[1], /ticket "Stack the items": `Ledger:` names "Items stack to 64", which is no row of the base ledger/);
	assert.match(errs[1], /holds no rows/);
});

test("#191 lint mode 1: a BACKTICKED out-of-scope entry covers its PRD heading — the heading part is normalized AFTER the arrow split, and the coverage parser agrees on the same shape", () => {
	const backticked = FIRST_SLICE_PLAN.replace("## Multiplayer → out of scope: PRD §9 Future", "## `Multiplayer` → out of scope: PRD §9 Future");
	const p = parsePlan(backticked);
	assert.equal(p.ledger!.entries.find((e) => e.outOfScope)?.heading, "Multiplayer");
	assert.deepEqual(lintFlat(p, FIRST), []);
	// Parity leg: the identical backticked shape in `## Coverage` parses to the same
	// heading — the two surfaces never disagree on an entry shape the brief tolerates.
	const cov = parsePlan("## Coverage\n- `Multiplayer` → out of scope: PRD §9 Future\n");
	assert.equal(cov.coverage![0].heading, "Multiplayer");
	assert.equal(cov.coverage![0].heading, p.ledger!.entries.find((e) => e.outOfScope)!.heading);
});

test("#191 lint: a focus plan is exempt from BOTH ledger modes — the exemption keys off the focus parameter, never docs.prd", () => {
	const focusPlan = parsePlan(`${ticket("Only")}\n## Out of scope\n- none\n`);
	// docs.prd set + a ledger on the base, focus dispatch: the call site passes NO ledger
	// option and NO docsError — the lint sees a plain focus plan and it is green.
	assert.deepEqual(lintFlat(focusPlan, {}), []);
	// the contrast: the options a NON-focus first slice carries would refuse the same plan.
	const errs = lintFlat(focusPlan, { specHeadings: PRD_HEADS, ledger: { mode: "first" } }).join("\n");
	assert.match(errs, /no `## Ledger` section/);
	assert.match(errs, /no `Ledger:` line and no `Ledger: none`/);
});

test("#191 lint: an unresolvable docs path REPLACES the mode checks — one error naming the key and the variable, no ledger or coverage error alongside", () => {
	const fx = makeFixture(JSON.stringify({ ...JSON.parse(BASE_CONFIG), docs: { prd: "{{nostamp}}/PRD.md" } }));
	try {
		const cfg = loadConfig(fx.repo);
		assert.ok(cfg);
		const docs = resolveDocsPaths(cfg, {});
		assert.equal(docs.status, "error");
		if (docs.status !== "error") return;
		assert.match(docs.error, /docs\.prd: cannot resolve `\{\{nostamp\}\}`/);
		// The first-slice plan (no ## Coverage at all) lints to the resolver error ALONE:
		// the coverage and ledger checks never coexist with it.
		assert.deepEqual(lintFlat(parsePlan(FIRST_SLICE_PLAN), { specHeadings: PRD_HEADS, docsError: docs.error }), [docs.error]);
	} finally { fx.cleanup(); }
});

// ---- ticket #446: the second direction — every GAP row is claimed by a ticket ------------
//
// The lint already paired every ticket's `Ledger:` line with a real gap row of the row set.
// The reverse pairing was missing: a gap row named by NO ticket sailed through with the lint
// green — a requirement silently dropped. The check runs in BOTH ledger modes, on the mode's
// own row set: the plan's `## Ledger` section (mode "first"), the base ledger (mode "later").
// Ticketed or merged rows are exempt; a plan linted without the ledger option never sees it.

const UNCLAIMED_ROW = "Rivers carve the valleys";
const withUnclaimedRow = (text: string) => text.replace("- [ ] Items stack to 64", `- [ ] Items stack to 64\n- [ ] ${UNCLAIMED_ROW}`);

test("#446 lint mode first: a gap row of the plan's ## Ledger section that no ticket names errors, naming the row", () => {
	const errs = lintFlat(parsePlan(withUnclaimedRow(FIRST_SLICE_PLAN)), FIRST);
	assert.deepEqual(errs, [
		`ledger gap row "${UNCLAIMED_ROW}": no ticket names it — every GAP row of the plan's \`## Ledger\` section must be claimed by a ticket's \`Ledger:\` line (a row nobody claims is a requirement dropped with the lint green)`,
	]);
});

test("#446 lint mode first: a plan whose tickets claim every gap row lints clean — a row two tickets claim still counts", () => {
	assert.deepEqual(lintFlat(parsePlan(FIRST_SLICE_PLAN), FIRST), [], "the fixture claims every row");
	const twice = FIRST_SLICE_PLAN.replace("Ledger: Caves appear below layer 10", "Ledger: Caves appear below layer 10\nLedger: Items stack to 64");
	assert.deepEqual(lintFlat(parsePlan(twice), FIRST), [], "a second claim on the same row changes nothing");
});

test("#446 lint mode later: a base-ledger gap row that no ticket names errors, naming the row", () => {
	const base = parseLedger(BASE_LEDGER_TEXT.replace("- [ ] Items stack to 64", `- [ ] Items stack to 64\n- [ ] ${UNCLAIMED_ROW}`));
	const errs = lintFlat(parsePlan(laterSlicePlan()), { specHeadings: PRD_HEADS, ledger: { mode: "later", base } });
	assert.deepEqual(errs, [
		`ledger gap row "${UNCLAIMED_ROW}": no ticket names it — every GAP row of the base ledger must be claimed by a ticket's \`Ledger:\` line (a row nobody claims is a requirement dropped with the lint green)`,
	]);
});

test("#446 lint: ticketed and merged rows are not required to be claimed — in either mode", () => {
	// Mode "first": a ` — #<n>` row and an `- [x]` row of the plan's own section sit outside the check.
	const firstPlan = [
		"# Plan",
		"",
		ticket("Build auth", "Ledger: Sessions expire"),
		"## Out of scope",
		"- none",
		"",
		"## Ledger",
		"",
		"## Auth",
		"- [ ] Sessions expire",
		"- [ ] Legacy row — #12",
		"- [x] Ancient work",
		"",
	].join("\n");
	assert.deepEqual(lintFlat(parsePlan(firstPlan), { specHeadings: ["Auth"], ledger: { mode: "first" } }), []);
	// Mode "later": the base ledger's ticketed and merged rows need no claim either.
	const base = parseLedger([
		"# Progress — PRD.md",
		"<!-- multipi:ledger prd=PRD.md -->",
		"",
		"## Auth",
		"- [ ] Sessions expire",
		"- [ ] Legacy row — #7",
		"- [x] Done row — #3",
		"",
	].join("\n"));
	const laterPlan = ["# Plan", "", ticket("Build auth", "Ledger: Sessions expire"), "## Out of scope", "- none"].join("\n");
	assert.deepEqual(lintFlat(parsePlan(laterPlan), { specHeadings: ["Auth"], ledger: { mode: "later", base } }), []);
});

test("#446 lint: the claim check never runs without the ledger option — a non-ledger plan keeps its old shape", () => {
	assert.deepEqual(lintFlat(parsePlan(withUnclaimedRow(FIRST_SLICE_PLAN)), {}), []);
});

// ---- ticket #192: ONE `Ledger:` grammar on both parser sides ----------------------------
//
// This excerpt is quoted identically in the smoke suite: tests/smoke-parts/11-ledger.sh
// holds the shared-grammar excerpt of the ledger writers, and part 09's board legs read
// the same grammar: the lint's named rows and the seed's numbered rows must agree string
// for string. The regressions these guard: the two readers
// classifying the same `Ledger:` line differently (a row numbered on one side, a gap forever
// on the other), the trailing-whitespace near-miss drifting (the trim exists on one side
// only), and a refused near-miss value numbering a row the lint rejects.

const GRAMMAR_HEADS = ["World generation", "Water", "Inventory"];
const GRAMMAR_EXCERPT = [
	"# Plan — the shared Ledger: grammar excerpt",
	"",
	"## Ledger",
	"",
	"## World generation",
	"- [ ] Terrain is generated from a seed",
	"- [ ] Caves appear below layer 10",
	"- [ ] Ores are placed by depth",
	"",
	"### Water",
	"- [ ] Lakes form in low terrain",
	"",
	"## Inventory",
	"- [ ] Items stack to 64",
	"",
	ticket("Build caves", "Ledger: Caves appear below layer 10"),
	ticket("Carve lakes", "Ledger: Lakes form in low terrain\nLedger: Items stack to 64"),
	ticket("Quiet helper", "Ledger: none"),
	ticket("Stock shelves", "Ledger: No such row anywhere"),
	ticket("Polish gems", "Ledger: - [ ] Caves appear below layer 10"),
	// The trailing whitespace under the value IS the near-miss (three spaces, deliberate):
	// both readers trim it to the bare row text.
	"## Ticket: Set the weather",
	"",
	"Why: it is needed.",
	"",
	"- [ ] it works",
	"Ledger: Terrain is generated from a seed   ",
	"Depends on: none",
	"Size: S",
	"Visual: no",
	"",
	"## Out of scope",
	"- sync",
	"",
].join("\n");

test("#192 the shared grammar excerpt: the lint names exactly the rows the seed numbers, per string", () => {
	const p = parsePlan(GRAMMAR_EXCERPT);
	// Per-string named values (`Ledger: none` yields none — the seed reader emits nothing):
	assert.deepEqual(
		p.tickets.map((t) => [t.title, t.ledgerLines.filter((v) => !/^none([^a-z0-9]|$)/i.test(v))]),
		[
			["Build caves", ["Caves appear below layer 10"]],
			["Carve lakes", ["Lakes form in low terrain", "Items stack to 64"]],
			["Quiet helper", []],
			["Stock shelves", ["No such row anywhere"]],
			["Polish gems", ["- [ ] Caves appear below layer 10"]],
			["Set the weather", ["Terrain is generated from a seed"]],
		],
		"the per-string named values drifted — keep this excerpt quote-identical to tests/smoke-parts/11-ledger.sh",
	);
	// The two refused strings error and name no row; the trimmed-whitespace value is
	// accepted — the smoke leg numbers "Terrain is generated from a seed" for it. The
	// Ores row stays a gap the whole excerpt names (#446: an unclaimed gap row errors).
	assert.deepEqual(lintFlat(p, { specHeadings: GRAMMAR_HEADS, ledger: { mode: "first" } }), [
		'ticket "Stock shelves": `Ledger:` names "No such row anywhere", which is no row of the plan\'s `## Ledger` section',
		'ticket "Polish gems": `Ledger:` value "- [ ] Caves appear below layer 10" carries a checkbox — the value is the requirement text verbatim (the exact string after the `- [ ] ` prefix)',
		'ledger gap row "Ores are placed by depth": no ticket names it — every GAP row of the plan\'s `## Ledger` section must be claimed by a ticket\'s `Ledger:` line (a row nobody claims is a requirement dropped with the lint green)',
	]);
});

// ---- ticket #240: ONE backtick rule across the heading surface ----------------------------
//
// The regression these tests guard: `specHeadings` kept the backticks of a PRD heading while
// the line parsers (the coverage parser, the ledger entry reader) stripped them. A backticked
// heading therefore failed the coverage lint and ledger mode "first" under EVERY spelling of
// the plan line. The agreement is the contract: both parser sides normalise a heading by the
// same rule — surrounding backticks and a leading `#` marker are not part of the heading.

const BT_PRD = "# PRD\n\n## `Auth`\n\n- [ ] Sessions expire\n";

test("#240 coverage: a backticked PRD heading passes the coverage lint whichever spelling the coverage line uses", () => {
	const heads = specHeadings(BT_PRD);
	const plan = (cov: string) => [
		"# Plan",
		"",
		ticket("Build auth"),
		"## Out of scope",
		"- none",
		"",
		"## Coverage",
		cov,
		"",
	].join("\n");
	// The stripped spelling and the verbatim copy of the PRD heading classify alike — both
	// arrows too. At HEAD the heading side keeps its backticks and neither line matches.
	for (const line of ["- Auth → Build auth", "- `Auth` → Build auth", "- Auth -> Build auth"]) {
		assert.deepEqual(lintFlat(parsePlan(plan(line)), { specHeadings: heads }), [], `coverage line ${line}`);
	}
});

test("#240 ledger mode first: a backticked PRD heading is covered whichever spelling the entry uses, and by an out-of-scope entry under either arrow", () => {
	const heads = specHeadings(BT_PRD);
	const plan = (entry: string) => [
		"# Plan",
		"",
		ticket("Build auth", "Ledger: Sessions expire"),
		"## Out of scope",
		"- none",
		"",
		"## Ledger",
		"",
		entry,
		"- [ ] Sessions expire",
		"",
	].join("\n");
	// Verbatim copy, stripped copy, and the ### level all cover the heading. At HEAD the
	// heading side keeps its backticks and no entry spelling matches.
	for (const entry of ["## `Auth`", "## Auth", "### `Auth`"]) {
		assert.deepEqual(lintFlat(parsePlan(plan(entry)), { specHeadings: heads, ledger: { mode: "first" } }), [], `entry ${entry}`);
	}
	// The out-of-scope escape (#191's post-split rule) covers the heading under either arrow.
	for (const arrow of ["→", "->"]) {
		const oos = ["# Plan", "", ticket("Quiet helper", "Ledger: none"), "## Out of scope", "- none", "", "## Ledger", "", `## \`Auth\` ${arrow} out of scope: deferred`, ""].join("\n");
		assert.deepEqual(lintFlat(parsePlan(oos), { specHeadings: heads, ledger: { mode: "first" } }), [], `oos ${arrow}`);
	}
});

test("#240 parser agreement: specHeadings and the coverage parser return the same heading text for every near-miss shape", () => {
	// Inner backticks and a doubled surrounding run are the shapes where two different
	// stripping rules would part ways; the two exported parsers must never disagree.
	for (const raw of ["`Auth`", "`a` b`", "``Double``", "`a` b"]) {
		const spec = specHeadings(`# PRD\n\n## ${raw}\n`)[0];
		const cov = parsePlan(`## Coverage\n- ${raw} → Some ticket\n`).coverage![0].heading;
		assert.equal(spec, cov, `shape ${JSON.stringify(raw)}: specHeadings vs the coverage parser`);
	}
});

test("#240 ledger mode later: a backticked base section is no heading surface — the rows decide and the mode stays green", () => {
	const base = parseLedger(["# Progress — PRD.md", "<!-- multipi:ledger prd=PRD.md -->", "", "## `Auth`", "- [ ] Sessions expire", ""].join("\n"));
	const plan = ["# Plan", "", ticket("Build auth", "Ledger: Sessions expire"), "## Out of scope", "- none"].join("\n");
	assert.deepEqual(lintFlat(parsePlan(plan), { specHeadings: specHeadings(BT_PRD), ledger: { mode: "later", base } }), []);
});

// ---- ticket #435: the phase chain of the analyst dispatch --------------------

const chainRec = (over: Partial<PlanRecord> = {}): PlanRecord => ({
	key: "analyst-prd-md", sourceSha: "src", planPath: "/p.md", planSha: "", state: "drafted",
	round: 1, lint: [], tickets: {}, plans: {}, at: 0, ...over,
});

test("#435 nextAnalystPass routes the chain: no record runs FOUNDATION, phase foundation resumes TICKETS, a legacy or recorded record runs the whole-plan brief", () => {
	assert.equal(nextAnalystPass(null), "foundation", "a fresh source starts at the foundation pass");
	assert.equal(nextAnalystPass(chainRec()), "full", "a record WITHOUT the phase field is legacy: today's single whole-plan brief");
	assert.equal(nextAnalystPass(chainRec({ phase: "foundation" })), "tickets", "the skeleton is on disk: the chain resumes at the tickets pass");
	assert.equal(nextAnalystPass(chainRec({ phase: "tickets" })), "full", "the round is recorded: the next dispatch is the whole-plan brief");
});

test("#435 foundationComplete: the pass is done when its marker content is on disk — the titles, plus the ledger section and the design direction as configured", () => {
	const skeleton = parsePlan(["# Plan", "", "## Ticket: Alpha", "", "## Ticket: Beta", "", "## Out of scope", "- sync", ""].join("\n"));
	assert.equal(foundationComplete(skeleton, { ledger: false, design: false }), true, "the title outline alone completes a plain round");
	assert.equal(foundationComplete(parsePlan("# Plan\n"), { ledger: false, design: false }), false, "no titles: the pass left nothing");
	const withLedger = parsePlan(["# Plan", "", "## Ticket: Alpha", "", "## Out of scope", "- sync", "", "## Ledger", "", "## Auth", "- [ ] it stores", ""].join("\n"));
	assert.equal(foundationComplete(withLedger, { ledger: true, design: false }), true, "the ledger section present");
	assert.equal(foundationComplete(skeleton, { ledger: true, design: false }), false, "a first slice without the ledger section is not done");
	const withDesign = parsePlan(["# Plan", "", "## Ticket: Alpha", "", "## Out of scope", "- sync", "", "## Design direction", "the look", ""].join("\n"));
	assert.equal(foundationComplete(withDesign, { ledger: false, design: true }), true, "the design direction present");
	assert.equal(foundationComplete(skeleton, { ledger: false, design: true }), false, "a configured design direction absent is not done");
});
