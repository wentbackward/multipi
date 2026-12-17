// Regression guard (#287): heavy.sh sizes the machine-wide queue from heavy.slots ALONE.
// The implementer capacity (implementers.max) must never leak into the heavy-job queue —
// the two limits have different costs and are configured apart.
import assert from "node:assert/strict";
import test from "node:test";
import { spawn, execFileSync } from "node:child_process";
import { existsSync, mkdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { makeFixture } from "../fixtures.ts";

const HEAVY_SH = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../scripts/heavy.sh");

/** Block until `file` exists (bounded); throws on timeout. Short bounded polls keep the
 * event loop free for the spawned children's exit events. */
function waitForFile(file: string, timeoutMs: number): void {
	const deadline = Date.now() + timeoutMs;
	while (!existsSync(file)) {
		if (Date.now() > deadline) throw new Error(`timed out waiting for ${file}`);
		execFileSync("sleep", ["0.05"]);
	}
}

function exitCode(child: ReturnType<typeof spawn>): Promise<number | null> {
	return new Promise((resolve) => child.on("exit", resolve));
}

test("heavy.sh sizes the queue from heavy.slots and ignores implementers.max", async () => {
	// Config: heavy.slots=2, implementers.max=1. If heavy.sh honoured implementers.max the
	// queue would clamp to ONE job and job B could not overlap job A. Job A holds its slot
	// for 5 s; B must start (and finish) INSIDE that window — the overlap proves the queue
	// holds heavy.slots jobs. The 5 s hold widens the overlap window fivefold over the 1 s
	// poll latency (#299): a loaded batch-gate machine cannot expire it before B starts.
	// The lock dir and TMPDIR are fixture-local: the run touches
	// nothing of the machine's (no shared slot locks, no stray pytest base dirs).
	const fx = makeFixture(JSON.stringify({
		base_branch: "main",
		heavy: { slots: 2, poll_seconds: 1 },
		implementers: { max: 1 },
	}));
	const flags = path.join(fx.dir, "flags");
	mkdirSync(flags, { recursive: true });
	const env = {
		...process.env,
		MULTIPI_LOCK_DIR: path.join(fx.dir, "locks"),
		TMPDIR: path.join(fx.dir, "tmp"),
		FLAG_DIR: flags,
	};
	mkdirSync(env.TMPDIR, { recursive: true });
	const run = (script: string) => spawn("bash", [HEAVY_SH, "bash", "-c", script], { cwd: fx.repo, env, stdio: "ignore" });
	try {
		const a = run(`touch "$FLAG_DIR/a.start"; sleep 5; touch "$FLAG_DIR/a.end"`);
		waitForFile(path.join(flags, "a.start"), 10_000);
		const b = run(`touch "$FLAG_DIR/b.start"; touch "$FLAG_DIR/b.end"`);
		waitForFile(path.join(flags, "b.start"), 10_000);
		assert.ok(!existsSync(path.join(flags, "a.end")), "job B overlapped job A: the queue holds heavy.slots jobs, not implementers.max");
		const [rcA, rcB] = await Promise.all([exitCode(a), exitCode(b)]);
		assert.equal(rcA, 0, "job A exits 0");
		assert.equal(rcB, 0, "job B exits 0");
		assert.ok(existsSync(path.join(flags, "a.end")), "job A completed");
	} finally {
		fx.cleanup();
	}
});
