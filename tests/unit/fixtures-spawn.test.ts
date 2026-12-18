import assert from "node:assert/strict";
import test from "node:test";
import { spawn, type ChildProcess } from "node:child_process";
import { EventEmitter } from "node:events";
import { spawnGuarded, waitForChildExit, withLiveChild } from "../fixtures.ts";

// Ticket #387: a pause leg died opaquely under parallel load — a late async spawn
// 'error' event fired while no test was active, and node --test reported a
// file-level "test failed" at 1:1 with no named leg. These guards turn every
// spawn/exit boundary into a bounded failure that names its leg.

test("spawnGuarded resolves the child once the process has spawned", async () => {
	const child = await spawnGuarded("spawn-verdict-leg", "sleep", ["0.2"], { stdio: "ignore" });
	assert.ok(child.pid !== undefined && child.pid > 0, `pid present, got ${String(child.pid)}`);
	await waitForChildExit("spawn-verdict-leg-exit", child, 10_000);
});

test("spawnGuarded rejects NAMED with the leg label when the binary cannot spawn — the file survives to report it", async () => {
	// The file reaching this assertion IS half the guard: an unguarded 'error'
	// event on this spawn would kill the file with an opaque "test failed" (#387).
	const failure = await spawnGuarded("missing-binary-leg", "definitely-missing-bin-xyz", []).then(
		() => undefined,
		(err: Error) => err,
	);
	assert.ok(failure instanceof Error, "the spawn failure surfaces as a rejection");
	assert.ok(failure.message.includes("missing-binary-leg"), `message names the leg: ${failure.message}`);
});

test("waitForChildExit resolves once the child exits", async () => {
	const child = spawn("sleep", ["0.2"], { stdio: "ignore" });
	await waitForChildExit("exit-resolve-leg", child, 10_000);
});

test("waitForChildExit rejects NAMED when the child outlives the window", async () => {
	const child = spawn("sleep", ["30"], { stdio: "ignore" });
	try {
		const failure = await waitForChildExit("exit-timeout-leg", child, 150).then(
			() => undefined,
			(err: Error) => err,
		);
		assert.ok(failure instanceof Error, "the timeout surfaces as a rejection");
		assert.ok(failure.message.includes("exit-timeout-leg"), `message names the leg: ${failure.message}`);
	} finally {
		child.kill("SIGKILL"); // our own test child; never left to linger
	}
});

test("waitForChildExit resolves at once for an already-dead child instead of hanging on a spent event", async () => {
	const child = spawn("sleep", ["0.2"], { stdio: "ignore" });
	await waitForChildExit("pre-exit-leg", child, 10_000);
	// The exit event is spent; a second wait on a dead child must resolve, not stall.
	await waitForChildExit("pre-exit-leg-again", child, 150);
});

// --- verdict-timeout orphan hunt (ticket #391, item 1) -------------------------------------
//
// A real fork settles in well under a millisecond, so no verdict window can force
// the timeout path against a real spawn without a timing lottery. The test drives
// the handler through a stand-in child that never emits 'spawn' or 'error': the
// verdict expires for sure, and the kill must be issued. Node 24 honours kill()
// before 'spawn' (the pending fork dies), so a killed stand-in stands for a real
// late spawn: the child cannot orphan.

test("verdict timeout kills the child — a stalled spawn never orphans (#391)", async () => {
	const events = new EventEmitter();
	const kills: unknown[] = [];
	const fake = Object.assign(events, {
		kill: (signal: unknown) => {
			kills.push(signal);
			return true;
		},
	}) as unknown as ChildProcess;

	const failure = await spawnGuarded("stall-leg", "sleep", ["120"], {}, 10, () => fake).then(
		() => undefined,
		(err: Error) => err,
	);
	assert.ok(failure instanceof Error, "the stalled verdict rejects");
	assert.ok(failure.message.includes("stall-leg"), `message names the leg: ${failure.message}`);
	assert.deepEqual(kills, ["SIGKILL"], "the timed-out child was killed, not abandoned");
});

// --- failure-path cleanup (ticket #391, item 2) ---------------------------------------------
//
// pause.test's live child used to linger its full 120 s whenever an assertion
// before the exit wait failed. withLiveChild kills whatever the body leaves
// behind, and this test simulates the failure path for real.

test("withLiveChild kills the child when the body throws — a failed assertion leaves no orphan (#391)", async () => {
	let seen: ChildProcess | undefined;
	const boom = await withLiveChild("throw-leg", "sleep", ["30"], {}, async (child) => {
		seen = child;
		throw new Error("simulated assertion failure");
	}).then(() => undefined, (err: Error) => err);
	assert.ok(boom instanceof Error && boom.message === "simulated assertion failure", `the body's failure propagates: ${String(boom)}`);
	assert.ok(seen !== undefined && seen.pid !== undefined, "the body saw the live child");
	// Bound the wait and sweep up ourselves: a regression must fail the test
	// WITHOUT turning the test into an orphan factory.
	try {
		await waitForChildExit("throw-leg cleanup", seen, 5000);
	} finally {
		seen.kill("SIGKILL");
	}
});
