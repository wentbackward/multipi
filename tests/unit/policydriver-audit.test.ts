import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import test from "node:test";
import path from "node:path";
import { mintToken, writeTokenFile, tokenDirFor, tokenFileName } from "../../extension/src/approvals.ts";
import { BASE_CONFIG, makeFixture, type Fixture } from "../fixtures.ts";

/**
 * #55 (folded-in adjacent park): `policydriver.ts` used to re-derive the audit log path
 * from a FRESH config load on EVERY audit append, and a null path was dropped silently.
 * Contract now: the path is resolved once per invocation from the loaded config, and the
 * unresolvable case routes through the audit-degraded warning (exactly once) instead of
 * vanishing — while the verdict itself always still prints (audit failures never break a
 * verdict, the hook's rule).
 *
 * Offline: the driver is spawned as a plain `node` process against a hermetic fixture
 * (its documented CLI; the shims drive it the same way).
 */
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const DRIVER = path.join(ROOT, "extension", "src", "policydriver.ts");

const DENY_PERMS = JSON.stringify({ permissions: { deny: ["Bash(badcmd:*)"], ask: [], allow: [] } });

function seedPerms(fx: Fixture): void {
	writeFileSync(path.join(fx.repo, "permissions.json"), DENY_PERMS);
}

function runDriver(fx: Fixture, command: string, extraEnv: Record<string, string> = {}): { stdout: string; stderr: string; status: number } {
	const env: NodeJS.ProcessEnv = { ...process.env, MULTIPI_HOME: path.join(fx.dir, "home") };
	// Hermetic against the approval machinery (#225): an ambient POLICY_SIGNING_SECRET on the
	// dev machine would make every ask verdict consult the token store. Token legs opt in.
	delete env.POLICY_SIGNING_SECRET;
	Object.assign(env, extraEnv);
	const r = spawnSync(process.execPath, [DRIVER, "--root", fx.repo, "--command", command], {
		encoding: "utf8", env, cwd: fx.repo,
	});
	return { stdout: r.stdout, stderr: r.stderr, status: r.status ?? -1 };
}

const auditLog = (fx: Fixture): string => path.join(fx.dir, "home", "proj", "logs", "policy-audit.jsonl");

// --- #225: an ask verdict consults the approval store before blocking (shim layer) --------
// The driver is the P3 consumer the shims ride: same consumeApproval entry as the hook,
// same verdict order, one audit family (layer=shim). ALLOW after a consumed token is what
// makes the shim exec the real binary — the singleshot guarantee travels with it.

const ASK_PERMS = JSON.stringify({ permissions: { deny: ["Bash(badcmd:*)"], ask: ["Bash(gh pr merge:*)"], allow: [] } });
const DRV_SECRET = "driver-test-signing-secret-not-a-real-credential";
const DRV_RULE = "Bash(gh pr merge:*)";
const DRV_DIRECTIVE = "ASK Bash(gh pr merge:*): gh pr merge 12. Operator approval required: run 'multipi-approve Bash(gh pr merge:*)' in your own shell, then retry.";

function seedAskPerms(fx: Fixture): void {
	writeFileSync(path.join(fx.repo, "permissions.json"), ASK_PERMS);
}

const drvTokenDir = (fx: Fixture): string => tokenDirFor(path.join(fx.dir, "home", "proj"));

function plantDrvToken(fx: Fixture, ruleId: string, over: Record<string, unknown> = {}): string {
	return writeTokenFile(drvTokenDir(fx), mintToken({ ruleId, ttlMinutes: 10, secret: DRV_SECRET, now: Date.now(), ...over }));
}

const drvLines = (fx: Fixture): Record<string, unknown>[] =>
	readFileSync(auditLog(fx), "utf8").trim().split("\n").map((l) => JSON.parse(l as string) as Record<string, unknown>);

const kinds = (fx: Fixture): Record<string, unknown>[] => drvLines(fx).filter((l) => l.kind === "consumed" || l.kind === "deny");

test("policydriver: an ask verdict with a live token prints ALLOW, spends it, and audits consumed (layer shim)", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		seedAskPerms(fx);
		const tok = plantDrvToken(fx, DRV_RULE);
		const r = runDriver(fx, "gh pr merge 12", { POLICY_SIGNING_SECRET: DRV_SECRET });
		assert.equal(r.status, 0);
		assert.equal(r.stdout, "ALLOW\n", "the shim execs the real binary on a consumed ask");
		assert.ok(!existsSync(tok), "the token is spent (singleshot at the driver)");
		const lines = drvLines(fx);
		const verdict = lines.find((l) => l.event === "verdict");
		assert.equal(verdict?.verdict, "ask", "the evaluator's ask is still recorded");
		assert.equal(verdict?.layer, "shim");
		const approvals = kinds(fx);
		assert.equal(approvals.length, 1);
		assert.equal(approvals[0].kind, "consumed");
		assert.equal(approvals[0].ruleId, DRV_RULE);
		assert.equal(approvals[0].layer, "shim");
		assert.equal(approvals[0].actionSummary, "gh pr merge 12");
	} finally { fx.cleanup(); }
});

test("policydriver: an ask verdict without a token blocks with the §6 directive and audits deny no-token", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		seedAskPerms(fx);
		const r = runDriver(fx, "gh pr merge 12", { POLICY_SIGNING_SECRET: DRV_SECRET });
		assert.ok(r.stdout.startsWith(`BLOCK\t${DRV_DIRECTIVE}`), `the directive is UNCHANGED by the wiring (${JSON.stringify(r.stdout)})`);
		const approvals = kinds(fx);
		assert.equal(approvals.length, 1);
		assert.equal(approvals[0].kind, "deny");
		assert.equal(approvals[0].reason, "no-token");
		assert.equal(approvals[0].layer, "shim");
	} finally { fx.cleanup(); }
});

test("policydriver: an expired token blocks the ask, audits deny expired, and stays in place", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		seedAskPerms(fx);
		const tok = plantDrvToken(fx, DRV_RULE, { now: Date.now() - 11 * 60_000 });
		const r = runDriver(fx, "gh pr merge 12", { POLICY_SIGNING_SECRET: DRV_SECRET });
		assert.ok(r.stdout.startsWith("BLOCK\tASK"), "an expired token never passes");
		const approvals = kinds(fx);
		assert.equal(approvals.length, 1);
		assert.equal(approvals[0].reason, "expired");
		assert.ok(existsSync(tok), "an expired token is evidence, not consumed");
	} finally { fx.cleanup(); }
});

test("policydriver: a bad-hmac token blocks the ask, audits deny bad-hmac, and stays in place", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		seedAskPerms(fx);
		const tok = plantDrvToken(fx, DRV_RULE);
		const body = JSON.parse(readFileSync(tok, "utf8")) as Record<string, unknown>;
		body.hmac = "0".repeat(64);
		writeFileSync(tok, JSON.stringify(body));
		const r = runDriver(fx, "gh pr merge 12", { POLICY_SIGNING_SECRET: DRV_SECRET });
		assert.ok(r.stdout.startsWith("BLOCK\tASK"), "a forged token never passes");
		const approvals = kinds(fx);
		assert.equal(approvals.length, 1);
		assert.equal(approvals[0].reason, "bad-hmac");
		assert.ok(existsSync(tok), "the forge stays auditable evidence");
	} finally { fx.cleanup(); }
});

test("policydriver: a foreign-rule token blocks the ask, audits deny foreign-rule", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		seedAskPerms(fx);
		// The file is NAMED for the asked rule but carries another rule's token.
		const foreign = mintToken({ ruleId: "Bash(git tag *)", ttlMinutes: 10, secret: DRV_SECRET, now: Date.now() });
		mkdirSync(drvTokenDir(fx), { recursive: true });
		writeFileSync(path.join(drvTokenDir(fx), tokenFileName(DRV_RULE)), JSON.stringify(foreign));
		const r = runDriver(fx, "gh pr merge 12", { POLICY_SIGNING_SECRET: DRV_SECRET });
		assert.ok(r.stdout.startsWith("BLOCK\tASK"), "a misdirected token never passes");
		const approvals = kinds(fx);
		assert.equal(approvals.length, 1);
		assert.equal(approvals[0].reason, "foreign-rule");
	} finally { fx.cleanup(); }
});

test("policydriver: singleshot end to end — the first ask consumes, the second blocks no-token", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		seedAskPerms(fx);
		plantDrvToken(fx, DRV_RULE);
		const first = runDriver(fx, "gh pr merge 12", { POLICY_SIGNING_SECRET: DRV_SECRET });
		assert.equal(first.stdout, "ALLOW\n", "the first call passes on the live token");
		const second = runDriver(fx, "gh pr merge 12", { POLICY_SIGNING_SECRET: DRV_SECRET });
		assert.ok(second.stdout.startsWith("BLOCK\tASK"), "the retry blocks: the token is spent");
		const approvals = kinds(fx);
		assert.equal(approvals.filter((l) => l.kind === "consumed").length, 1, "one consumption, ever");
		assert.equal(approvals.filter((l) => l.reason === "no-token").length, 1, "the spent retry audits no-token");
	} finally { fx.cleanup(); }
});

test("policydriver: a deny verdict never consults the approval store (a token cannot buy a deny)", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		seedAskPerms(fx);
		const tok = plantDrvToken(fx, "Bash(badcmd:*)");
		const r = runDriver(fx, "badcmd x", { POLICY_SIGNING_SECRET: DRV_SECRET });
		assert.ok(r.stdout.startsWith("BLOCK\tDENIED Bash(badcmd:*):"), "the deny holds");
		assert.ok(existsSync(tok), "the token is untouched — denies consume nothing");
		assert.equal(kinds(fx).length, 0, "no approval line on a deny verdict");
	} finally { fx.cleanup(); }
});

test("policydriver: no resolvable secret ⇒ the ask blocks as before and writes no approval line (bootstrap)", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		seedAskPerms(fx);
		// runDriver deleted POLICY_SIGNING_SECRET and the fixture has no keyring: nothing could
		// verify, so there is no attempt — the directive still guides the operator's first mint.
		const r = runDriver(fx, "gh pr merge 12");
		assert.ok(r.stdout.startsWith(`BLOCK\t${DRV_DIRECTIVE}`), "the ask blocks");
		assert.equal(kinds(fx).length, 0, "no approval line when no secret resolves");
	} finally { fx.cleanup(); }
});

test("policydriver loads the config exactly ONCE per invocation (#55 review: audit path and store dir share one load)", () => {
	// White-box pin for a structural requirement the behaviour tests cannot see: a second
	// loadConfig would still pass every behavioural test (the config cannot change under a
	// running process), so the "one load" contract is pinned where it lives — in the source.
	// The .pi mirror is byte-identical (installsync), so this one file pins both.
	const src = readFileSync(DRIVER, "utf8");
	const calls = src.match(/\bloadConfig\s*\(/g) ?? [];
	assert.equal(calls.length, 1,
		`exactly one loadConfig call site (found ${calls.length}): main() derives the audit path and the store dir from the SAME load`);
	assert.ok(!src.includes("auditLogPath"), "the per-append auditLogPath resolver is gone");
});

test("policydriver: a resolved audit path receives the verdict line and warns nothing", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		seedPerms(fx);
		const r = runDriver(fx, "badcmd x");
		assert.equal(r.status, 0, "the driver exits 0 when it decides");
		assert.ok(r.stdout.startsWith("BLOCK\tDENIED Bash(badcmd:*):"), `the deny line prints (${JSON.stringify(r.stdout)})`);
		assert.equal(r.stderr, "", "a resolvable audit path does not warn");
		const lines = readFileSync(auditLog(fx), "utf8").trim().split("\n").map((l) => JSON.parse(l as string));
		assert.equal(lines.length, 1, "exactly one verdict line");
		assert.equal(lines[0].layer, "shim");
		assert.equal(lines[0].verdict, "deny");
	} finally { fx.cleanup(); }
});

test("policydriver: an unresolvable audit path warns DEGRADED once and the verdict still prints", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		seedPerms(fx);
		// A PRESENT-BUT-CORRUPT .devloop.json: loadConfig returns null, so no logs dir can be
		// resolved — the exact case the silent-skip used to swallow.
		writeFileSync(fx.config, "{broken");
		const r = runDriver(fx, "badcmd x");
		assert.equal(r.status, 0, "the driver exits 0 when it decides");
		assert.ok(r.stdout.startsWith("BLOCK\tDENIED policy:unusable:"), `the fail-closed deny prints (${JSON.stringify(r.stdout)})`);
		const auditWarns = r.stderr.split("\n").filter((l) => l.includes("audit"));
		assert.equal(auditWarns.length, 1, `exactly one audit-degraded warning (${JSON.stringify(r.stderr)})`);
		assert.ok(auditWarns[0].includes("DEGRADED"), "the warning names the degraded audit");
		assert.ok(!existsSync(auditLog(fx)), "nowhere to write: no audit file appears");
	} finally { fx.cleanup(); }
});
