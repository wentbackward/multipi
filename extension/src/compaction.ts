/**
 * Compaction deferral (#405): the decision function behind the orchestrator's
 * `session_before_compact` hook.
 *
 * Auto-compaction fires between turns inside a run. Mid-wave, that interrupts
 * the orchestrator while it loads role reports. This module defers such a
 * compaction to a convenient boundary: it cancels when children are in flight
 * AND the projected context is below the hard ceiling. At or above the ceiling
 * compaction proceeds, and at the wake boundary (no children in flight) it
 * proceeds too — the idle-adjacent moment the pre-prompt check provides.
 *
 * Provider overflow recovery stays the backstop: an overflow-triggered
 * compaction is never cancelled, and a manual `/compact` is never cancelled
 * either — the user asked for it. An unknown context window fails open, and so
 * does a non-finite token projection (a harness defect, not a wave signal).
 *
 * Pure node: no pi imports, no IO. The extension (index.ts) wires it to the
 * hook; the trigger site and the projected tokens come from the hook payload
 * (`reason`, `preparation.tokensBefore`) and `ctx.getContextUsage()`. The two
 * timing knobs (#408) come from the `compaction` block of .devloop.json.
 */

/**
 * The DEFAULT hard reserve (#405): tokens held back from the projected context
 * when the operator configures no ceiling — ceiling = contextWindow − reserve.
 * Ticket #408 made the reserve a config choice (`compaction.hard_reserve`):
 * this constant is now the fallback an absent or invalid value lands on. Above
 * the ceiling compaction proceeds regardless of the wave.
 */
export const COMPACTION_HARD_RESERVE = 32768;

/** What triggered the compaction — the hook's `reason` field, verbatim. */
export type CompactionTrigger = "manual" | "threshold" | "overflow";

export interface CompactionDecisionInput {
	reason: CompactionTrigger;
	/** Projected context tokens at compaction time (`preparation.tokensBefore`). */
	tokensBefore: number;
	/** The active model's context window, or null when the harness did not report one. */
	contextWindow: number | null;
	/** Dispatch children in flight in this orchestrator session (childreg). */
	childrenInFlight: number;
	/** Operator knob (#408, `compaction.defer_mid_wave`): false ⇒ never cancel —
	 * compaction is pure threshold behaviour. True keeps the #405 deferral. */
	deferMidWave: boolean;
	/** Operator knob (#408, `compaction.hard_reserve`): ceiling = contextWindow −
	 * hardReserve. At or beyond the window the ceiling is not positive and
	 * compaction proceeds (fail open). */
	hardReserve: number;
}

export interface CompactionDecision {
	/** True when the hook must return `{ cancel: true }`. */
	cancel: boolean;
	/** One-line rationale for the console. */
	why: string;
}

/**
 * Decide whether a compaction waits for a convenient boundary. The only
 * cancellation path: deferral switched on (#408), a threshold-triggered
 * compaction, a wave in flight, and the projected context strictly below the
 * hard ceiling. Everything else proceeds.
 */
export function decideCompaction(input: CompactionDecisionInput): CompactionDecision {
	const { reason, tokensBefore, contextWindow, childrenInFlight, deferMidWave, hardReserve } = input;
	if (reason === "manual") {
		return { cancel: false, why: "manual /compact passes through" };
	}
	if (reason === "overflow") {
		return { cancel: false, why: "overflow recovery is the backstop and passes through" };
	}
	if (!deferMidWave) {
		return { cancel: false, why: "compaction deferral is switched off (defer_mid_wave false): compaction proceeds" };
	}
	if (childrenInFlight <= 0) {
		return { cancel: false, why: "no wave in flight: convenient boundary, compaction proceeds" };
	}
	if (contextWindow === null) {
		return { cancel: false, why: "context window unknown: compaction proceeds (fail open)" };
	}
	if (!Number.isFinite(tokensBefore)) {
		// Harness defect guard (#405 review): a NaN projection makes every
		// comparison false, so a bare `>= ceiling` would cancel mid-wave forever.
		// Fail open, the same direction as an unknown context window.
		return { cancel: false, why: "projected context is not a finite number: compaction proceeds (fail open)" };
	}
	const ceiling = contextWindow - hardReserve;
	if (ceiling <= 0) {
		// A reserve at or beyond the window leaves no positive ceiling (#408).
		// Proceed — the same fail-open direction as an unknown context window.
		return { cancel: false, why: `hard reserve ${hardReserve} leaves no positive ceiling (window ${contextWindow}): compaction proceeds (fail open)` };
	}
	if (tokensBefore >= ceiling) {
		return { cancel: false, why: `projected context ${tokensBefore} is at or above the hard ceiling ${ceiling}` };
	}
	return {
		cancel: true,
		why: `deferring mid-wave compaction: ${tokensBefore} tokens is below the hard ceiling ${ceiling} while ${childrenInFlight} child(ren) are in flight`,
	};
}
