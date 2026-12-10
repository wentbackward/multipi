import assert from "node:assert/strict";
import test from "node:test";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { tmpdir } from "node:os";
import { dropPlanRecord, lintPlan, nextPlanStep, outstandingPlanFindings, parsePlan, readPlanRecord, sha256, specHeadings, ticketKey, updatePlanRecord, PLAN_RECORD_FILE, type PlanRecord, type PlanStages } from "../../extension/src/plan.ts";
import { allStages, parsePlanBlock, BUILTIN_PLAN_STAGES } from "../../extension/src/config.ts";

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
	assert.equal(parsePlanBlock({ max_rounds: 0 }).maxRounds, 3, "a malformed budget reads as the default");
	const names = (plan: ReturnType<typeof parsePlanBlock>, stages: unknown[] = []) => allStages({ plan, stages } as never).map((s) => s.name);
	assert.deepEqual(names(d), BUILTIN_PLAN_STAGES.map((s) => s.name));
	assert.deepEqual(names(parsePlanBlock({ review: false })), []);
	assert.equal(names(d, [{ name: "ticket-review", role: "mine", at: "ticket", required: true }]).filter((n) => n === "ticket-review").length, 1);
});
