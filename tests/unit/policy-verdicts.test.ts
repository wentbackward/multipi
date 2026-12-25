// The classifier verdict pin (#468): the representative command set of THIS repo's
// live permissions.json driven through the ONE evaluator (extension/src/policy.ts),
// pinning verdict + deciding rule id for every class. The classifier is the
// deterministic core of the permission model: it reports allow/deny/ask plus the
// rule that decided, and nothing blocks. Drift in the matching or in the rule set
// reddens this pin.
//
// The rows also carry the REMOVAL pins: the command-machinery rules of the old
// model (the minter CLI, the token store, the signing secret) are gone from the
// rule set — their commands fall to the default posture with no rule id.
//
// Offline: pure evaluate() over the committed config + permissions.json, no
// fixture install, no service, no network.
import assert from "node:assert/strict";
import test from "node:test";
import { writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { makeFixture } from "../fixtures.ts";
import { loadPolicy, evaluate, RULE_POLICY_UNUSABLE } from "../../extension/src/policy.ts";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(HERE, "..", "..");

/** The LIVE policy: this repo's committed .devloop.json + armed permissions.json. */
function livePolicy() {
	const p = loadPolicy(ROOT);
	assert.equal(p.ok, true, `the live policy must load: ${p.error ?? ""}`);
	assert.equal(p.hasPermissionsFile, true, "this repo arms its policy (permissions.json committed)");
	return p;
}

const ev = (command: string) => evaluate(livePolicy(), { actor: "verdict-pin", tool: "bash", command });
const evRead = (p: string) => evaluate(livePolicy(), { actor: "verdict-pin", tool: "read", paths: [p] });
const evEdit = (p: string) => evaluate(livePolicy(), { actor: "verdict-pin", tool: "edit", paths: [p] });

// --- deny: the agent stops (a chat "yes" does NOT lift a deny) ------------------

const DENY_ROWS: Array<[string, string]> = [
	["sudo reboot", "Bash(sudo:*)"],
	["git push --force origin feat", "Bash(*git*push*--force*)"],
	["git push -f origin feat", "Bash(*git*push* -f *)"],
	["git reset --hard origin", "Bash(git reset --hard origin:*)"],
	["rm -rf /", "Bash(rm -rf /:*)"],
	["rm -rf ~", "Bash(rm -rf ~:*)"],
	["gh repo delete org/repo", "Bash(gh repo delete:*)"],
	["gh pr merge 5 --admin", "Bash(*gh pr merge*--admin*)"],
	["gh auth token", "Bash(gh auth token:*)"],
];

for (const [command, ruleId] of DENY_ROWS) {
	test(`the classifier denies "${command}" by the rule ${ruleId}`, () => {
		const d = ev(command);
		assert.equal(d.verdict, "deny", `verdict drift on "${command}"`);
		assert.equal(d.ruleId, ruleId, `deciding rule drift on "${command}"`);
	});
}

test("the classifier denies reading ./.env by Read(./.env) and editing .env.local by Edit(./.env.*)", () => {
	const r = evRead("./.env");
	assert.equal(r.verdict, "deny");
	assert.equal(r.ruleId, "Read(./.env)");
	const e = evEdit(".env.local");
	assert.equal(e.verdict, "deny");
	assert.equal(e.ruleId, "Edit(./.env.*)");
});

// --- ask: the agent asks the operator in chat; a "yes" permits that instance ----

const ASK_ROWS: Array<[string, string]> = [
	["scripts/cleanup-worktrees.sh --apply", "Bash(*cleanup-worktrees.sh *--apply*)"],
	["git tag -a v1.0.0 -m release", "Bash(git tag -a*)"],
	["git tag -d v1.0.0", "Bash(git tag -d*)"],
	["git push --tags origin feat", "Bash(*git*push*--tags*)"],
	["git push origin refs/tags/v1.0.0", "Bash(*push* refs/tags/*)"],
	["gh pr merge 12 --squash", "Bash(*gh pr merge*)"],
	["git push origin main", "Bash(*git push* main)"],
	["gh release create v1.0.0", "Bash(gh release create *)"],
];

for (const [command, ruleId] of ASK_ROWS) {
	test(`the classifier asks for "${command}" by the rule ${ruleId}`, () => {
		const d = ev(command);
		assert.equal(d.verdict, "ask", `verdict drift on "${command}"`);
		assert.equal(d.ruleId, ruleId, `deciding rule drift on "${command}"`);
	});
}

// --- allow: the agent does it, no question --------------------------------------

const ALLOW_ROWS: Array<[string, string]> = [
	["git status --short", "Bash(git status *)"],
	["git log -3", "Bash(git log *)"],
	["gh issue view 5", "Bash(gh issue view *)"],
	["git push -u origin HEAD", "Bash(git push -u origin HEAD)"],
	["npx tsc --noEmit", "Bash(npx tsc --noEmit)"],
];

for (const [command, ruleId] of ALLOW_ROWS) {
	test(`the classifier allows "${command}" by the rule ${ruleId}`, () => {
		const d = ev(command);
		assert.equal(d.verdict, "allow", `verdict drift on "${command}"`);
		assert.equal(d.ruleId, ruleId, `deciding rule drift on "${command}"`);
	});
}

// --- the removal pins: the token machinery left no rules behind ------------------

test("the minter command falls to the posture — the self-mint deny rule is gone", () => {
	const d = ev("scripts/multipi-approve policy:git-tag");
	assert.equal(d.verdict, "allow", "no rule may deny the retired minter — the machinery is removed, not re-lawed");
	assert.equal(d.ruleId, undefined, "a posture default carries no rule id");
});

test("token-store and secret paths fall to the posture — their deny rules are gone", () => {
	for (const p of ["~/.multipi/proj/dev-loop-tokens/abc.tok", "~/.multipi/proj/policy-secret"]) {
		const r = evRead(p);
		assert.equal(r.verdict, "allow", `read ${p}: the token-machinery denials are gone`);
		assert.equal(r.ruleId, undefined);
	}
	const e = evEdit("~/.multipi/proj/dev-loop-tokens/abc.tok");
	assert.equal(e.verdict, "allow", "edit of a token path falls to the posture too");
	assert.equal(e.ruleId, undefined);
});

// --- posture + fail-closed (fixture: the live files cannot be bent) ---------------

test("an unmatched command follows the default posture with no rule id", () => {
	const d = ev("ls -la");
	assert.equal(d.verdict, "allow");
	assert.equal(d.ruleId, undefined);
	assert.match(d.reason ?? "", /posture/);
});

test("a corrupt permissions.json fails closed: the classifier denies everything", () => {
	const fx = makeFixture("{}");
	try {
		writeFileSync(path.join(fx.repo, "permissions.json"), "{ not json");
		const p = loadPolicy(fx.repo);
		assert.equal(p.ok, false);
		const d = evaluate(p, { actor: "verdict-pin", tool: "bash", command: "git status" });
		assert.equal(d.verdict, "deny");
		assert.equal(d.ruleId, RULE_POLICY_UNUSABLE);
	} finally { fx.cleanup(); }
});