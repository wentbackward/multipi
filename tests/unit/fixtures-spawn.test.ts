import assert from "node:assert/strict";
import test from "node:test";
import { spawn } from "node:child_process";
import { spawnGuarded, waitForChildExit } from "../fixtures.ts";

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
