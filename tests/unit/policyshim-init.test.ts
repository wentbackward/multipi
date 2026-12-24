// Unit pins for the git shim's INIT-TARGET tail (ticket #335, from review-322 r2).
//
// These run the REAL shim artifact (scripts/policy-shims/git, copied into a fixture
// install) against an ARMED policy, with the real git replaced by the MULTIPI_SHIM_REAL_GIT
// seam stand-in. The stand-in logs every argv it receives and exits 0. So a verdict is
// observable two ways: the shim's exit code and stderr line, and whether the real git was
// reached at all. A denied init must never reach the real binary — the verdict lands first
// (ticket #322's contract, extended here to the redirected and symlinked creation sites).
//
// The fixture: a synthetic install root (.devloop.json + permissions.json + the copied
// shims + the extension sources). "self" is a directory inside that root; "foreign" is a
// scratch dir outside it. The policy loads with no rules and the default allow posture, so
// only the structural repo-scope rules decide: self passes, foreign denies.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { copyFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, realpathSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const COMMON_SRC = path.join(REPO, "scripts", "lib", "common.sh");
const BASH = ["/usr/bin/bash", "/bin/bash"].find((p) => existsSync(p)) ?? "/bin/bash";
assert.ok(BASH, "bash for the shim runs");

interface Harness {
	/** The fixture install root — the policy's SELF tree. */
	root: string;
	/** A directory OUTSIDE the fixture root: every foreign creation site in these tests. */
	foreign: string;
	/** A work-tree directory inside the fixture root: the self init site. */
	selfTree: string;
	/** The stand-in's argv log; its mere existence proves the real binary was reached. */
	callsLog: string;
	/** The spy driver's argv log; set only in driverSpy mode — the resolved --target
	 * surface (tail #345). Absent otherwise. */
	spyLog?: string;
	run(args: string[], cwd: string, extraEnv?: NodeJS.ProcessEnv): { status: number; stdout: string; stderr: string };
	cleanup(): void;
}

/** Build one armed fixture install with a seam stand-in for the real git. With
 * `driverSpy`, the fixture's copied policydriver.ts is REPLACED by a spy that logs every
 * argv the shim builds and answers ALLOW — the shim crosses a file boundary to reach the
 * evaluator, so its argv (every resolved --target included) is observable there. */
function armedHarness(opts: { driverSpy?: boolean } = {}): Harness {
	const dir = mkdtempSync(path.join(tmpdir(), "multipi-unit-shim335-"));
	const foreign = mkdtempSync(path.join(tmpdir(), "multipi-unit-shim335-for-"));
	const root = path.join(dir, "install");
	const shimDir = path.join(root, "scripts", "policy-shims");
	mkdirSync(path.join(shimDir, "lib"), { recursive: true });
	mkdirSync(path.join(root, "scripts", "lib"), { recursive: true });
	mkdirSync(path.join(root, ".pi", "extensions", "multipi-devloop"), { recursive: true });
	copyFileSync(path.join(REPO, "scripts", "policy-shims", "git"), path.join(shimDir, "git"));
	copyFileSync(path.join(REPO, "scripts", "policy-shims", "lib", "policyshim.sh"), path.join(shimDir, "lib", "policyshim.sh"));
	copyFileSync(path.join(REPO, "scripts", "policy-shims", "lib", "classify.sh"), path.join(shimDir, "lib", "classify.sh"));
	copyFileSync(path.join(REPO, "scripts", "lib", "common.sh"), path.join(root, "scripts", "lib", "common.sh"));
	cpSync(path.join(REPO, "extension", "src"), path.join(root, ".pi", "extensions", "multipi-devloop", "src"), { recursive: true });
	// Armed policy: config present, permissions.json present, no rules → posture allow.
	// Only the structural repo-scope rules decide here.
	writeFileSync(path.join(root, ".devloop.json"), "{}\n");
	writeFileSync(path.join(root, "permissions.json"), JSON.stringify({ permissions: { deny: [], allow: [], ask: [] } }));
	const spyLog = path.join(dir, "driver-argv.log");
	if (opts.driverSpy) {
		writeFileSync(
			path.join(root, ".pi", "extensions", "multipi-devloop", "src", "policydriver.ts"),
			`import { appendFileSync } from "node:fs";\nappendFileSync(${JSON.stringify(spyLog)}, JSON.stringify(process.argv.slice(2)) + "\\n");\nconsole.log("ALLOW");\n`,
		);
	}
	const selfTree = path.join(root, "proj");
	mkdirSync(selfTree);
	// The fixture root must BE a repo: the driver's loadConfig resolves the config through
	// the main worktree root (config.ts mainRoot), and a non-repo root reads as "missing".
	// The setup call runs under a SCRUBBED PATH (ticket #151 discipline): a dogfood session
	// carries the policy-shims dir on PATH, an mkdtemp root is foreign to whatever that
	// shim tree protects, and the unscrubbed setup call would die DENIED — or worse, pass
	// only while some checkout's shim is stale. Scrub with the gate's own resolver.
	const scrub = spawnSync(BASH, ["-c", `. "${COMMON_SRC}"\ndl_scrub_policy_shims "$PATH"`], { encoding: "utf8" });
	assert.equal(scrub.status, 0, `the PATH scrub must run: ${scrub.stderr}`);
	const gi = spawnSync("git", ["init", "-q", root], { encoding: "utf8", env: { ...process.env, PATH: scrub.stdout.trim() } });
	assert.equal(gi.status, 0, `the fixture root must init as a repo: ${gi.stderr}`);
	// The stand-in: the seam target. It logs argv and exits 0 — never a compiled artifact,
	// which the seam explicitly allows (policyshim.sh shim_find_real).
	const callsLog = path.join(dir, "calls.log");
	const standin = path.join(dir, "real-git-standin");
	writeFileSync(standin, `#!/usr/bin/env bash\nprintf '%s\\n' "$*" >> "${callsLog}"\nexit 0\n`, { mode: 0o755 });
	const nodeDir = path.dirname(process.execPath);
	const shimPath = path.join(shimDir, "git");
	return {
		root,
		foreign,
		selfTree,
		callsLog,
		spyLog: opts.driverSpy ? spyLog : undefined,
		run(args, cwd, extraEnv = {}) {
			const r = spawnSync(BASH, [shimPath, ...args], {
				cwd,
				env: {
					PATH: `${nodeDir}:/usr/bin:/bin`,
					MULTIPI_SHIM_REAL_GIT: standin,
					MULTIPI_HOME: path.join(root, "home"),
					...extraEnv,
				},
				encoding: "utf8",
				timeout: 20_000,
			});
			return { status: r.status ?? -1, stdout: r.stdout ?? "", stderr: r.stderr ?? "" };
		},
		cleanup() {
			rmSync(dir, { recursive: true, force: true });
			rmSync(foreign, { recursive: true, force: true });
		},
	};
}

/** The deny contract: exit 126, the named rule on stderr, and the real binary unreached. */
function assertForeignDeny(h: Harness, r: { status: number; stderr: string }): void {
	assert.equal(r.status, 126, `expected deny 126, got ${r.status}; stderr: ${r.stderr}`);
	assert.match(r.stderr, /DENIED oneshot:foreign-repo:/, `the foreign rule must name the deny: ${r.stderr}`);
	assert.ok(!existsSync(h.callsLog), "a denied init must NOT reach the real binary (no stand-in call logged)");
}

test("an inherited _SIM_INIT_DIR cannot steer the init target: a foreign no-positional init is denied", () => {
	// review-322 r2 SF1, reproduced: the env value used to win when no positional exists.
	// cwd is a foreign dir, the env points the target at a SELF path. Pre-fix: ALLOW, the
	// real git creates the repo in the foreign dir. Post-fix: the env is neutralized, the
	// target is the acting (foreign) dir, the deny lands before any exec.
	const h = armedHarness();
	try {
		const r = h.run(["init"], h.foreign, { _SIM_INIT_DIR: path.join(h.root, "proj") });
		assertForeignDeny(h, r);
	} finally {
		h.cleanup();
	}
});

test("a --git-dir redirect to a foreign location is denied before any exec (both spellings)", () => {
	// The ticket's reproduction: from a self cwd, `git --git-dir=<foreign> init` created the
	// repo at the foreign path under ALLOW (real git 2.53 verified: rc 0). Each redirected
	// location is now judged as an additional target; the worst verdict wins.
	const h = armedHarness();
	try {
		for (const shape of [`--git-dir=${h.foreign}`, "--git-dir"]) {
			const args = shape === "--git-dir" ? ["--git-dir", h.foreign, "init"] : [shape, "init"];
			const r = h.run(args, h.selfTree);
			assertForeignDeny(h, r);
			assert.ok(!existsSync(path.join(h.foreign, "HEAD")), `the ${shape} shape must leave no repo at the foreign path`);
		}
	} finally {
		h.cleanup();
	}
});

test("an init --separate-git-dir redirect to a foreign location is denied (both spellings)", () => {
	// --separate-git-dir parks the repo's git dir at the foreign path while the work tree
	// stays put. The git dir IS the repo, so it joins the judged target set.
	const h = armedHarness();
	try {
		for (const shape of [`--separate-git-dir=${h.foreign}`, "--separate-git-dir"]) {
			const args = shape === "--separate-git-dir" ? ["init", "--separate-git-dir", h.foreign] : ["init", shape];
			const r = h.run(args, h.selfTree);
			assertForeignDeny(h, r);
			assert.ok(!existsSync(path.join(h.foreign, "HEAD")), `the ${shape} shape must leave no git dir at the foreign path`);
		}
	} finally {
		h.cleanup();
	}
});

test("an init target behind a symlinked ancestor is physicalized: the symlink escape is denied", () => {
	// Classification was lexical: a symlink inside the self tree pointing outside let
	// `git init link/proj` create a foreign repo under ALLOW. The shim now resolves the
	// target through its nearest existing ancestor, so the foreign site is judged.
	const h = armedHarness();
	try {
		symlinkSync(h.foreign, path.join(h.selfTree, "link"));
		const r = h.run(["init", "link/proj"], h.selfTree);
		assertForeignDeny(h, r);
		assert.ok(!existsSync(path.join(h.foreign, "proj")), "the escape must not create anything under the symlink target");
	} finally {
		h.cleanup();
	}
});

test("the physicalized init target keeps ONE leading slash at root and an intact join below an existing ancestor (#345)", () => {
	// review-335 SHOULD FIX, reproduced: an ALL-ABSENT path walked up to root and re-added
	// root's separator, so the resolved target came out //absent/x/y. The verdict never
	// noticed — the driver's path.resolve collapses the double slash — but the target string
	// IS the contract handed to the evaluator, and it must be a plain absolute path.
	// Observation surface: the spy driver at the shim's file-boundary seam logs every
	// --target the shim resolved (no source grep, no verdict-surface proxy).
	const h = armedHarness({ driverSpy: true });
	try {
		const absent = path.join("/", "multipi-345-absent-tail", "x", "y");
		const r1 = h.run(["init", absent], h.selfTree);
		assert.equal(r1.status, 0, `the spy answers ALLOW — the call must ride through: ${r1.stderr}`);
		// Control leg: the join below an EXISTING ancestor must stay intact — the fix must
		// not eat a legitimate separator. Compare against the PHYSICAL selfTree (the shim
		// resolves through pwd -P).
		const r2 = h.run(["init", "nested-deep"], h.selfTree);
		assert.equal(r2.status, 0, `the spy answers ALLOW — the call must ride through: ${r2.stderr}`);
		const lines = readFileSync(h.spyLog!, "utf8").trim().split("\n").map((l) => JSON.parse(l as string) as string[]);
		const targets = lines.flatMap((a) => a.flatMap((x, i) => (x === "--target" && i + 1 < a.length ? [a[i + 1] as string] : [])));
		assert.deepEqual(
			targets.sort(),
			[absent, path.join(realpathSync(h.selfTree), "nested-deep")].sort(),
			`the resolved targets must carry one leading slash at root and an intact join below an existing ancestor`,
		);
	} finally {
		h.cleanup();
	}
});

test("an init inside the self tree passes the shims and reaches the real binary (control)", () => {
	// The allow path must survive the tail: a self-tree target still evaluates to ALLOW and
	// execs the real binary with the argv untouched.
	const h = armedHarness();
	try {
		const r = h.run(["init", "nested"], h.selfTree);
		assert.equal(r.status, 0, `self init must pass, got ${r.status}; stderr: ${r.stderr}`);
		assert.ok(existsSync(h.callsLog), "the allowed init must reach the real binary");
	} finally {
		h.cleanup();
	}
});

test("a fully-self --separate-git-dir init passes (control: the judged set does not over-deny)", () => {
	// Both judged locations sit inside the self tree. Over-denial here would break a
	// legitimate self operation — the fail-safe direction protects, it must not become the
	// only direction.
	const h = armedHarness();
	try {
		const r = h.run(["init", "--separate-git-dir", path.join(h.selfTree, "sgd.git"), "wt"], h.selfTree);
		assert.equal(r.status, 0, `a self separate-git-dir init must pass, got ${r.status}; stderr: ${r.stderr}`);
		assert.ok(existsSync(h.callsLog), "the allowed init must reach the real binary");
	} finally {
		h.cleanup();
	}
});
