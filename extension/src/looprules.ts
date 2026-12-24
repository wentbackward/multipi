/**
 * The process-rules file (ticket #452): LOOP-RULES.md sits at the repo root, beside
 * .devloop.json, and carries the PROCESS policy of the loop — when a finding may stop
 * it (the absorb-or-block filter, rule #1) and the citation duty every escalation owes.
 * Product decisions and product debt live in docs/DECISIONS.md and the tickets; ticket
 * comments carry per-run briefs; loop state files carry machine session state, never
 * policy prose.
 *
 * The file is append-only: one entry per line, `ID | date | scope | source | statement |
 * examples`; supersession is by reference to the old ID, never an edit of an old line.
 * The operator commits entries directly; agents propose them through a ticket or a PR.
 */

import { readFileSync } from "node:fs";
import path from "node:path";

/** The rules-file name at the repo root. */
export const LOOP_RULES_FILE = "LOOP-RULES.md";

/** One entry line: the numeric ID leads, then the pipe-separated fields. */
const ENTRY_LINE = /^\s*\d+\s*\|/;

export interface LoopRulesView {
	/** The absolute path of the rules file — named even when absent (the status says where it belongs). */
	file: string;
	/** False when the file does not exist or cannot be read. */
	present: boolean;
	/** The number of entry lines; 0 when absent. */
	entries: number;
}

/**
 * Read the rules file: the path, its presence and its entry count. An absent or
 * unreadable file is a VIEW (present=false), never an error — the display surfaces
 * (devloop_status) never fail on it, and the setup skill seeds it on first install.
 */
export function readLoopRules(repoRoot: string): LoopRulesView {
	const file = path.join(repoRoot, LOOP_RULES_FILE);
	let text: string;
	try {
		text = readFileSync(file, "utf8");
	} catch {
		return { file, present: false, entries: 0 };
	}
	return { file, present: true, entries: text.split("\n").filter((l) => ENTRY_LINE.test(l)).length };
}

/**
 * Does an escalation text cite the rules? The citation grammar is deliberately small:
 * a rule ID — the word "rule" or "rules" followed by a number (an optional "#" in
 * between, as in "LOOP-RULES rule 3" or "rule #1") — or the tag "ruleless" (the
 * genuine-uncertainty tag; the tag is itself the trigger to ask). A file reference
 * with no rule ID ("see LOOP-RULES.md") is NOT a citation: it names no rule.
 */
export function escalationCitesRule(text: string): boolean {
	if (/\bruleless\b/i.test(text)) return true;
	return /\brules?\s*#?\s*\d+\b/i.test(text);
}
