/**
 * The STE-lite prose lint engine (spec 2026-12-13-plain-language §1/§3, ticket #204).
 * PURE NODE: no IO, no dictionary, no model — `lintProse(text, rules)` is a function of
 * its two arguments, and the rule ids below are the ONE vocabulary every later consumer
 * (plan lint, gate, dispatch, decision.sh) quotes. The spec's Non-goals bind: technical
 * names are allowed in any case (a word check gives false alarms), so no dictionary;
 * no model judges style anywhere in the module.
 *
 * What the lint counts (spec §1), and the reading of each clause this engine pins:
 * - Code fences, inline code, URLs, headings and table separator rows are removed
 *   before counting. A heading is an ATX heading (`#`…`######` + space/EOL); a table
 *   separator row is a line of `|`, `-`, `:` and spaces carrying at least one `|` and
 *   one `-` (a bare `---` thematic break is left as inert zero-word text). A whole-line
 *   removal (fence, heading, separator) BREAKS the paragraph — removed lines are
 *   structure, never join two paragraphs.
 * - Inline code counts as ONE word: each span becomes an opaque sentinel character
 *   (private-use area, U+E000) — one per span, adjacent spans stay distinct words —
 *   its content is never judged for banned terms, its characters never end a sentence,
 *   and it is dropped from quotes.
 * - URLs: `http:`/`https:` URLs are removed (one space); a markdown link's TEXT stays
 *   (it is prose).
 * - A list item and a table cell are each their own paragraph; a table row splits on
 *   unescaped `|` (an escaped `\|` is cell content).
 * - A sentence ends at `.`, `!`, `?`, a blank line or a list item. Punctuation ends a
 *   sentence when a run of terminators and closing quotes/brackets after it reaches
 *   whitespace or the end; a `.` followed by a DIGIT never ends (`1.5`, `v2.0` are one
 *   word). An abbreviation ("e.g. ") falsely splits — harmless: false splits only
 *   shorten sentences, they can never invent a finding.
 * - The banned matcher is whole word or phrase, case ignored: phrase words are joined
 *   by flexible whitespace (a phrase may span a line break), and a letter/digit/underscore
 *   on either side refuses the match ("every" ≠ "very", "robustness" ≠ "robust").
 *
 * Findings carry `line` (the offending unit's first line; banned-word: the match's
 * first line), `endLine` (the unit's last line — the `--diff` consumers filter on the
 * span; equal to `line` for a single-line unit) and a quote of at most 60 characters,
 * whitespace-normalized to one line.
 */

/** The rule ids — the one vocabulary the later consumers quote (spec §1, §3). */
export type ProseRuleId = "long-sentence" | "long-paragraph" | "banned-word";

/** One finding: the line span, the rule and a ≤60-character normalized quote. */
export interface ProseFinding {
	/** 1-based line the finding starts on (banned-word: the line of the match). */
	line: number;
	/** 1-based last line of the offending unit (equal to `line` for a single-line unit). */
	endLine: number;
	rule: ProseRuleId;
	/** At most 60 characters, whitespace-normalized, no newline. */
	quote: string;
}

/** The effective rules; `lintProse` fills every missing field with its §1 default. */
export interface ProseRules {
	maxSentenceWords: number;
	maxParagraphSentences: number;
	banned: readonly string[];
}

/** §1 defaults (pinned here so config.ts and the tests share one source). */
export const DEFAULT_MAX_SENTENCE_WORDS = 25;
export const DEFAULT_MAX_PARAGRAPH_SENTENCES = 6;

/** The character window an untrusted call site lints (ticket #209 review round; reused
 * by the plan lint of #205): the engine runs quadratic time on degenerate bodies — a
 * 64 KB body once blocked the event loop for seconds. The cap bounds that synchronous
 * cost; a call site reports the cut, never silently drops what lies past it. */
export const PROSE_LINT_CHAR_CAP = 16 * 1024;

/** The default banned list: the spec §1 list verbatim (sixteen terms — the ticket #204
 * body says "fifteen"; the spec list governs, DECISIONS.md 2026-12-14). */
export const DEFAULT_BANNED: readonly string[] = [
	"basically", "essentially", "actually", "very", "really",
	"in order to", "it is important to note", "it should be noted", "note that",
	"utilize", "leverage", "robust", "seamless", "comprehensive", "holistic",
	"going forward",
];

/** Opaque stand-in for an inline-code span (private-use area: not a letter, not a digit). */
const SENTINEL = "\uE000";
const QUOTE_MAX = 60;
const TERMINATORS = ".!?";
const CLOSERS = /["')\]]/;

/** A cleaned source line: its text (URLs removed, code spans sentinelized) and the
 * ORIGINAL line number it came from (removals never shift the numbering). */
interface Line { n: number; text: string }
/** A paragraph unit: consecutive lines that form one paragraph (a list item, a table
 * cell or a run of prose lines). */
interface Unit { lines: Line[] }
/** One sentence of a unit, as an offset range of the unit's joined text. `lineIdx`
 * is the first NON-WHITESPACE offset (a sentence after a line break starts on the
 * separator newline, which belongs to the previous line's mapping). */
interface Sentence { text: string; startIdx: number; endIdx: number; lineIdx: number }

const escapeRe = (s: string): string => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/** The banned-term matcher: whole word or phrase, case ignored, flexible inner
 * whitespace. An empty term never matches. */
function bannedPattern(term: string): RegExp | null {
	const parts = term.trim().split(/\s+/).filter(Boolean);
	if (parts.length === 0) return null;
	return new RegExp(`(?<![\\p{L}\\p{N}_])${parts.map(escapeRe).join("\\s+")}(?![\\p{L}\\p{N}_])`, "giu");
}

/** One cleaned line: URLs removed (one space), inline-code spans sentinelized. */
function cleanLine(line: string): string {
	return line.replace(/https?:\/\/[^\s)>\]]+/g, " ").replace(/`[^`]+`/g, SENTINEL);
}

/** A table row (`| … |`) splits on unescaped `|`; `\|` is cell content. */
function splitCells(row: string): string[] {
	const inner = row.slice(1, -1);
	const cells: string[] = [];
	let cur = "";
	for (let i = 0; i < inner.length; i++) {
		if (inner[i] === "\\" && inner[i + 1] === "|") { cur += "|"; i++; continue; }
		if (inner[i] === "|") { cells.push(cur.trim()); cur = ""; continue; }
		cur += inner[i];
	}
	cells.push(cur.trim());
	return cells;
}

const isTableSeparator = (t: string): boolean => t.includes("|") && t.includes("-") && /^[\s|:-]+$/.test(t);
const isListItem = (line: string): boolean => /^\s*([-*+]|\d+[.)])(\s|$)/.test(line);

/** The paragraph units of the text, in order: fences, headings and separator rows are
 * removed as structural breaks; list items and table cells become their own units. */
function parseUnits(text: string): Unit[] {
	const raw = text.split("\n");
	const units: Unit[] = [];
	let cur: Line[] | null = null;
	let inFence = false;
	let fenceChar = "";
	const close = (): void => { if (cur !== null && cur.length > 0) units.push({ lines: cur }); cur = null; };
	for (let i = 0; i < raw.length; i++) {
		const line = raw[i];
		const n = i + 1;
		const fence = /^(\s{0,3})(`{3,}|~{3,})(.*)$/.exec(line);
		if (fence) {
			// An opening fence takes an info string; a closing fence carries none.
			if (!inFence) { inFence = true; fenceChar = fence[2][0]; close(); }
			else if (fence[2][0] === fenceChar && fence[3].trim() === "") { inFence = false; close(); }
			continue; // the fence line and everything inside the fence are removed
		}
		if (inFence) continue;
		if (/^\s*$/.test(line)) { close(); continue; }
		if (/^\s{0,3}#{1,6}(\s|$)/.test(line)) { close(); continue; } // ATX heading
		const t = line.trim();
		if (isTableSeparator(t)) { close(); continue; }
		if (t.startsWith("|") && t.endsWith("|") && t.length > 1) {
			close();
			for (const cell of splitCells(t)) {
				if (cell !== "") units.push({ lines: [{ n, text: cleanLine(cell) }] });
			}
			continue;
		}
		if (isListItem(line)) { close(); cur = [{ n, text: cleanLine(line) }]; continue; }
		if (cur === null) cur = [];
		cur.push({ n, text: cleanLine(line) });
	}
	close();
	return units;
}

/** Offset → 1-based line number over a unit's joined text. */
function lineFinder(unit: Unit): (idx: number) => number {
	const starts: number[] = [];
	let acc = 0;
	for (const l of unit.lines) { starts.push(acc); acc += l.text.length + 1; }
	return (idx: number): number => {
		let n = 0;
		for (let k = 0; k < starts.length; k++) { if (starts[k] <= idx) n = k; else break; }
		return unit.lines[n].n;
	};
}

/** True when the punctuation at `i` ends a sentence: `.`, `!` or `?` whose terminator
 * run (+ closing quotes/brackets) reaches whitespace or the end; `.` before a digit
 * never does (`1.5`, `v2.0`). */
function endsSentence(text: string, i: number): boolean {
	const c = text[i];
	if (c !== "." && c !== "!" && c !== "?") return false;
	if (c === ".") {
		const next = i + 1 < text.length ? text[i + 1] : "";
		if (next >= "0" && next <= "9") return false;
	}
	let j = i;
	while (j < text.length && TERMINATORS.includes(text[j])) j++;
	while (j < text.length && CLOSERS.test(text[j])) j++;
	const after = j < text.length ? text[j] : "";
	return j >= text.length || /\s/.test(after);
}

const firstNonWs = (text: string, from: number): number => {
	for (let i = from; i < text.length; i++) {
		if (!/\s/.test(text[i])) return i;
	}
	return from;
};

/** The sentences of a unit's joined text: tiled terminator-delimited ranges plus the
 * unterminated tail. A sentence ends only inside the unit — blank lines and list items
 * already broke the units. */
function splitSentences(text: string): Sentence[] {
	const out: Sentence[] = [];
	let start = 0;
	for (let i = 0; i < text.length; i++) {
		if (!endsSentence(text, i)) continue;
		let j = i;
		while (j < text.length && TERMINATORS.includes(text[j])) j++;
		while (j < text.length && CLOSERS.test(text[j])) j++;
		out.push({ text: text.slice(start, j), startIdx: start, endIdx: j, lineIdx: firstNonWs(text, start) });
		start = j;
		i = j - 1; // the consumed run is scanned, not re-tested char by char
	}
	if (start < text.length) out.push({ text: text.slice(start), startIdx: start, endIdx: text.length, lineIdx: firstNonWs(text, start) });
	return out;
}

/** Words in a sentence text: whitespace tokens holding a letter/digit count as one
 * word; every sentinel (inline-code span) counts as one more (adjacent spans = adjacent
 * words); bare punctuation counts as none. */
function countWords(text: string): number {
	let n = 0;
	for (const tok of text.split(/\s+/)) {
		if (tok === "") continue;
		if (/[\p{L}\p{N}]/u.test(tok)) n++;
		n += tok.split(SENTINEL).length - 1;
	}
	return n;
}

/** The ≤60-character quote of a text: sentinels dropped, whitespace collapsed to one
 * line, ellipsised when truncated. */
function toQuote(text: string): string {
	let q = text.split(SENTINEL).join("").replace(/\s+/g, " ").trim();
	if (q.length > QUOTE_MAX) q = q.slice(0, QUOTE_MAX - 1) + "…";
	return q;
}

/** The lint result WITH its denominator (ticket #210): the findings plus the total
 * sentence count the text yielded — the doctor's trend share divides a file's
 * long-sentence count by `totalSentences`, and a zero total prints its `n/a`
 * placeholder instead of a share. One pass produces both views, so the denominator
 * can never drift from the numerator's. */
export interface ProseLintTotals {
	findings: ProseFinding[];
	/** Every sentence the engine counted (fences, headings and separator rows excluded;
	 * list items and table cells are paragraphs of their own — #204's counting contract). */
	totalSentences: number;
}

/**
 * Lint one text and count its sentences in ONE pass. Every missing rule field takes
 * its §1 default. Findings come in document order: per paragraph unit, its over-long
 * sentences and the banned terms they hold (position order), then the over-long-
 * paragraph finding for the unit.
 */
export function lintProseWithTotals(text: string, rules: Partial<ProseRules> = {}): ProseLintTotals {
	const maxSentenceWords = rules.maxSentenceWords ?? DEFAULT_MAX_SENTENCE_WORDS;
	const maxParagraphSentences = rules.maxParagraphSentences ?? DEFAULT_MAX_PARAGRAPH_SENTENCES;
	const banned = rules.banned ?? DEFAULT_BANNED;
	const patterns = banned.map(bannedPattern).filter((p): p is RegExp => p !== null);
	const findings: ProseFinding[] = [];
	let totalSentences = 0;
	for (const unit of parseUnits(text.replace(/\r\n/g, "\n"))) {
		const joined = unit.lines.map((l) => l.text).join("\n");
		const lineOf = lineFinder(unit);
		const sentences = splitSentences(joined);
		totalSentences += sentences.length;
		for (const s of sentences) {
			if (countWords(s.text) > maxSentenceWords) {
				findings.push({ line: lineOf(s.lineIdx), endLine: lineOf(s.endIdx - 1), rule: "long-sentence", quote: toQuote(s.text) });
			}
			const hits: { index: number; length: number }[] = [];
			for (const p of patterns) {
				p.lastIndex = 0;
				let m: RegExpExecArray | null;
				while ((m = p.exec(s.text)) !== null) hits.push({ index: m.index, length: m[0].length });
			}
			hits.sort((a, b) => a.index - b.index);
			for (const h of hits) {
				findings.push({ line: lineOf(s.startIdx + h.index), endLine: lineOf(s.startIdx + h.index + h.length - 1), rule: "banned-word", quote: toQuote(s.text) });
			}
		}
		if (sentences.length > maxParagraphSentences) {
			findings.push({ line: unit.lines[0].n, endLine: unit.lines[unit.lines.length - 1].n, rule: "long-paragraph", quote: toQuote(joined) });
		}
	}
	return { findings, totalSentences };
}

/** The findings-only view of the lint (the #204 surface — prose-cli, the later gate
 * and dispatch consumers); `lintProseWithTotals` is the same pass with the sentence
 * denominator attached (ticket #210). */
export function lintProse(text: string, rules: Partial<ProseRules> = {}): ProseFinding[] {
	return lintProseWithTotals(text, rules).findings;
}

/** Renders findings as one prefixed line each (the shared renderer of the #209 dispatch
 * warning and the #205 plan lint, review-205 round 2). Findings sharing a line, rule
 * and quote form a group: one sentence holding the same banned term twice. Every member
 * of a group larger than one carries a `[hit i/m]` marker, so identical lines stay
 * distinguishable. Group totals count the FULL finding list, so a caller showing a
 * slice keeps an honest denominator. */
export function renderFindingLines(findings: ProseFinding[], prefix: string): string[] {
	const size = new Map<string, number>();
	const seen = new Map<string, number>();
	for (const f of findings) {
		const key = `${f.line}|${f.rule}|${f.quote}`;
		size.set(key, (size.get(key) ?? 0) + 1);
	}
	return findings.map((f) => {
		const key = `${f.line}|${f.rule}|${f.quote}`;
		const n = (seen.get(key) ?? 0) + 1;
		seen.set(key, n);
		const line = `${prefix}line ${f.line} ${f.rule}: ${f.quote}`;
		return (size.get(key) ?? 1) > 1 ? `${line} [hit ${n}/${size.get(key)}]` : line;
	});
}

// ---------------------------------------------------------------------------
// Report budgets (spec 2026-12-13-plain-language §5, ticket #208): the word count
// of a child report WITHOUT fenced code, and the skeleton an over-budget report
// swaps its tail for. Both are pure text functions — the budget itself (which role,
// how many words) is the config's `prose.report_words` map, read by the consumers
// (the dispatch tool, the board).
// ---------------------------------------------------------------------------

/** A fence line: up to three leading spaces, three or more backticks or tildes,
 * an optional info string (the parseUnits grammar, reused verbatim). */
const FENCE_LINE = /^(\s{0,3})(`{3,}|~{3,})(.*)$/;

/** The fence state a fence line leaves behind: an opening fence (none held) takes
 * the line's fence character; a closing fence (same character, empty info string)
 * releases it; any other fence line inside a fence keeps the state. Non-fence
 * lines return the state unchanged. */
function fenceToggle(line: string, fenceChar: string): string {
	const m = FENCE_LINE.exec(line);
	if (!m) return fenceChar;
	if (fenceChar === "") return m[2][0];
	if (m[2][0] === fenceChar && m[3].trim() === "") return "";
	return fenceChar;
}

/**
 * The word count of a child report, WITHOUT fenced code blocks (ticket #208).
 * Only the fences are excluded — headings, list items, table rows and prose all
 * count (the budget measures what the orchestrator reads, not the lint's prose
 * window). The word convention is the engine's: an inline-code span counts as ONE
 * word, URLs are removed, punctuation-only tokens count as none. Indented lines
 * count too: excluding them would let a child dodge the budget by indenting its
 * text. The skeleton (below) is the surface that treats an indented block as
 * not-a-claim.
 */
export function countReportWords(text: string): number {
	let words = 0;
	let fenceChar = "";
	for (const raw of text.replace(/\r\n/g, "\n").split("\n")) {
		if (FENCE_LINE.test(raw)) { fenceChar = fenceToggle(raw, fenceChar); continue; }
		if (fenceChar !== "") continue;
		words += countWords(cleanLine(raw));
	}
	return words;
}

/** The contract-line markers an over-budget report keeps (spec §5). */
const CONTRACT_PREFIXES = ["STATUS:", "VERDICT:", "VERIFICATION:"];

/** The bold/italic wrapper statusClaim strips before its marker test (tools.ts) —
 * the same discipline the skeleton applies before reading a contract line. */
const MARK_WRAP = /^(?:\*\*|__|\*|_)(.*?)(?:\*\*|__|\*|_)$/;

/**
 * The skeleton of an over-budget report (spec 2026-12-13 §5, ticket #208): its ATX
 * section headings and its contract lines (STATUS:, VERDICT:, VERIFICATION:), in
 * document order — the render the late-report surface swaps the body for. Fenced
 * lines and indented blocks (four spaces or a tab — one tab IS an indented code
 * block, CommonMark) are never headings or contract lines (a
 * copied template in either is not a claim); surrounding bold/italic marks are
 * stripped from a contract line and the stripped line renders.
 */
export function reportSkeleton(text: string): string[] {
	const out: string[] = [];
	let fenceChar = "";
	for (const raw of text.replace(/\r\n/g, "\n").split("\n")) {
		if (FENCE_LINE.test(raw)) { fenceChar = fenceToggle(raw, fenceChar); continue; }
		if (fenceChar !== "") continue;
		if (/^(?:\s{4}|\t)/.test(raw)) continue; // four spaces or a tab: an indented block, not a claim (review-208)
		if (/^\s{0,3}#{1,6}(\s|$)/.test(raw)) { out.push(raw.trim()); continue; }
		const line = raw.trim();
		const bare = (MARK_WRAP.exec(line)?.[1] ?? line).trim();
		if (CONTRACT_PREFIXES.some((p) => bare.startsWith(p))) out.push(bare);
	}
	return out;
}
