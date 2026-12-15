/**
 * The append-only decisions journal's entry verdicts (spec 2026-12-13-plain-language
 * §7.1, ticket #211). PURE NODE: no IO — the entry line, the word budget and the ONE
 * prose engine (prose.ts) decide whether an entry may enter the journal. The writer
 * glue (argument parsing, the config read, the file append) is decision-cli.ts; the
 * gate-side counterpart is the built-in `decisions` check in gate-train.sh.
 */
import { countReportWords, lintProse, type ProseFinding, type ProseRules } from "./prose.ts";

/** The journal's entry grammar: `- YYYY-MM-DD — #<n> <text>`, one line. */
export function buildDecisionEntry(date: string, ticket: string, text: string): string {
	return `- ${date} — #${ticket} ${text}`;
}

/** The verdict of one entry line: the word budget and the prose findings. */
export interface DecisionVerdict {
	ok: boolean;
	/** The engine-convention word count of the WHOLE entry line. */
	words: number;
	/** The prose findings of the entry (empty when clean). */
	findings: ProseFinding[];
}

/**
 * One entry against `prose.decision_words` and the prose engine. The counter is
 * `countReportWords` — exact for an entry line: an entry is a single line that can
 * never be a fence line, and the engine's word convention holds (an inline-code span
 * counts as one word, URLs are removed, punctuation-only tokens count as none).
 * Both checks bind: `ok` holds only within the budget AND with zero findings.
 */
export function checkDecisionEntry(entry: string, rules: ProseRules, maxWords: number): DecisionVerdict {
	const words = countReportWords(entry);
	const findings = lintProse(entry, rules);
	return { ok: words <= maxWords && findings.length === 0, words, findings };
}