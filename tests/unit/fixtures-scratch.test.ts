// Scratch-root lifecycle pins for the unit fixtures (ticket #232).
//
// The residue this pins: unit runs leaked multipi-unit-* roots. Construction failures
// and signal deaths had no cleanup path, and nothing swept the orphans. 16,190 roots
// drove /tmp inodes to 100%. The policy mirrors tests/smoke-scratch.sh (#224) on the
// node side: roots are tracked from birth, removed on exit/INT/TERM/HUP, and a 24 h
// init sweep backstops SIGKILL. TMPDIR relocates everything; no new seam.
// The file's own i232-scratch-* sandboxes get the same treatment: a dedicated module
// sweeps them at import (review round 1, #232).

import assert from "node:assert/strict";
import test from "node:test";
import { spawn, spawnSync } from "node:child_process";
import {
	chmodSync,
	existsSync,
	mkdirSync,
	mkdtempSync,
	readdirSync,
	rmSync,
	utimesSync,
	writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import * as fixtures from "../fixtures.ts";
import { SANDBOX_PREFIX } from "./scratch-sandbox.ts";

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "..", "..");
const fixturesPath = path.resolve(here, "..", "fixtures.ts");
const sandboxModulePath = path.resolve(here, "scratch-sandbox.ts");

/** The exported sweeper. This pin precedes the fix: the export arrives with it. */
function sweepStale(): (root?: string, now?: number) => void {
	const fn = (fixtures as { sweepStaleUnitRoots?: (root?: string, now?: number) => void })
		.sweepStaleUnitRoots;
	assert.equal(typeof fn, "function", "fixtures.ts must export sweepStaleUnitRoots");
	return fn as (root?: string, now?: number) => void;
}

/** One throwaway directory per test; the children's TMPDIR points here. */
function sandbox(): string {
	return mkdtempSync(path.join(tmpdir(), SANDBOX_PREFIX));
}

/** Remove a sandbox; chmod first, because git's read-only dirs defeat a plain rm (#224). */
function drop(dir: string): void {
	spawnSync("chmod", ["-R", "u+w", dir], { stdio: "ignore" });
	rmSync(dir, { recursive: true, force: true });
}

function unitRoots(dir: string): string[] {
	return readdirSync(dir).filter((name) => name.startsWith("multipi-unit-"));
}

function writeScript(dir: string, body: string): string {
	const file = path.join(dir, "child.mjs");
	writeFileSync(file, body);
	return file;
}

/**
 * The child command line: the repo's own PATH scrub (the gate's rule, #70/#151), then
 * `exec node`, so the child pid IS the node pid and signals land on the run directly.
 */
function childCommand(script: string): string[] {
	return [
		"/bin/bash",
		"-c",
		[
			`. "${path.join(repoRoot, "scripts", "lib", "common.sh")}"`,
			`export PATH="$(dl_scrub_policy_shims "$PATH")"`,
			`exec node "$1"`,
		].join("; "),
		"_",
		script,
	];
}

test("a unit run that exits normally leaves no fixture root behind", () => {
	const sb = sandbox();
	try {
		const script = writeScript(sb, [
			`import { makeFixture, BASE_CONFIG } from ${JSON.stringify(fixturesPath)};`,
			`makeFixture(BASE_CONFIG);`,
			`makeFixture(BASE_CONFIG);`,
			`// No cleanup call: the run's own exit must remove both roots.`,
		].join("\n"));
		const args = childCommand(script);
		const res = spawnSync(args[0], args.slice(1), {
			env: { ...process.env, TMPDIR: sb },
			encoding: "utf8",
			timeout: 120_000,
		});
		assert.equal(res.status, 0, `the child run must succeed: ${res.stderr}`);
		assert.deepEqual(unitRoots(sb), [], "every fixture root must be gone after the run");
	} finally {
		drop(sb);
	}
});

test("a fixture whose construction dies mid-way leaves no root behind", () => {
	const sb = sandbox();
	try {
		const script = writeScript(sb, [
			`import { makeFixture, BASE_CONFIG } from ${JSON.stringify(fixturesPath)};`,
			`try {`,
			`\tmakeFixture(BASE_CONFIG);`,
			`} catch { /* the construction failure is the case under test */ }`,
		].join("\n"));
		// An empty PATH: git cannot resolve, so construction dies right after the mkdtemp.
		const res = spawnSync(process.execPath, [script], {
			env: { ...process.env, TMPDIR: sb, PATH: "" },
			encoding: "utf8",
			timeout: 60_000,
		});
		assert.equal(res.status, 0, `the child must survive the failed build: ${res.stderr}`);
		assert.deepEqual(unitRoots(sb), [], "the half-built root must die with the run");
	} finally {
		drop(sb);
	}
});

test("a SIGTERM'd unit run removes its roots and exits 143", async () => {
	const sb = sandbox();
	const marker = path.join(sb, "ready.txt");
	try {
		const script = writeScript(sb, [
			`import { makeFixture, BASE_CONFIG } from ${JSON.stringify(fixturesPath)};`,
			`import { writeFileSync } from "node:fs";`,
			`makeFixture(BASE_CONFIG);`,
			`writeFileSync(${JSON.stringify(marker)}, "ready");`,
			`setInterval(() => {}, 1000); // hold the loop open until the runner TERMs us`,
		].join("\n"));
		const args = childCommand(script);
		const child = spawn(args[0], args.slice(1), {
			env: { ...process.env, TMPDIR: sb },
			stdio: "ignore",
		});
		// Attach BEFORE the kill: an early death must still resolve, never hang the test.
		const closed = new Promise<number | null>((resolve) => {
			child.on("close", (code) => resolve(code));
		});
		const deadline = Date.now() + 30_000;
		while (!existsSync(marker) && Date.now() < deadline) {
			await new Promise((resolve) => setTimeout(resolve, 50));
		}
		assert.ok(existsSync(marker), "the child never built its fixture");
		child.kill("SIGTERM");
		const code = await closed;
		assert.equal(code, 143, "the TERM trap keeps the conventional exit (#224)");
		assert.deepEqual(unitRoots(sb), [], "the root must die with the signaled run");
	} finally {
		drop(sb);
	}
});

test("the stale sweep removes an aged root, read-only nesting included, and spares young, foreign and file entries", () => {
	const sb = sandbox();
	try {
		// The #224 smoke-sweep fixture geometry, adapted to the unit prefix.
		const aged = (Date.now() - 25 * 3600 * 1000) / 1000;
		const stamp = (p: string): void => utimesSync(p, aged, aged);
		mkdirSync(path.join(sb, "multipi-unit-old111", "nested"), { recursive: true });
		writeFileSync(path.join(sb, "multipi-unit-old111", "nested", "blob"), "x\n");
		mkdirSync(path.join(sb, "multipi-unit-young222"));
		mkdirSync(path.join(sb, "multipi-smoke.old333"));
		mkdirSync(path.join(sb, "multipi-ledger.old444"));
		writeFileSync(path.join(sb, "multipi-unit-not-a-dir"), "blob");
		chmodSync(path.join(sb, "multipi-unit-old111", "nested"), 0o555);
		// Stamp the roots LAST: creating the nesting above bumped their own mtimes (#224).
		stamp(path.join(sb, "multipi-unit-old111"));
		stamp(path.join(sb, "multipi-smoke.old333"));
		stamp(path.join(sb, "multipi-ledger.old444"));
		stamp(path.join(sb, "multipi-unit-not-a-dir"));
		sweepStale()(sb, Date.now());
		assert.ok(!existsSync(path.join(sb, "multipi-unit-old111")), "an aged root must go, chmod-then-rm");
		assert.ok(existsSync(path.join(sb, "multipi-unit-young222")), "a young root may belong to a live run");
		assert.ok(existsSync(path.join(sb, "multipi-smoke.old333")), "another tool's prefix is never touched");
		assert.ok(existsSync(path.join(sb, "multipi-ledger.old444")), "another tool's prefix is never touched");
		assert.ok(existsSync(path.join(sb, "multipi-unit-not-a-dir")), "a name-matching FILE is not scratch");
	} finally {
		drop(sb);
	}
});

test("a fresh run's init sweeps the aged orphan a killed run left", () => {
	const sb = sandbox();
	try {
		mkdirSync(path.join(sb, "multipi-unit-orphan", "nested"), { recursive: true });
		writeFileSync(path.join(sb, "multipi-unit-orphan", "nested", "blob"), "x\n");
		mkdirSync(path.join(sb, "multipi-unit-young"));
		const aged = (Date.now() - 25 * 3600 * 1000) / 1000;
		utimesSync(path.join(sb, "multipi-unit-orphan", "nested"), aged, aged);
		utimesSync(path.join(sb, "multipi-unit-orphan"), aged, aged);
		// A bare import: the module's init sweep is the code under test. No git needed.
		const script = writeScript(sb, `import ${JSON.stringify(fixturesPath)};\n`);
		const res = spawnSync(process.execPath, [script], {
			env: { ...process.env, TMPDIR: sb, PATH: "" },
			encoding: "utf8",
			timeout: 60_000,
		});
		assert.equal(res.status, 0, `the init run must succeed: ${res.stderr}`);
		assert.ok(!existsSync(path.join(sb, "multipi-unit-orphan")), "the aged orphan must be swept at init");
		assert.ok(existsSync(path.join(sb, "multipi-unit-young")), "a young root survives the init sweep");
	} finally {
		drop(sb);
	}
});

test("an import of the sandbox module sweeps aged i232-scratch roots and spares young ones", () => {
	const sb = sandbox();
	try {
		// The #224 age rule on this prefix: aged root swept, young root spared, at import.
		const aged = (Date.now() - 25 * 3600 * 1000) / 1000;
		const oldRoot = path.join(sb, `${SANDBOX_PREFIX}old111`);
		const youngRoot = path.join(sb, `${SANDBOX_PREFIX}young222`);
		mkdirSync(oldRoot, { recursive: true });
		mkdirSync(youngRoot);
		utimesSync(oldRoot, aged, aged);
		// A bare import: the module's init sweep is the code under test. No git needed.
		const script = writeScript(sb, `import ${JSON.stringify(sandboxModulePath)};\n`);
		const res = spawnSync(process.execPath, [script], {
			env: { ...process.env, TMPDIR: sb, PATH: "" },
			encoding: "utf8",
			timeout: 60_000,
		});
		assert.equal(res.status, 0, `the import run must succeed: ${res.stderr}`);
		assert.ok(!existsSync(oldRoot), "an aged sandbox root must go at import");
		assert.ok(existsSync(youngRoot), "a young sandbox root survives the import sweep");
	} finally {
		drop(sb);
	}
});