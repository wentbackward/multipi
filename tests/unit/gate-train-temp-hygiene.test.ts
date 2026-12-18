// Temp-hygiene pins for gate-train's kill path (ticket #390).
//
// What each test prevents:
//   1. a gate killed while HOLDING a temp file (the fixture's --gate-timeout bound,
//      an operator Ctrl-C) leaving that file behind in TMPDIR — the race #387 traced
//      to the serial-overlap pin's flaky timeout test. The kill lands while the file
//      demonstrably exists (the test polls for it), so the aftermath assertion cannot
//      pass vacuously;
//   2. the same leak on the LATE kill — during the check phase, when the gate's own
//      stop trap is installed: the exit path (runner stop + temp removal) must leave
//      TMPDIR empty and must not hang;
//   3. the kill racing ESRCH — the gate exits in the window between the probe and
//      the kill, so `process.kill(-pid)` faces a gone pid and throws. Left uncaught,
//      the errno turns the leg into an opaque ERROR instead of a clean assertion
//      (review of #390). The helper must read ESRCH as "already exited" and hand
//      back the exit descriptor Node recorded, keeping the aftermath assertions
//      reachable.

import assert from "node:assert/strict";
import test from "node:test";
import { spawn, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const GATE_TRAIN = path.join(REPO, "scripts", "gate-train.sh");
const BRANCH = "feat/390-hygiene";
const sleep = (ms: number): Promise<void> => new Promise((r) => setTimeout(r, ms));

/** One throwaway root: the project sandbox ($root/w) and the TMPDIR target ($root/sb). */
function sandbox(): string {
	return mkdtempSync(path.join(tmpdir(), "r390-hygiene-"));
}

function drop(dir: string): void {
	rmSync(dir, { recursive: true, force: true });
}

function run(cmd: string[], cwd: string, env: NodeJS.ProcessEnv): void {
	const res = spawnSync(cmd[0], cmd.slice(1), { cwd, env, encoding: "utf8" });
	assert.equal(res.status, 0, `${cmd.join(" ")} failed: ${res.stderr ?? ""}`);
}

/**
 * Build the gate environment the stress fixture uses, standalone: a scratch repo with
 * a bare origin, one check, fake-gh on PATH, scrubbed policy shims, isolated
 * MULTIPI_HOME. $root/sb is the TMPDIR target the tests poll and assert on; it must
 * hold nothing but the gate's own temp files.
 */
function gateEnv(root: string): { project: string; env: NodeJS.ProcessEnv } {
	const w = path.join(root, "w");
	const sb = path.join(root, "sb");
	for (const d of [path.join(w, "bin"), path.join(w, "home"), path.join(w, "locks"), sb]) {
		mkdirSync(d, { recursive: true });
	}
	const scrub = spawnSync(
		"/bin/bash",
		["-c", `. ${REPO}/scripts/lib/common.sh && dl_scrub_policy_shims "$PATH"`],
		{ encoding: "utf8" },
	);
	assert.equal(scrub.status, 0, "the policy-shim scrub must run");
	const env: NodeJS.ProcessEnv = {
		...process.env,
		TMPDIR: sb,
		MULTIPI_HOME: path.join(w, "home"),
		MULTIPI_LOCK_DIR: path.join(w, "locks"),
		MULTIPI_GH_SETTLE_SECONDS: "0",
		FAKE_GH_DIR: path.join(w, "gh"),
		GIT_CONFIG_GLOBAL: path.join(w, "gitconfig"),
		PATH: `${path.join(w, "bin")}:${scrub.stdout.trim()}`,
	};
	run(["git", "config", "--global", "user.name", "tester"], w, env);
	run(["git", "config", "--global", "user.email", "tester@example.invalid"], w, env);
	run(["git", "config", "--global", "init.defaultBranch", "main"], w, env);
	run(["ln", "-s", path.join(REPO, "tests", "fake-gh"), path.join(w, "bin", "gh")], w, env);
	const project = path.join(w, "project");
	run(["git", "init", "-q", "--bare", path.join(w, "origin.git")], w, env);
	spawnSync("git", ["clone", "-q", path.join(w, "origin.git"), project], { cwd: w, env });
	writeFileSync(path.join(project, "src.txt"), "line one\n");
	run(["git", "add", "."], project, env);
	run(["git", "commit", "-q", "-m", "chore: start"], project, env);
	run(["git", "push", "-q", "origin", "main"], project, env);
	run(["git", "checkout", "-q", "-b", BRANCH, "origin/main"], project, env);
	// One check that runs long enough for a mid-check kill to land inside it.
	writeFileSync(
		path.join(project, ".devloop.json"),
		JSON.stringify({
			base_branch: "main",
			checks: [{ name: "tick", command: "sleep 3", heavy: false }],
			heavy: { slots: 2, poll_seconds: 1 },
		}),
	);
	run(["git", "add", "-A"], project, env);
	run(["git", "commit", "-q", "-m", "test: hygiene fixture"], project, env);
	run(["git", "push", "-q", "-u", "origin", BRANCH], project, env);
	return { project, env };
}

/** Spawn the gate detached (its own process group) so the kill reaches the whole tree, mirroring `timeout`. */
function spawnGate(project: string, env: NodeJS.ProcessEnv) {
	return spawn("/bin/bash", [GATE_TRAIN, BRANCH], { cwd: project, env, detached: true, stdio: "ignore" });
}

/** Poll `probe` every 5 ms until it answers truthy or `budgetMs` elapses; return the answer or null. */
async function poll<T>(budgetMs: number, probe: () => T | null): Promise<T | null> {
	const deadline = Date.now() + budgetMs;
	while (Date.now() < deadline) {
		const hit = probe();
		if (hit) return hit;
		await sleep(5);
	}
	return null;
}

/**
 * Kill the gate's whole group and wait for it to exit; return the exit descriptor, or
 * null if it hung. A gate that already exited (ESRCH on a gone group) yields the exit
 * descriptor Node recorded — it exited, it did not hang (review of #390).
 */
async function killAndWait(
	gate: ReturnType<typeof spawnGate>,
): Promise<{ code: number | null; signal: NodeJS.Signals | null } | null> {
	const exited = new Promise<{ code: number | null; signal: NodeJS.Signals | null } | null>((resolve) => {
		gate.on("exit", (code, signal) => resolve({ code, signal }));
	});
	const pid = gate.pid;
	assert.ok(pid !== undefined, "the gate spawn must have a pid");
	try {
		process.kill(-pid, "SIGTERM");
	} catch (err) {
		// ESRCH: the gate exited and was reaped between the probe and the kill. Treat
		// it as "already exited": adopt the descriptor Node recorded, so the caller
		// asserts the aftermath instead of facing an opaque errno. Any other errno
		// propagates — only "no such process" means the run is over.
		if ((err as NodeJS.ErrnoException).code !== "ESRCH") throw err;
		return { code: gate.exitCode, signal: gate.signalCode };
	}
	let timer: ReturnType<typeof setTimeout> | undefined;
	const result = await Promise.race([
		exited,
		new Promise<null>((resolve) => {
			timer = setTimeout(() => resolve(null), 30_000);
		}),
	]);
	clearTimeout(timer);
	return result;
}

test("a gate killed while holding a temp file leaves nothing in TMPDIR", async () => {
	const root = sandbox();
	try {
		const { project, env } = gateEnv(root);
		const sb = path.join(root, "sb");
		const gate = spawnGate(project, env);
		// The first temp file IS the probe target: its appearance proves the gate held
		// something at kill time, so the aftermath assertion cannot pass vacuously.
		const seen = await poll(60_000, () => readdirSync(sb)[0] ?? null);
		assert.ok(seen !== null, "the gate must create a temp file before the kill lands — the probe saw none");
		const desc = await killAndWait(gate);
		assert.ok(desc !== null, "the killed gate must exit on its own — it hung after SIGTERM");
		assert.deepEqual(
			readdirSync(sb),
			[],
			`a killed gate must leave no temp file behind in TMPDIR (it held ${seen} at kill time)`,
		);
	} finally {
		drop(root);
	}
});

test("a gate killed mid-check leaves nothing in TMPDIR", async () => {
	const root = sandbox();
	try {
		const { project, env } = gateEnv(root);
		const sb = path.join(root, "sb");
		const gate = spawnGate(project, env);
		// The configured check's log (train-<index>-…, the built-in steps never carry an
		// index) appears at the check's launch: the kill then lands while the check runs —
		// the late path, after the gate's stop trap is installed.
		const logs = path.join(env.MULTIPI_HOME as string, path.basename(project), "logs");
		const started = await poll(60_000, () => {
			if (!existsSync(logs)) return null;
			return readdirSync(logs).find((f) => /^train-[0-9]+-.*\.log$/.test(f)) ?? null;
		});
		assert.ok(started !== null, "the gate must reach the check phase — no check log appeared");
		const desc = await killAndWait(gate);
		assert.ok(desc !== null, "the killed gate must exit on its own — it hung after SIGTERM");
		assert.deepEqual(readdirSync(sb), [], "a gate killed mid-check must leave no temp file behind in TMPDIR");
	} finally {
		drop(root);
	}
});

test("a gate that exited before the kill lands asserts cleanly instead of erroring", async () => {
	// The ESRCH race (item 3): a detached child that exits on its own reproduces the
	// exact state — the 'exit' event has fired, the pid is reaped, and the group kill
	// faces ESRCH. The helper must adopt the recorded exit, not let the errno escape.
	const gate = spawn("/bin/bash", ["-c", "exit 0"], { detached: true, stdio: "ignore" });
	const gone = new Promise<void>((resolve) => {
		gate.once("exit", () => resolve());
	});
	await gone;
	const desc = await killAndWait(gate);
	assert.ok(desc !== null, "an already-exited gate must read as 'exited', not hang or error");
	assert.equal(desc.code, 0, "the descriptor must carry the exit the child recorded");
	assert.equal(desc.signal, null, "a clean exit records no signal");
});
