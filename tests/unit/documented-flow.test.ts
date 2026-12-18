import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import {
	chmodSync, mkdirSync, mkdtempSync, readFileSync, existsSync, openSync, readSync, closeSync,
	rmSync, symlinkSync, writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

/**
 * The documented onboarding flow must end green (ticket #312). Two verifier
 * observations, both reproduced here as behaviour pins:
 *   - a fresh install that seeds `.devloop.json` from the shipped template
 *     ended in a red doctor (MISSING "checks"). The template's empty checks
 *     array is the config schema's own default, and the GATE is what refuses
 *     an empty set;
 *   - `make check` on a fresh clone died with "tsc: not found" until a manual
 *     `npm ci` — the Makefile carried no install guard.
 * Regressions prevented: the documented flow ending red again (either side),
 * and the install guard firing when node_modules already exists.
 * External services are faked: `gh` is tests/fake-gh, `npm`/`shellcheck` are
 * logging shims. No network, no real registry.
 */
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const INSTALL_SH = path.join(ROOT, "scripts", "install.sh");
const TEMPLATE = path.join(ROOT, "templates", "devloop.json");
const DECISIONS_TEMPLATE = path.join(ROOT, "templates", "DECISIONS.md");
const MAKEFILE = path.join(ROOT, "Makefile");
const FAKE_GH = path.join(ROOT, "tests", "fake-gh");

/**
 * The ambient MULTIPI_CONFIG this process started with, captured before any
 * test touches it. The hygiene pin below compares against it (#331 item 1).
 */
const AMBIENT_MULTIPI_CONFIG = process.env.MULTIPI_CONFIG;

/** PATH minus every entry whose git or gh is an interpreted script (the policy-shim scrub). */
const SCRUBBED_PATH = (process.env.PATH ?? "").split(":").filter((entry) => {
	if (entry === "") return false;
	for (const bin of ["git", "gh"]) {
		let head = "";
		try {
			const fd = openSync(path.join(entry, bin), "r");
			try {
				const buf = Buffer.alloc(2);
				readSync(fd, buf, 0, 2, 0);
				head = buf.toString("latin1");
			} finally { closeSync(fd); }
		} catch { /* the binary is not there — the entry stays */ }
		if (head === "#!") return false;
	}
	return true;
}).join(":");

function git(cwd: string, args: string[], env: NodeJS.ProcessEnv): void {
	const r = spawnSync("git", args, { cwd, encoding: "utf8", env });
	assert.equal(r.status, 0, `git ${args.join(" ")} failed: ${r.stderr}`);
}

/** A throwaway repo with an isolated state home, a fake gh and an origin remote. */
function makeTargetRepo(): string {
	const dir = mkdtempSync(path.join(os.tmpdir(), "documented-flow-"));
	const repo = path.join(dir, "proj");
	mkdirSync(repo, { recursive: true });
	mkdirSync(path.join(dir, "home"), { recursive: true });
	mkdirSync(path.join(dir, "locks"), { recursive: true });
	mkdirSync(path.join(dir, "gh"), { recursive: true });
	mkdirSync(path.join(dir, "bin"), { recursive: true });
	symlinkSync(FAKE_GH, path.join(dir, "bin", "gh"));
	// The fixture git identity lives in the fixture's own global config.
	writeFileSync(path.join(dir, "gitconfig"), "[user]\n\tname = tester\n\temail = tester@example.invalid\n[init]\n\tdefaultBranch = main\n");
	const env: NodeJS.ProcessEnv = {
		...process.env, PATH: SCRUBBED_PATH, GIT_CONFIG_GLOBAL: path.join(dir, "gitconfig"),
	};
	git(repo, ["init", "-q"], env);
	writeFileSync(path.join(repo, "README.md"), "# fixture\n");
	git(repo, ["add", "-A"], env);
	git(repo, ["-c", "user.name=tester", "-c", "user.email=tester@example.invalid", "commit", "-qm", "init"], env);
	git(repo, ["remote", "add", "origin", "https://example.invalid/fixture.git"], env);
	return dir;
}

/**
 * The env keys the fixture legs need, and nothing else. The ambient spread
 * let a stray export leak in: MULTIPI_CONFIG alone redirects every script's
 * config resolution (ticket #320). Pinning the keys keeps the fixture hermetic.
 */
function fxEnv(fx: string): NodeJS.ProcessEnv {
	return {
		PATH: `${path.join(fx, "bin")}:${SCRUBBED_PATH}`,
		MULTIPI_HOME: path.join(fx, "home"),
		MULTIPI_LOCK_DIR: path.join(fx, "locks"),
		FAKE_GH_DIR: path.join(fx, "gh"),
		GIT_CONFIG_GLOBAL: path.join(fx, "gitconfig"),
		MULTIPI_GH_SETTLE_SECONDS: "0",
		GH_REPO: "",
		MULTIPI_CHILD: "",
	};
}

/**
 * Documented flow steps 1-3: the installer, the config seeded VERBATIM from
 * the template, the repo docs wired, the dependency prerequisite satisfied.
 * Returns the target repo. The doctor leg stays with each caller: the stray-env
 * test below walks the same steps under a polluted environment.
 */
function installAndSeed(fx: string): string {
	const repo = path.join(fx, "proj");
	// Step 1: the installer (the documented first command of the flow).
	const inst = spawnSync("bash", [INSTALL_SH, repo], { encoding: "utf8", env: fxEnv(fx) });
	assert.equal(inst.status, 0, `install.sh failed: ${inst.stdout}${inst.stderr}`);
	// Step 2: seed the config from the template, byte for byte — the flow the
	// verifiers walked. No hand-editing: the template's own bytes must survive.
	writeFileSync(path.join(repo, ".devloop.json"), readFileSync(TEMPLATE));
	// Step 3: wire the repo docs (devloop-setup §5: AGENTS.md section + journal).
	writeFileSync(path.join(repo, "AGENTS.md"), "# Project\n\n## Dev loop\n\nWork through the open tickets with the devloop skill.\n");
	mkdirSync(path.join(repo, "docs"), { recursive: true });
	writeFileSync(path.join(repo, "docs", "DECISIONS.md"), readFileSync(DECISIONS_TEMPLATE));
	// Prerequisite for a non-multipi target: typebox and the pi package must be
	// resolvable. Offline stand-ins stand in for `npm i -D` (the probe only asks
	// whether the names resolve and evaluate).
	for (const pkg of ["typebox", "@earendil-works/pi-coding-agent"]) {
		const dir = path.join(repo, "node_modules", pkg);
		mkdirSync(dir, { recursive: true });
		writeFileSync(path.join(dir, "package.json"), JSON.stringify({ name: pkg, version: "0.0.0", type: "module", main: "index.js" }));
		writeFileSync(path.join(dir, "index.js"), "export {};\n");
	}
	return repo;
}

/**
 * Criterion: the doctor on the throwaway repo is clean after the documented
 * steps. rc 0, zero MISSING/PROBLEM lines, and the empty-checks state stays
 * VISIBLE as a note. The steps: install.sh, seed `.devloop.json` from the
 * template VERBATIM, wire the repo docs, satisfy the dependency prerequisite.
 */
test("the documented install flow ends with a clean doctor on a fresh target", () => {
	const fx = makeTargetRepo();
	try {
		const repo = installAndSeed(fx);
		// Step 4: the doctor — the installed copy, the way the operator runs it.
		const doc = spawnSync("bash", [path.join(repo, "scripts", "doctor.sh")], {
			cwd: repo, encoding: "utf8", env: fxEnv(fx), timeout: 120_000,
		});
		const out = doc.stdout + doc.stderr;
		assert.equal(doc.status, 0, `the documented flow ends red:\n${out}`);
		assert.ok(out.includes("doctor: ready"), `no ready line:\n${out}`);
		assert.ok(!/^(MISSING|PROBLEM)/m.test(out), `counted problems on a fresh target:\n${out}`);
		// The empty-checks state stays visible: a note, never silence, never MISSING.
		assert.match(out, /^note[^\n]*checks/m, `no note about the unconfigured checks:\n${out}`);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

/**
 * Regression prevented: a stray MULTIPI_CONFIG exported in the operator's shell
 * redirects config resolution. Every loop script reads MULTIPI_CONFIG before
 * the repo's .devloop.json, so the documented flow then ends red. fxEnv pins
 * the env keys the flow needs instead of spreading the ambient environment.
 * The stray key therefore cannot leak into the child legs (ticket #320).
 */
test("a stray MULTIPI_CONFIG in the ambient environment cannot hijack the documented flow", () => {
	const fx = makeTargetRepo();
	const prior = process.env.MULTIPI_CONFIG;
	// Every mutation rides the try, so a throwing setup leaves nothing behind —
	// the finally restores the prior value: present stays present, absent stays
	// absent (#331 item 1, the doctor.test pattern).
	try {
		process.env.MULTIPI_CONFIG = path.join(fx, "hijacked.devloop.json");
		const repo = installAndSeed(fx);
		const doc = spawnSync("bash", [path.join(repo, "scripts", "doctor.sh")], {
			cwd: repo, encoding: "utf8", env: fxEnv(fx), timeout: 120_000,
		});
		const out = doc.stdout + doc.stderr;
		assert.equal(doc.status, 0, `the stray env key hijacked the flow:\n${out}`);
		assert.ok(out.includes("doctor: ready"), `no ready line:\n${out}`);
	} finally {
		if (prior === undefined) delete process.env.MULTIPI_CONFIG;
		else process.env.MULTIPI_CONFIG = prior;
		rmSync(fx, { recursive: true, force: true });
	}
});

/**
 * Regression prevented: a fixture that mutates process.env leaks into whatever
 * runs next in the same process. The stray-key test above sets
 * MULTIPI_CONFIG; its finally must restore the value found at module load —
 * present stays present, absent stays absent (#331 item 1). Red before the
 * restore when the run carries an ambient key: run it with
 * `MULTIPI_CONFIG=<path> node --test tests/unit/documented-flow.test.ts`.
 */
test("the stray MULTIPI_CONFIG test restores the ambient key exactly as it found it", () => {
	assert.equal(
		process.env.MULTIPI_CONFIG, AMBIENT_MULTIPI_CONFIG,
		"the ambient MULTIPI_CONFIG leaked: the stray-key fixture did not restore it",
	);
});

/**
 * Criterion: `make check` on a clone without node_modules installs the
 * dependencies itself. The guard runs npm ci and says so, then stays quiet on
 * the next run. Observed through a logging npm shim — the real registry is
 * never touched. The smoke/hygiene targets are stubs; the shellcheck shim makes
 * the leg environment-independent (the target takes the shimmed branch either way).
 */
test("make check runs npm ci only when node_modules is absent", () => {
	const fx = mkdtempSync(path.join(os.tmpdir(), "make-guard-"));
	const bin = path.join(fx, "bin");
	mkdirSync(bin, { recursive: true });
	const log = path.join(fx, "npm.log");
	writeFileSync(path.join(bin, "npm"), `#!/usr/bin/env bash\nprintf '%s\\n' "$*" >> "${log}"\nexit 0\n`);
	writeFileSync(path.join(bin, "shellcheck"), "#!/usr/bin/env bash\nexit 0\n");
	for (const f of ["npm", "shellcheck"]) chmodSync(path.join(bin, f), 0o755);
	// The artifact under test is the repo's OWN Makefile; the check targets whose
	// scripts live outside the fixture are stubbed so the leg stays offline.
	writeFileSync(path.join(fx, "Makefile"), readFileSync(MAKEFILE));
	mkdirSync(path.join(fx, "scripts"), { recursive: true });
	mkdirSync(path.join(fx, "tests"), { recursive: true });
	writeFileSync(path.join(fx, "tests", "smoke.sh"), "echo 'smoke: 1 passed, 0 failed'\n");
	writeFileSync(path.join(fx, "tests", "hygiene.sh"), "echo 'hygiene: 1 passed, 0 failed'\n");
	const env: NodeJS.ProcessEnv = { ...process.env, PATH: `${bin}:${SCRUBBED_PATH}` };
	try {
		// Leg 1: no node_modules — the guard must fire before any check runs.
		const first = spawnSync("make", ["check"], { cwd: fx, encoding: "utf8", env, timeout: 120_000 });
		assert.equal(first.status, 0, `make check failed on a bare clone:\n${first.stdout}${first.stderr}`);
		assert.ok(existsSync(log), "the guard never reached npm — no npm ci on a bare clone");
		const calls = readFileSync(log, "utf8").split("\n").filter(Boolean);
		assert.ok(calls.some((c) => c.startsWith("ci ")), `npm ci never ran (calls: ${calls.join(" | ")})`);
		assert.ok(calls.some((c) => c.startsWith("run check")), `the ts step never ran (calls: ${calls.join(" | ")})`);
		assert.match(first.stdout, /node_modules absent/, `no clear message on the install:\n${first.stdout}`);
		assert.match(first.stdout, /npm ci/, `the message does not name npm ci:\n${first.stdout}`);
		// Leg 2: node_modules present — the guard stays quiet, the checks still run.
		rmSync(log);
		mkdirSync(path.join(fx, "node_modules"), { recursive: true });
		const second = spawnSync("make", ["check"], { cwd: fx, encoding: "utf8", env, timeout: 120_000 });
		assert.equal(second.status, 0, `make check failed with node_modules present:\n${second.stdout}${second.stderr}`);
		const again = existsSync(log) ? readFileSync(log, "utf8").split("\n").filter(Boolean) : [];
		assert.ok(!again.some((c) => c.startsWith("ci ")), `the guard reinstalled over an existing node_modules (calls: ${again.join(" | ")})`);
		assert.ok(again.some((c) => c.startsWith("run check")), `the ts step never ran on the second pass (calls: ${again.join(" | ")})`);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

/**
 * Regression prevented: `make -j check` races the legs. The ts leg can start
 * before the install guard finishes npm ci, and tsc dies with "not found".
 * The Makefile declares .NOTPARALLEL:, so every leg stays serial even under
 * -j. The npm shim makes the ci leg slow and logs its finish. The log order
 * then pins that the ts leg starts only after the install leg completes.
 */
test("make check stays serial under -j: the ts leg starts only after the install leg finishes", () => {
	const fx = mkdtempSync(path.join(os.tmpdir(), "make-serial-"));
	const bin = path.join(fx, "bin");
	mkdirSync(bin, { recursive: true });
	const log = path.join(fx, "npm.log");
	writeFileSync(path.join(bin, "npm"),
		`#!/usr/bin/env bash\nif [ "$1" = ci ]; then sleep 1; printf 'ci done\\n' >> "${log}"; else printf '%s\\n' "$*" >> "${log}"; fi\n`);
	writeFileSync(path.join(bin, "shellcheck"), "#!/usr/bin/env bash\nexit 0\n");
	for (const f of ["npm", "shellcheck"]) chmodSync(path.join(bin, f), 0o755);
	// The artifact under test is the repo's OWN Makefile; the legs whose scripts
	// live outside the fixture are stubbed so the run stays offline.
	writeFileSync(path.join(fx, "Makefile"), readFileSync(MAKEFILE));
	mkdirSync(path.join(fx, "scripts"), { recursive: true });
	mkdirSync(path.join(fx, "tests"), { recursive: true });
	writeFileSync(path.join(fx, "tests", "smoke.sh"), "echo 'smoke: 1 passed, 0 failed'\n");
	writeFileSync(path.join(fx, "tests", "hygiene.sh"), "echo 'hygiene: 1 passed, 0 failed'\n");
	const env: NodeJS.ProcessEnv = { ...process.env, PATH: `${bin}:${SCRUBBED_PATH}` };
	try {
		const r = spawnSync("make", ["-j4", "check"], { cwd: fx, encoding: "utf8", env, timeout: 120_000 });
		assert.equal(r.status, 0, `make -j4 check failed:\n${r.stdout}${r.stderr}`);
		const lines = readFileSync(log, "utf8").split("\n").filter(Boolean);
		const ciDone = lines.indexOf("ci done");
		const tsStart = lines.findIndex((line) => line.startsWith("run check"));
		assert.ok(ciDone >= 0, `the install leg never logged its finish (calls: ${lines.join(" | ")})`);
		assert.ok(tsStart >= 0, `the ts leg never ran (calls: ${lines.join(" | ")})`);
		assert.ok(ciDone < tsStart, `the ts leg raced the install leg (calls: ${lines.join(" | ")})`);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});
