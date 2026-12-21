import assert from "node:assert/strict";
import test from "node:test";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
	branchSlug, worktreePath, portRange,
	assembleImplementerBrief, assembleReviewerBrief, assembleAnalystBrief, assembleVerifierBrief,
	parseReviewVerdict, assembleRoleBrief, contractText,
	assembleScenarioWriterBrief, parseScenarioLines, scenarioLinesForTicket, buildScenarioComment,
	resolveStyleBlock, resolveChildContext, applyChildContext,
} from "../../extension/src/brief.ts";
import { defaultProseConfig, loadConfig, resolveDocsPaths } from "../../extension/src/config.ts";
import { makeFixture, BASE_CONFIG } from "../fixtures.ts";

const REPO = "/home/u/src/proj";
const HEAVY = "/opt/multipi/scripts/heavy.sh";

test("branchSlug is deterministic and bounded", () => {
	assert.equal(branchSlug("Add Redis Caching to the Session Store"), "add-redis-caching");
	assert.equal(branchSlug("!!!  fix:   login   (401s)"), "fix-login-401s");
	assert.ok(branchSlug("a b c d e f g h i j k l m n o p q r s t u v w").length <= 24);
	assert.equal(branchSlug(""), "work");
});

test("worktreePath is the sibling of the repo root", () => {
	assert.equal(worktreePath(REPO, 7), "/home/u/src/proj-7");
});

test("portRange sits above the gate range", () => {
	const heavy = { portBase: 9100, portStep: 10, slots: 2 };
	assert.deepEqual(portRange(heavy, 0), [9121, 9130]);
	assert.deepEqual(portRange(heavy, 1), [9131, 9140]);
});

test("implementer brief carries every deterministic fact and the STATUS contract", () => {
	const brief = assembleImplementerBrief({
		ticket: 7, title: "Add thing",
		worktree: "/home/u/src/proj-7", branch: "feat/7-add-thing",
		stackOn: undefined,
		notes: "/state/notes/pr-feat_7-add-thing.md",
		fastCheck: "make fmt-check lint",
		heavy: HEAVY, remote: "origin", baseBranch: "main",
		portRange: [9121, 9130],
	});
	for (const needle of ["/home/u/src/proj-7", "feat/7-add-thing", "origin/main",
		"/state/notes/pr-feat_7-add-thing.md", "make fmt-check lint", HEAVY, "9121", "9130",
		"Refs #7", "Closes #7", "STATUS: DONE", "STATUS: BLOCKED", "docs/DECISIONS.md", "scripts/decision.sh"]) {
		assert.ok(brief.includes(needle), `brief missing: ${needle}`);
	}
});

test("implementer brief names the stack base when stacking", () => {
	const brief = assembleImplementerBrief({
		ticket: 8, title: "Stack", worktree: "/w/8", branch: "feat/8-stack",
		stackOn: "feat/7-add-thing", notes: "/n.md", fastCheck: "true", heavy: "/h",
		remote: "origin", baseBranch: "main", portRange: [9121, 9130],
	});
	assert.ok(brief.includes("origin/feat/7-add-thing"));
});

test("implementer brief notes in-progress work on resume", () => {
	const fresh = assembleImplementerBrief({
		ticket: 7, title: "New", worktree: "/w/7", branch: "feat/7-new",
		stackOn: undefined, notes: "/n.md", fastCheck: "true", heavy: "/h",
		remote: "origin", baseBranch: "main", portRange: [9121, 9130],
	});
	assert.ok(!/work in progress/i.test(fresh));
	const resumed = assembleImplementerBrief({
		ticket: 7, title: "Resume", worktree: "/w/7", branch: "feat/7-resume",
		stackOn: undefined, notes: "/n.md", fastCheck: "true", heavy: "/h",
		remote: "origin", baseBranch: "main", portRange: [9121, 9130], resumed: true,
	});
	assert.ok(/work in progress/i.test(resumed));
});
test("implementer brief carries the latest ticket comment verbatim", () => {
	const brief = assembleImplementerBrief({
		ticket: 7,
		title: "T",
		worktree: "/w",
		branch: "b",
		notes: "/n.md",
		fastCheck: "true",
		heavy: "/h",
		remote: "origin",
		baseBranch: "main",
		portRange: [9000, 9009],
		reviewNote: "MUST FIX 1. scripts/doctor.sh:54 — do the thing",
	});
	assert.ok(brief.includes("Latest ticket comment"), "section present");
	assert.ok(brief.includes("MUST FIX 1. scripts/doctor.sh:54 — do the thing"), "verbatim");
	assert.ok(brief.includes("its latest comments"), "step 2 mandates reading comments");
	const plain = assembleImplementerBrief({
		ticket: 7, title: "T", worktree: "/w", branch: "b", notes: "/n.md", fastCheck: "true",
		heavy: "/h", remote: "origin", baseBranch: "main", portRange: [9000, 9009],
	});
	assert.ok(!plain.includes("Latest ticket comment"), "no section without a comment");
});

// --- the ledger tick instruction (#193): the ledger on the base makes the brief
// carry the tick-before-final-commit rule; without it the brief says nothing.

test("implementer brief instructs the ledger tick before the final commit when the ledger rides the base (#193)", () => {
	const brief = assembleImplementerBrief({
		ticket: 7, title: "T", worktree: "/w", branch: "b", notes: "/n.md", fastCheck: "true",
		heavy: "/h", remote: "origin", baseBranch: "main", portRange: [9000, 9009],
		ledger: "docs/PROGRESS.md",
	});
	for (const needle of ["scripts/ledger.sh tick 7", "docs/PROGRESS.md", "final commit", "nothing to tick", "NORMAL"]) {
		assert.ok(brief.includes(needle), `brief missing: ${needle}`);
	}
	assert.ok(brief.includes("— #7"), "the brief names the row suffix the tick flips");
});

test("implementer brief carries no ledger instruction without ledger context (#193)", () => {
	const brief = assembleImplementerBrief({
		ticket: 7, title: "T", worktree: "/w", branch: "b", notes: "/n.md", fastCheck: "true",
		heavy: "/h", remote: "origin", baseBranch: "main", portRange: [9000, 9009],
	});
	assert.ok(!brief.includes("ledger"), "docs.prd unset or no ledger on the base: the brief stays silent");
});

// --- review mission (#172): an outstanding non-APPROVE verdict IS the mission ---

test("parseReviewVerdict takes the last VERDICT line, ignoring body quotes and usage footers", () => {
	// the real report shape: verdict, then a usage footer line after it
	assert.equal(parseReviewVerdict("MUST FIX: do the thing\n\nVERDICT: CHANGES REQUIRED\n\n[usage: tokens 1/2]\n"), "CHANGES REQUIRED");
	// a mid-body quote never wins over the terminal verdict
	assert.equal(parseReviewVerdict("as agreed, VERDICT: CHANGES REQUIRED would block\n\nVERDICT: APPROVE\n"), "APPROVE");
	// the contract vocabulary, spelled exactly
	assert.equal(parseReviewVerdict("VERDICT: CHANGES\n"), "CHANGES");
	// no parsable verdict (absent, unknown or truncated report) → null: the review stays outstanding
	assert.equal(parseReviewVerdict("the review died halfway\n"), null);
	assert.equal(parseReviewVerdict(""), null);
	assert.equal(parseReviewVerdict("VERDICT: LGTM\n"), null);
});

test("implementer brief states the outstanding review verdict and the report path", () => {
	const brief = assembleImplementerBrief({
		ticket: 7, title: "Fix round", worktree: "/w/7", branch: "feat/7-fix",
		notes: "/n.md", fastCheck: "true", heavy: "/h", remote: "origin", baseBranch: "main",
		portRange: [9000, 9009],
		outstandingReview: { verdict: "CHANGES REQUIRED", path: "/state/reports/review-7.md" },
	});
	assert.ok(brief.includes("IS the mission"), "the mission-precedence block is present");
	assert.ok(brief.includes("CHANGES REQUIRED"), "the verdict is stated");
	assert.ok(brief.includes("/state/reports/review-7.md"), "the review report path rides the brief");
	assert.ok(/do not re-verify|FAILED/i.test(brief), "re-verification-only rounds are refused");
	assert.ok(brief.includes("Findings addressed"), "the fix-round report owes a findings-citation section");
});

test("implementer brief flags an unparsable review report as outstanding with its path", () => {
	const brief = assembleImplementerBrief({
		ticket: 7, title: "Fix round", worktree: "/w/7", branch: "feat/7-fix",
		notes: "/n.md", fastCheck: "true", heavy: "/h", remote: "origin", baseBranch: "main",
		portRange: [9000, 9009],
		outstandingReview: { verdict: null, path: "/state/reports/review-7.md" },
	});
	assert.ok(brief.includes("IS the mission"), "the mission-precedence block is present");
	assert.ok(brief.includes("/state/reports/review-7.md"), "the report path rides the brief");
});

test("implementer brief carries no review-mission block on APPROVE or on a fresh ticket", () => {
	const fresh = assembleImplementerBrief({
		ticket: 7, title: "New", worktree: "/w/7", branch: "feat/7-new",
		notes: "/n.md", fastCheck: "true", heavy: "/h", remote: "origin", baseBranch: "main",
		portRange: [9000, 9009],
	});
	assert.ok(!fresh.includes("IS the mission"), "fresh ticket: no mission block");
	const approved = assembleImplementerBrief({
		ticket: 7, title: "Approved", worktree: "/w/7", branch: "feat/7-app",
		notes: "/n.md", fastCheck: "true", heavy: "/h", remote: "origin", baseBranch: "main",
		portRange: [9000, 9009],
		outstandingReview: { verdict: "APPROVE", path: "/state/reports/review-7.md" },
	});
	assert.ok(!approved.includes("IS the mission"), "an APPROVE verdict is not an outstanding review");
	assert.ok(!approved.includes("/state/reports/review-7.md"), "no report path leaks into an APPROVE brief");
});


test("reviewer brief carries branch, base, verdict contract, tree-clean rule, safety note", () => {
	const brief = assembleReviewerBrief({
		branch: "feat/7-x", baseBranch: "main", remote: "origin", worktree: "/w/7", ticket: 7,
		fastCheck: "make lint", safetyNote: "touches money",
	});
	for (const needle of ["feat/7-x", "origin/main", "/w/7", "VERDICT: APPROVE", "VERDICT: CHANGES REQUIRED", "money", "git status --porcelain"]) {
		assert.ok(brief.includes(needle), `reviewer brief missing: ${needle}`);
	}
});

test("reviewer brief omits the safety note when not provided", () => {
	const brief = assembleReviewerBrief({
		branch: "b", baseBranch: "main", remote: "origin", worktree: "/w", ticket: 1, fastCheck: "true",
	});
	assert.ok(!/deeper safety checklist/i.test(brief));
});

test("verifier brief embeds the task and worktree", () => {
	const brief = assembleVerifierBrief({ task: "Audit the backfill of 2026-09 outputs", worktree: "/repo" });
	assert.ok(brief.includes("Audit the backfill of 2026-09 outputs"));
	assert.ok(brief.includes("/repo"));
});

test("analyst brief: spec mode carries spec, repo, plan path and the plan contract", () => {
	const brief = assembleAnalystBrief({ spec: "docs/prd.md", repoRoot: "/repo", planPath: "/h/multipi/proj/notes/tickets-prd.md" });
	assert.ok(brief.includes("`docs/prd.md`"), "spec path carried");
	assert.ok(brief.includes("relative to /repo"), "repo root context");
	assert.ok(brief.includes("/h/multipi/proj/notes/tickets-prd.md"), "plan path");
	assert.ok(brief.includes("## Ticket: <imperative title"), "plan format");
	assert.ok(brief.includes("Out of scope"), "out-of-scope deliverable");
	assert.ok(brief.includes("gh issue list"), "dedupes against open tickets");
	assert.ok(brief.includes("STATUS: DONE"), "report contract");
});

// ---- ticket #434: stream the plan write, drop the full-plan report clone ------
//
// The analyst is the loop's only unbounded single-shot unit. Two giant single-turn outputs
// made it worse: one whole plan in a single heredoc, and the FULL plan repeated at the end of
// the report. Nothing consumes the report clone (every reader opens the plan FILE). These tests
// pin the two replacements: incremental authoring of the file, and a BOUNDED report summary.

/** The text of a round block: from its heading to the "Before planning:" line that follows. */
function roundSection(brief: string, head: string): string {
	const a = brief.indexOf(head);
	assert.ok(a >= 0, `the brief carries "${head}"`);
	const b = brief.indexOf("Before planning:", a);
	assert.ok(b > a, `the "${head}" block ends at "Before planning:"`);
	return brief.slice(a, b);
}

test("analyst brief: the plan is authored incrementally and the report is a bounded summary, never the plan text (#434)", () => {
	const brief = assembleAnalystBrief({ spec: "docs/prd.md", repoRoot: "/repo", planPath: "/h/notes/tickets-prd.md" });
	// the full-plan report clone is gone: no directive repeats the plan into the report
	// review-434.2: the pin is the EXACT clone directive ("repeat the FULL plan"), not any
	// "FULL plan" mention — a benign future mention must not redden this test.
	assert.ok(!/repeat the FULL plan/i.test(brief), "no full-plan report clone directive (the exact #434 wording)");
	assert.ok(!/at the end of your report/i.test(brief), "no report-clone trailer");
	// incremental authoring is mandated: successive appends, never one giant heredoc
	assert.ok(/INCREMENTALLY/i.test(brief), "incremental authoring is mandated");
	assert.ok(/successive bash appends/i.test(brief), "the file is built with successive appends");
	assert.ok(/Never one giant heredoc/i.test(brief), "one giant heredoc is refused");
	assert.ok(/verify each append landed/i.test(brief), "each append is verified before the next");
	// the report is bounded: one assertion that it asks for a summary (what/where/open
	// questions), not the plan text.
	const boundedSummary = /SHORT summary/i.test(brief) && /what you wrote and where/i.test(brief)
		&& /deviations/i.test(brief) && /open questions/i.test(brief);
	assert.ok(boundedSummary, "the report is a bounded summary: what/where, deviations, open questions");
	assert.ok(/Never paste the plan text/i.test(brief), "the report must not carry the plan text");
});

test("analyst brief: focus mode embeds the operator feedback verbatim", () => {
	const brief = assembleAnalystBrief({ focus: "the alert email arrived TWICE", repoRoot: "/repo", planPath: "/p.md" });
	assert.ok(brief.includes("the alert email arrived TWICE"), "feedback verbatim");
	assert.ok(!brief.includes("## Ticket: <imperative title") === false, "still has the plan format");
});

// ---- ticket #416: the wording-fix mission and the prose findings in a round brief -------

const WORDING_FINDINGS = ['ticket "Widget": line 3 long-sentence: Why: the service is very robust and it will handle every request'];

test("analyst brief: the wording-fix mission quotes the findings and keeps everything else byte-stable", () => {
	const brief = assembleAnalystBrief({ spec: "docs/prd.md", repoRoot: "/repo", planPath: "/p/plan.md", wordingFix: { round: 2, maxRounds: 15, findings: WORDING_FINDINGS } });
	assert.ok(brief.includes("## Wording fix (round 2/15)"), "the round marker rides the mission");
	for (const f of WORDING_FINDINGS) assert.ok(brief.includes(f), "the finding is quoted verbatim");
	assert.ok(brief.includes("/p/plan.md"), "the plan path");
	assert.ok(/byte-for-byte/.test(brief), "the byte-stability instruction");
	assert.ok(!brief.includes("## Plan round"), "a wording fix is not a full round");
	// #434, narrowed by review-434.2: the pin is the exact clone directive.
	assert.ok(!/repeat the FULL plan/i.test(brief), "no full-plan report clone directive");
	// #435 (review-434.1): the round block directs surgical edits and spells out the rebuild idiom.
	const section = roundSection(brief, "## Wording fix");
	assert.ok(/IN PLACE/.test(section) && /never re-emit/i.test(section), "the named units are edited in place, the file is not re-emitted");
	assert.ok(section.includes("(`>`)"), "the rebuild idiom: the first section overwrites");
	assert.ok(section.includes("(`>>`)"), "the rebuild idiom: the remainder appends");
	assert.ok(!/INCREMENTALLY|successive bash appends/i.test(section), "the ambiguous incremental-append directive is gone from the round block");
});

test("analyst brief: a full round carries the prose findings beside the lint errors; no prose, no block", () => {
	const withProse = assembleAnalystBrief({ spec: "docs/prd.md", repoRoot: "/repo", planPath: "/p/plan.md", round: { round: 2, maxRounds: 15, lint: ["the plan lint is red"], reports: [], prose: WORDING_FINDINGS } });
	assert.ok(withProse.includes("## Plan round 2/15"), "the round marker");
	assert.ok(withProse.includes(WORDING_FINDINGS[0]), "the prose finding rides the brief");
	assert.ok(/never invalidates/i.test(withProse), "the brief states a prose finding cannot kill the round");
	const without = assembleAnalystBrief({ spec: "docs/prd.md", repoRoot: "/repo", planPath: "/p/plan.md", round: { round: 2, maxRounds: 15, lint: [], reports: [] } });
	assert.ok(!without.includes("long-sentence"), "no prose block without findings");
	// #434, narrowed by review-434.2: the pin is the exact clone directive.
	assert.ok(!/repeat the FULL plan/i.test(withProse), "no full-plan report clone directive");
	// #435 (review-434.1): the round block directs surgical edits and spells out the rebuild idiom.
	const section = roundSection(withProse, "## Plan round");
	assert.ok(/IN PLACE/.test(section) && /never re-emit/i.test(section), "the named units are edited in place, the file is not re-emitted");
	assert.ok(section.includes("(`>`)"), "the rebuild idiom: the first section overwrites");
	assert.ok(section.includes("(`>>`)"), "the rebuild idiom: the remainder appends");
	assert.ok(!/INCREMENTALLY|successive bash appends/i.test(section), "the ambiguous incremental-append directive is gone from the round block");
});

// ---- ticket #435: the two-pass round (foundation → tickets) ------------------
//
// The analyst's one unit was the whole artifact; #435 phases the first round into two
// bounded passes. These tests pin the two pass briefs: the foundation pass carries the
// skeleton material and FORBIDS bodies; the tickets pass appends bodies and guards the
// foundation. The legacy/fix-round brief keeps today's shape (pinned above, and in tools.test).

const PASS_INPUT = { spec: "docs/prd.md", repoRoot: "/repo", planPath: "/p/plan.md" } as const;

test("analyst brief: the FOUNDATION pass carries the ledger/design/title-outline directives and forbids ticket bodies (#435)", () => {
	const brief = assembleAnalystBrief({ ...PASS_INPUT, pass: "foundation", ledger: { path: "/repo/docs/PROGRESS.md", mode: "first" }, designDirection: "/repo/docs/design.md" });
	assert.ok(brief.includes("this is the FOUNDATION pass"), "the pass is announced");
	// the skeleton material rides, verbatim from the shared blocks
	assert.ok(brief.includes("/repo/docs/PROGRESS.md"), "the ledger path");
	assert.ok(brief.includes("FIRST slice"), "the first-slice rule rides verbatim");
	assert.ok(brief.includes("One entry per PRD heading"), "the ## Ledger section format");
	assert.ok(brief.includes("/repo/docs/design.md"), "the design direction path");
	assert.ok(brief.includes("Design foundation"), "the design rules");
	// the title outline, in dependency order — and bodies are forbidden
	assert.ok(brief.includes("every ticket TITLE, in dependency order"), "the title-outline directive");
	assert.ok(/NO ticket bodies in this pass/.test(brief), "bodies are forbidden");
	assert.ok(!brief.includes("Why: <one or two sentences"), "the body format is not stated");
	assert.ok(!brief.includes("## Plan round") && !brief.includes("## Wording fix"), "a pass carries no round mission");
	// the skeleton is authored incrementally, as in the whole-plan brief (#434 idiom)
	assert.ok(/INCREMENTALLY/i.test(brief) && /verify each append landed/i.test(brief), "the skeleton is authored incrementally");
});

test("analyst brief: a focus FOUNDATION pass carries no ledger material (#435 — the #191 exemption holds on the new surface)", () => {
	const brief = assembleAnalystBrief({ focus: "the caves never appear", repoRoot: "/repo", planPath: "/p.md", pass: "foundation" });
	assert.ok(!/ledger/i.test(brief), "no ledger sentence on a focus foundation pass");
	assert.ok(brief.includes("every ticket TITLE, in dependency order"), "the title-outline directive stands");
	assert.ok(/NO ticket bodies in this pass/.test(brief), "bodies are forbidden");
});

test("analyst brief: the TICKETS pass appends the bodies under the existing headings and forbids rewriting the foundation (#435)", () => {
	const brief = assembleAnalystBrief({ ...PASS_INPUT, pass: "tickets", ledger: { path: "/repo/docs/PROGRESS.md", mode: "first" } });
	assert.ok(brief.includes("this is the TICKETS pass"), "the pass is announced");
	assert.ok(brief.includes("/p/plan.md"), "the plan path (the skeleton is on disk there)");
	assert.ok(/Do NOT rewrite the foundation/.test(brief), "the foundation is guarded");
	assert.ok(/byte-for-byte/.test(brief), "the foundation sections stay byte-for-byte");
	assert.ok(/except where\s+a finding or a lint error names them/.test(brief), "the only exception: a finding or lint error that names them");
	// the body format is stated — the bodies are this pass's deliverable
	assert.ok(brief.includes("Why: <one or two sentences"), "the body format rides");
	assert.ok(brief.includes("Acceptance criteria:"), "the criteria format rides");
	assert.ok(brief.includes("one `Ledger:` line per named row"), "the Ledger: grammar rides");
	assert.ok(/incrementally: one ticket at a time/.test(brief), "the bodies are inserted one ticket at a time");
	assert.ok(!brief.includes("## Coverage"), "the coverage map is on disk — the tickets pass does not restate it");
});

// ---- ticket #442: the canonical vertical-slice definition ---------------------------------
//
// The rubric's vertical-slice concept carried THREE divergent renderings, the bare one
// ("not a horizontal layer") ambiguous enough to spin review rounds. The operator approved
// ONE canonical text, STE-split, for word-for-word use at every rendering site. The brief's
// rules block is the surface the analyst reads in every brief; this test pins the canonical
// text there (whitespace-normalized — the brief wraps the rule across lines, the words are
// the contract) and refuses the old "horizontal layer" rendering.

const CANONICAL_VERTICAL_SLICE =
	"Each ticket delivers ONE capability. It ends in a demonstrable state: a person can see or use it, or a committed test proves the capability works end-to-end. It is not a scaffold pass.";

test("analyst brief: the rules block carries the canonical vertical-slice definition, never the \"horizontal layer\" wording (#442)", () => {
	const variants: ReadonlyArray<[string, string]> = [
		["whole-plan", assembleAnalystBrief({ ...PASS_INPUT })],
		["foundation", assembleAnalystBrief({ ...PASS_INPUT, pass: "foundation" })],
	];
	for (const [name, brief] of variants) {
		assert.ok(
			brief.replace(/\s+/g, " ").includes(CANONICAL_VERTICAL_SLICE),
			`${name} brief carries the canonical vertical-slice text word-for-word`,
		);
		assert.ok(!/horizontal layer/i.test(brief), `${name} brief keeps no "horizontal layer" rendering`);
	}
});

// ---- ticket #191: the ledger slice in the analyst brief (spec 2026-12-12 §4) ------------
//
// The call site hands the brief the resolved ledger path and the DETECTED slice mode; the
// brief states exactly ONE slice rule and never the other's text. The regressions these
// tests guard: the wrong slice rule leaking into a brief, the section format demanded of a
// later slice (its plan must not carry the section), the grammar missing from a slice (the
// lint refuses every ticket without it), ledger material surviving into a focus dispatch or
// an unresolved config (the lint and the gate own the fail-and-name surfaces, spec §1).
// Ticket #440 inverted the cap pins: the briefs carry NO ticket-count ceiling; the #191
// mode-isolation and format pins still hold.

const LEDGER_BRIEF_INPUT = { repoRoot: "/repo", planPath: "/p.md", spec: "docs/PRD.md" } as const;

test("analyst brief: the first-slice mode states ONLY the first-slice rule, with the ## Ledger section format and the Ledger: grammar", () => {
	const brief = assembleAnalystBrief({ ...LEDGER_BRIEF_INPUT, ledger: { path: "/repo/docs/PROGRESS.md", mode: "first" } });
	assert.ok(brief.includes("FIRST slice"), "the first-slice rule");
	assert.ok(!brief.includes("LATER slice"), "the later-slice rule never appears");
	assert.ok(brief.includes("/repo/docs/PROGRESS.md"), "the resolved ledger path");
	assert.ok(brief.includes("One entry per PRD heading"), "the ## Ledger section format");
	assert.ok(brief.includes("out of scope: <reason>"), "the excluded-heading form");
	assert.ok(brief.includes("one `Ledger:` line per named row"), "the Ledger: grammar");
	assert.ok(brief.includes("Ledger: none"), "the exception form");
	assert.ok(!/at most \d+ tickets/i.test(brief), "no ticket-count ceiling — the slice cap is removed (#440)");
	assert.ok(!/slice cap/i.test(brief), "the cap language is gone (#440)");
	assert.ok(brief.includes("the ones with no unmet dependency first"), "the dependency-order guidance survives the cap removal (#440)");
	assert.ok(!/coverage/i.test(brief), "the coverage rule stepped aside for the ledger");
});

test("analyst brief: the later-slice mode states ONLY the later-slice rule, with the grammar but no section format", () => {
	const brief = assembleAnalystBrief({ ...LEDGER_BRIEF_INPUT, ledger: { path: "/repo/docs/PROGRESS.md", mode: "next" } });
	assert.ok(brief.includes("LATER slice"), "the later-slice rule");
	assert.ok(!brief.includes("FIRST slice"), "the first-slice rule never appears");
	assert.ok(brief.includes("/repo/docs/PROGRESS.md"), "the resolved ledger path");
	assert.ok(!brief.includes("One entry per PRD heading"), "a later slice must not carry the section");
	assert.ok(!brief.includes("out of scope: <reason>"), "no section format at all");
	assert.ok(brief.includes("one `Ledger:` line per named row"), "the grammar is required on every slice");
	assert.ok(!/at most \d+ tickets/i.test(brief), "no ticket-count ceiling — the slice cap is removed (#440)");
	assert.ok(!/slice cap/i.test(brief), "the cap language is gone (#440)");
	assert.ok(brief.includes("Take the NEXT gap rows"), "the next-gap-rows rule survives the cap removal (#440)");
});

test("analyst brief: a focus dispatch carries no ledger material — no sentence, no slice rule, no format block", () => {
	// The exemption keys off the dispatch's focus input, never off docs.prd: the call site
	// passes NO ledger input for a focus dispatch even with docs.prd set and a ledger on
	// the base, so the renderer below sees nothing to state.
	const brief = assembleAnalystBrief({ focus: "the caves never appear", repoRoot: "/repo", planPath: "/p.md" });
	assert.ok(!/ledger/i.test(brief), "no ledger sentence, slice rule or format block");
});

test("analyst brief: unresolvable docs paths render the rest of the brief with the ledger material absent", () => {
	const fx = makeFixture(JSON.stringify({ ...JSON.parse(BASE_CONFIG), docs: { prd: "{{nostamp}}/PRD.md" } }));
	try {
		const cfg = loadConfig(fx.repo);
		assert.ok(cfg);
		const docs = resolveDocsPaths(cfg, {});
		assert.ok(docs.status === "error", "fixture: the placeholder has no value");
		// What the call site computes for this config (tools.ts docsLedger): an error → no
		// surface → the whole ledger material omitted. No placeholder text leaks, nothing
		// thrown blocks the dispatch.
		const brief = assembleAnalystBrief({ ...LEDGER_BRIEF_INPUT, ledger: undefined });
		assert.ok(!/ledger/i.test(brief), "the ledger material is absent");
		assert.ok(!brief.includes("nostamp"), "no placeholder text leaks");
		assert.ok(brief.includes("`docs/PRD.md`"), "the rest of the brief renders");
	} finally { fx.cleanup(); }
});

// --- scenario-writer (dark-factory spec §4) ---------------------------------

test("scenario-writer brief carries the ticket, its criteria, the cited spec and the store dir", () => {
	const brief = assembleScenarioWriterBrief({
		ticket: 11, title: "Cache hit skips recompute",
		body: [
			"## Why", "Spec §4 — a ticket is judged by its holdout scenarios.", "",
			"Reads docs/superpowers/specs/2026-11-01-multipi-dark-factory.md §4.", "",
			"## Acceptance criteria", "- [ ] CRITERION-CACHE-HIT is met", "- [ ] CRITERION-CACHE-MISS is met",
		].join("\n"),
		storeDir: "/state/proj/scenarios", repoRoot: "/home/u/src/proj",
	});
	for (const needle of [
		"#11", "Cache hit skips recompute",
		"CRITERION-CACHE-HIT", "CRITERION-CACHE-MISS",                  // the acceptance criteria
		"docs/superpowers/specs/2026-11-01-multipi-dark-factory.md §4", // the cited spec section
		"/state/proj/scenarios",                                       // the store dir
		"/home/u/src/proj",                                            // runs at the repo root
		"t11-",                                                        // the id convention for THIS ticket
	]) assert.ok(brief.includes(needle), `brief missing: ${needle}`);
});

test("scenario-writer brief mandates: store-only writes, never the code, BLOCKED when the store is inside the repo, titles-only report contract", () => {
	const brief = assembleScenarioWriterBrief({
		ticket: 7, title: "Close position", body: "body", storeDir: "/s", repoRoot: "/r",
	});
	assert.match(brief, /only inside the store/i, "writes only inside the store");
	assert.match(brief, /never read the code/i, "never reads the code");
	assert.match(brief, /required: true/, "required: true for core behaviour");
	assert.match(brief, /t<ticket>-<slug>/, "id convention");
	assert.match(brief, /store lies inside the repository/i, "the BLOCKED condition");
	assert.match(brief, /^STATUS: DONE$/m, "report: STATUS: DONE");
	assert.match(brief, /^STATUS: BLOCKED/m, "report: STATUS: BLOCKED");
	assert.match(brief, /required\|scored, new\|changed/, "report: one line per scenario");
	assert.match(brief, /TITLES ONLY/i, "the issue list carries titles, never the scenario text");
});

test("parseScenarioLines extracts id/title/kind/state and drops everything after the flag parens", () => {
	const report = [
		"Wrote the scenarios.",
		"",
		"t1-cache-hit — Cache hit returns the stored value (required, new) — SECRET-BODY-ALPHA must not leak",
		"t1-cache-miss — A miss recomputes once (scored, changed) SECRET-BODY-BETA must not leak",
		"",
		"Some prose line with an em dash — nothing to parse.",
		"x1-nope — not a ticket-prefixed id (required, new)",
		"t1-malformed — line without the flag parens",
		"STATUS: DONE",
	].join("\n");
	const lines = parseScenarioLines(report);
	assert.deepEqual(lines, [
		{ id: "t1-cache-hit", title: "Cache hit returns the stored value", kind: "required", state: "new" },
		{ id: "t1-cache-miss", title: "A miss recomputes once", kind: "scored", state: "changed" },
	]);
});

test("parseScenarioLines ignores empty input and duplicates (first occurrence wins)", () => {
	assert.deepEqual(parseScenarioLines(""), []);
	assert.deepEqual(parseScenarioLines("\n  \n\n"), []);
	const dup = "t2-a — Alpha (required, new)\nt2-a — Alpha (scored, changed)\n";
	assert.deepEqual(parseScenarioLines(dup), [{ id: "t2-a", title: "Alpha", kind: "required", state: "new" }]);
});

test("buildScenarioComment is titles only: id, title, required, new/changed — and nothing else", () => {
	const comment = buildScenarioComment(1, [
		{ id: "t1-cache-hit", title: "Cache hit returns the stored value", kind: "required", state: "new" },
		{ id: "t1-cache-miss", title: "A miss recomputes once", kind: "scored", state: "changed" },
	]);
	for (const needle of ["#1", "t1-cache-hit", "Cache hit returns the stored value", "required", "new", "t1-cache-miss", "scored", "changed"])
		assert.ok(comment.includes(needle), `comment missing: ${needle}`);
	assert.ok(!comment.includes("SECRET"), "no body text in the comment");
});

test("scenarioLinesForTicket keeps only the t<ticket>- rows (foreign ids and longer prefixes excluded)", () => {
	const mine = { id: "t7-mine", title: "Mine", kind: "required" as const, state: "new" as const };
	const lines = [
		mine,
		{ id: "t8-theirs", title: "Theirs", kind: "scored" as const, state: "changed" as const },
		{ id: "t71-prefix-decoy", title: "Decoy", kind: "required" as const, state: "new" as const },
	];
	assert.deepEqual(scenarioLinesForTicket(7, lines), [mine]);
	assert.deepEqual(scenarioLinesForTicket(8, lines), [{ id: "t8-theirs", title: "Theirs", kind: "scored", state: "changed" }]);
});

test("buildScenarioComment drops foreign ids — a writer reporting the wrong ticket cannot pollute the review list", () => {
	const comment = buildScenarioComment(7, [
		{ id: "t7-mine", title: "Mine", kind: "required", state: "new" },
		{ id: "t8-theirs", title: "Theirs", kind: "scored", state: "changed" },
	]);
	assert.ok(comment.includes("t7-mine"), "own ticket's line stays");
	assert.ok(!comment.includes("t8-theirs") && !comment.includes("Theirs"), "foreign line dropped");
});

// --- the first wall (spec §3): briefs never name the store ------------------

// Realistic layout: the state dir holds worktrees/ and notes/ (which the briefs name)
// plus a sibling scenarios/ dir that stands in for the store. The assemblers take
// no config argument, so the store path enters as a counter-example only — it must
// appear in NO input field and in NO output.
const STATE = "/state/proj";
const STORE_PATH = `${STATE}/scenarios`;

function assertNoStore(brief: string, label: string): void {
	assert.ok(!/scenario store/i.test(brief), `${label} brief names the store`);
	assert.ok(!brief.includes(STORE_PATH), `${label} brief names the store path`);
}

test("implementer brief never names the scenario store or its path", () => {
	const brief = assembleImplementerBrief({
		ticket: 9, title: "Guard role children",
		worktree: `${STATE}/worktrees/proj/issue-9`, branch: "feat/9-guard-role-children",
		notes: `${STATE}/notes/pr-feat_9-guard-role-children.md`,
		fastCheck: "npx tsc --noEmit", heavy: "/opt/multipi/scripts/heavy.sh",
		remote: "origin", baseBranch: "main", portRange: [8621, 8630],
		reviewNote: "dependency is stacked on an unmerged branch",
	});
	assert.ok(brief.includes(`${STATE}/worktrees/proj/issue-9`), "worktree still named");
	assertNoStore(brief, "implementer");
});

test("reviewer brief never names the scenario store or its path", () => {
	const brief = assembleReviewerBrief({
		branch: "feat/9-x", baseBranch: "main", remote: "origin",
		worktree: `${STATE}/worktrees/proj/issue-9`, ticket: 9, fastCheck: "npx tsc --noEmit",
	});
	assert.ok(brief.includes(`${STATE}/worktrees/proj/issue-9`), "worktree still named");
	assertNoStore(brief, "reviewer");
});

test("verifier brief never names the scenario store or its path", () => {
	const brief = assembleVerifierBrief({ task: "Audit the merged output of ticket 9", worktree: `${STATE}/worktrees/proj/issue-9` });
	assert.ok(brief.includes(`${STATE}/worktrees/proj/issue-9`), "worktree still named");
	assertNoStore(brief, "verifier");
});

// --- generic role brief (spec 2026-12-09 §1.4) ----------------------------------

test("role brief carries the ticket, grounds, task, and the status contract verbatim", () => {
	const b = assembleRoleBrief({
		role: "doc-auditor", contract: "status", cwd: REPO, baseBranch: "main",
		ticket: { number: 7, title: "Audit the docs", body: "- [ ] every page builds" },
		branch: "feat/7-audit", task: "Check the README.", spec: "docs/spec.md", focus: "the install section",
	});
	assert.match(b, /You are the doc-auditor role/);
	assert.ok(b.includes(`Work at ${REPO}.`));
	assert.ok(b.includes("## Ticket #7: Audit the docs\n- [ ] every page builds"));
	assert.ok(b.includes("- Branch: feat/7-audit") && b.includes("- Base branch: main") && b.includes("- Spec: docs/spec.md"));
	assert.ok(b.includes("## Assignment\nCheck the README.") && b.includes("## Focus\nthe install section"));
	assert.ok(b.trimEnd().endsWith("STATUS: DONE\nSTATUS: BLOCKED — <one-line reason>"));
	assert.ok(!b.includes("## Text mode") && !b.includes("## Stage inputs") && !b.includes("## Rubric"));
});

test("role brief states the verdict and the score contracts verbatim", () => {
	assert.ok(contractText("verdict").endsWith("VERDICT: APPROVE\nVERDICT: CHANGES REQUIRED"));
	const b = assembleRoleBrief({ role: "design-reviewer", contract: "score", cwd: REPO, baseBranch: "main", rubric: ["contrast", "spacing"] });
	assert.ok(b.includes("## Rubric\n- contrast\n- spacing"));
	assert.ok(b.includes('{"scores":{"contrast":<0..1>,"spacing":<0..1>},"findings":['), b);
	assert.match(b, /the tool decides the result/);
});

test("role brief lists the stage inputs; text mode says so and drops the needs-image items from the rubric", () => {
	const b = assembleRoleBrief({
		role: "design-reviewer", contract: "score", cwd: REPO, baseBranch: "main",
		rubric: ["contrast", "polish"], needsImage: ["polish"], textMode: true,
		stageOut: "/logs/stage-design-7", stageFiles: ["home.png", "checks.txt"],
	});
	assert.ok(b.includes("## Stage inputs\nDirectory: /logs/stage-design-7\n- home.png\n- checks.txt"));
	assert.ok(b.includes("## Text mode\nYou cannot see images."));
	assert.ok(b.includes("NOT scored in this run: polish."));
	assert.ok(b.includes("## Rubric\n- contrast\n\n"), "the skipped item is not in the rubric");
	assert.ok(b.includes('{"scores":{"contrast":<0..1>}'));
	const seeing = assembleRoleBrief({ role: "design-reviewer", contract: "score", cwd: REPO, baseBranch: "main", rubric: ["contrast", "polish"], needsImage: ["polish"] });
	assert.ok(seeing.includes("- polish") && !seeing.includes("## Text mode"));
});

// ---- the plain-language style block (spec 2026-12-13 §5, ticket #207) ------

const STYLE = "# Plain-language style (STE-lite)\n1. Keep a sentence short.";

/** The minimal input of each brief assembler, with the given resolved style block. */
function everyBrief(style: string | undefined): Record<string, string> {
	return {
		implementer: assembleImplementerBrief({
			ticket: 7, title: "Add thing", worktree: "/w/7", branch: "feat/7-add-thing",
			notes: "/n.md", fastCheck: "true", heavy: "/h", remote: "origin", baseBranch: "main",
			portRange: [9121, 9130], style,
		}),
		reviewer: assembleReviewerBrief({
			branch: "feat/7-add-thing", baseBranch: "main", remote: "origin",
			worktree: "/w/7", ticket: 7, fastCheck: "true", style,
		}),
		verifier: assembleVerifierBrief({ task: "audit the logs", worktree: REPO, style }),
		analyst: assembleAnalystBrief({ focus: "make the install section plain", repoRoot: REPO, planPath: "/p/plan.md", style }),
		"scenario-writer": assembleScenarioWriterBrief({
			ticket: 7, title: "Add thing", body: "- [ ] it works", storeDir: "/store", repoRoot: REPO, style,
		}),
		role: assembleRoleBrief({ role: "doc-auditor", contract: "status", cwd: REPO, baseBranch: "main", style }),
	};
}

test("every brief assembler embeds the resolved style block", () => {
	for (const [name, brief] of Object.entries(everyBrief(STYLE))) {
		assert.ok(brief.includes(STYLE), `${name} brief is missing the resolved style block`);
	}
});

test("no style block leaves every brief free of it — and of an undefined trace", () => {
	for (const [name, brief] of Object.entries(everyBrief(undefined))) {
		assert.ok(!brief.includes("Plain-language style"), `${name} brief shows an empty style block`);
		assert.ok(!brief.includes("undefined"), `${name} brief leaks undefined where the style block would sit`);
	}
});

/** A temp repo root holding templates/style.md with `content` (null = no template file). */
function tmpRootWithTemplate(content: string | null): string {
	const root = mkdtempSync(path.join(os.tmpdir(), "multipi-style-"));
	if (content !== null) {
		mkdirSync(path.join(root, "templates"), { recursive: true });
		writeFileSync(path.join(root, "templates", "style.md"), content);
	}
	return root;
}

test("the resolved block names the role's report budget; an unnamed role gets no budget line", () => {
	const root = tmpRootWithTemplate("# Plain-language style\n\n1. Keep sentences short.\n");
	const block = (role: string): string | undefined => resolveStyleBlock(root, defaultProseConfig(), role);
	assert.ok(block("implementer")?.includes("400 words"), block("implementer"));
	assert.ok(block("code-reviewer")?.includes("600 words"));
	assert.ok(block("verifier")?.includes("600 words"));
	assert.ok(block("analyst")?.includes("800 words"));
	assert.ok(!block("scenario-writer")?.includes("words"), "an unnamed role gets no budget line");
	assert.ok(block("implementer")?.includes("1. Keep sentences short."), "the template text rides the block verbatim");
	rmSync(root, { recursive: true, force: true });
});

test("an explicit report_words map replaces the defaults for the budget line", () => {
	const root = tmpRootWithTemplate("rules\n");
	const prose = defaultProseConfig();
	prose.reportWords = { implementer: 120 };
	assert.ok(resolveStyleBlock(root, prose, "implementer")?.includes("120 words"));
	assert.ok(!resolveStyleBlock(root, prose, "code-reviewer")?.includes("words"));
	rmSync(root, { recursive: true, force: true });
});

test("prose OFF still carries the guidance — only the budget line is config-driven (#417)", () => {
	const root = tmpRootWithTemplate("# style\n\n1. rule\n");
	const block = resolveStyleBlock(root, false, "implementer");
	assert.ok(block?.includes("1. rule"), `the guidance rides the block with prose off: ${block}`);
	assert.ok(!block?.includes("words"), "an off prose config names no report budget");
	rmSync(root, { recursive: true, force: true });
});

test("a brief assembled with prose OFF carries a sentence of the shipped templates/style.md (#417)", () => {
	// The directive: guidance is always on, enforcement is opt-in. The real shipped
	// template resolves with prose false, and its sentence reaches the assembled brief.
	const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
	const style = resolveStyleBlock(repoRoot, false, "implementer");
	assert.ok(style?.includes("Write short sentences of up to 25 words"), `the shipped guidance resolved: ${style}`);
	const brief = assembleImplementerBrief({
		ticket: 7, title: "Add thing", worktree: "/w/7", branch: "feat/7-add-thing",
		notes: "/n.md", fastCheck: "true", heavy: HEAVY, remote: "origin", baseBranch: "main",
		portRange: [9121, 9130], style,
	});
	assert.ok(brief.includes("Write short sentences of up to 25 words"), "the assembled brief drops the guidance with prose off");
});

test("a missing or empty template yields no block — dispatch never fails (#417 keeps the template behavior)", () => {
	const roots = [tmpRootWithTemplate(null), tmpRootWithTemplate(""), tmpRootWithTemplate("   \n\n")];
	for (const root of roots) {
		for (const prose of [false, defaultProseConfig()] as const) {
			assert.equal(resolveStyleBlock(root, prose, "implementer"), undefined, `root ${root}`);
		}
	}
	for (const root of roots) rmSync(root, { recursive: true, force: true });
});

// ---- child context (ticket #285): the explicit, recorded preamble -----------
//
// The regressions these tests guard: a child silently inheriting the operator's global
// pi context instead of the recorded one, a preamble that arrives after (or without) the
// role brief, a hash that does not match the text the child read, and a misconfigured
// preamble path that lets the dispatch start instead of refusing and naming the path.

const sha = (text: string): string => createHash("sha256").update(text, "utf8").digest("hex");

test("resolveChildContext reads the AGENTS.md of the directory the child runs in and hashes it", () => {
	const dir = mkdtempSync(path.join(os.tmpdir(), "dl-cc-agents-"));
	try {
		writeFileSync(path.join(dir, "AGENTS.md"), "Repo rules.\nSecond line.\n");
		const r = resolveChildContext(dir, undefined, dir);
		assert.equal(r.ok, true);
		if (!r.ok) return;
		assert.equal(r.context.agents, "Repo rules.\nSecond line.\n", "the file's text verbatim");
		assert.equal(r.context.agentsSha, sha("Repo rules.\nSecond line.\n"), "the hash pins the text the child read");
		assert.equal(r.context.preamble, undefined, "no configured preamble");
		assert.equal(r.context.preambleSha, undefined);
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resolveChildContext includes a configured preamble and hashes it; a relative path resolves against the base dir", () => {
	const dir = mkdtempSync(path.join(os.tmpdir(), "dl-cc-pre-"));
	try {
		// The preamble lives OUTSIDE the repository (the allowed shape) …
		const outside = path.join(dir, "operator-preamble.md");
		writeFileSync(outside, "Operator text.\n");
		const r1 = resolveChildContext(dir, outside, dir);
		assert.equal(r1.ok, true);
		if (!r1.ok) return;
		assert.equal(r1.context.preamble, "Operator text.\n");
		assert.equal(r1.context.preambleSha, sha("Operator text.\n"));
		// … and a relative path resolves against the base dir (the repo root).
		writeFileSync(path.join(dir, "rel.md"), "rel text\n");
		const r2 = resolveChildContext(dir, "rel.md", dir);
		assert.equal(r2.ok, true);
		if (!r2.ok) return;
		assert.equal(r2.context.preamble, "rel text\n", "the relative path resolved against the base dir");
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("resolveChildContext refuses a set preamble path that cannot be read, naming the path", () => {
	const dir = mkdtempSync(path.join(os.tmpdir(), "dl-cc-bad-"));
	try {
		const missing = path.join(dir, "no-such-preamble.md");
		const r = resolveChildContext(dir, missing, dir);
		assert.equal(r.ok, false, "an unreadable preamble never yields a context");
		if (r.ok) return;
		assert.ok(r.error.includes(missing), `the error names the path: ${r.error}`);
		// A `~/` path expands to the home directory, then faces the same named refusal.
		const tilde = resolveChildContext(dir, "~/dl-cc-no-such-preamble.md", dir);
		assert.equal(tilde.ok, false);
		if (tilde.ok) return;
		assert.ok(tilde.error.includes(path.join(os.homedir(), "dl-cc-no-such-preamble.md")), `the error names the home-expanded path: ${tilde.error}`);
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("applyChildContext puts the preamble before the role brief, then the project rules; an empty context leaves the brief untouched", () => {
	const dir = mkdtempSync(path.join(os.tmpdir(), "dl-cc-wrap-"));
	try {
		writeFileSync(path.join(dir, "AGENTS.md"), "PROJECT RULES TEXT\n");
		const full = resolveChildContext(dir, undefined, dir);
		assert.equal(full.ok, true);
		if (!full.ok) return;
		const wrapped = applyChildContext("ROLE BRIEF BODY", dir, { ...full.context, preamble: "PREAMBLE TEXT", preambleSha: sha("PREAMBLE TEXT") });
		assert.ok(wrapped.startsWith("## Operator preamble"), "the preamble block comes first");
		assert.ok(wrapped.indexOf("PREAMBLE TEXT") < wrapped.indexOf("PROJECT RULES TEXT"), "the preamble precedes the project rules");
		assert.ok(wrapped.indexOf("PROJECT RULES TEXT") < wrapped.indexOf("ROLE BRIEF BODY"), "the rules precede the role brief");
		assert.ok(wrapped.endsWith("ROLE BRIEF BODY"), "the role brief rides last, verbatim");
		// A directory with no AGENTS.md and no preamble: the brief comes back untouched.
		const bare = mkdtempSync(path.join(os.tmpdir(), "dl-cc-bare-"));
		try {
			const empty = resolveChildContext(bare, undefined, bare);
			assert.equal(empty.ok, true);
			if (!empty.ok) return;
			assert.equal(empty.context.agents, undefined, "no AGENTS.md is absence, not an error");
			assert.equal(applyChildContext("ROLE BRIEF BODY", bare, empty.context), "ROLE BRIEF BODY", "nothing to add: the brief is untouched");
		} finally { rmSync(bare, { recursive: true, force: true }); }
	} finally { rmSync(dir, { recursive: true, force: true }); }
});
