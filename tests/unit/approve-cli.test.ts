// #54 should-fix 4: `multipi-approve --target ""` must be rejected at PARSE time.
// An explicit empty --target previously widened silently to "*" (the widest possible
// scope) — fail closed instead. Run hermetically from an empty temp dir: the parse
// guard fires before config load, so nothing reads or writes real state.
import assert from "node:assert/strict";
import test, { type TestContext } from "node:test";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { BASE_CONFIG, makeFixture } from "../fixtures.ts";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const SCRIPT = path.join(ROOT, "scripts", "multipi-approve");
const RULE = "Bash(git tag *)";

interface ExecErr extends Error { status: number | null; stderr: NodeJS.ArrayBufferView | string; }

/** The exit-2 + stderr pair for a failing script invocation. */
function fail(cwd: string, args: string[]): ExecErr {
	try {
		execFileSync("bash", [SCRIPT, ...args], { cwd, stdio: "pipe" });
	} catch (e) {
		return e as ExecErr;
	}
	assert.fail(`expected ${args.join(" ")} to fail`);
}

test("multipi-approve: an explicit EMPTY --target is rejected at parse time (exit 2, error names the option)", (t) => {
	const dir = mkdtempSync(path.join(os.tmpdir(), "multipi-approve-cli-"));
	t.after(() => rmSync(dir, { recursive: true, force: true }));
	const err = fail(dir, [RULE, "--target", ""]);
	assert.equal(err.status, 2, "usage/environment errors are exit code 2");
	assert.match(String(err.stderr), /--target/, "the error names the offending option");
	assert.match(String(err.stderr), /empty/, "the error says the value must not be empty");
});

test("multipi-approve: a NON-empty --target passes the parse stage (fails later, at config load — not at parse)", (t) => {
	const dir = mkdtempSync(path.join(os.tmpdir(), "multipi-approve-cli-"));
	t.after(() => rmSync(dir, { recursive: true, force: true }));
	// From an empty, non-git temp dir the script gets past parsing and dies at
	// `dl_load_config required` — proof the guard does not over-block real values.
	const err = fail(dir, [RULE, "--target", "main"]);
	assert.equal(err.status, 2);
	assert.match(String(err.stderr), /not inside a git repository|no config at/, "the failure is the config load, not the parse stage");
});

// --- review-457 fold-in: a blank rule id is a parse-time usage error -------------------

test("multipi-approve: an EMPTY or whitespace-only rule id is rejected at parse time (exit 2, names the blank id)", (t) => {
	const dir = mkdtempSync(path.join(os.tmpdir(), "multipi-approve-cli-"));
	t.after(() => rmSync(dir, { recursive: true, force: true }));
	// From an empty temp dir the parse guard fires BEFORE the config load: the error
	// names the blank rule id. Previously a blank id reached node and failed there
	// ("mintToken: ruleId must be a non-blank string") with no usage output — while
	// the sibling empty-`--target` guard already rejects at parse time.
	for (const blank of ["", " ", "\t "]) {
		const err = fail(dir, [blank]);
		assert.equal(err.status, 2, `blank rule id ${JSON.stringify(blank)}: exit code 2`);
		assert.match(String(err.stderr), /must not be blank/, "the error names the blank rule id");
		assert.doesNotMatch(String(err.stderr), /not inside a git repository|no config at|mintToken/, "the guard fires at parse time, before the config load and before node");
	}
	// A blank id anywhere in a batch rejects the WHOLE batch at parse time.
	const err = fail(dir, [RULE, "  "]);
	assert.equal(err.status, 2);
	assert.match(String(err.stderr), /must not be blank/);
});

// --- #457: help shows both rule-id forms, the worked examples, and the notes -------

test("multipi-approve: --help shows both rule-id forms, the two worked examples, and the per-layer/singleshot notes", (t) => {
	const dir = mkdtempSync(path.join(os.tmpdir(), "multipi-approve-help-"));
	t.after(() => rmSync(dir, { recursive: true, force: true }));
	const out = execFileSync("bash", [SCRIPT, "--help"], { cwd: dir, stdio: "pipe" }).toString();
	assert.match(out, /policy:git-tag/, "the named structural id form appears");
	assert.match(out, /Bash\(\*gh pr merge\*\)/, "the raw pattern form quotes permissions.json's ask-list merge-verb rule verbatim");
	assert.match(out, /multipi-approve policy:git-tag/, "worked example 1: the named structural id");
	assert.match(out, /multipi-approve 'Bash\(\*gh pr merge\*\)'/, "worked example 2: the raw pattern");
	assert.match(out, /both layers/i, "the per-layer token note appears (a command asking at both layers needs a token per layer)");
	assert.match(out, /singleshot/i, "the singleshot consumption note appears");
});

// --- #457: multi-rule minting (design spec 2026-12-23 §4.4) -------------------------

interface MintSetup {
	cwd: string;               // the fixture repo — the CLI runs from here
	env: NodeJS.ProcessEnv;    // MULTIPI_HOME + a FIXTURE signing secret (never a real credential)
	tokDir: string;            // <MULTIPI_HOME>/<repo>/dev-loop-tokens
}

/** Hermetic mint setup: fixture git repo + config, a temp MULTIPI_HOME, a fixture
 * signing secret. Tokens land under the temp home, never in the repo or the real home. */
function mintSetup(t: TestContext): MintSetup {
	const f = makeFixture(BASE_CONFIG);
	t.after(f.cleanup);
	const home = path.join(f.dir, "operator-home");
	return {
		cwd: f.repo,
		env: { ...process.env, MULTIPI_HOME: home, POLICY_SIGNING_SECRET: "fixture-operator-secret-not-a-real-credential" },
		tokDir: path.join(home, path.basename(f.repo), "dev-loop-tokens"),
	};
}

function mint(s: MintSetup, args: string[]): string {
	return execFileSync("bash", [SCRIPT, ...args], { cwd: s.cwd, env: s.env, stdio: "pipe" }).toString();
}

function mintFail(s: MintSetup, args: string[]): { status: number | null; stdout: string; stderr: string } {
	try {
		execFileSync("bash", [SCRIPT, ...args], { cwd: s.cwd, env: s.env, stdio: "pipe" });
	} catch (e) {
		const err = e as { status?: number | null; stdout?: Buffer; stderr?: Buffer };
		return { status: err.status ?? null, stdout: (err.stdout?.toString() ?? ""), stderr: (err.stderr?.toString() ?? "") };
	}
	assert.fail(`expected ${args.join(" ")} to fail`);
}

/** Visible (non-hidden) FILES in the token dir; [] when the dir does not exist. The
 * hidden `.mint-<hex>` temps of a failed rename are crash residue — the module sweeps
 * them at the next consume attempt (approvals.ts), so they are not token files. A
 * pre-created DIRECTORY at a token path (the failure injection) is not a file either. */
function tokenFiles(tokDir: string): string[] {
	try {
		return readdirSync(tokDir, { withFileTypes: true }).filter((d) => d.isFile() && !d.name.startsWith(".")).map((d) => d.name);
	} catch {
		return [];
	}
}

test("multipi-approve: several rule ids mint one token file per rule, sequentially (--target/--ttl apply to the whole batch)", (t) => {
	const s = mintSetup(t);
	// --ttl sits BETWEEN two ids: options interleave with the rule ids.
	const out = mint(s, ["policy:git-tag", "--ttl", "1", "policy:tag-push", "Bash(*gh pr merge*)"]);
	assert.deepEqual(
		tokenFiles(s.tokDir).sort(),
		["Bash__gh_pr_merge__.tok", "policy_git-tag.tok", "policy_tag-push.tok"],
		"N ids yield N token files",
	);
	for (const [name, rule] of [
		["policy_git-tag.tok", "policy:git-tag"],
		["policy_tag-push.tok", "policy:tag-push"],
		["Bash__gh_pr_merge__.tok", "Bash(*gh pr merge*)"],
	] as const) {
		const tok = JSON.parse(readFileSync(path.join(s.tokDir, name), "utf8")) as { ruleId: string; targetScope: string; issuedAt: number; expiresAt: number };
		assert.equal(tok.ruleId, rule, "the payload carries the rule it was minted for");
		assert.equal(tok.targetScope, "*", "the default scope applies to every rule of the batch");
		assert.equal(tok.expiresAt - tok.issuedAt, 60_000, "--ttl 1 applies to every rule of the batch");
	}
	assert.equal(out.split("minted approval for rule").length - 1, 3, "one per-rule output block per rule");
	assert.equal(out.split("singleshot").length - 1, 1, "the invocation-level lines print once per batch");
});

test("multipi-approve: a mid-sequence failure removes the token files already written and names the failed rule", (t) => {
	const s = mintSetup(t);
	// Fail rule 2 deterministically: its token path pre-exists as a DIRECTORY, so the
	// atomic rename in writeTokenFile throws (rename file-onto-dir ⇒ EISDIR).
	mkdirSync(path.join(s.tokDir, "policy_tag-push.tok"), { recursive: true });
	const res = mintFail(s, ["Bash(git tag *)", "policy:tag-push", "Bash(*gh pr merge*)"]);
	assert.equal(res.status, 2, "a usage/environment failure is exit code 2");
	// The failure is a WRITE failure — the message must not mix "minting" and "writing"
	// (review-457 fold-in nit): the write verb names the failed step.
	assert.match(res.stderr, /writing the token for rule "policy:tag-push" failed/, "the error names the failed rule and the failed step");
	assert.match(res.stderr, /removed 1 token file/, "the error says the earlier write was rolled back");
	assert.deepEqual(tokenFiles(s.tokDir), [], "no token files from the invocation survive");
	assert.doesNotMatch(res.stdout, /minted approval/, "a rolled-back mint is never claimed as minted");
});

test("multipi-approve: a single rule id behaves as before — one file, today's six output lines", (t) => {
	const s = mintSetup(t);
	const out = mint(s, ["Bash(git tag *)"]);
	assert.deepEqual(tokenFiles(s.tokDir), ["Bash_git_tag___.tok"], "one token file");
	const tok = JSON.parse(readFileSync(path.join(s.tokDir, "Bash_git_tag___.tok"), "utf8")) as { ruleId: string; issuedAt: number; expiresAt: number };
	assert.equal(tok.ruleId, "Bash(git tag *)");
	assert.equal(tok.expiresAt - tok.issuedAt, 10 * 60_000, "the policy default TTL (10) applies");
	const lines = out.trimEnd().split("\n");
	assert.equal(lines.length, 6, "the single-rule output keeps today's six lines");
	assert.equal(lines[0], "multipi-approve: minted approval for rule Bash(git tag *)");
	assert.match(lines[1], /^  token:   \//, "the token path line");
	assert.equal(lines[2], "  scope:   *");
	assert.match(lines[3], /^  ttl:     10 minute\(s\) \(expires /);
	assert.match(lines[4], /POLICY_SIGNING_SECRET/, "the secret-source note");
	assert.match(lines[5], /singleshot/, "the singleshot note");
});

test("multipi-approve: a repeated rule id mints once (the duplicate is dropped, first occurrence wins)", (t) => {
	const s = mintSetup(t);
	const out = mint(s, ["policy:git-tag", "policy:git-tag"]);
	assert.deepEqual(tokenFiles(s.tokDir), ["policy_git-tag.tok"], "one file per DISTINCT rule");
	assert.equal(out.split("minted approval for rule").length - 1, 1, "one output block");
});

test("multipi-approve: an unknown option is still a parse-time usage error (exit 2)", (t) => {
	const dir = mkdtempSync(path.join(os.tmpdir(), "multipi-approve-cli-"));
	t.after(() => rmSync(dir, { recursive: true, force: true }));
	const err = fail(dir, ["--nope"]);
	assert.equal(err.status, 2, "the exit-code contract survives the multi-id parse rewrite");
	assert.match(String(err.stderr), /unknown option/, "options are still options, never rule ids");
});
