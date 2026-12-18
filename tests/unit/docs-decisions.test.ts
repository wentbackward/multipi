// The resolved decisions-journal path (ticket #274): `docs.decisions` joins the closed
// config-key list beside `docs.prd`/`docs.ledger` (spec-ledger #187 precedent) — a path,
// defaulting to docs/DECISIONS.md, expanding `{{name}}` variables, stamp-first where a
// ticket context exists, and NEVER dormant (the journal exists without docs.prd: the
// default path applies unconditionally, unlike the ledger default). The regressions
// these tests guard: a sandboxed child writing OUTSIDE its sandbox (the reported defect
// — the brief, the gate, the compaction carrier all pinned <repo-root>/docs/DECISIONS.md);
// an unresolved placeholder shipping as a LITERAL path (the {{sandbox}} obligation: the
// resolver must ERROR naming the key and the variable, §6 wording); a stamp's value
// losing to the current project values (the wrong product's journal); the archive of a
// custom journal landing under docs/ instead of beside the journal; and the default
// behaviour drifting (the key unset must keep today's bits).
import assert from "node:assert/strict";
import test from "node:test";
import { execFileSync, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { loadConfig, resolveDecisionsPath } from "../../extension/src/config.ts";
import { assembleImplementerBrief } from "../../extension/src/brief.ts";
import { makeFixture, BASE_CONFIG } from "../fixtures.ts";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const VARS_CLI = path.join(ROOT, "extension", "src", "vars-cli.ts");
const DECISION_SH = path.join(ROOT, "scripts", "decision.sh");
const DOCS_ARCHIVE_SH = path.join(ROOT, "scripts", "docs-archive.sh");

const BASE_JOURNAL = "# Decisions\n- 2026-01-01 — base entry\n";

function cfgFor(docs: unknown, extra: Record<string, unknown> = {}) {
	return makeFixture(JSON.stringify({ ...JSON.parse(BASE_CONFIG), docs, ...extra }));
}

/** Run a shell script of THIS repo against a fixture repo (cwd decides the repo). */
function runScript(script: string, cwd: string, args: string[], env: Record<string, string> = {}) {
	return spawnSync("bash", [script, ...args], { cwd, encoding: "utf8", env: { ...process.env, ...env } });
}

// --- config parsing ---------------------------------------------------------------

test("loadConfig parses docs.decisions; a non-string reads as unset", () => {
	const fx = cfgFor({ decisions: "models/x/docs/DECISIONS.md" });
	try {
		const cfg = loadConfig(fx.repo);
		assert.ok(cfg);
		assert.deepEqual(cfg.docs, { decisions: "models/x/docs/DECISIONS.md" });
	} finally { fx.cleanup(); }
	const fx2 = cfgFor({ decisions: 7, ledger: "docs/P.md" });
	try {
		const cfg = loadConfig(fx2.repo);
		assert.ok(cfg);
		assert.equal(cfg.docs.decisions, undefined, "a non-string decisions is unset");
		assert.equal(cfg.docs.ledger, "docs/P.md", "the other keys still parse");
	} finally { fx2.cleanup(); }
	for (const docs of ["x", 42, [], { decisions: "" }, { decisions: 42 }]) {
		const f = cfgFor(docs);
		try {
			const cfg = loadConfig(f.repo);
			assert.ok(cfg);
			assert.deepEqual(cfg.docs, {}, `docs ${JSON.stringify(docs)} leaves the key unset`);
		} finally { f.cleanup(); }
	}
});

// --- the resolver -------------------------------------------------------------------

test("resolveDecisionsPath defaults to the repo-root docs/DECISIONS.md with no docs block — never dormant", () => {
	// The regression this pins: the journal must resolve WITHOUT docs.prd (the ledger
	// feature's off-state must not take the journal down with it).
	const fx = makeFixture(BASE_CONFIG);
	try {
		const res = resolveDecisionsPath(loadConfig(fx.repo)!);
		assert.equal(res.status, "ok");
		if (res.status !== "ok") return;
		assert.equal(res.path, path.join(fx.repo, "docs", "DECISIONS.md"));
	} finally { fx.cleanup(); }
});

test("resolveDecisionsPath expands {{sandbox}} stamp-first — the ticket stamp wins, the project values are the fallback", () => {
	// The regression: a stamp's value losing to the current values (the wrong product's
	// journal) or the placeholder shipping literal (the oneshot {{sandbox}} shape).
	const fx = cfgFor({ decisions: "models/{{sandbox}}/docs/DECISIONS.md" }, { vars: { sandbox: "project-slug" } });
	try {
		const cfg = loadConfig(fx.repo)!;
		const current = resolveDecisionsPath(cfg);
		assert.equal(current.status, "ok");
		if (current.status !== "ok") return;
		assert.equal(current.path, path.join(fx.repo, "models", "project-slug", "docs", "DECISIONS.md"));
		const stamped = resolveDecisionsPath(cfg, { sandbox: "stamped" });
		assert.equal(stamped.status, "ok");
		if (stamped.status !== "ok") return;
		assert.equal(stamped.path, path.join(fx.repo, "models", "stamped", "docs", "DECISIONS.md"), "the stamp wins over the project value");
	} finally { fx.cleanup(); }
});

test("resolveDecisionsPath passes an absolute path through and anchors a relative one at the repo root", () => {
	const fx = cfgFor({ decisions: "/abs/place/JOURNAL.md" });
	try {
		const res = resolveDecisionsPath(loadConfig(fx.repo)!);
		assert.equal(res.status, "ok");
		if (res.status !== "ok") return;
		assert.equal(res.path, "/abs/place/JOURNAL.md");
	} finally { fx.cleanup(); }
});

test("resolveDecisionsPath errors naming the key and the variable on an unresolved placeholder — never a literal path", () => {
	const fx = cfgFor({ decisions: "models/{{nope}}/docs/DECISIONS.md" });
	try {
		const res = resolveDecisionsPath(loadConfig(fx.repo)!);
		assert.equal(res.status, "error");
		if (res.status !== "error") return;
		assert.ok(res.error.includes("docs.decisions"), `the error names the key: ${res.error}`);
		assert.ok(res.error.includes("{{nope}}"), `the error names the variable: ${res.error}`);
		assert.ok(res.error.includes("cannot resolve"), `the error carries the §6 wording: ${res.error}`);
	} finally { fx.cleanup(); }
});

// --- the shell entry to the resolver --------------------------------------------------

test("vars-cli path docs.decisions prints the resolved journal with no docs.prd; rc 2 names the key and variable", () => {
	const fx = cfgFor({ decisions: "models/{{sandbox}}/docs/DECISIONS.md" }, { vars: { sandbox: "alpha" } });
	try {
		const ok = spawnSync("node", [VARS_CLI, "path", "docs.decisions"], { cwd: fx.repo, encoding: "utf8" });
		assert.equal(ok.status, 0, `rc: ${ok.status} ${ok.stderr}`);
		assert.equal(ok.stdout.trim(), path.join(fx.repo, "models", "alpha", "docs", "DECISIONS.md"));
	} finally { fx.cleanup(); }
	const fx2 = cfgFor({ decisions: "models/{{nope}}/docs/DECISIONS.md" });
	try {
		const bad = spawnSync("node", [VARS_CLI, "path", "docs.decisions"], { cwd: fx2.repo, encoding: "utf8" });
		assert.equal(bad.status, 2);
		assert.ok(bad.stderr.includes("docs.decisions") && bad.stderr.includes("{{nope}}"), `stderr: ${bad.stderr}`);
	} finally { fx2.cleanup(); }
	const fx3 = makeFixture(BASE_CONFIG);
	try {
		const def = spawnSync("node", [VARS_CLI, "path", "docs.decisions"], { cwd: fx3.repo, encoding: "utf8" });
		assert.equal(def.status, 0, `the default resolves with no docs block: ${def.stderr}`);
		assert.equal(def.stdout.trim(), path.join(fx3.repo, "docs", "DECISIONS.md"));
	} finally { fx3.cleanup(); }
});

// --- the writer: the acceptance behaviour test ---------------------------------------

test("decision.sh add lands the entry in the configured journal and leaves docs/DECISIONS.md byte-identical", () => {
	// The reported defect, end to end through the SHIPPED script: the entry must land in
	// the sandbox journal, and the root journal must not move. The leg pins MULTIPI_CHILD
	// off — the fixture is one main-checkout-shaped repo, and the stamped-child leg
	// (main-checkout refusal, worktree append) belongs to #281 in decision.test.ts.
	const fx = cfgFor({ decisions: "models/{{sandbox}}/docs/DECISIONS.md" }, { vars: { sandbox: "alpha" } });
	try {
		mkdirSync(path.join(fx.repo, "docs"), { recursive: true });
		writeFileSync(path.join(fx.repo, "docs", "DECISIONS.md"), BASE_JOURNAL);
		const before = readFileSync(path.join(fx.repo, "docs", "DECISIONS.md"));
		const r = runScript(DECISION_SH, fx.repo, ["add", "--ticket", "99", "Pick the simplest option that fits."], { MULTIPI_CHILD: "", MULTIPI_DECISION_NOW: "2030-01-01" });
		assert.equal(r.status, 0, `rc ${r.status}: ${r.stderr}`);
		assert.equal(r.stdout.trim(), "- 2030-01-01 — #99 Pick the simplest option that fits.");
		const sandbox = path.join(fx.repo, "models", "alpha", "docs", "DECISIONS.md");
		assert.ok(readFileSync(sandbox, "utf8").endsWith("- 2030-01-01 — #99 Pick the simplest option that fits.\n"), "the entry landed in the sandbox journal");
		assert.deepEqual(readFileSync(path.join(fx.repo, "docs", "DECISIONS.md")), before, "the root journal is byte-identical");
	} finally { fx.cleanup(); }
});

test("decision.sh add fails rc 2 naming the key when the journal path has an unresolved placeholder", () => {
	const fx = cfgFor({ decisions: "models/{{nope}}/docs/DECISIONS.md" });
	try {
		const r = runScript(DECISION_SH, fx.repo, ["add", "--ticket", "99", "Pick the simplest option that fits."], { MULTIPI_CHILD: "", MULTIPI_DECISION_NOW: "2030-01-01" });
		assert.equal(r.status, 2, `rc ${r.status}: ${r.stdout} ${r.stderr}`);
		assert.ok((r.stdout + r.stderr).includes("docs.decisions") && (r.stdout + r.stderr).includes("{{nope}}"), "the refusal names the key and the variable");
	} finally { fx.cleanup(); }
});

// --- the compaction carrier ------------------------------------------------------------

test("docs-archive.sh journal compacts the configured journal and archives beside it, not under docs/", () => {
	const fx = cfgFor({ decisions: "decisions/JOURNAL.md" }, { prose: { decision_entries: 2, decision_keep: 2 } });
	try {
		mkdirSync(path.join(fx.repo, "decisions"), { recursive: true });
		let journal = "# Decisions\n";
		for (let i = 1; i <= 5; i++) journal += `- 2026-01-0${i} — entry number ${i}.\n`;
		writeFileSync(path.join(fx.repo, "decisions", "JOURNAL.md"), journal);
		const r = runScript(DOCS_ARCHIVE_SH, fx.repo, ["journal", "--apply"]);
		assert.equal(r.status, 0, `rc ${r.status}: ${r.stdout} ${r.stderr}`);
		const archive = path.join(fx.repo, "decisions", "archive", "DECISIONS-2026-01-01--2026-01-03.md");
		assert.ok(readFileSync(archive, "utf8").includes("entry number 3."), "the archive holds the moved span beside the journal");
		const live = readFileSync(path.join(fx.repo, "decisions", "JOURNAL.md"), "utf8");
		assert.ok(live.includes("entry number 4.") && live.includes("entry number 5.") && !live.includes("entry number 1."), "the live journal keeps the newest entries");
		// The default location stays untouched: no root journal, no docs/archive.
		assert.ok(!existsSync(path.join(fx.repo, "docs")), "docs/ is not created for a custom journal");
	} finally { fx.cleanup(); }
});

// --- the implementer brief names the resolved journal -----------------------------------

const BRIEF_BASE = {
	ticket: 7, title: "Add thing",
	worktree: "/home/u/src/proj-7", branch: "feat/7-add-thing",
	notes: "/state/notes/pr.md", fastCheck: "true", heavy: "/opt/heavy.sh",
	remote: "origin", baseBranch: "main", portRange: [9121, 9130] as [number, number],
};

test("the implementer brief names the resolved decisions journal wherever the brief names a journal", () => {
	// The regression: a sandboxed child pointed at the root journal (the reported defect).
	// The brief names the journal three times when resumed: the resume block, the writer
	// instruction and the never-edit warning — every one carries the resolved path.
	const JOURNAL = "models/alpha/docs/DECISIONS.md";
	const custom = assembleImplementerBrief({ ...BRIEF_BASE, resumed: true, decisions: JOURNAL });
	assert.equal(custom.split(JOURNAL).length - 1, 3, "the resolved journal is named in the resume block and both step-5 mentions");
	assert.ok(custom.includes("Never use the edit or write tool on models/alpha/docs/DECISIONS.md;"), "the never-edit warning names the resolved journal");
	const plain = assembleImplementerBrief(BRIEF_BASE);
	assert.ok(!plain.includes("models/alpha"), "no journal named without the field");
});

test("the implementer brief keeps today's docs/DECISIONS.md wording when no journal path is given", () => {
	// The default text is bit-identical to today (the key-unset regression guard at the brief level).
	const plain = assembleImplementerBrief({ ...BRIEF_BASE, resumed: true });
	assert.ok(plain.includes("(decision to docs/DECISIONS.md)"), "the resume block keeps the default path");
	assert.ok(plain.includes("   docs/DECISIONS.md through"), "step 5 keeps the default path");
	assert.equal(plain.split("docs/DECISIONS.md").length - 1, 3, "the default journal is named exactly where it is named today");
});

// --- the linked-worktree shape (review-274) ----------------------------------------------
// The implementer children run in LINKED worktrees — that is their hot path. The resolved
// path anchors at cfg.root, the MAIN worktree (config.ts mainRoot). The writer and the
// compaction carrier must therefore map it into the checkout they run in, the ledger's
// tick precedent (scripts/ledger.sh): the entry rides the child's branch, the main tree
// stays clean.

test("from a linked worktree the child's journal entry rides its branch — the writer and the compactor anchor at the current checkout, not the main root", () => {
	// The regression (review-274): both surfaces anchored at the main root. From a
	// worktree the writer appended the MAIN root's journal — the entry never rode the
	// branch, the gate never saw it, and the main tree went dirty. The compactor
	// refused with "resolves outside the repository" — a wrong diagnosis, the path IS
	// inside the repo, just under the main root.
	const fx = makeFixture(JSON.stringify({ ...JSON.parse(BASE_CONFIG), prose: { decision_entries: 2, decision_keep: 2 } }));
	try {
		mkdirSync(path.join(fx.repo, "docs"), { recursive: true });
		const baseJournal = "# Decisions\n- 2026-01-01 — entry number 1.\n- 2026-01-02 — entry number 2.\n- 2026-01-03 — entry number 3.\n";
		writeFileSync(path.join(fx.repo, "docs", "DECISIONS.md"), baseJournal);
		execFileSync("git", ["add", "docs/DECISIONS.md"], { cwd: fx.repo });
		execFileSync("git", ["commit", "-qm", "docs: the journal"], { cwd: fx.repo });
		// The linked worktree — the implementer's shape.
		const wt = path.join(fx.dir, "wt");
		execFileSync("git", ["worktree", "add", "-q", wt, "-b", "feat/274-wt"], { cwd: fx.repo });
		// The writer from the worktree: the entry lands in the WORKTREE's journal.
		const r = runScript(DECISION_SH, wt, ["add", "--ticket", "99", "Pick the simplest option that fits."], { MULTIPI_DECISION_NOW: "2030-01-01" });
		assert.equal(r.status, 0, `rc ${r.status}: ${r.stderr}`);
		const wtJournal = path.join(wt, "docs", "DECISIONS.md");
		assert.ok(readFileSync(wtJournal, "utf8").endsWith("- 2030-01-01 — #99 Pick the simplest option that fits.\n"), "the entry landed in the worktree's journal");
		const wtStatus = execFileSync("git", ["status", "--porcelain"], { cwd: wt, encoding: "utf8" });
		assert.match(wtStatus, /docs\/DECISIONS\.md/, "the change rides the worktree's tree — the branch carries it");
		assert.equal(readFileSync(path.join(fx.repo, "docs", "DECISIONS.md"), "utf8"), baseJournal, "the main root's journal is byte-identical");
		assert.equal(execFileSync("git", ["status", "--porcelain"], { cwd: fx.repo, encoding: "utf8" }), "", "the main worktree stays clean");
		// The compaction carrier from the worktree: it acts on the WORKTREE's journal.
		const a = runScript(DOCS_ARCHIVE_SH, wt, ["journal", "--apply"]);
		assert.equal(a.status, 0, `rc ${a.status}: ${a.stdout} ${a.stderr}`);
		assert.ok(existsSync(path.join(wt, "docs", "archive", "DECISIONS-2026-01-01--2026-01-02.md")), "the archive landed beside the worktree's journal");
		const live = readFileSync(wtJournal, "utf8");
		assert.ok(live.includes("entry number 3.") && live.includes("#99"), "the worktree's journal keeps the newest entries");
		assert.ok(!live.includes("entry number 1."), "the moved span left the worktree's live journal");
		assert.equal(readFileSync(path.join(fx.repo, "docs", "DECISIONS.md"), "utf8"), baseJournal, "the main root's journal is byte-identical after compaction");
		assert.equal(execFileSync("git", ["status", "--porcelain"], { cwd: fx.repo, encoding: "utf8" }), "", "the main worktree stays clean after compaction");
	} finally { fx.cleanup(); }
});

// --- the hysteresis pair (ticket #280): trigger vs keep floor -------------------------------
// The regression these tests guard: the trigger EQUALING the compact target (the old
// budget semantics) — compaction fires after almost every merge and lands the journal
// right back at the trigger, the churn the operator stopgap only papered over. The
// pair: `prose.decision_entries` is the TRIGGER (over it, never at it), `prose.decision_keep`
// is the FLOOR the move lands on. A journal at or below the trigger moves nothing;
// an over-trigger journal moves down to the floor, not to the trigger.

test("compaction fires only over the trigger and lands on the keep floor", () => {
	// trigger 5, keep 2: at the trigger nothing moves; one past, the move lands at 2.
	const fx = cfgFor({}, { prose: { decision_entries: 5, decision_keep: 2 } });
	try {
		const journalWith = (n: number): string => {
			let j = "# Decisions\n";
			for (let i = 1; i <= n; i++) j += `- 2026-01-0${i} — entry number ${i}.\n`;
			return j;
		};
		const journalPath = path.join(fx.repo, "docs", "DECISIONS.md");
		mkdirSync(path.join(fx.repo, "docs"), { recursive: true });
		// Phase A — AT the trigger (5 entries, trigger 5): nothing moves, byte-identical.
		writeFileSync(journalPath, journalWith(5));
		const at = runScript(DOCS_ARCHIVE_SH, fx.repo, ["journal", "--apply"]);
		assert.equal(at.status, 0, `rc ${at.status}: ${at.stdout} ${at.stderr}`);
		assert.ok(at.stdout.includes("nothing to move"), `the at-trigger run does not report nothing-to-move: ${at.stdout}`);
		assert.equal(readFileSync(journalPath, "utf8"), journalWith(5), "the at-trigger journal is byte-identical");
		assert.ok(!existsSync(path.join(fx.repo, "docs", "archive")), "the at-trigger run writes no archive");
		// Phase B — one PAST the trigger (6 entries): the move lands at the keep floor.
		writeFileSync(journalPath, journalWith(6));
		const over = runScript(DOCS_ARCHIVE_SH, fx.repo, ["journal", "--apply"]);
		assert.equal(over.status, 0, `rc ${over.status}: ${over.stdout} ${over.stderr}`);
		const archive = path.join(fx.repo, "docs", "archive", "DECISIONS-2026-01-01--2026-01-04.md");
		assert.ok(existsSync(archive), `the over-trigger run archives the oldest four (6 - keep 2), got: ${over.stdout}`);
		const live = readFileSync(journalPath, "utf8");
		assert.ok(live.includes("entry number 5.") && live.includes("entry number 6."), "the live journal keeps the newest entries");
		assert.ok(!live.includes("entry number 1."), "the moved span left the live journal");
		// Phase C — at the floor (2 entries, trigger 5): the rerun is a no-op.
		const again = runScript(DOCS_ARCHIVE_SH, fx.repo, ["journal", "--apply"]);
		assert.equal(again.status, 0, `rc ${again.status}: ${again.stdout} ${again.stderr}`);
		assert.ok(again.stdout.includes("nothing to move"), `the floor rerun does not report nothing-to-move: ${again.stdout}`);
		assert.equal(readFileSync(journalPath, "utf8"), live, "the floor rerun leaves the journal byte-identical");
	} finally { fx.cleanup(); }
});

// --- the keep guards (ticket #365, review-280 SHOULD FIX 1) -------------------------------
// The two #280 guards that were verified by hand and never pinned.
// The failure the reviewer named: a refactor drops the keep case block.
// A malformed keep then feeds `$((count - keep))` as 0.
// The move takes the WHOLE journal, the newest entry included — data loss
// nothing in the suite would notice. The knob is read only over the trigger,
// so both fixtures sit over the trigger with a newest-last journal.

const THREE_ENTRY_JOURNAL = "# Decisions\n- 2026-01-01 — entry number 1.\n- 2026-01-02 — entry number 2.\n- 2026-01-03 — entry number 3.\n";

test("a malformed decision_keep refuses rc 2 and writes nothing — the whole journal never moves", () => {
	// One value per refusal alternative.
	// 0 reads as 0 in the arithmetic — the whole journal would move.
	// "abc" kills the arithmetic with an unpinned rc.
	// "007" reads octal and miscomputes the floor.
	// The refusal precedes any write, so --apply changes nothing;
	// the byte-identity and no-archive assertions are the pin.
	const malformed: [keep: unknown, why: string][] = [
		[0, "reads as 0 in the arithmetic — the whole journal would move"],
		["abc", "kills the arithmetic with an unpinned rc"],
		["007", "reads octal and miscomputes the floor"],
	];
	for (const [keep, why] of malformed) {
		const fx = cfgFor({}, { prose: { decision_entries: 2, decision_keep: keep } });
		try {
			const journalPath = path.join(fx.repo, "docs", "DECISIONS.md");
			mkdirSync(path.join(fx.repo, "docs"), { recursive: true });
			writeFileSync(journalPath, THREE_ENTRY_JOURNAL);
			const before = readFileSync(journalPath);
			const r = runScript(DOCS_ARCHIVE_SH, fx.repo, ["journal", "--apply"]);
			assert.equal(r.status, 2, `keep ${JSON.stringify(keep)} (${why}) must refuse: rc ${r.status} ${r.stdout} ${r.stderr}`);
			assert.ok((r.stdout + r.stderr).includes("prose.decision_keep"), `the refusal names the knob: ${r.stdout} ${r.stderr}`);
			assert.deepEqual(readFileSync(journalPath), before, `keep ${JSON.stringify(keep)}: the journal is byte-identical`);
			assert.ok(!existsSync(path.join(fx.repo, "docs", "archive")), `keep ${JSON.stringify(keep)}: no archive is written`);
		} finally { fx.cleanup(); }
	}
});

test("decision_keep above the entry count is a no-op at rc 0 — the over-trigger journal stays byte-identical", () => {
	// Trigger 2, the default keep 40, 3 entries: over the trigger but WITHIN the
	// floor. The floor guard's diagnosis is the pin.
	// Without the guard the run reaches the move arithmetic with a negative span.
	// It exits 0 through the Standing-section catch-all — the same rc, a WRONG
	// diagnosis, and the guard's clean no-op gone.
	const fx = cfgFor({}, { prose: { decision_entries: 2, decision_keep: 40 } });
	try {
		const journalPath = path.join(fx.repo, "docs", "DECISIONS.md");
		mkdirSync(path.join(fx.repo, "docs"), { recursive: true });
		writeFileSync(journalPath, THREE_ENTRY_JOURNAL);
		const before = readFileSync(journalPath);
		const r = runScript(DOCS_ARCHIVE_SH, fx.repo, ["journal", "--apply"]);
		assert.equal(r.status, 0, `rc ${r.status}: ${r.stdout} ${r.stderr}`);
		assert.ok(r.stdout.includes("within the keep floor"), `the no-op names the keep floor: ${r.stdout}`);
		assert.ok(r.stdout.includes("nothing to move"), `the no-op reports nothing-to-move: ${r.stdout}`);
		assert.deepEqual(readFileSync(journalPath), before, "the journal is byte-identical — the entry count is untouched");
		assert.ok(!existsSync(path.join(fx.repo, "docs", "archive")), "no archive is written");
	} finally { fx.cleanup(); }
});
