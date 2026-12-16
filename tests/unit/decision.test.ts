import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync, readFileSync, mkdirSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { buildDecisionEntry, checkDecisionEntry, journalEntries, decisionsCompact } from "../../extension/src/decision.ts";
import { defaultProseConfig, proseRules } from "../../extension/src/config.ts";

/**
 * The append-only decisions journal (spec 2026-12-13-plain-language §7.1, ticket #211):
 * the entry verdict (word budget + the ONE prose engine), the decision.sh rc contract
 * (0 appended · 1 refused · 2 usage or config) and the #212 compaction grammar
 * (journalEntries — the TS mirror of common.sh dl_journal_index — and the
 * decisionsCompact trigger boundary). Regressions prevented: an entry over the
 * budget or carrying a prose finding reaching the journal; a refusal that touches the
 * file anyway; a usage error exiting 0/1 and smuggling a bad entry past the caller;
 * a fence or Standing-section line counted as a journal entry (the trigger would fire
 * on a copied template); the compact trigger tripping AT the budget instead of past it.
 * The shipped script's legs live in tests/smoke.sh (the artifact the gate invokes).
 */
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const CLI = path.join(ROOT, "extension", "src", "decision-cli.ts");
const RULES = proseRules(defaultProseConfig());
assert.ok(RULES !== false, "the default config is ON — the test premise");

const BASE_JOURNAL = "# Decisions\n- 2026-01-01 — base entry\n";

/** A throwaway repo: git root + a config + a one-entry journal. Removed after the test. */
function makeRepo(config = "{}"): string {
	const dir = mkdtempSync(path.join(os.tmpdir(), "decision-test-"));
	spawnSync("git", ["init", "-q"], { cwd: dir });
	writeFileSync(path.join(dir, ".devloop.json"), config);
	mkdirSync(path.join(dir, "docs"), { recursive: true });
	writeFileSync(path.join(dir, "docs", "DECISIONS.md"), BASE_JOURNAL);
	return dir;
}

function run(dir: string, args: string[], env: Record<string, string> = {}) {
	return spawnSync(process.execPath, [CLI, ...args], {
		cwd: dir, encoding: "utf8",
		env: { ...process.env, MULTIPI_DECISION_NOW: "", ...env },
	});
}

const journal = (dir: string): string => readFileSync(path.join(dir, "docs", "DECISIONS.md"), "utf8");

test("a short clean entry passes the decision checks", () => {
	const entry = buildDecisionEntry("2030-01-01", "99", "Pick the simplest option that fits.");
	const v = checkDecisionEntry(entry, RULES, 150);
	assert.equal(v.ok, true, `clean entry must pass: ${JSON.stringify(v.findings)}`);
	assert.equal(v.words < 150, true);
});

test("the word budget counts the whole entry line and is inclusive at the limit", () => {
	// The entry prefix carries exactly two words: the date token and `#<n>` (the em dash
	// is punctuation). The convention itself is the regression this test pins.
	const text = "alpha beta gamma delta epsilon zeta eta theta iota kappa";
	const entry = buildDecisionEntry("2030-01-01", "99", text);
	const atLimit = checkDecisionEntry(entry, RULES, 12); // 10 text words + 2 prefix words
	assert.equal(atLimit.ok, true, "an entry AT the budget passes");
	assert.equal(atLimit.words, 12, "the count covers the whole entry line");
	const over = checkDecisionEntry(entry, RULES, 11);
	assert.equal(over.ok, false, "an entry OVER the budget is refused");
	assert.equal(over.words, 12);
});

test("a banned word in the entry yields the prose finding", () => {
	const entry = buildDecisionEntry("2030-01-01", "99", "We utilize the simple option here.");
	const v = checkDecisionEntry(entry, RULES, 150);
	assert.equal(v.ok, false, "a banned word refuses the entry");
	assert.ok(v.findings.some((f) => f.rule === "banned-word"), "the finding names the rule");
});

test("add appends the seam-dated entry and keeps the old bytes a prefix", () => {
	const dir = makeRepo();
	try {
		const r = run(dir, ["add", "--ticket", "99", "Pick the simplest option."], { MULTIPI_DECISION_NOW: "2030-01-01" });
		assert.equal(r.status, 0, `rc 0 on append: ${r.stderr}`);
		assert.equal(journal(dir), BASE_JOURNAL + "- 2030-01-01 — #99 Pick the simplest option.\n");
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("without the seam the entry carries today's date", () => {
	const dir = makeRepo();
	try {
		const r = run(dir, ["add", "--ticket", "99", "Pick the simplest option."]);
		assert.equal(r.status, 0, `rc 0 on append: ${r.stderr}`);
		const d = new Date();
		const today = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
		assert.ok(journal(dir).endsWith(`- ${today} — #99 Pick the simplest option.\n`), `the entry carries today: ${journal(dir)}`);
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a refused entry leaves the journal byte-unchanged", () => {
	const dir = makeRepo();
	try {
		const r = run(dir, ["add", "--ticket", "99", "We utilize the simple option here."]);
		assert.equal(r.status, 1, "a finding refuses with rc 1");
		assert.match(r.stdout, /banned-word/, "the finding is printed");
		assert.equal(journal(dir), BASE_JOURNAL, "the file is byte-unchanged after a refusal");
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("the configured decision_words budget refuses an over-budget entry", () => {
	const dir = makeRepo(JSON.stringify({ prose: { decision_words: 5 } }));
	try {
		const r = run(dir, ["add", "--ticket", "99", "alpha beta gamma delta epsilon zeta"]);
		assert.equal(r.status, 1, "over the configured budget: rc 1");
		assert.equal(journal(dir), BASE_JOURNAL, "the file is byte-unchanged after a refusal");
		const ok = run(dir, ["add", "--ticket", "99", "alpha beta"]); // 2 text words + 2 prefix = 4 ≤ 5
		assert.equal(ok.status, 0, `under the budget appends: ${ok.stderr}`);
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("usage errors exit 2", () => {
	const dir = makeRepo();
	try {
		const bad: readonly (readonly string[])[] = [
			["add"], // missing --ticket
			["add", "--ticket"], // --ticket without a value
			["add", "--ticket", "99", ""], // empty text
			["add", "--ticket", "99", "two\nlines"], // the entry grammar is one line
			["add", "--ticket", "abc", "Pick the simplest option."], // ticket not a positive decimal
			["remove", "--ticket", "99", "Pick the simplest option."], // unknown subcommand
		];
		for (const args of bad) {
			const r = run(dir, args as string[]);
			assert.equal(r.status, 2, `rc 2 for ${JSON.stringify(args)}: ${r.stdout}${r.stderr}`);
			assert.equal(journal(dir), BASE_JOURNAL, `no append for ${JSON.stringify(args)}`);
		}
		// A malformed MULTIPI_DECISION_NOW is a usage error, not a silent default: a bad
		// date would poison the journal's order.
		const r = run(dir, ["add", "--ticket", "99", "Pick the simplest option."], { MULTIPI_DECISION_NOW: "yesterday" });
		assert.equal(r.status, 2, "a malformed seam date is rc 2");
		assert.equal(journal(dir), BASE_JOURNAL);
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a calendar-invalid seam date is rc 2 and leaves the journal byte-unchanged", () => {
	// review-211 round 2 finding 1: the shape-only regex let `2026-13-45` through —
	// a month-13 date sorts after every valid date, and the journal is append-only,
	// so the poison would be permanent. Month overflow AND day-out-of-range (the
	// Feb-30 shape, caught by the Date round-trip) both die at rc 2 before any write.
	const dir = makeRepo();
	try {
		for (const seam of ["2026-13-45", "2026-02-30"]) {
			const r = run(dir, ["add", "--ticket", "99", "Pick the simplest option."], { MULTIPI_DECISION_NOW: seam });
			assert.equal(r.status, 2, `rc 2 for seam ${seam}: ${r.stdout}${r.stderr}`);
			assert.equal(journal(dir), BASE_JOURNAL, `no append for seam ${seam}`);
		}
		// The validator is not stricter than the calendar: a real leap day passes.
		const ok = run(dir, ["add", "--ticket", "99", "Pick the simplest option."], { MULTIPI_DECISION_NOW: "2028-02-29" });
		assert.equal(ok.status, 0, `a real leap day appends: ${ok.stderr}`);
		assert.ok(journal(dir).endsWith("- 2028-02-29 — #99 Pick the simplest option.\n"), `the leap-day entry landed: ${journal(dir)}`);
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("an unreadable config is a usage error (rc 2)", () => {
	// A git repo WITHOUT a .devloop.json: the writer cannot resolve the budget or the
	// rules, so it refuses instead of guessing.
	const dir = mkdtempSync(path.join(os.tmpdir(), "decision-noconfig-"));
	try {
		spawnSync("git", ["init", "-q"], { cwd: dir });
		const r = run(dir, ["add", "--ticket", "99", "Pick the simplest option."]);
		assert.equal(r.status, 2, `rc 2 without a config: ${r.stdout}${r.stderr}`);
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("prose: false skips the content checks and still appends (the off-switch promise)", () => {
	// The off-switch covers every part of the spec — including THIS writer: an entry the
	// linter would refuse still lands in the journal when prose is false.
	const dir = makeRepo(JSON.stringify({ prose: false }));
	try {
		const r = run(dir, ["add", "--ticket", "99", "We utilize the simple option here."], { MULTIPI_DECISION_NOW: "2030-01-01" });
		assert.equal(r.status, 0, `the off-switch never refuses a content finding: ${r.stdout}${r.stderr}`);
		assert.equal(journal(dir), BASE_JOURNAL + "- 2030-01-01 — #99 We utilize the simple option here.\n",
			"the old bytes stay a prefix and the entry appends");
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a journal without a trailing newline gains the separator — two clean lines, never a glued pair", () => {
	const dir = makeRepo();
	try {
		writeFileSync(path.join(dir, "docs", "DECISIONS.md"), "# Decisions\n- 2026-01-01 — base entry"); // no trailing \n
		const r = run(dir, ["add", "--ticket", "99", "Pick the simplest option."], { MULTIPI_DECISION_NOW: "2030-01-01" });
		assert.equal(r.status, 0, `rc 0 on append: ${r.stderr}`);
		assert.equal(journal(dir), "# Decisions\n- 2026-01-01 — base entry\n- 2030-01-01 — #99 Pick the simplest option.\n",
			"the separator rides between the old content and the entry");
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("an unwritable journal path is an IO failure (rc 2), never a content refusal (rc 1)", () => {
	// rc 1 is contractually reserved for a CONTENT refusal. A write failure (read-only
	// fs, bad permissions, the path is not a file) must not impersonate one, and must
	// not dump a stack trace either. A directory at the journal path fails every write
	// regardless of uid (a chmod-only fixture would pass under root).
	const dir = makeRepo();
	try {
		rmSync(path.join(dir, "docs", "DECISIONS.md"));
		mkdirSync(path.join(dir, "docs", "DECISIONS.md"));
		const r = run(dir, ["add", "--ticket", "99", "Pick the simplest option."]);
		assert.equal(r.status, 2, `rc 2 on a write failure, not rc 1: ${r.stdout}${r.stderr}`);
		assert.match(r.stderr, /could not read or write/, "the failure names the cause");
		assert.doesNotMatch(r.stderr, /\n\s+at /, `no stack trace: ${r.stderr}`);
	} finally { rmSync(dir, { recursive: true, force: true }); }
});
// --- #212: the compaction grammar and the trigger boundary ------------------------

test("journalEntries keeps file order with the line number and date of each entry", () => {
	const journal = "# Decisions\n\n- 2026-01-01 — first entry.\n- 2026-01-02 — second entry.\n";
	assert.deepEqual(journalEntries(journal), [
		{ line: 3, date: "2026-01-01", text: "- 2026-01-01 — first entry." },
		{ line: 4, date: "2026-01-02", text: "- 2026-01-02 — second entry." },
	], "the entries come back in file order, oldest first, with their 1-based line numbers");
});

test("journalEntries skips fenced lines and the Standing decisions section", () => {
	// Regression prevented: a copied template inside a fence, or a Standing-section line,
	// counted as a live entry — the `decisions: compact` trigger would fire on structure.
	const journal = [
		"# Decisions",                                              // 1
		"",                                                         // 2
		"## Standing decisions",                                    // 3
		"- 2020-01-01 — a standing line, not a journal entry.",     // 4
		"",                                                         // 5
		"```",                                                      // 6
		"- 2020-02-02 — fenced, not an entry.",                     // 7
		"```",                                                      // 8
		"- 2026-01-01 — the first real entry.",                     // 9
		"",                                                         // 10
	].join("\n");
	const entries = journalEntries(journal);
	assert.deepEqual(entries.map((e) => e.date), ["2026-01-01"], "only the real entry counts");
	assert.equal(entries[0].line, 9, "the line number points at the entry, fences and Standing included");
});

test("journalEntries accepts the entry grammar exactly — malformed dates and offsets stay out", () => {
	// Regression prevented: a near-match line (short date, mid-text date) counted as an
	// entry — the compaction would then move a line the grammar never promised to move.
	const journal = [
		"- 2026-1-1 — malformed date.",
		"not - 2026-01-01 — the dash is mid-text.",
		"- 2026-01-01",
		"- 2026-01-02 — dated to the line end.",
	].join("\n");
	assert.deepEqual(
		journalEntries(journal).map((e) => e.text),
		["- 2026-01-01", "- 2026-01-02 — dated to the line end."],
		"a bare dated line and a dated-then-text line are entries; everything else is text",
	);
});

test("decisionsCompact trips strictly past the entry budget, never at it", () => {
	// Regression prevented: the trigger firing AT the budget (>= instead of >) — the
	// compaction ticket would be raised on a journal the config still allows.
	const entries = (n: number) => Array.from({ length: n }, (_, i) => ({ line: i + 1, date: "2026-01-01", text: "- 2026-01-01 — e" }));
	assert.equal(decisionsCompact(entries(60), 60), false, "AT the budget is not compact");
	assert.equal(decisionsCompact(entries(61), 60), true, "one entry past the budget is compact");
	assert.equal(decisionsCompact([], 60), false, "an empty journal is never compact");
});
