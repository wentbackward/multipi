import assert from "node:assert/strict";
import test from "node:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { tmpdir } from "node:os";
import { dropPlanRecord, lintPlan, nextPlanStep, noProgress, owedStreak, planOwes, outstandingPlanFindings, parsePlan, readPlanRecord, sha256, specHeadings, ticketKey, ticketOwedKey, updatePlanRecord, PLAN_RECORD_FILE, type PlanRecord, type PlanStages } from "../../extension/src/plan.ts";
import { allStages, defaultProseConfig, parsePlanBlock, proseRules, BUILTIN_PLAN_STAGES } from "../../extension/src/config.ts";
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
	assert.deepEqual(lintPlan(parsePlan(GOOD), { specHeadings: HEADS }), []);
	assert.deepEqual(lintPlan(parsePlan(`${ticket("Only")}\n## Out of scope\n- none\n`)), []);
});

test("lintPlan: each error class is reported and names the ticket or the heading", () => {
	const lint = (text: string, heads: string[] | undefined = HEADS) => lintPlan(parsePlan(text), { specHeadings: heads }).join("\n");
	assert.match(lintPlan(parsePlan("nothing")).join("\n"), /no `## Ticket:` section/);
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
	const lint = (text: string) => lintPlan(parsePlan(text), { design: true }).join("\n");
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
	assert.equal(parsePlanBlock({ max_rounds: 0 }).maxRounds, 15, "a malformed budget reads as the default");
	assert.equal(parsePlanBlock({ max_rounds: 2 }).maxRounds, 2, "an explicit value wins");
	assert.deepEqual(BUILTIN_PLAN_STAGES.map((s) => s.maxRounds), [15, 15], "the built-in plan stages share the backstop");
	const names = (plan: ReturnType<typeof parsePlanBlock>, stages: unknown[] = []) => allStages({ plan, stages } as never).map((s) => s.name);
	assert.deepEqual(names(d), BUILTIN_PLAN_STAGES.map((s) => s.name));
	assert.deepEqual(names(parsePlanBlock({ review: false })), []);
	assert.equal(names(d, [{ name: "ticket-review", role: "mine", at: "ticket", required: true }]).filter((n) => n === "ticket-review").length, 1);
});

// ---- ticket #181: format slips and the no-progress stop -----------------------

test("#181 coverage: a leading # marker (and backticks) is not part of the heading; a near-match line is shown in the error", () => {
	const plan = (cov: string) => parsePlan(["# Plan", "", ticket("Store notes"), "## Out of scope", "- x", "", "## Coverage", cov, ""].join("\n"));
	assert.deepEqual(lintPlan(plan("- ## Acceptance Criteria → Store notes"), { specHeadings: ["Acceptance Criteria"] }), []);
	assert.deepEqual(lintPlan(plan("- `### Acceptance Criteria` → Store notes"), { specHeadings: ["Acceptance Criteria"] }), []);
	assert.deepEqual(lintPlan(plan("- 3. Acceptance Criteria: → Store notes"), { specHeadings: ["Acceptance Criteria"] }), [
		'spec heading "Acceptance Criteria": the coverage section does not list it (found "3. Acceptance Criteria:" — write the heading text only, exactly as in the spec)',
	]);
	assert.deepEqual(lintPlan(plan("- Something else entirely → Store notes"), { specHeadings: ["Acceptance Criteria"] }), ['spec heading "Acceptance Criteria": the coverage section does not list it']);
});

test("#181 lint: a ticket title with , or ; fails with the rule's message", () => {
	for (const title of ["Wire the start, pause and help shell", "Store; list"]) {
		const errors = lintPlan(parsePlan(["# Plan", "", ticket(title), "## Out of scope", "- x", ""].join("\n")));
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
	assert.deepEqual(lintPlan(plan, { openIssues: new Set([190, 7]) }), [], "the number is open on the tracker");
	// 2: neither an earlier ticket of the plan nor open → the error names the number
	const errs = lintPlan(plan, { openIssues: new Set([7]) });
	assert.equal(errs.length, 1);
	assert.match(errs[0], /ticket "Slice": `Depends on` names #190/);
	// 3: the tracker was unreadable at lint time → `#n` passes structurally
	assert.deepEqual(lintPlan(plan, { openIssues: null }), [], "an unreadable tracker accepts #n structurally");
	// edges: no open set supplied, or an empty one, fails closed; a # that is not a number stays a title miss
	assert.match(lintPlan(plan).join("\n"), /names #190/, "no open set supplied fails closed");
	assert.match(lintPlan(plan, { openIssues: new Set() }).join("\n"), /names #190/, "an empty open set fails closed");
	assert.match(lintPlan(parsePlan(planText("#x1"))).join("\n"), /names "#x1", which is no earlier ticket/, "a # that is not a number stays a title miss");
	// an earlier title and an open number mix in one line, in any order
	assert.deepEqual(lintPlan(parsePlan(planText("Store notes, #190")), { openIssues: new Set([190]) }), []);
	assert.deepEqual(lintPlan(parsePlan(planText("#190; Store notes")), { openIssues: new Set([190]) }), []);
});

test("#190 lint: a `Depends on #<n>` entry naming an EARLIER ticket literally titled `#<n>` passes even when the tracker lists no such issue", () => {
	const planText = (deps: string) => ["# Plan", "", ticket("#190"), ticket("Slice", "", deps), "## Out of scope", "- x", ""].join("\n");
	// the degenerate title is still a title: an earlier plan ticket satisfies the dependency
	assert.deepEqual(lintPlan(parsePlan(planText("#190")), { openIssues: new Set([7]) }), [], "an earlier ticket titled #190 satisfies Depends on #190 — no spurious red lint");
	// the tracker state cannot turn a KNOWN earlier ticket into an error: unreadable, or omitted
	assert.deepEqual(lintPlan(parsePlan(planText("#190")), { openIssues: null }), [], "an unreadable tracker keeps the title match green");
	assert.deepEqual(lintPlan(parsePlan(planText("#190"))), [], "a title match needs no tracker read at all");
	// it mixes with other earlier titles in one line
	const mixed = ["# Plan", "", ticket("#190"), ticket("Store notes"), ticket("Slice", "", "#190; Store notes"), "## Out of scope", "- x", ""].join("\n");
	assert.deepEqual(lintPlan(parsePlan(mixed), { openIssues: new Set([7]) }), []);
	// the fix does not widen the pass: a number matching NEITHER stays an error naming the number
	const errs = lintPlan(parsePlan(planText("#191")), { openIssues: new Set([7]) });
	assert.equal(errs.length, 1);
	assert.match(errs[0], /names #191, which is neither an earlier ticket of this plan nor an open ticket/);
});

// ---- ticket #205: the plan lint's prose rule (plain-language spec 2026-12-13 §4.1) -----

// One well-formed ticket block whose Why line carries a 28-word sentence holding the
// banned "very" and "robust", plus a 7-word sentence holding "note that"; the second
// ticket is clean, so every error must name the first.
const BAD_PROSE_PLAN = [
	"# Plan",
	"",
	"## Ticket: Widget",
	"",
	"Why: the service is very robust and it will handle every request that the system receives during a single day of heavy operation without any failures at all. Note that the cache clears every night.",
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
	// the default rules fire four findings, all on the Why line, all naming Widget:
	// the long sentence, its two banned terms, then the second sentence's banned term
	const errs = lintPlan(parsePlan(BAD_PROSE_PLAN), { prose: rules });
	assert.equal(errs.length, 4);
	assert.match(errs[0], /^ticket "Widget": line 3 long-sentence: Why: the service is very robust/);
	assert.match(errs[1], /^ticket "Widget": line 3 banned-word: Why: the service is very robust.* \[hit 1\/2\]$/);
	assert.match(errs[2], /^ticket "Widget": line 3 banned-word: Why: the service is very robust.* \[hit 2\/2\]$/);
	assert.match(errs[3], /^ticket "Widget": line 3 banned-word: Note that the cache clears every night\.$/);
	assert.ok(errs.every((e) => e.startsWith('ticket "Widget"')), "the clean ticket adds no error");
	// custom rules shift the findings: a higher ceiling lifts the long sentence, and the
	// custom banned list replaces the default one — only "cache" fires, in sentence two
	const shifted = lintPlan(parsePlan(BAD_PROSE_PLAN), { prose: { ...rules, maxSentenceWords: 40, banned: ["cache"] } });
	assert.deepEqual(shifted, ['ticket "Widget": line 3 banned-word: Note that the cache clears every night.']);
	// a ceiling above every sentence and an empty banned list leave the plan green
	assert.deepEqual(lintPlan(parsePlan(BAD_PROSE_PLAN), { prose: { ...rules, maxSentenceWords: 100, banned: [] } }), []);
});

test("#205 plan lint: the prose option absent or false yields no prose error; a clean plan stays green with the rules on", () => {
	const plan = parsePlan(BAD_PROSE_PLAN);
	assert.deepEqual(lintPlan(plan), [], "the option absent: the plan lints exactly as before #205");
	assert.deepEqual(lintPlan(plan, { prose: false }), [], "prose: false is the off-switch: no prose error");
	// the off-switch does not mask the other classes either — they still fire without prose
	assert.match(lintPlan(parsePlan("## Ticket: Bare\nWhy.\n\n## Out of scope\n"), { prose: false }).join("\n"), /no acceptance criterion/);
	// and the rules do not fire spuriously on an ordinary plan
	const rules = proseRules(defaultProseConfig());
	if (rules === false) throw new Error("unreachable: the default prose block is on");
	assert.deepEqual(lintPlan(parsePlan(GOOD), { specHeadings: HEADS, prose: rules }), [], "the GOOD fixture's prose is clean under the configured rules");
});

// review-205 SHOULD FIX 1: the plan lint inherits #209's quadratic engine shape on a
// degenerate block, so the block is linted only to the shared character window, and the
// cut is an error (a silent cap would read as a clean block).
test("#205 plan lint: a ticket block past the 16 KiB window is linted to the cut, and the cut is an error", () => {
	const rules = proseRules(defaultProseConfig());
	if (rules === false) throw new Error("unreachable: the default prose block is on");
	// The filler is one-sentence paragraphs — clean under the rules. The banned "actually"
	// sits one paragraph PAST the window: the cut must hide it from the engine.
	const fillerPara = "The cache clears nightly.";
	const late = "The widget uses actually.";
	const fillerCount = Math.ceil(PROSE_LINT_CHAR_CAP / (fillerPara.length + 2)) + 5;
	const filler = Array.from({ length: fillerCount }, () => fillerPara).join("\n\n");
	const plan = parsePlan([
		"# Plan", "",
		"## Ticket: Widget", "",
		"Why: the widget is very robust.", "",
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
	// fixture sanity: the late banned word really does sit past the window
	assert.ok(plan.tickets[0].text.indexOf(late) > PROSE_LINT_CHAR_CAP, "fixture: the late banned word sits past the window");
	const errs = lintPlan(plan, { prose: rules });
	assert.ok(errs.some((e) => e.includes(`only the first ${PROSE_LINT_CHAR_CAP} characters were linted`)), `the cut is an error: ${errs.join(" | ")}`);
	assert.ok(errs.some((e) => e.includes("very robust")), "the pre-cut finding still fires");
	assert.ok(!errs.some((e) => e.includes("actually")), "the post-cut banned word is never linted");
});
