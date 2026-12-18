// Tail pins for the #327 serial-overlap surface (ticket #340).
//
// What each test prevents:
//   1. a typo'd `--iters 0` looping zero times and printing PASS — the vacuous green
//      review-327 flagged; the rejection must precede any scratch work;
//   2. the shared pin's judgement drifting: clean windows stay silent, a planted overlap
//      is flagged by pair, unreadable stamps are named NONNUMERIC;
//   3. the drift returning: a consumer re-defining a pin locally instead of sourcing the
//      shared snippet. The ticket sanctions this structural guard — the alternative it
//      offered (a parity pin diffing two marked regions) policed the same failure class;
//   4. a wedged gate run hanging the diagnostic forever: `--gate-timeout` ends it.
//      The named line and rc 1 prove the bound fired, and the scratch root is gone.

import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const FIXTURE = path.join(REPO, "tests", "fixtures", "serial-overlap-stress.sh");
const PIN = path.join(REPO, "tests", "fixtures", "serial-overlap-pin.sh");
const PART03 = path.join(REPO, "tests", "smoke-parts", "03-gate-chain.sh");

/** The five functions the shared pin owns; a consumer must never own a copy. */
const PIN_FNS = ["ts_begin", "ts_end", "ts_all_numeric", "iv_overlaps", "pin_flag"];

/**
 * Build the no-local-copy detector for one pin function: a definition of `fn`
 * at the start of a line, in either spelling — `fn()` or `function fn()`.
 */
function redefinitionPattern(fn: string): RegExp {
	return new RegExp(`^\\s*(?:function\\s+)?${fn}\\s*\\(\\)`, "m");
}

/** One throwaway directory; the fixture's TMPDIR points here. */
function sandbox(prefix: string): string {
	return mkdtempSync(path.join(tmpdir(), prefix));
}

/** Remove a sandbox whatever it holds. */
function drop(dir: string): void {
	rmSync(dir, { recursive: true, force: true });
}

test("the stress fixture rejects --iters 0 with a usage error before any work", () => {
	const sb = sandbox("r340-iters-");
	try {
		const res = spawnSync("/bin/bash", [FIXTURE, "--iters", "0"], {
			env: { ...process.env, TMPDIR: sb },
			encoding: "utf8",
			timeout: 120_000,
		});
		assert.equal(
			res.status,
			2,
			`--iters 0 must be a usage error, never a vacuous zero-loop PASS (status ${res.status})`,
		);
		assert.match(String(res.stderr ?? ""), /usage: serial-overlap-stress\.sh/);
		assert.deepEqual(readdirSync(sb), [], "the rejection must precede the scratch root");
	} finally {
		drop(sb);
	}
});

test("the shared overlap pin flags a planted overlap, stays silent on clean windows, names unreadable stamps", () => {
	const res = spawnSync(
		"/bin/bash",
		[
			"-c",
			[
				`set -u`,
				`. ${JSON.stringify(PIN)}`,
				`d=$(mktemp -d) || exit 1`,
				`printf 'begin p1 1000\\nend p1 3000\\n' >"$d/train-0-sp-par.log"`,
				`printf 'begin s1 2500\\nend s1 4500\\n' >"$d/train-1-sp-ser1.log"`,
				`printf 'begin s2 4600\\nend s2 6600\\n' >"$d/train-2-sp-ser2.log"`,
				`echo "FLAG1=$(pin_flag "$d")"`,
				`printf 'begin s1 3500\\nend s1 4500\\n' >"$d/train-1-sp-ser1.log"`,
				`echo "CLEAN=[$(pin_flag "$d")]"`,
				`rm -f "$d/train-2-sp-ser2.log"`,
				`echo "MISSING=[$(pin_flag "$d")]"`,
				`rm -rf "$d"`,
			].join("\n"),
		],
		{ encoding: "utf8", timeout: 60_000 },
	);
	const out = String(res.stdout ?? "");
	assert.equal(res.status, 0, `the pin script must run clean: ${res.stderr ?? ""}`);
	assert.ok(out.includes("FLAG1=OVERLAP par/ser1"), `a planted overlap must be flagged by pair: ${out}`);
	assert.ok(out.includes("CLEAN=[]"), `disjoint windows must stay silent: ${out}`);
	assert.ok(out.includes("MISSING=[NONNUMERIC"), `unreadable stamps must be named, not guessed: ${out}`);
});

test("the fixture and part 03 source the shared pin and keep no local copy", () => {
	for (const file of [FIXTURE, PART03]) {
		const src = readFileSync(file, "utf8");
		assert.ok(src.includes("serial-overlap-pin.sh"), `${file} must source the shared pin`);
		for (const fn of PIN_FNS) {
			assert.ok(
				!redefinitionPattern(fn).test(src),
				`${file} must not re-define ${fn} locally — the shared snippet is the only copy`,
			);
		}
	}
});

test("the no-local-copy guard flags a function-style redefinition of every pin", () => {
	// Regression: the guard's regex only knew the `fn()` spelling, so a consumer
	// re-defining a pin as `function fn() { ... }` slipped past it unnoticed.
	const planted = PIN_FNS.map((fn, i) =>
		i % 2 === 0 ? `function ${fn}() { :; }` : `${fn}() { :; }`,
	).join("\n");
	for (const fn of PIN_FNS) {
		assert.ok(redefinitionPattern(fn).test(planted), `the ${fn} definition must be flagged`);
	}
	// The guard must not over-widen: sourcing and calling the pin stays clean.
	const consumer = [`source "${PIN}"`, `out=$(pin_flag "$d")`].join("\n");
	for (const fn of PIN_FNS) {
		assert.ok(!redefinitionPattern(fn).test(consumer), `sourcing and calling must stay clean (${fn})`);
	}
});

test("the fixture's --gate-timeout bound ends a gate run that exceeds it", () => {
	const sb = sandbox("r340-timeout-");
	try {
		const started = Date.now();
		const res = spawnSync(
			"/bin/bash",
			[FIXTURE, "--iters", "1", "--loops", "0", "--gate-timeout", "1"],
			{ env: { ...process.env, TMPDIR: sb }, encoding: "utf8", timeout: 180_000 },
		);
		const elapsedMs = Date.now() - started;
		assert.match(String(res.stdout ?? ""), /GATE TIMEOUT/, "the fired bound must be named in the run report");
		assert.equal(res.status, 1, "a timed-out run flags and reddens the fixture (rc 1)");
		assert.ok(elapsedMs < 120_000, `the diagnostic must terminate on its own (took ${elapsedMs}ms)`);
		assert.deepEqual(readdirSync(sb), [], "the scratch root must be cleaned after the timeout");
	} finally {
		drop(sb);
	}
});
