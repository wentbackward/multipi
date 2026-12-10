/**
 * The `score` terminal contract (spec 2026-12-09 §1.3): the role ends with ONE JSON line —
 * `{"scores":{"<item>":<0..1>,…},"findings":[{"where","problem","fix"},…]}` — and the TOOL
 * decides APPROVE / CHANGES from the stage's rubric and threshold. The model reports, the
 * machine decides (the scenario-judge rule). Pure node.
 */

export interface ScoreFinding {
	where: string;
	problem: string;
	fix: string;
}

export interface ScoreReport {
	scores: Record<string, number>;
	findings: ScoreFinding[];
}

export interface ScoreDecision {
	result: "APPROVE" | "CHANGES";
	/** Rubric items below the threshold, missing, or — for an invalid report — all of them. */
	failed: string[];
}

/** The default pass mark of a rubric item (`stages[].threshold`). */
export const DEFAULT_SCORE_THRESHOLD = 0.7;

const str = (v: unknown): string => (typeof v === "string" ? v : "");

/**
 * Parse the report's LAST non-empty line as a score line. Null when it is not one: not
 * JSON, no `scores` object, or a score that is not a finite number in 0..1 (an invalid
 * line is a failed round — never a partial credit). `findings` is optional; entries that
 * are not objects are dropped, and missing fields read as "".
 */
export function parseScore(report: string): ScoreReport | null {
	const last = report.split("\n").map((l) => l.trim()).reverse().find((l) => l !== "") ?? "";
	if (!last.startsWith("{")) return null;
	let raw: unknown;
	try {
		raw = JSON.parse(last);
	} catch {
		return null;
	}
	if (typeof raw !== "object" || raw === null || Array.isArray(raw)) return null;
	const o = raw as Record<string, unknown>;
	if (typeof o.scores !== "object" || o.scores === null || Array.isArray(o.scores)) return null;
	const scores: Record<string, number> = {};
	for (const [k, v] of Object.entries(o.scores as Record<string, unknown>)) {
		if (typeof v !== "number" || !Number.isFinite(v) || v < 0 || v > 1) return null;
		scores[k] = v;
	}
	const findings: ScoreFinding[] = [];
	if (Array.isArray(o.findings)) {
		for (const f of o.findings) {
			if (typeof f !== "object" || f === null || Array.isArray(f)) continue;
			const fo = f as Record<string, unknown>;
			findings.push({ where: str(fo.where), problem: str(fo.problem), fix: str(fo.fix) });
		}
	}
	return { scores, findings };
}

/**
 * Decide a score round. APPROVE only when every counted rubric item has a score at or above
 * the threshold; an item with no score counts as 0. `skip` names the items that do not
 * count this round (the `needs_image` items of a text-mode run). Fail closed: an invalid
 * report (null) or an empty rubric is CHANGES.
 */
export function decideScore(report: ScoreReport | null, rubric: readonly string[], threshold: number = DEFAULT_SCORE_THRESHOLD, skip: readonly string[] = []): ScoreDecision {
	const counted = rubric.filter((item) => !skip.includes(item));
	if (rubric.length === 0) return { result: "CHANGES", failed: [] };
	if (!report) return { result: "CHANGES", failed: [...counted] };
	const failed = counted.filter((item) => (Object.hasOwn(report.scores, item) ? report.scores[item] : 0) < threshold);
	return { result: failed.length === 0 ? "APPROVE" : "CHANGES", failed };
}
