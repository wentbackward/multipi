// Armed-PATH immunity pins for the unit fixtures (ticket #369).
//
// The residue this pins: a dogfood session arms PATH with the policy-shims dir, and every
// unit file importing tests/fixtures.ts spawned git through the shims. Fixture setup died
// `DENIED oneshot:foreign-repo` (#366's report: 11 docs-decisions deaths). The cure is the
// codified scrub, the node twin of dl_scrub_policy_shims (scripts/lib/common.sh, ticket
// #70): drop every PATH entry whose git or gh is an interpreted script. The shims protect
// the loop's sessions and must never veto the loop's own verification — the posture
// tests/smoke-lib.sh takes at entry.
//
// Regressions prevented: an entry with an interpreted git or gh surviving the scrub (the
// fixtures die DENIED again), or a clean entry dropped by mistake (git stops resolving).

import assert from "node:assert/strict";
import test from "node:test";
import { execFileSync, spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import * as fixtures from "../fixtures.ts";
import { SANDBOX_PREFIX } from "./scratch-sandbox.ts";

const here = path.dirname(fileURLToPath(import.meta.url));
const fixturesPath = path.resolve(here, "..", "fixtures.ts");

/** The exported scrub. This pin precedes the fix: the export arrives with it. */
function scrub(): (pathValue: string) => string {
	const fn = (fixtures as { scrubPolicyShims?: (pathValue: string) => string }).scrubPolicyShims;
	assert.equal(typeof fn, "function", "fixtures.ts must export scrubPolicyShims");
	return fn as (pathValue: string) => string;
}

/** One throwaway sandbox per test; the fake bins and the child script live here. */
function sandbox(): string {
	return mkdtempSync(path.join(tmpdir(), SANDBOX_PREFIX));
}

function drop(dir: string): void {
	rmSync(dir, { recursive: true, force: true });
}

/** A fake PATH dir whose named binary is an interpreted script denying every call. */
function armedDir(sb: string, name: string, bin: string): string {
	const dir = path.join(sb, name);
	mkdirSync(dir, { recursive: true });
	writeFileSync(path.join(dir, bin), `#!/bin/sh\nprintf 'DENIED ${name}\\n' >&2\nexit 126\n`, { mode: 0o755 });
	return dir;
}

test("the PATH scrub drops entries whose git or gh is an interpreted script, keeps the rest in order", () => {
	const sb = sandbox();
	try {
		const interpGit = armedDir(sb, "interp-git", "git");
		const interpGh = armedDir(sb, "interp-gh", "gh");
		// A compiled stub: the first bytes are not `#!`, so the entry stays.
		const compiled = path.join(sb, "compiled");
		mkdirSync(compiled);
		writeFileSync(path.join(compiled, "git"), "\u007fELF stub\n", { mode: 0o755 });
		// An ordinary dir carrying no git and no gh at all stays.
		const plain = path.join(sb, "plain");
		mkdirSync(plain);
		// A one-byte `#` file is NOT the two-byte magic — the entry stays (rule boundary).
		const hashOnly = path.join(sb, "hash-only");
		mkdirSync(hashOnly);
		writeFileSync(path.join(hashOnly, "git"), "#", { mode: 0o755 });
		// A missing entry passes through untouched, as the shell scrub passes it.
		const missing = path.join(sb, "missing");

		const input = [interpGit, compiled, "", missing, interpGh, plain, hashOnly].join(":");
		assert.deepEqual(
			scrub()(input).split(":"),
			[compiled, missing, plain, hashOnly],
			"only the interpreted-script entries go; empty entries drop as the shell scrub drops them; order holds",
		);
	} finally {
		drop(sb);
	}
});

test("the fixture harness builds and commits a repo under an armed policy-shim PATH", () => {
	const sb = sandbox();
	const armed = armedDir(sb, "armed-bin", "git");
	try {
		// The child inherits an ARMED PATH: the fake shim dir leads, denying every git
		// call. The harness import must scrub it off before the first fixture git runs.
		const script = path.join(sb, "child.mjs");
		writeFileSync(script, [
			`import { makeFixture, BASE_CONFIG } from ${JSON.stringify(fixturesPath)};`,
			`import { execFileSync } from "node:child_process";`,
			`const fx = makeFixture(BASE_CONFIG);`,
			`const sha = execFileSync("git", ["rev-parse", "--short", "HEAD"], { cwd: fx.repo, encoding: "utf8" }).trim();`,
			`console.log("OK " + sha);`,
		].join("\n"));
		const res = spawnSync(process.execPath, [script], {
			env: { ...process.env, TMPDIR: sb, PATH: `${armed}:${process.env.PATH}` },
			encoding: "utf8",
			timeout: 120_000,
		});
		assert.equal(res.status, 0, `the armed fixture run must survive the shim: ${res.stderr}`);
		assert.match(res.stdout, /^OK [0-9a-f]{7,}$/m, "the run must print the fixture's commit");
	} finally {
		drop(sb);
	}
});

test("a symlinked shim dir is dropped like its target — the scrub resolves the entry's realpath", () => {
	// The #375 named drift case: the shell twin and the export both realpath the entry
	// dir before the magic check, so a symlinked shim dir drops exactly like its target.
	const sb = sandbox();
	try {
		const target = armedDir(sb, "symlink-target", "git");
		const link = path.join(sb, "shims-link");
		symlinkSync(target, link);
		const compiled = path.join(sb, "compiled");
		mkdirSync(compiled);
		writeFileSync(path.join(compiled, "git"), "\u007fELF stub\n", { mode: 0o755 });
		assert.deepEqual(
			fixtures.scrubPolicyShims([link, compiled].join(":")).split(":"),
			[compiled],
			"the symlink entry drops via its target's magic; the order holds",
		);
	} finally {
		drop(sb);
	}
});

test("a FIFO named git does not wedge the scrub — the entry passes, as the shell's [ -f ] skips it", () => {
	// Regression prevented: openSync on a FIFO with no writer blocks forever, so one
	// FIFO in a PATH dir would hang the whole suite. The shell twin's [ -f ] skips it;
	// the scrub must too. The scrub runs in a CHILD under a timeout: an unguarded block
	// becomes a red pin here, never a wedged run.
	const sb = sandbox();
	try {
		const fifoDir = path.join(sb, "fifo-dir");
		mkdirSync(fifoDir);
		execFileSync("mkfifo", [path.join(fifoDir, "git")]);
		const script = path.join(sb, "child.mjs");
		writeFileSync(script, [
			`import { scrubPolicyShims } from ${JSON.stringify(fixturesPath)};`,
			`process.stdout.write(scrubPolicyShims(${JSON.stringify(fifoDir)}));`,
		].join("\n"));
		// The child's PATH is inert, so the fixtures import-time scrub cannot hang either.
		// killSignal SIGKILL: a child blocked in openSync cannot service the SIGTERM
		// handler fixtures.ts registers, so SIGTERM would never land — SIGKILL always does.
		const res = spawnSync(process.execPath, [script], {
			encoding: "utf8", env: { ...process.env, PATH: "/usr/bin:/bin" }, timeout: 20_000, killSignal: "SIGKILL",
		});
		assert.equal(res.status, 0, `the scrub must not block on a FIFO: ${res.stderr || String(res.signal)}`);
		assert.equal(res.stdout, fifoDir, "a FIFO entry passes through untouched, as the shell scrub passes it");
	} finally {
		drop(sb);
	}
});

test("doctor.test rides the exported scrub — no second copy lives in the file", () => {
	// The drift this prevents: a hand-rolled inline scrub diverging from the export
	// (#369's tail: doctor.test's copy skipped the entry realpathSync the shell twin
	// performs). The ticket pins the cure via the suite, not a review-time grep.
	const src = readFileSync(path.join(here, "doctor.test.ts"), "utf8");
	assert.match(
		src,
		/import\s*\{[^}]*\bscrubPolicyShims\b[^}]*\}\s*from\s*"\.\.\/fixtures\.ts"/,
		"doctor.test.ts must import scrubPolicyShims from ../fixtures.ts",
	);
	assert.ok(!src.includes("openSync") && !src.includes("readSync"),
		"doctor.test.ts still carries a hand-rolled magic scan — it must ride the export");
});