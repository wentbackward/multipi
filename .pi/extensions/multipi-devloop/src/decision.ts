/**
 * The append-only decisions journal's entry verdicts and compaction grammar (spec
 * 2026-12-13-plain-language §7.1/§7.2, tickets #211/#212). PURE NODE: no IO — the
 * entry line, the word budget, the prose engine (prose.ts) and the journal text
 * decide whether an entry may enter the journal and when the journal is compact.
 * The writer glue (argument parsing, the config read, the file append) is
 * decision-cli.ts; the gate-side counterpart is the built-in `decisions` check in
 * gate-train.sh; the bash surfaces (docs-archive.sh, doctor) read the same grammar
 * from scripts/lib/common.sh dl_journal_index.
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

/** One journal entry line: its 1-based line number, its date and its full text. */
export interface JournalEntry {
	line: number;
	date: string;
	text: string;
}

/**
 * The journal's entry lines (ticket #212): `- YYYY-MM-DD` lines (optionally followed
 * by a space) OUTSIDE code fences and OUTSIDE a `## Standing decisions` section. The
 * section is the heading plus its tight list: it ends at the first blank line, at the
 * next `## ` heading, or at the last line — whichever comes first (a LOOSE standing
 * list leaks its later items into the entry count: the Standing decisions summary
 * ticket writes a tight one). File order = oldest first. The TS mirror of
 * scripts/lib/common.sh dl_journal_index: the bash surfaces read the grammar from
 * there, this copy feeds the extension surfaces (devloop_status). A fence line
 * toggles on up to three leading spaces then ``` or ~~~; a trailing CR is stripped
 * before the match, exactly as the awk reading does.
 */
export function journalEntries(journal: string): JournalEntry[] {
	const out: JournalEntry[] = [];
	let infence = false;
	let instand = false;
	const lines = journal.split("\n");
	for (let i = 0; i < lines.length; i++) {
		const text = lines[i].replace(/\r$/, "");
		if (/^ {0,3}(```|~~~)/.test(text)) {
			infence = !infence;
			continue;
		}
		if (infence) continue;
		if (/^##[ \t]/.test(text)) {
			instand = text.toLowerCase().replace(/[ \t]+$/, "") === "## standing decisions";
			continue;
		}
		if (instand) {
			// A blank line ends the section; its list lines are never entries.
			if (/^[ \t]*$/.test(text)) instand = false;
			continue;
		}
		const m = /^- (\d{4}-\d{2}-\d{2})( |$)/.exec(text);
		if (m) out.push({ line: i + 1, date: m[1], text });
	}
	return out;
}

/**
 * The compaction trigger (plain-language spec §7.2; hysteresis ticket #280): the
 * journal is compact when its live entries pass `prose.decision_entries` — STRICTLY
 * past the trigger, never at it. Informational only: the line reports the trigger
 * state; the GATE compacts an over-trigger journal on the next train (nothing here
 * blocks anything, and no ticket is ever raised for it).
 */
export function decisionsCompact(entries: readonly JournalEntry[], trigger: number): boolean {
	return entries.length > trigger;
}
