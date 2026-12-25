// Seed guided arming (ticket #456; design docs/superpowers/specs/
// 2026-12-23-permissions-experience-design.md §4.3): the installer-source seed
// (templates/permissions.json) and the `policy.sh seed` subcommand that arms a repo
// with it. Every behavioural criterion is exercised through a public interface:
// the seed LANDS a file the one evaluator loads green (AC1); the overwrite refusal
// is a pinned rc pair (AC2); the explainer output is PARSED for every rule class
// present in the seed, each with a one-line reason (AC3); the #453 tag-rule choice
// is pinned as verdict pairs through evaluate() — a listing that falls through to
// the default-allow posture, a mutation that asks. The installer ships the seed and
// never arms the target (arming stays opt-in).
//
// Offline: a makeFixture repo + the real install.sh, no network, no real service.
import assert from "node:assert/strict";
import test from "node:test";
import { execFileSync, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { makeFixture, BASE_CONFIG, type Fixture } from "../fixtures.ts";
import { loadPolicy, evaluate } from "../../extension/src/policy.ts";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(HERE, "..", "..");
const BASH = ["/usr/bin/bash", "/bin/bash"].find((p) => existsSync(p)) ?? "/bin/bash";
/** The installer-source seed — the single source of the rule set under test. */
const SEED_TEMPLATE = path.join(ROOT, "templates", "permissions.json");

interface SeedShape {
	permissions: { deny: string[]; ask: string[]; allow: string[] };
}
const seedTemplate = (): SeedShape => JSON.parse(readFileSync(SEED_TEMPLATE, "utf8")) as SeedShape;
const classCount = (cls: keyof SeedShape["permissions"]): number => seedTemplate().permissions[cls].length;

// --- the fixture: built once, installed once (the real installer path) ----------------
//
// The tests below run in DECLARATION ORDER (node:test's default is sequential) and
// share the fixture: test 1 asserts the unarmed post-install state, later tests seed
// it. An install without a permissions.json copy is the fresh-install shape — the
// policy is inactive until `policy.sh seed` arms it.

let fx: Fixture | null = null;
function fixture(): Fixture {
	if (fx) return fx;
	const built = makeFixture(BASE_CONFIG);
	execFileSync(BASH, [path.join(ROOT, "scripts", "install.sh"), built.repo], { stdio: "pipe" });
	fx = built;
	return built;
}

const policySh = (f: Fixture): string => path.join(f.repo, "scripts", "policy.sh");

/** Run the INSTALLED policy.sh (the fixture's own copy — the surface an operator hits). */
function runPolicy(f: Fixture, ...args: string[]): { status: number; stdout: string; stderr: string } {
	const r = spawnSync(BASH, [policySh(f), ...args], {
		cwd: f.repo,
		env: { ...process.env, MULTIPI_HOME: path.join(f.dir, "home") },
		encoding: "utf8",
		timeout: 60_000,
	});
	if (r.error) throw r.error;
	return { status: r.status ?? -1, stdout: r.stdout ?? "", stderr: r.stderr ?? "" };
}

/** The seeded policy at the fixture root, with the precondition that it IS the seed:
 * a sentinel or a stale file would load green too, so the precondition checks the
 * rule COUNT against the template — the fixture must carry the seed's rule set. */
function seededPolicy(f: Fixture) {
	const policy = loadPolicy(f.repo);
	const tmpl = seedTemplate();
	const expected = tmpl.permissions.deny.length + tmpl.permissions.ask.length + tmpl.permissions.allow.length;
	assert.equal(policy.hasPermissionsFile, true, "precondition: a prior test must have seeded the fixture");
	assert.equal(policy.ok, true, `the seeded policy must load green: ${policy.error ?? ""}`);
	assert.equal(policy.rules.length, expected, "precondition: the fixture must carry the SEED rule set (count drift)");
	return policy;
}

/** The stateful tests below need the fixture SEEDED. A filtered run may skip the
 * seeding tests (review-456 fold-in), so each stateful test calls this first:
 * `--force` re-lands the seed from the template — idempotent, and the precondition
 * holds in any order or selective run. */
function ensureSeeded(f: Fixture): void {
	const r = runPolicy(f, "seed", "--force");
	assert.equal(r.status, 0, `ensureSeeded: seeding the fixture failed: ${r.stdout}${r.stderr}`);
}

// --- 1. the installer ships the seed; it never arms; the enforcement machinery is gone ---

test("install.sh ships the seed template into .pi/templates and never writes the target's permissions.json", () => {
	const f = fixture();
	const shipped = path.join(f.repo, ".pi", "templates", "permissions.json");
	assert.ok(existsSync(shipped), "the installer must copy the seed into .pi/templates beside devloop.json");
	assert.deepEqual(readFileSync(shipped), readFileSync(SEED_TEMPLATE), "the shipped seed must be the source template byte-for-byte");
	assert.ok(!existsSync(path.join(f.repo, "permissions.json")), "install.sh must NEVER write the target's permissions.json — arming stays opt-in");
});

test("install.sh ships the classifier lib but NOT the removed enforcement machinery (#468)", () => {
	const f = fixture();
	// The classifier is the keeper: the structural grammar lib stays for `policy.sh explain`.
	assert.ok(existsSync(path.join(f.repo, "scripts", "policy-shims", "lib", "classify.sh")), "the classifier lib must still ship");
	// The token machinery and the shim GATES are removed — the installer must not lay them down.
	for (const gone of [
		["scripts", "multipi-approve"],
		["scripts", "policy-shims", "git"],
		["scripts", "policy-shims", "gh"],
		["scripts", "policy-shims", "lib", "policyshim.sh"],
	]) {
		assert.ok(!existsSync(path.join(f.repo, ...gone)), `the removed machinery must not ship: ${gone.join("/")}`);
	}
});

// --- 2. AC1: the seed lands, the evaluator loads it green, the doctor-leg report renders --

test("policy.sh seed writes the seed, reports the doctor-leg verdict green, and the evaluator loads it", () => {
	const f = fixture();
	const seedRun = runPolicy(f, "seed");
	assert.equal(seedRun.status, 0, `seed must succeed: ${seedRun.stdout}${seedRun.stderr}`);
	const landed = path.join(f.repo, "permissions.json");
	assert.ok(existsSync(landed), "seed must write permissions.json at the repo root");
	assert.deepEqual(readFileSync(landed), readFileSync(SEED_TEMPLATE), "the landed file must be the seed template byte-for-byte");
	// The ONE evaluator — the same loadPolicy the hook, the doctor and show share.
	const policy = loadPolicy(f.repo);
	assert.equal(policy.ok, true, `the seeded policy must load green: ${policy.error ?? ""}`);
	assert.equal(policy.hasPermissionsFile, true);
	const counts = { deny: 0, ask: 0, allow: 0 };
	for (const r of policy.rules) counts[r.cls]++;
	assert.equal(counts.deny, classCount("deny"), "deny count drift");
	assert.equal(counts.ask, classCount("ask"), "ask count drift");
	assert.equal(counts.allow, classCount("allow"), "allow count drift");
	// The doctor-leg report: the verdict, posture and rule counts the doctor's policy
	// leg prints, in the doctor's own shape — the operator sees it green.
	const total = counts.deny + counts.ask + counts.allow;
	assert.ok(total > 0, "the seed must carry rules");
	assert.match(
		seedRun.stdout,
		new RegExp(`seed: policy loaded \\(posture ${policy.config.posture}; rules: ${counts.deny} deny, ${counts.ask} ask, ${counts.allow} allow\\)`),
		`the seed report must render the doctor-leg verdict line; output:\n${seedRun.stdout}`,
	);
	// show renders the same policy through the same counts.
	const show = runPolicy(f, "show");
	assert.equal(show.status, 0);
	assert.match(show.stdout, /policy: loaded/);
	assert.match(show.stdout, new RegExp(`rules \\(${total} total; ${counts.deny} deny, ${counts.ask} ask, ${counts.allow} allow\\)`));
});

// --- 3. AC3: the explainer lists every class present, each with a one-line reason -------

test("the seed explainer lists every rule class present in the seed with a one-line reason", () => {
	const f = fixture();
	const out = runPolicy(f, "seed", "--force").stdout; // a fresh capture; --force keeps the file landed
	const tmpl = seedTemplate();
	const present = (["deny", "ask", "allow"] as const).filter((c) => tmpl.permissions[c].length > 0);
	assert.ok(present.length > 0, "precondition: the seed carries rules");
	for (const cls of present) {
		const n = tmpl.permissions[cls].length;
		const m = new RegExp(`^  ${cls} \\(${n} rules\\) — (.+)$`, "m").exec(out);
		assert.ok(m, `the explainer must list class ${cls} (${n} rules) with a reason; output:\n${out}`);
		assert.ok(m[1].trim().length > 10, `the ${cls} reason must be a real one-liner, got: ${m[1]}`);
	}
	// Exactly the present classes — an absent class must never be listed.
	const listed = [...out.matchAll(/^  (deny|ask|allow) \(\d+ rules\) — /gm)].map((m) => m[1]).sort();
	assert.deepEqual(listed, [...present].sort(), "the explainer must list exactly the classes present in the seed");
});

// --- 4. AC2: the overwrite refusal is a pinned rc pair ----------------------------------

test("seeding over an existing permissions.json refuses without --force and replaces it with --force", () => {
	const f = fixture();
	const dest = path.join(f.repo, "permissions.json");
	const sentinel = '{\n  "permissions": { "deny": ["Bash(sentinel-no-overwrite:*)"] }\n}\n';
	writeFileSync(dest, sentinel);
	const refused = runPolicy(f, "seed");
	assert.equal(refused.status, 2, `overwrite without --force must refuse with the usage/environment family; got ${refused.status}`);
	assert.match(refused.stdout + refused.stderr, /--force/, "the refusal must name --force");
	assert.equal(readFileSync(dest, "utf8"), sentinel, "the refused seed must leave the existing file byte-unchanged");
	const forced = runPolicy(f, "seed", "--force");
	assert.equal(forced.status, 0, `--force must replace: ${forced.stdout}${forced.stderr}`);
	assert.deepEqual(readFileSync(dest), readFileSync(SEED_TEMPLATE), "--force must land the seed template byte-for-byte");
});

test("policy.sh seed refuses an unknown flag with the usage family (rc 2)", () => {
	const f = fixture();
	const r = runPolicy(f, "seed", "--bogus");
	assert.equal(r.status, 2, "a bad flag is the usage family");
	assert.match(r.stderr, /usage/i);
});

// --- 4b. review-456 fold-in SF1: a DIRECTORY at the destination must be refused ------
// `mv -f tmp dir` moves the temp file INTO the directory — the seed then reads a
// directory as the policy and fails as EISDIR, leaving stray .seedtmp residue. The
// refusal names the shape; nothing lands inside; the directory survives.

test("policy.sh seed refuses a DIRECTORY at the destination even with --force (rc 2; nothing lands inside it)", (t) => {
	const built = makeFixture(BASE_CONFIG);
	t.after(built.cleanup);
	execFileSync(BASH, [path.join(ROOT, "scripts", "install.sh"), built.repo], { stdio: "pipe" });
	const dest = path.join(built.repo, "permissions.json");
	mkdirSync(dest);
	writeFileSync(path.join(dest, "sentinel.txt"), "keep\n");
	const r = runPolicy(built, "seed", "--force");
	assert.equal(r.status, 2, `a directory destination is the usage/environment family; got ${r.status}: ${r.stdout}${r.stderr}`);
	assert.match(r.stdout + r.stderr, /director/, "the refusal must name the directory shape");
	assert.ok(existsSync(dest), "the refused directory must survive");
	assert.deepEqual(readdirSync(dest), ["sentinel.txt"], "nothing may land inside the directory (the mv-into-directory failure mode)");
});

// --- 5. the #453 tag-rule choice: mutations ask, listings fall through -------------------

test("the seed's tag rules ask the mutation verbs and let listings fall through to the default-allow posture", () => {
	const f = fixture();
	ensureSeeded(f);
	const policy = seededPolicy(f);
	// The measured choice (#453 §9.1): the broad `Bash(git tag *)` ask swallowed tag
	// listings at the hook, so the seed enumerates mutation verbs and listings fall
	// through to the default-allow posture. Reverting to the broad rule reddens this.
	const probes: Array<[string, "allow" | "ask" | "deny", string | undefined]> = [
		["git tag", "allow", undefined],
		["git tag -l", "allow", undefined],
		["git tag -n1", "allow", undefined],
		["git tag --list", "allow", undefined],
		["git tag v0.3.0", "ask", "Bash(git tag v*)"],
		["git tag -a v0.3.0 -m rel", "ask", "Bash(git tag -a*)"],
		["git tag -d v0.3.0", "ask", "Bash(git tag -d*)"],
		["git tag -f v0.3.0", "ask", "Bash(git tag -f*)"],
		["git push origin refs/tags/v0.3.0", "ask", "Bash(*push* refs/tags/*)"],
		["gh release create v0.3.0", "ask", "Bash(gh release create *)"],
		["gh release delete v0.3.0 -y", "ask", "Bash(gh release delete*)"],
		["gh release list", "allow", undefined],
	];
	for (const [command, verdict, ruleId] of probes) {
		const d = evaluate(policy, { actor: "seed-test", tool: "bash", command });
		assert.equal(d.verdict, verdict, `${command}: verdict drift — the #453 tag-rule choice`);
		assert.equal(d.ruleId, ruleId, `${command}: rule id drift`);
	}
});

// --- 6. the deny set: ordinary rules only; the token-machinery denies are gone ------

test("the seed keeps the battle-tested ordinary denies and carries no token-machinery rules", () => {
	const f = fixture();
	ensureSeeded(f);
	const policy = seededPolicy(f);
	const bashProbes: Array<[string, string]> = [
		["sudo reboot", "Bash(sudo:*)"],
		["gh auth token", "Bash(gh auth token:*)"],
		["gh repo delete org/repo", "Bash(gh repo delete:*)"],
		["git push --force origin feat", "Bash(*git*push*--force*)"],
	];
	for (const [command, ruleId] of bashProbes) {
		const d = evaluate(policy, { actor: "seed-test", tool: "bash", command });
		assert.equal(d.verdict, "deny", `${command}: the seed must keep this deny`);
		assert.equal(d.ruleId, ruleId, `${command}: the deciding deny rule drifted`);
	}
	const readProbe = (p: string, ruleId: string) => {
		const d = evaluate(policy, { actor: "seed-test", tool: "read", paths: [p] });
		assert.equal(d.verdict, "deny", `read ${p}: the seed must keep this deny`);
		assert.equal(d.ruleId, ruleId, `read ${p}: the deciding deny rule drifted`);
	};
	readProbe("./.env", "Read(./.env)");
	// The removal side (#468): the minter, the token store and the signing secret are
	// GONE — their commands fall to the default posture, no rule id. A resurrected
	// machinery rule reddens this.
	const postureProbe = (command: string) => {
		const d = evaluate(policy, { actor: "seed-test", tool: "bash", command });
		assert.equal(d.verdict, "allow", `${command}: the removed machinery must carry no rule`);
		assert.equal(d.ruleId, undefined, `${command}: a posture default carries no rule id`);
	};
	postureProbe("scripts/multipi-approve policy:git-tag");
	const tokRead = evaluate(policy, { actor: "seed-test", tool: "read", paths: ["~/.multipi/proj/dev-loop-tokens/abc.tok"] });
	assert.equal(tokRead.verdict, "allow", "the token-dir denial is gone with the token store");
	assert.equal(tokRead.ruleId, undefined);
	const secretRead = evaluate(policy, { actor: "seed-test", tool: "read", paths: ["~/.multipi/proj/policy-secret"] });
	assert.equal(secretRead.verdict, "allow", "the secret-file denial is gone with the signing secret");
	assert.equal(secretRead.ruleId, undefined);
});
