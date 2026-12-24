import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { scrubPolicyShims } from "../fixtures.ts";
import { LOOP_RULES_FILE, readLoopRules, escalationCitesRule } from "../../extension/src/looprules.ts";

/**
 * The absorb-or-block escalation filter (#452), pinned at its three surfaces:
 *   - the rules reader (LOOP-RULES.md path + entry count, the absent case),
 *   - the escalation citation grammar (a rule ID or the ruleless tag),
 *   - the installer seed (a fresh target gets rule #1; an existing file is never
 *     overwritten — the rules file is project policy, like .devloop.json).
 * Regressions prevented: a status that hides the rules file, a citation check that
 * rejects every report (or accepts every report), an installer that clobbers the
 * project's own process rules on an upgrade.
 */
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const INSTALL = path.join(ROOT, "scripts", "install.sh");
const TEMPLATE = path.join(ROOT, "templates", "LOOP-RULES.md");

/** PATH minus every entry whose git or gh is an interpreted script (tests/fixtures.ts). */
const SCRUBBED_PATH = scrubPolicyShims(process.env.PATH ?? "");

const SEED_TEXT = [
	"# LOOP-RULES.md — process rules",
	"",
	"## Rules",
	"",
	"1 | 2026-12-24 | loop-wide | ticket #452 | A finding stops the loop ONLY IF continuing would fundamentally impact the system design. | a style nit parks under the polish tail",
	"",
].join("\n");

// --- the reader: path + entry count, the absent case -------------------------

test("readLoopRules counts the entry lines and names an absent file instead of failing", () => {
	const dir = mkdtempSync(path.join(os.tmpdir(), "looprules-read-"));
	try {
		const file = path.join(dir, LOOP_RULES_FILE);
		// Absent: the view names the path the file would have, present=false, zero entries.
		const missing = readLoopRules(dir);
		assert.equal(missing.file, file);
		assert.equal(missing.present, false);
		assert.equal(missing.entries, 0);
		// Present: the header and the "## Rules" heading are NOT entries; entry lines are.
		writeFileSync(file, SEED_TEXT);
		const one = readLoopRules(dir);
		assert.equal(one.present, true);
		assert.equal(one.entries, 1, `the entry line must count once:\n${SEED_TEXT}`);
		writeFileSync(file, `${SEED_TEXT}2 | 2026-12-24 | loop-wide | ticket #452 | second entry | example\n`);
		assert.equal(readLoopRules(dir).entries, 2, "a second entry line counts");
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});

// --- the citation grammar ----------------------------------------------------

test("escalationCitesRule accepts a rule ID or the ruleless tag; bare prose does not pass", () => {
	// Citations: "rule <n>", "rule #<n>", the plural form, and the ruleless tag.
	assert.ok(escalationCitesRule("Blocked on the credential seam. See LOOP-RULES rule 3."), "rule <n>");
	assert.ok(escalationCitesRule("Applying rule #1 (absorb-or-block): the debt is absorbed."), "rule #<n>");
	assert.ok(escalationCitesRule("rules 2 and 5 both speak to this"), "the plural form");
	assert.ok(escalationCitesRule("ruleless — genuine uncertainty: the cap rule is ambiguous."), "the ruleless tag");
	// Not citations: a blocked reason with no reference, and a file reference with no rule ID.
	assert.ok(!escalationCitesRule("Blocked: the store directory lies inside the repository."), "a bare blocked reason");
	assert.ok(!escalationCitesRule("See LOOP-RULES.md for the process rules."), "a file reference with no rule ID");
	assert.ok(!escalationCitesRule(""), "empty text");
});

// --- the installer seed ------------------------------------------------------

function gitInitRepo(dir: string): void {
	const r = spawnSync("git", ["init", "-q", "-b", "main"], { cwd: dir, encoding: "utf8", env: { PATH: SCRUBBED_PATH, HOME: dir } });
	assert.equal(r.status, 0, `git init failed: ${r.stderr}`);
}

function runInstall(target: string): void {
	const r = spawnSync("bash", [INSTALL, target], {
		encoding: "utf8",
		timeout: 120_000,
		env: { PATH: SCRUBBED_PATH, HOME: path.join(target, "..", "home") },
	});
	assert.equal(r.status, 0, `install.sh failed: ${r.stderr}`);
}

test("install seeds LOOP-RULES.md with rule #1 on a fresh target, and never overwrites an existing one", () => {
	const dir = mkdtempSync(path.join(os.tmpdir(), "looprules-install-"));
	try {
		mkdirSync(path.join(dir, "home"), { recursive: true });
		const target = path.join(dir, "proj");
		mkdirSync(target);
		gitInitRepo(target);
		// Fresh target: the seed lands with rule #1 (the absorb-or-block wording).
		runInstall(target);
		const seeded = path.join(target, LOOP_RULES_FILE);
		assert.ok(existsSync(seeded), "install.sh must seed LOOP-RULES.md at the target root");
		const text = readFileSync(seeded, "utf8");
		assert.match(text, /^1 \| \d{4}-\d{2}-\d{2} \|/m, "the seed carries entry line rule #1");
		assert.match(text, /absorb-or-block/i, "the seed carries the absorb-or-block rule");
		assert.ok(existsSync(TEMPLATE), "the seed source templates/LOOP-RULES.md must exist");
		// An existing rules file is PROJECT POLICY: a re-run (upgrade) keeps it byte-for-byte.
		const owned = "# LOOP-RULES.md — process rules\n\n1 | 2026-01-01 | loop-wide | operator | the operator's own rule | example\n";
		writeFileSync(seeded, owned);
		runInstall(target);
		assert.equal(readFileSync(seeded, "utf8"), owned, "an upgrade must never overwrite the project's rules file");
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});
