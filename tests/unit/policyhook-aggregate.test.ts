// Aggregating block messages at the HOOK layer (ticket #454; design
// docs/superpowers/specs/2026-12-23-permissions-experience-design.md §4.4).
// When a call asks, the block message lists every rule id the call will ask for:
// the blocking layer FIRST (the §6 directive, unchanged), then every statically
// predictable layer — the shim layer, predicted from the command string through the
// ONE classifier source (scripts/policy-shims/lib/classify.sh, spawned via its CLI).
// Pinned here:
//   - a predicted shim ASK joins the directive with its own exact mint command,
//   - a predicted shim DENY is named as NOT grantable (no mint command — a token
//     cannot buy a deny; the agent must not mint into a wall),
//   - a "may ask" (possible) prediction stays OUT of the block message (explain
//     carries it; "will ask" is the bar for a mint directive),
//   - a DENY verdict carries no aggregation (the rule is "when a call asks"),
//   - no classifier installed ⇒ the plain §6 directive verbatim, SILENTLY (graceful
//     degrade: no shim layer exists to predict there),
//   - an installed-but-CORRUPT classifier ⇒ the same plain directive, with ONE
//     diagnostic warning (review-454 fold-in: silent corruption is undiagnosable).
//
// Offline: bash only; the fixture's enforcer never consults a live service.
import assert from "node:assert/strict";
import test from "node:test";
import { copyFileSync, mkdirSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { createPolicyEnforcer, type PolicyEnforcer } from "../../extension/src/policyhook.ts";
import { BASE_CONFIG, makeFixture, type Fixture } from "../fixtures.ts";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const CLASSIFY_SRC = path.join(ROOT, "scripts", "policy-shims", "lib", "classify.sh");

function seed(permsJson: string, withClassifier: boolean, warns?: string[]): { fx: Fixture; f: PolicyEnforcer } {
	const fx = makeFixture(BASE_CONFIG);
	const env: NodeJS.ProcessEnv = { ...process.env, MULTIPI_HOME: path.join(fx.dir, "home") };
	delete env.POLICY_SIGNING_SECRET; // hermetic: no ambient secret makes asks consult the store
	writeFileSync(path.join(fx.repo, "permissions.json"), permsJson);
	if (withClassifier) {
		const lib = path.join(fx.repo, "scripts", "policy-shims", "lib");
		mkdirSync(lib, { recursive: true });
		copyFileSync(CLASSIFY_SRC, path.join(lib, "classify.sh"));
	}
	const f = createPolicyEnforcer({ root: fx.repo, env, warn: (m) => { if (warns) warns.push(m); } });
	return { fx, f };
}

const PERMS = (o: { deny?: string[]; ask?: string[]; allow?: string[] }): string =>
	JSON.stringify({ permissions: { deny: o.deny ?? [], ask: o.ask ?? [], allow: o.allow ?? [] } });

const block = (f: PolicyEnforcer, command: string): string | undefined =>
	f.onToolCall({ toolName: "bash", input: { command }, sessionId: "agg" })?.reason;

test("an ask block aggregates the shim layer's predicted ask with its exact mint command", () => {
	const { fx, f } = seed(PERMS({ ask: ["Bash(git tag *)"] }), true);
	try {
		assert.equal(
			block(f, "git tag -a v454-x -m rel"),
			"ASK Bash(git tag *): bash: git tag -a v454-x -m rel. Operator approval required: run 'multipi-approve Bash(git tag *)' in your own shell, then retry." +
				" Static prediction: the shim layer also asks policy:git-tag. Mint it too: run 'multipi-approve policy:git-tag' in your own shell.",
			"the directive stays byte-stable; the aggregation appends one sentence per predicted class",
		);
	} finally { fx.cleanup(); }
});

test("an ask block names a predicted structural deny as not grantable — no mint command", () => {
	const { fx, f } = seed(PERMS({ ask: ["Bash(git push *)"] }), true);
	try {
		const reason = block(f, "git push origin main");
		assert.equal(
			reason,
			"ASK Bash(git push *): bash: git push origin main. Operator approval required: run 'multipi-approve Bash(git push *)' in your own shell, then retry." +
				" Static prediction: the shim layer denies policy:base-branch — a structural deny; no token lifts it. This call still fails after the mint.",
			"a predicted deny is named, labelled, and never offered as a mint; the sentence stands alone — no 'also asks' precedes it (review-454 fold-in)",
		);
		assert.ok(!reason!.includes("multipi-approve policy:base-branch"), "a deny gets no mint command");
	} finally { fx.cleanup(); }
});

test("a possible (may-ask) prediction stays out of the block message", () => {
	const { fx, f } = seed(PERMS({ ask: ["Bash(git push *)"] }), true);
	try {
		assert.equal(
			block(f, "git push origin v454-b"),
			"ASK Bash(git push *): bash: git push origin v454-b. Operator approval required: run 'multipi-approve Bash(git push *)' in your own shell, then retry.",
			"a bare push name may resolve to a tag — explain says MAY ASK; the mint directive needs a WILL ASK",
		);
	} finally { fx.cleanup(); }
});

test("a deny verdict carries no aggregation (the rule is: when a call asks)", () => {
	const { fx, f } = seed(PERMS({ deny: ["Bash(gh repo delete:*)"] }), true);
	try {
		assert.equal(
			block(f, "gh repo delete example-org/example-repo"),
			"DENIED Bash(gh repo delete:*): denied by rule: Bash(gh repo delete:*)",
			"the deny line is untouched — a deny is not mintable and needs no batch",
		);
	} finally { fx.cleanup(); }
});

test("no classifier installed ⇒ the plain §6 directive verbatim, silently (degrade, never crash)", () => {
	const warns: string[] = [];
	const { fx, f } = seed(PERMS({ ask: ["Bash(git tag *)"] }), false, warns);
	try {
		assert.equal(
			block(f, "git tag -a v454-x -m rel"),
			"ASK Bash(git tag *): bash: git tag -a v454-x -m rel. Operator approval required: run 'multipi-approve Bash(git tag *)' in your own shell, then retry.",
			"without the shims installed there is no second layer to predict",
		);
		assert.equal(warns.length, 0, "an ABSENT classifier is the documented graceful path — no warning");
	} finally { fx.cleanup(); }
});

test("an installed-but-CORRUPT classifier degrades to the plain directive with ONE diagnostic warning", () => {
	const warns: string[] = [];
	const { fx, f } = seed(PERMS({ ask: ["Bash(git tag *)"] }), true, warns);
	try {
		// Corruption: the installer-owned classifier EXISTS but fails (review-454
		// fold-in: it used to degrade silently, same as absent — undiagnosable).
		writeFileSync(path.join(fx.repo, "scripts", "policy-shims", "lib", "classify.sh"), "#!/usr/bin/env bash\nexit 3\n");
		const reason = block(f, "git tag -a v458-c -m rel");
		assert.equal(
			reason,
			"ASK Bash(git tag *): bash: git tag -a v458-c -m rel. Operator approval required: run 'multipi-approve Bash(git tag *)' in your own shell, then retry.",
			"the directive stands alone — no prediction, never a crash",
		);
		assert.equal(warns.length, 1, `exactly ONE diagnostic warning; got: ${JSON.stringify(warns)}`);
		assert.match(warns[0], /classify\.sh/, "the warning names the failing classifier");
		block(f, "git tag -a v458-d -m rel"); // a second ask must not add warn spam
		assert.equal(warns.length, 1, "the warning fires once per session, not per call");
	} finally { fx.cleanup(); }
});
