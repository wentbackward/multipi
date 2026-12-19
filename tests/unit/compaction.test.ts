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
 *
 * Ticket #408 made the timing a config choice; the decide function carries both
 * knobs (`deferMidWave`, `hardReserve`) and the tests below guard their edges:
 * defer off ⇒ never cancel; a custom reserve moves the boundary; a reserve at or
 * beyond the window leaves no positive ceiling ⇒ fail open (proceeds).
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
		deferMidWave: true,
		hardReserve: COMPACTION_HARD_RESERVE,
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

// --- the #408 knobs -----------------------------------------------------------

test("decideCompaction: deferMidWave false never cancels, even mid-wave below the ceiling", () => {
	// The operator switched deferral off: compaction is pure threshold behaviour.
	const d = decideCompaction(input({ deferMidWave: false }));
	assert.equal(d.cancel, false);
	assert.ok(d.why.length > 0, "the decision carries a one-line reason for the console");
});

test("decideCompaction: a custom hardReserve moves the boundary both ways", () => {
	// Window 200k. A LARGER reserve (50k) lowers the ceiling to 150k: 167231
	// tokens — below the DEFAULT ceiling, so the default cancels — now proceeds;
	// 149999 still cancels.
	assert.equal(decideCompaction(input({ tokensBefore: 167_231, hardReserve: 50_000 })).cancel, false);
	assert.equal(decideCompaction(input({ tokensBefore: 149_999, hardReserve: 50_000 })).cancel, true);
	// A SMALLER reserve (1k) raises the ceiling to 199k: 198k cancels where the
	// default (ceiling 167232) would have proceeded; at the ceiling it proceeds.
	assert.equal(decideCompaction(input({ tokensBefore: 198_000, hardReserve: 1_000 })).cancel, true);
	assert.equal(decideCompaction(input({ tokensBefore: 199_000, hardReserve: 1_000 })).cancel, false);
});

test("decideCompaction: a hardReserve at or beyond the context window proceeds (fail open)", () => {
	// Mid-wave, far below the default ceiling: a reserve >= the window leaves no
	// positive ceiling, so compaction proceeds — the same fail-open direction as
	// an unknown window (#408).
	assert.equal(decideCompaction(input({ hardReserve: WINDOW })).cancel, false);
	assert.equal(decideCompaction(input({ hardReserve: WINDOW + 50_000 })).cancel, false);
});
