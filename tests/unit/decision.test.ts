import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync, readFileSync, mkdirSync, realpathSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { buildDecisionEntry, checkDecisionEntry, journalEntries, decisionsCompact } from "../../extension/src/decision.ts";
import { defaultProseConfig, proseRules } from "../../extension/src/config.ts";
import { scrubPolicyShims } from "../fixtures.ts";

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
	// gitOk rides the scrubbed PATH (#373): an armed ambient policy-shim dir must
	// not deny the fixture's init and redden the suite off-branch.
	gitOk(dir, ["init", "-q"]);
	writeFileSync(path.join(dir, ".devloop.json"), config);
	mkdirSync(path.join(dir, "docs"), { recursive: true });
	writeFileSync(path.join(dir, "docs", "DECISIONS.md"), BASE_JOURNAL);
	return dir;
}

function run(dir: string, args: string[], env: Record<string, string> = {}) {
	return spawnSync(process.execPath, [CLI, ...args], {
		cwd: dir, encoding: "utf8",
		// Both seams are pinned per leg: an ambient MULTIPI_CHILD (the suite runs inside a
		// stamped child) or MULTIPI_DECISION_NOW must not leak into a leg that did not ask.
		// The PATH is the scrubbed one — the CLI's git calls are read-only, but the scrub
		// keeps the whole leg independent of an armed ambient environment.
		env: { ...process.env, PATH: SCRUBBED_PATH, MULTIPI_DECISION_NOW: "", MULTIPI_CHILD: "", ...env },
	});
}

function gitOk(cwd: string, args: string[]): void {
	const r = spawnSync("git", args, { cwd, encoding: "utf8", env: { ...process.env, PATH: SCRUBBED_PATH } });
	assert.equal(r.status, 0, `git ${args.join(" ")} failed: ${r.stderr}`);
}

/**
 * The main checkout (committed, so a worktree can anchor on HEAD) and one linked
 * worktree, siblings under one temp base. Paths come back realpath'd — git reports
 * real paths, the assertions compare against them. Removed after the test.
 */
function makeMainAndWorktree(): { base: string; main: string; wt: string } {
	const base = mkdtempSync(path.join(os.tmpdir(), "decision-wt-"));
	const main = path.join(base, "main");
	mkdirSync(main);
	gitOk(main, ["init", "-q"]);
	writeFileSync(path.join(main, ".devloop.json"), "{}");
	mkdirSync(path.join(main, "docs"), { recursive: true });
	writeFileSync(path.join(main, "docs", "DECISIONS.md"), BASE_JOURNAL);
	gitOk(main, ["add", "-A"]);
	// The gpgsign=false pin mirrors tests/fixtures.ts: a host global config with
	// commit.gpgsign=true must not kill fixture setup (review-281, ticket #297).
	gitOk(main, ["-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", "commit", "-qm", "init"]);
	const wt = path.join(base, "wt");
	gitOk(main, ["worktree", "add", "-q", "--detach", wt, "HEAD"]);
	return { base, main: realpathSync(main), wt: realpathSync(wt) };
}

const journal = (dir: string): string => readFileSync(path.join(dir, "docs", "DECISIONS.md"), "utf8");

/** PATH minus every entry whose git or gh is an interpreted script — the EXPORTED scrub (#383):
 * one copy, tests/fixtures.ts's twin of dl_scrub_policy_shims. The inline copy this replaces
 * skipped the entry realpathSync the shell twin performs; the dedup is the whole fix (#375's
 * precedent for doctor.test.ts, #379's for documented-flow.test.ts). The authority-separation
 * posture is unchanged (#70/#151): the shims never adjudicate the loop's own verification,
 * and the fixture repo is this file's own — created and removed by the test. The armed-PATH
 * pin in decision-armed-path.test.ts stays the behavioral guard. */
const SCRUBBED_PATH = scrubPolicyShims(process.env.PATH ?? "");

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

test("an over-limit sentence in the entry yields the prose finding", () => {
	// 31 words: strictly past the buffered limit (cap 25 + buffer 5 = 30).
	const entry = buildDecisionEntry("2030-01-01", "99", "The buffered engine flags any sentence over thirty words and this entry carries one to prove the prose lint still refuses a bad entry after the banned list left the engine.");
	const v = checkDecisionEntry(entry, RULES, 150);
	assert.equal(v.ok, false, "an over-limit sentence refuses the entry");
	assert.ok(v.findings.some((f) => f.rule === "long-sentence"), "the finding names the rule");
});

test("banned-era vocabulary alone never refuses an entry — the rule left the contract (#414)", () => {
	const entry = buildDecisionEntry("2030-01-01", "99", "We utilize the simple option here.");
	const v = checkDecisionEntry(entry, RULES, 150);
	assert.equal(v.ok, true, "a short entry with banned-era words passes");
	assert.deepEqual(v.findings, [], "no finding rides on the banned vocabulary");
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
	const dir = makeRepo(JSON.stringify({ prose: {} }));
	try {
		const r = run(dir, ["add", "--ticket", "99", "The buffered engine flags any sentence over thirty words and this entry carries one to prove the prose lint still refuses a bad entry after the banned list left the engine."]);
		assert.equal(r.status, 1, "a finding refuses with rc 1");
		assert.match(r.stdout, /long-sentence/, "the finding is printed");
		assert.equal(journal(dir), BASE_JOURNAL, "the file is byte-unchanged after a refusal");
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("an absent prose block skips the content checks — the entry appends even with a banned word (#417)", () => {
	// Regression prevented: the content validation coming back by default — the directive
	// makes enforcement opt-in, and the journal writer must honour the absent block.
	const dir = makeRepo();
	try {
		const r = run(dir, ["add", "--ticket", "99", "We utilize the simple option here."], { MULTIPI_DECISION_NOW: "2030-01-01" });
		assert.equal(r.status, 0, `an absent block never refuses: ${r.stderr}`);
		assert.equal(journal(dir), BASE_JOURNAL + "- 2030-01-01 — #99 We utilize the simple option here.\n");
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

test("text starting with a dash is refused as a pasted journal line — the prefix fix named, rc 2, journal byte-unchanged", () => {
	// Regression prevented (#354): a child pastes the RENDERED journal line
	// (`- <date> — #<n> …`) as the text and meets a bare "unknown option" that blames
	// the option parser for a content mistake. The refusal must name the confusion —
	// the writer adds the '- <date> — #<n>' prefix itself — so the retry is the right one.
	const dir = makeRepo();
	try {
		const r = run(dir, ["add", "--ticket", "99", "- 2030-01-01 — #99 the rendered line"]);
		assert.equal(r.status, 2, `rc 2: ${r.stdout}${r.stderr}`);
		assert.match(r.stderr, /the writer adds it/, "the refusal names the writer-added prefix");
		assert.equal(journal(dir), BASE_JOURNAL, "the file is byte-unchanged");
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a lone-dash token is refused with both remedies named — quote or drop the prefix — rc 2, journal byte-unchanged", () => {
	// Regression prevented (#356): an unquoted pasted journal line splits into tokens,
	// and the first is "-" ALONE — no space inside, so the spaced-token shape never
	// fires. The bare "unknown option: -" taught nothing: the exact #354 class, one
	// shape narrower. The refusal names both remedies the scanner cannot tell apart.
	const dir = makeRepo();
	try {
		// The argv of the ticket's unquoted paste, verified with printf: the shell
		// splits on spaces, and "#99 the line" becomes a comment. The lone "-" is
		// the first dashed token, and the refusal fires on it.
		const r = run(dir, ["add", "--ticket", "99", "-", "2030-01-01", "—"]);
		assert.equal(r.status, 2, `rc 2: ${r.stdout}${r.stderr}`);
		assert.match(r.stderr, /quote/i, "the refusal names the quoting remedy");
		assert.match(r.stderr, /prefix/, "the refusal names the dropped-prefix remedy");
		assert.equal(journal(dir), BASE_JOURNAL, "the file is byte-unchanged");
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("word-split text is refused with the one-quoted-argument fix named, rc 2, journal byte-unchanged", () => {
	// Regression prevented (#354): unquoted entry text word-splits into several
	// positionals, and the bare argument count never says to QUOTE — a child can
	// conclude the writer cannot take the text at all and hand-append instead. The
	// refusal names the quoted form.
	const dir = makeRepo();
	try {
		const r = run(dir, ["add", "--ticket", "99", "the", "fix", "rides", "the", "mandated", "path"]);
		assert.equal(r.status, 2, `rc 2: ${r.stdout}${r.stderr}`);
		assert.match(r.stderr, /quoted/i, "the refusal names the quoting fix");
		assert.equal(journal(dir), BASE_JOURNAL, "the file is byte-unchanged");
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a real ticket's recorded entry text appends via the writer — the #354 bypass-pressure canary", () => {
	// Regression prevented (#354): a future tightening of the word budget or the prose
	// rules starts refusing the journal's REAL entries — the exact pressure that drove
	// the four hand-appends this ticket investigated. The text is ticket #340's real
	// second entry, which review-340 proved passes checkDecisionEntry; it must keep
	// appending clean through the writer.
	const dir = makeRepo();
	try {
		const text = "The stress fixture bounds each gate run with timeout --kill-after, steered by --gate-timeout seconds, default 120. rc 124 or 137 counts as a flagged run with a named line. Reason: a wedged gate hung the diagnostic until an external kill. Alternative: a fixed internal bound with no flag — a test could not shorten it to prove termination.";
		const r = run(dir, ["add", "--ticket", "340", text], { MULTIPI_DECISION_NOW: "2026-12-17" });
		assert.equal(r.status, 0, `a real entry appends: ${r.stdout}${r.stderr}`);
		assert.ok(journal(dir).endsWith(`- 2026-12-17 — #340 ${text}\n`), "the entry lands byte-exact");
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
		gitOk(dir, ["init", "-q"]);
		const r = run(dir, ["add", "--ticket", "99", "Pick the simplest option."]);
		assert.equal(r.status, 2, `rc 2 without a config: ${r.stdout}${r.stderr}`);
	} finally { rmSync(dir, { recursive: true, force: true }); }
});

test("prose: false skips the content checks and still appends (the off-switch promise)", () => {
	// The off-switch covers every part of the spec — including THIS writer: an entry the
	// linter would refuse still lands in the journal when prose is false.
	const dir = makeRepo(JSON.stringify({ prose: false }));
	try {
		const r = run(dir, ["add", "--ticket", "99", "The buffered engine flags any sentence over thirty words and this entry carries one to prove the prose lint still refuses a bad entry after the banned list left the engine."], { MULTIPI_DECISION_NOW: "2030-01-01" });
		assert.equal(r.status, 0, `the off-switch never refuses a content finding: ${r.stdout}${r.stderr}`);
		assert.equal(journal(dir), BASE_JOURNAL + "- 2030-01-01 — #99 The buffered engine flags any sentence over thirty words and this entry carries one to prove the prose lint still refuses a bad entry after the banned list left the engine.\n",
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
// --- #281: a stamped child never writes the main checkout -------------------------

test("a child writing from the main checkout is refused — rc 2, both paths named, nothing written", () => {
	// Regression prevented: the #274 incident replayed — a child appended to the MAIN
	// checkout's journal, the entry left the branch, and the main tree went dirty.
	const { base, main } = makeMainAndWorktree();
	try {
		const r = run(main, ["add", "--ticket", "99", "Pick the simplest option."], { MULTIPI_CHILD: "1", MULTIPI_DECISION_NOW: "2030-01-01" });
		assert.equal(r.status, 2, `the child refusal exits 2: ${r.stdout}${r.stderr}`);
		assert.match(r.stderr, /main checkout/, "the refusal names the situation");
		assert.ok(r.stderr.includes(main), `the refusal names the main checkout path: ${r.stderr}`);
		assert.ok(r.stderr.includes(path.join(main, "docs", "DECISIONS.md")), `the refusal names the journal: ${r.stderr}`);
		assert.equal(journal(main), BASE_JOURNAL, "the main journal is byte-unchanged");
	} finally { rmSync(base, { recursive: true, force: true }); }
});

test("a child in a linked worktree appends to its own journal and leaves the main checkout clean", () => {
	const { base, main, wt } = makeMainAndWorktree();
	try {
		const r = run(wt, ["add", "--ticket", "99", "Pick the simplest option."], { MULTIPI_CHILD: "1", MULTIPI_DECISION_NOW: "2030-01-01" });
		assert.equal(r.status, 0, `the worktree child appends: ${r.stderr}`);
		assert.equal(journal(wt), BASE_JOURNAL + "- 2030-01-01 — #99 Pick the simplest option.\n", "the entry rides the worktree's journal");
		assert.equal(journal(main), BASE_JOURNAL, "the main checkout stays clean");
	} finally { rmSync(base, { recursive: true, force: true }); }
});

test("without MULTIPI_CHILD an append from the main checkout succeeds (operator unchanged)", () => {
	const { base, main } = makeMainAndWorktree();
	try {
		const r = run(main, ["add", "--ticket", "99", "Pick the simplest option."], { MULTIPI_CHILD: "", MULTIPI_DECISION_NOW: "2030-01-01" });
		assert.equal(r.status, 0, `the operator append works: ${r.stderr}`);
		assert.equal(journal(main), BASE_JOURNAL + "- 2030-01-01 — #99 Pick the simplest option.\n");
	} finally { rmSync(base, { recursive: true, force: true }); }
});

test("the #281 scenario survives a global commit.gpgsign=true host", () => {
	// Regression prevented (review-281): a host with global commit.gpgsign=true killed
	// all three #281 tests at fixture setup — the init commit died "gpg failed to sign
	// the data". The fixture commit pins gpgsign=false for itself, the way
	// tests/fixtures.ts pins it for its repos. Tests in this file run sequentially, so
	// the env swap below is restored in finally and leaks into no other leg.
	const cfgDir = mkdtempSync(path.join(os.tmpdir(), "decision-gpgsign-"));
	const cfg = path.join(cfgDir, "gitconfig");
	writeFileSync(cfg, "[commit]\n\tgpgsign = true\n");
	const prev = process.env.GIT_CONFIG_GLOBAL;
	process.env.GIT_CONFIG_GLOBAL = cfg;
	try {
		const { base, wt } = makeMainAndWorktree();
		try {
			const r = run(wt, ["add", "--ticket", "99", "Pick the simplest option."], { MULTIPI_CHILD: "1", MULTIPI_DECISION_NOW: "2030-01-01" });
			assert.equal(r.status, 0, `the worktree child appends under a signing host: ${r.stderr}`);
			assert.equal(journal(wt), BASE_JOURNAL + "- 2030-01-01 — #99 Pick the simplest option.\n", "the entry rides the worktree's journal");
		} finally { rmSync(base, { recursive: true, force: true }); }
	} finally {
		if (prev === undefined) delete process.env.GIT_CONFIG_GLOBAL;
		else process.env.GIT_CONFIG_GLOBAL = prev;
		rmSync(cfgDir, { recursive: true, force: true });
	}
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

test("decisionsCompact trips strictly past the trigger, never at it", () => {
	// Regression prevented: the trigger firing AT it (>= instead of >) — the compact
	// line would name a journal the config still allows (ticket #280: the trigger is
	// prose.decision_entries, default 100; the numbers here pin the boundary, not the default).
	const entries = (n: number) => Array.from({ length: n }, (_, i) => ({ line: i + 1, date: "2026-01-01", text: "- 2026-01-01 — e" }));
	assert.equal(decisionsCompact(entries(100), 100), false, "AT the trigger is not compact");
	assert.equal(decisionsCompact(entries(101), 100), true, "one entry past the trigger is compact");
	assert.equal(decisionsCompact([], 100), false, "an empty journal is never compact");
});
