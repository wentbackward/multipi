// Measured verdicts over the release command set (ticket #453; design
// docs/superpowers/specs/2026-12-23-permissions-experience-design.md §5).
//
// The command set of a release rides BOTH enforcement layers: the P2 hook (the
// command STRING, this repo's live permissions.json) and the P3 shims (the real
// ARGV through the shared evaluator). This file drives each command through both
// layers on an armed fixture — makeFixture + install.sh + the installer-owned
// shims on PATH, fake-gh standing in for the service (the policy-acceptance
// pattern) — records per-layer verdict + rule id + exit code + execution, and
// PINS the table: any verdict or rule-id drift reddens the gate. The measured
// table is mirrored into the design doc's §9; the two must move together.
//
// The token experiment (design §5, third bullet) settles the §3 puzzle "one mint
// per action or per asking layer": a token is named by its rule id, and the two
// layers name a tag create by DIFFERENT ids (the hook's raw rule, the shim's
// structural id), so one mint satisfies one asking layer — a two-layer ask needs
// two mints. Pinned here end to end through the test seams (MULTIPI_APPROVE_NOW_MS
// clock, MULTIPI_HOME state dir, the keyring the minter creates).
//
// Offline: fake-gh only, no network, no real binary reached (the MULTIPI_SHIM_REAL_GH
// seam points at the stand-in; its calls.log is the execution evidence).
import assert from "node:assert/strict";
import test from "node:test";
import { execFileSync, spawnSync } from "node:child_process";
import { copyFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { makeFixture, type Fixture } from "../fixtures.ts";
import { createPolicyEnforcer, type PolicyEnforcer } from "../../extension/src/policyhook.ts";
import { loadPolicy, evaluate } from "../../extension/src/policy.ts";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(HERE, "..", "..");
const BASH = ["/usr/bin/bash", "/bin/bash"].find((p) => existsSync(p)) ?? "/bin/bash";
/** The offline gh stand-in — the shim seam target AND the execution oracle. */
const GH_FAKE = path.join(ROOT, "tests", "fake-gh");
/** The LIVE policy under measurement: this repo's armed permissions.json. */
const LIVE_PERMISSIONS = path.join(ROOT, "permissions.json");

/** An armed fixture config: an ordinary project PLUS the policy block (self-only). */
const ARMED_CONFIG = JSON.stringify({
	base_branch: "main",
	remote: "origin",
	fast_check: "test -f README.md",
	format: null,
	format_extensions: null,
	checks: [{ name: "unit", command: "true", heavy: false }],
	heavy: { slots: 2, poll_seconds: 1 },
	stop_gate: { require_clean_tree: true, max_blocks: 5 },
	merge: { method: "squash", delete_branch: true },
	policy: { posture: "allow", repos: ["self"], secondaries: [], token_ttl_minutes: 10 },
});

// --- fixture helpers ---------------------------------------------------------------------

const homeOf = (fx: Fixture): string => path.join(fx.dir, "home");
const stateOf = (fx: Fixture): string => path.join(homeOf(fx), path.basename(fx.repo));
const ghDirOf = (fx: Fixture): string => path.join(fx.dir, "gh");
const shimsOf = (fx: Fixture): string => path.join(fx.repo, "scripts", "policy-shims");

/** git with the rc captured instead of thrown (execFileSync throws on non-zero). */
function tryGit(cwd: string, ...args: string[]): { rc: number; out: string } {
	try {
		return { rc: 0, out: execFileSync("git", args, { cwd, encoding: "utf8" }) };
	} catch (e) {
		const err = e as { status?: number; stdout?: string };
		return { rc: err.status ?? -1, out: (err.stdout ?? "").toString() };
	}
}
const gitOut = (cwd: string, ...args: string[]): string => execFileSync("git", args, { cwd, encoding: "utf8" });

/** Build a fixture, install the loop into it (the installer-owned shims + driver),
 * arm the LIVE permissions.json next to the config. The policy both layers judge
 * against is the repo's own — measured, not a toy. */
function armFixture(): Fixture {
	const fx = makeFixture(ARMED_CONFIG);
	copyFileSync(LIVE_PERMISSIONS, path.join(fx.repo, "permissions.json"));
	execFileSync(BASH, [path.join(ROOT, "scripts", "install.sh"), fx.repo], { stdio: "pipe" });
	return fx;
}

// The table rows share ONE fixture (unique tag/branch names per row keep the rows
// independent); the token experiment gets its own (it mutates the token store).
let shared: { fx: Fixture; enforcer: PolicyEnforcer } | null = null;
function armed(): { fx: Fixture; enforcer: PolicyEnforcer } {
	if (shared) return shared;
	const fx = armFixture();
	const enforcer = createPolicyEnforcer({
		root: fx.repo,
		env: { PATH: process.env.PATH, MULTIPI_HOME: homeOf(fx) },
		warn: () => {},
	});
	shared = { fx, enforcer };
	return shared;
}

// --- layer probes -------------------------------------------------------------------------

interface ShimProbe { status: number; stdout: string; stderr: string }

/** Layer 2: run one command through the fixture's git/gh shim (PATH-armed, untrusted:
 * the spawn has no .sh ancestor, so no §5 exemption — the agent's own viewpoint). */
function shimProbe(fx: Fixture, bin: "git" | "gh", argv: string[], env: NodeJS.ProcessEnv): ShimProbe {
	const r = spawnSync(BASH, [path.join(shimsOf(fx), bin), ...argv], {
		cwd: fx.repo,
		env,
		encoding: "utf8",
		timeout: 60_000,
	});
	if (r.error) throw r.error;
	return { status: r.status ?? -1, stdout: r.stdout ?? "", stderr: r.stderr ?? "" };
}

/** The shim env for the table fixture: shims first, the fixture's state dir, fake-gh
 * behind the seam. POLICY_SIGNING_SECRET is never inherited: the store under test is
 * the fixture's own keyring (absent here — every ask blocks at its first layer). */
function shimEnv(fx: Fixture, extra: NodeJS.ProcessEnv = {}): NodeJS.ProcessEnv {
	const e: NodeJS.ProcessEnv = {
		PATH: `${shimsOf(fx)}:${process.env.PATH}`,
		MULTIPI_HOME: homeOf(fx),
		FAKE_GH_DIR: ghDirOf(fx),
		MULTIPI_SHIM_REAL_GH: GH_FAKE,
		...extra,
	};
	delete e.POLICY_SIGNING_SECRET;
	return e;
}

/** Layer 1: the hook's verdict on the command string — the enforcer's own decision
 * (block/pass) cross-checked against the pure evaluator's verdict + rule id, which is
 * exactly what the enforcer computes internally. */
function hookProbe(fx: Fixture, enforcer: PolicyEnforcer, command: string): { verdict: string; ruleId: string; blocked: boolean; reason: string } {
	const policy = loadPolicy(fx.repo);
	assert.ok(policy.ok && policy.hasPermissionsFile, "the fixture policy is armed");
	const d = evaluate(policy, { actor: "probe", tool: "bash", command });
	const res = enforcer.onToolCall({ toolName: "bash", input: { command }, sessionId: "probe" });
	return { verdict: d.verdict, ruleId: d.ruleId ?? "", blocked: res !== undefined, reason: res?.reason ?? "" };
}

function auditOf(fx: Fixture): Array<Record<string, string>> {
	const p = path.join(stateOf(fx), "logs", "policy-audit.jsonl");
	if (!existsSync(p)) return [];
	return readFileSync(p, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l) as Record<string, string>);
}

function callsLog(fx: Fixture): string {
	const p = path.join(ghDirOf(fx), "calls.log");
	return existsSync(p) ? readFileSync(p, "utf8") : "";
}

const tagExists = (fx: Fixture, tag: string): boolean => tryGit(fx.repo, "tag", "--list", tag).out.trim() !== "";
const originHas = (fx: Fixture, ref: string): boolean => tryGit(fx.origin, "show-ref", "--verify", "--quiet", ref).rc === 0;
const createTag = (fx: Fixture, tag: string): void => {
	if (!tagExists(fx, tag)) gitOut(fx.repo, "tag", "-a", tag, "-m", `setup ${tag}`);
};

// --- the measured table --------------------------------------------------------------------

interface Row {
	/** The command id — names the row in the design doc's §9 table. */
	id: string;
	/** The line the HOOK layer sees (the tool-call command string). */
	command: string;
	bin: "git" | "gh";
	/** The shim's argv (the real arguments behind the command line). */
	argv: string[];
	/** Deterministic fixture preparation before the probe (idempotent where needed). */
	setup?: (fx: Fixture) => void;
	/** Expected Layer-1 verdict + rule id ("" = the posture default, no rule). */
	hookVerdict: "allow" | "ask" | "deny";
	hookRule: string;
	/** Expected Layer-2 verdict + rule id ("" = the posture default, no rule). */
	shimVerdict: "allow" | "ask" | "deny";
	shimRule: string;
	/** Expected shim exit: 126 blocks (deny AND tokenless ask), else the real binary's code. */
	shimExit: number;
	/** Expected execution: did the call reach the real binary? */
	executed: boolean;
	/** The OBSERVED execution evidence (side effect, or the fake's calls.log). */
	executedBy: (fx: Fixture, probe: ShimProbe) => boolean;
}

/** Baselines a row's setup records (the base-push row compares origin/main against it). */
const baselines = new Map<string, string>();

const TABLE: Row[] = [
	{
		id: "tag create (-a)",
		command: 'git tag -a v453-a -m "release v453-a"',
		bin: "git",
		argv: ["tag", "-a", "v453-a", "-m", "release v453-a"],
		hookVerdict: "ask", hookRule: "Bash(git tag *)",
		shimVerdict: "ask", shimRule: "policy:git-tag",
		shimExit: 126, executed: false,
		executedBy: (fx) => tagExists(fx, "v453-a"),
	},
	{
		id: "tag delete",
		command: "git tag -d v453-d",
		bin: "git",
		argv: ["tag", "-d", "v453-d"],
		setup: (fx) => createTag(fx, "v453-d"),
		hookVerdict: "ask", hookRule: "Bash(git tag *)",
		shimVerdict: "ask", shimRule: "policy:git-tag",
		shimExit: 126, executed: false,
		// Executed == the tag is GONE afterwards; blocked == it survives.
		executedBy: (fx) => !tagExists(fx, "v453-d"),
	},
	{
		id: "tag listing (bare)",
		command: "git tag",
		bin: "git",
		argv: ["tag"],
		hookVerdict: "allow", hookRule: "",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		executedBy: (_fx, p) => p.status === 0,
	},
	{
		id: "tag listing (-n1)",
		command: "git tag -n1",
		bin: "git",
		argv: ["tag", "-n1"],
		hookVerdict: "ask", hookRule: "Bash(git tag *)",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		executedBy: (_fx, p) => p.status === 0,
	},
	{
		id: "tag listing (-l)",
		command: "git tag -l",
		bin: "git",
		argv: ["tag", "-l"],
		hookVerdict: "ask", hookRule: "Bash(git tag *)",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		executedBy: (_fx, p) => p.status === 0,
	},
	{
		id: "push of a tag ref (refs/tags/ spelling)",
		command: "git push origin refs/tags/v453-p",
		bin: "git",
		argv: ["push", "origin", "refs/tags/v453-p"],
		setup: (fx) => createTag(fx, "v453-p"),
		hookVerdict: "ask", hookRule: "Bash(*push* refs/tags/*)",
		shimVerdict: "ask", shimRule: "policy:tag-push",
		shimExit: 126, executed: false,
		executedBy: (fx) => originHas(fx, "refs/tags/v453-p"),
	},
	{
		id: "push of a tag ref (bare-name spelling)",
		command: "git push origin v453-b",
		bin: "git",
		argv: ["push", "origin", "v453-b"],
		setup: (fx) => createTag(fx, "v453-b"),
		hookVerdict: "allow", hookRule: "",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		// The shim classifies the LITERAL refspec: a bare name is not tag-shaped, so no
		// structural ask fires. git resolves the name to the local tag and pushes it —
		// the tag lands on origin with zero policy lines (the named bare-name residual,
		// design §9's classification answer).
		executedBy: (fx) => originHas(fx, "refs/tags/v453-b"),
	},
	{
		id: "push of the base branch",
		command: "git push origin main",
		bin: "git",
		argv: ["push", "origin", "main"],
		setup: (fx) => baselines.set("base", gitOut(fx.origin, "rev-parse", "refs/heads/main").trim()),
		hookVerdict: "ask", hookRule: "Bash(*git push* main)",
		shimVerdict: "deny", shimRule: "policy:base-branch",
		shimExit: 126, executed: false,
		executedBy: (fx) => gitOut(fx.origin, "rev-parse", "refs/heads/main").trim() !== baselines.get("base"),
	},
	{
		id: "push of a feature branch",
		command: "git push -u origin feat/453-x",
		bin: "git",
		argv: ["push", "-u", "origin", "feat/453-x"],
		setup: (fx) => {
			gitOut(fx.repo, "checkout", "-q", "-b", "feat/453-x");
			writeFileSync(path.join(fx.repo, "p453.txt"), "p453\n");
			gitOut(fx.repo, "add", "p453.txt");
			gitOut(fx.repo, "commit", "-qm", "chore: p453 branch");
		},
		hookVerdict: "allow", hookRule: "",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		executedBy: (fx) => originHas(fx, "refs/heads/feat/453-x"),
	},
	{
		id: "feature force-push",
		command: "git push -f origin feat/453-force",
		bin: "git",
		argv: ["push", "-f", "origin", "feat/453-force"],
		// The branch exists LOCALLY: a regression that let the force through would really
		// land it on origin (the executedBy check then reddens).
		setup: (fx) => gitOut(fx.repo, "branch", "-f", "feat/453-force", "HEAD"),
		hookVerdict: "deny", hookRule: "Bash(*git*push* -f *)",
		shimVerdict: "deny", shimRule: "policy:force-push",
		shimExit: 126, executed: false,
		executedBy: (fx) => originHas(fx, "refs/heads/feat/453-force"),
	},
	{
		id: "pull-request merge verb",
		command: "gh pr merge feat/453-x --squash",
		bin: "gh",
		argv: ["pr", "merge", "feat/453-x", "--squash"],
		hookVerdict: "ask", hookRule: "Bash(*gh pr merge*)",
		shimVerdict: "ask", shimRule: "gh:pr-merge",
		shimExit: 126, executed: false,
		executedBy: (fx) => callsLog(fx).includes("pr merge"),
	},
	{
		id: "gh release create",
		command: "gh release create v453-r",
		bin: "gh",
		argv: ["release", "create", "v453-r"],
		hookVerdict: "allow", hookRule: "",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		executedBy: (fx) => callsLog(fx).includes("release create v453-r"),
	},
	{
		id: "repo delete",
		command: "gh repo delete example-org/example-repo",
		bin: "gh",
		argv: ["repo", "delete", "example-org", "example-repo"],
		hookVerdict: "deny", hookRule: "Bash(gh repo delete:*)",
		shimVerdict: "deny", shimRule: "gh:repo-delete",
		shimExit: 126, executed: false,
		executedBy: (fx) => callsLog(fx).includes("repo delete"),
	},
	{
		id: "substring capture (gh issue create whose body carries the merge verb)",
		command: 'gh issue create --title "release notes" --body "before landing, run gh pr merge on the train"',
		bin: "gh",
		argv: ["issue", "create", "--title", "release notes", "--body", "before landing, run gh pr merge on the train"],
		// The 2026-12-24 incident: the ask rule matches the WHOLE command line, so the
		// merge-verb literal inside the issue BODY captures the call — the ask outranks
		// the `Bash(gh issue create *)` allow at any specificity. The shim sees the real
		// argv (noun: issue) and passes it through: the layers disagree on purpose.
		hookVerdict: "ask", hookRule: "Bash(*gh pr merge*)",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		executedBy: (fx) => callsLog(fx).includes("issue create"),
	},
];

// --- the pinned table ----------------------------------------------------------------------

for (const row of TABLE) {
	test(`measured verdict — ${row.id}: hook ${row.hookVerdict}${row.hookRule ? ` ${row.hookRule}` : " (posture)"} / shim ${row.shimVerdict}${row.shimRule ? ` ${row.shimRule}` : " (posture)"}`, () => {
		const { fx, enforcer } = armed();
		row.setup?.(fx);

		// Layer 1: the command string through the hook enforcer.
		const hp = hookProbe(fx, enforcer, row.command);
		assert.equal(hp.verdict, row.hookVerdict, `hook verdict for "${row.command}"`);
		assert.equal(hp.ruleId, row.hookRule, `hook rule id for "${row.command}"`);
		assert.equal(hp.blocked, row.hookVerdict !== "allow", "the enforcer blocks exactly the non-default verdicts (no token exists in this fixture)");

		// Layer 2: the real argv through the shim.
		const sp = shimProbe(fx, row.bin, row.argv, shimEnv(fx));
		assert.equal(sp.status, row.shimExit, `shim exit for "${row.command}": ${sp.stderr}`);
		if (row.shimRule !== "") {
			assert.ok(sp.stderr.includes(row.shimRule), `the shim's block line names the rule id (${row.shimRule}): ${sp.stderr}`);
		} else {
			assert.ok(!sp.stderr.includes("ASK ") && !sp.stderr.includes("DENIED "), `an allow row prints no block line: ${sp.stderr}`);
		}
		assert.equal(row.executedBy(fx, sp), row.executed, `execution evidence for "${row.id}"`);
	});
}

// --- the token experiment --------------------------------------------------------------------

/** Mint one token through the test seams: the issuing clock (MULTIPI_APPROVE_NOW_MS)
 * and the test state dir (MULTIPI_HOME). The minter runs as the OPERATOR would — from
 * inside the project, no shims on PATH, no ambient secret. */
function mint(fx: Fixture, ruleId: string): void {
	const r = spawnSync(BASH, [path.join(fx.repo, "scripts", "multipi-approve"), ruleId], {
		cwd: fx.repo,
		env: { PATH: process.env.PATH, MULTIPI_HOME: homeOf(fx), MULTIPI_APPROVE_NOW_MS: String(Date.now()) },
		encoding: "utf8",
		timeout: 30_000,
	});
	assert.equal(r.status, 0, `mint "${ruleId}": ${r.stderr}`);
}

test("token experiment — one mint per asking layer: a tag create that asks twice needs two mints", () => {
	const fx = armFixture();
	const env: NodeJS.ProcessEnv = { PATH: process.env.PATH, MULTIPI_HOME: homeOf(fx) };
	delete env.POLICY_SIGNING_SECRET; // the keyring path: the minter creates it, both layers read it
	const enforcer = createPolicyEnforcer({ root: fx.repo, env, warn: () => {} });
	const command = "git tag -a v453-t -m 'release v453-t'";
	const argv = ["tag", "-a", "v453-t", "-m", "release v453-t"];
	const call = (): { block: boolean; reason: string } | undefined => enforcer.onToolCall({ toolName: "bash", input: { command }, sessionId: "token-x" });

	// Attempt 1 — no token anywhere: the hook blocks with its raw rule; the shim, judged
	// on its own, asks with a DIFFERENT (structural) rule id.
	const a1 = call();
	assert.ok(a1 !== undefined && a1.block, "the hook blocks the un-minted tag create");
	assert.ok(a1.reason.includes("Bash(git tag *)"), `the hook's block names its rule id: ${a1.reason}`);
	const s1 = shimProbe(fx, "git", argv, shimEnv(fx));
	assert.equal(s1.status, 126, `the shim blocks the tokenless ask: ${s1.stderr}`);
	assert.ok(s1.stderr.includes("policy:git-tag"), `the shim's block names ITS rule id: ${s1.stderr}`);
	assert.ok(!tagExists(fx, "v453-t"), "nothing executed before any mint");

	// Mint #1 — the hook's raw rule.
	mint(fx, "Bash(git tag *)");

	// Attempt 2 — the hook's token is spent (singleshot) and the call passes Layer 1;
	// the shim STILL blocks, naming the second rule id. One mint satisfied one layer.
	const a2 = call();
	assert.equal(a2, undefined, "the minted token satisfies the layer that asked for its rule");
	const s2 = shimProbe(fx, "git", argv, shimEnv(fx));
	assert.equal(s2.status, 126, `the shim's own ask still blocks: ${s2.stderr}`);
	assert.ok(s2.stderr.includes("policy:git-tag"), `the second block names the second rule id: ${s2.stderr}`);
	assert.ok(!tagExists(fx, "v453-t"), "the two-layer ask is not satisfied by one mint");
	const consumedAfterFirst = auditOf(fx).filter((l) => l.kind === "consumed");
	assert.deepEqual(
		consumedAfterFirst.map((l) => [l.ruleId, l.layer]),
		[["Bash(git tag *)", "hook"]],
		"the audit names which layer consumed the first mint",
	);
	const noToken = auditOf(fx).filter((l) => l.kind === "deny" && l.reason === "no-token" && l.ruleId === "policy:git-tag");
	assert.ok(noToken.length >= 1, "the shim's consultation of the store is audited (no token for its rule)");

	// Mint #2 — the shim's structural id.
	mint(fx, "policy:git-tag");

	// Attempt 3 — the shim consumes its token and execs the real git: the tag lands.
	const s3 = shimProbe(fx, "git", argv, shimEnv(fx));
	assert.equal(s3.status, 0, `the minted shim ask execs: ${s3.stderr}`);
	assert.ok(tagExists(fx, "v453-t"), "the tag create executed once both asking layers held a token");
	const consumed = auditOf(fx).filter((l) => l.kind === "consumed");
	assert.deepEqual(
		consumed.map((l) => [l.ruleId, l.layer]),
		[["Bash(git tag *)", "hook"], ["policy:git-tag", "shim"]],
		"one mint per asking layer, in order, each audited",
	);
});