import assert from "node:assert/strict";
import test from "node:test";
import { decideCompaction, COMPACTION_HARD_RESERVE } from "../../extension/src/compaction.ts";

/**
 * Compaction deferral (#405): the decide function behind the orchestrator's
 * `session_before_compact` hook. These tests guard the regressions that matter:
 *  - a mid-wave threshold compaction below the hard ceiling is CANCELLED — the
 *    burst-interrupting compaction the ticket names;
 *  - at or above the hard ceiling compaction PROCEEDS — the provider-overflow
 *    backstop must never be starved;
 *  - the wake boundary (no children in flight) PROCEEDS — the convenient moment;
 *  - manual `/compact` and overflow recovery ALWAYS pass through;
 *  - an unknown context window fails open (proceeds) — cancellation is opt-in.
 */

const WINDOW = 200_000;
const CEILING = WINDOW - COMPACTION_HARD_RESERVE;

type Input = Parameters<typeof decideCompaction>[0];

function input(over: Partial<Input> = {}): Input {
	return {
		reason: "threshold",
		tokensBefore: CEILING - 1_000,
		contextWindow: WINDOW,
		childrenInFlight: 2,
		...over,
	};
}

test("the hard reserve is a pinned named constant of 32768 tokens", () => {
	assert.equal(COMPACTION_HARD_RESERVE, 32768);
});

test("decideCompaction: a mid-wave threshold compaction below the hard ceiling is cancelled", () => {
	const d = decideCompaction(input());
	assert.equal(d.cancel, true);
	assert.ok(d.why.length > 0, "the decision carries a one-line reason for the console");
});

test("decideCompaction: at the hard ceiling a mid-wave compaction proceeds (boundary, not below)", () => {
	assert.equal(decideCompaction(input({ tokensBefore: CEILING })).cancel, false);
});

test("decideCompaction: at the wake boundary (no children in flight) compaction proceeds below the ceiling", () => {
	assert.equal(decideCompaction(input({ childrenInFlight: 0 })).cancel, false);
});

test("decideCompaction: a manual /compact is never cancelled, even mid-wave below the ceiling", () => {
	assert.equal(decideCompaction(input({ reason: "manual" })).cancel, false);
});

test("decideCompaction: an overflow-recovery compaction is never cancelled (the backstop stays)", () => {
	assert.equal(decideCompaction(input({ reason: "overflow" })).cancel, false);
});

test("decideCompaction: an unknown context window fails open (compaction proceeds)", () => {
	assert.equal(decideCompaction(input({ contextWindow: null })).cancel, false);
});

test("decideCompaction: a non-finite tokensBefore proceeds instead of cancelling", () => {
	// Harness defect: a NaN (or infinite) projection makes every comparison false,
	// so a bare `>= ceiling` would cancel mid-wave forever. Fail open, like an
	// unknown context window (#405 review).
	for (const bad of [Number.NaN, Number.POSITIVE_INFINITY, Number.NEGATIVE_INFINITY]) {
		assert.equal(
			decideCompaction(input({ tokensBefore: bad })).cancel,
			false,
			`tokensBefore=${String(bad)} must fail open, not cancel`,
		);
	}
});
