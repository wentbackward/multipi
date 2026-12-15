import assert from "node:assert/strict";
import test from "node:test";
import { lintProse, lintProseWithTotals, countReportWords, reportSkeleton, DEFAULT_BANNED, DEFAULT_MAX_PARAGRAPH_SENTENCES, DEFAULT_MAX_SENTENCE_WORDS } from "../../extension/src/prose.ts";

/**
 * The STE-lite prose lint engine (spec 2026-12-13-plain-language §1/§3, ticket #204).
 * These tests pin every rule of §1 and every removal of §1 on fixtures: the rule ids
 * (long-sentence, long-paragraph, banned-word), the defaults (25 / 6 / the §1 list),
 * the whole-word case-ignored banned matcher, and the counting contract — code fences,
 * inline code, URLs, headings and table separator rows are removed first, inline code
 * counts as one word, a list item and a table cell are each their own paragraph, and a
 * sentence ends at `.`, `!`, `?`, a blank line or a list item. Plus the Non-goals pin:
 * a fixture of dense technical nouns yields no finding (no dictionary, no model).
 */

/** n filler words ending in a period: "word0 word1 … word{n-1}." */
const sent = (n: number): string => Array.from({ length: n }, (_, i) => `word${i}`).join(" ") + ".";
/** n filler words, no terminator. */
const words = (n: number): string => Array.from({ length: n }, (_, i) => `word${i}`).join(" ");
/** n short sentences, one per line (a single paragraph — no blank line between). */
const para = (n: number): string => Array.from({ length: n }, (_, i) => `Sent ${i} here now.`).join("\n");

// --- rule 1: sentence length --------------------------------------------------

test("a sentence of exactly max_sentence_words words is clean, one word over is long-sentence", () => {
	assert.equal(DEFAULT_MAX_SENTENCE_WORDS, 25, "the §1 default is pinned");
	assert.deepEqual(lintProse(sent(25), {}), []);
	const f = lintProse(sent(26), {});
	assert.equal(f.length, 1);
	assert.equal(f[0].rule, "long-sentence");
	assert.equal(f[0].line, 1);
	assert.equal(f[0].endLine, 1);
	// An explicit limit obeys the same boundary.
	assert.deepEqual(lintProse("One two three.", { maxSentenceWords: 3 }), []);
	assert.equal(lintProse("One two three.", { maxSentenceWords: 2 }).length, 1);
});

// --- rule 2: paragraph size ----------------------------------------------------

test("a paragraph of exactly max_paragraph_sentences sentences is clean, one sentence over is long-paragraph", () => {
	assert.equal(DEFAULT_MAX_PARAGRAPH_SENTENCES, 6, "the §1 default is pinned");
	assert.deepEqual(lintProse(para(6), {}), []);
	const f = lintProse(para(7), {});
	assert.equal(f.length, 1);
	assert.equal(f[0].rule, "long-paragraph");
	assert.equal(f[0].line, 1);
	assert.equal(f[0].endLine, 7, "the finding spans the whole paragraph");
	assert.equal(lintProse("A. B.", { maxParagraphSentences: 1 }).length, 1);
});

// --- rule 5: the banned matcher -------------------------------------------------

test("the default banned list is the §1 list, whole word and case ignored", () => {
	assert.deepEqual([...DEFAULT_BANNED], [
		"basically", "essentially", "actually", "very", "really",
		"in order to", "it is important to note", "it should be noted", "note that",
		"utilize", "leverage", "robust", "seamless", "comprehensive", "holistic",
		"going forward",
	], "spec §1 carries sixteen terms (the ticket body says fifteen; the spec list governs)");
	const f = lintProse("This is actually fine.", {});
	assert.equal(f.length, 1);
	assert.equal(f[0].rule, "banned-word");
	assert.equal(f[0].line, 1);
	// Case is ignored; each match is its own finding.
	assert.equal(lintProse("VERY ROBUST things.", {}).length, 2);
	assert.equal(lintProse("Basically fine.", {}).length, 1);
});

test("the banned matcher is WHOLE WORD: inside a word it never matches", () => {
	// "Every" holds "very", "robustness" holds "robust" — neither may fire.
	assert.deepEqual(lintProse("Every vendor was robustness at scale.", {}), []);
});

test("a banned PHRASE matches case-ignorantly across flexible whitespace and lines", () => {
	assert.equal(lintProse("We ship in order to serve.", {}).length, 1);
	assert.equal(lintProse("We ship In   Order To serve.", {}).length, 1);
	const f = lintProse("We note\nthat this is fine.", {});
	assert.equal(f.length, 1, "the phrase may span a line break inside the paragraph");
	assert.equal(f[0].rule, "banned-word");
	assert.equal(f[0].line, 1);
	assert.equal(f[0].endLine, 2);
});

test("banned terms inside removed text never fire (fence, inline code, URL)", () => {
	assert.deepEqual(lintProse("Run `actually` now.", {}), [], "inline code is not judged");
	assert.deepEqual(lintProse("```\nactually\n```", {}), [], "a fence is not judged");
	assert.deepEqual(lintProse("See https://example.com/actually/here for the guide.", {}), [], "a URL is not judged");
});

// --- the §1 removals -------------------------------------------------------------

test("code fences are removed before counting", () => {
	// Without the removal the 40-word fenced sentence and the banned term would fire.
	assert.deepEqual(lintProse(`Short intro line.\n\`\`\`\n${sent(40)} basically truly\n\`\`\`\nShort outro.`, {}), []);
});

test("inline code counts as ONE word (and cannot hide a sentence end)", () => {
	const line = `${words(23)} \`git push --force-with-lease\` final.`;
	assert.deepEqual(lintProse(line, {}), [], "23 words + 1 code word + 1 word = 25, the default limit");
	assert.equal(lintProse(line, { maxSentenceWords: 24 }).length, 1, "one word over fires");
	// A period INSIDE the code span does not end the sentence.
	assert.deepEqual(lintProse("Run `a.b.c` now.", { maxParagraphSentences: 1 }), []);
});

test("URLs are removed before counting", () => {
	// 25 words + a URL: clean only because the URL is removed (else 26 words).
	assert.deepEqual(lintProse(`${words(25)} https://example.com/q.`, {}), []);
	assert.deepEqual(lintProse("Read https://example.com/a/long/path/now and continue.", {}), []);
});

test("headings are removed before counting and break the paragraph", () => {
	// A 30-word terminator-less heading would merge with the line below if counted.
	assert.deepEqual(lintProse(`# ${words(30)}\nBody sentence here.`, {}), []);
	// The heading line is a boundary: 4 + 4 sentences stay two clean paragraphs.
	assert.deepEqual(lintProse("One. Two. Three. Four.\n# Heading here\nFive. Six. Seven. Eight.", { maxParagraphSentences: 6 }), []);
});

test("table separator rows are removed and break the paragraph", () => {
	// The separator line carries no words, but if it rode the paragraph the seventh
	// sentence would join it: 7 sentences would fire. Removed ⇒ 6 + 1, clean.
	assert.deepEqual(lintProse("One. Two. Three. Four. Five. Six.\n| --- | --- |\nSeven.", {}), []);
});

// --- paragraph units: list items and table cells ----------------------------------

test("a list item is its own paragraph", () => {
	const items = Array.from({ length: 7 }, (_, i) => `- Item ${i} one.`).join("\n");
	assert.deepEqual(lintProse(items, {}), [], "seven one-sentence items: merged they would be 7 sentences");
	const f = lintProse("- Fine item.\n- Actually bad item.", {});
	assert.equal(f.length, 1);
	assert.equal(f[0].rule, "banned-word");
	assert.equal(f[0].line, 2, "the finding names the item's own line");
	assert.equal(lintProse(`- ${sent(30)}`, {}).length, 1, "a long sentence inside an item fires on the item");
});

test("a table cell is its own paragraph", () => {
	const row = "| Alpha. | Beta. | Gamma. | Delta. | Epsilon. | Zeta. | Eta. |";
	assert.deepEqual(lintProse(row, {}), [], "seven one-sentence cells: the row as one paragraph would fire");
	const f = lintProse("| Fine one. | Actually bad. |", {});
	assert.equal(f.length, 1);
	assert.equal(f[0].rule, "banned-word");
	assert.equal(f[0].line, 1);
});

// --- sentence ends ----------------------------------------------------------------

test("a sentence ends at . ! ? a blank line or a list item", () => {
	// The three punctuation terminators: 4 sentences, over an explicit limit of 3.
	assert.equal(lintProse("Go. Stop! Wait? Done.", { maxParagraphSentences: 3 }).length, 1);
	// A blank line splits the paragraphs.
	assert.deepEqual(lintProse("One. Two. Three. Four.\n\nFive. Six. Seven. Eight.", { maxParagraphSentences: 6 }), []);
	// A list item ends the sentence before it (and starts its own paragraph).
	assert.deepEqual(lintProse("One. Two.\n- Three. Four.", { maxParagraphSentences: 3 }), []);
	// A period before a DIGIT does not end (1.5 is one word, not a sentence end).
	assert.equal(lintProse("Mix 1.5 liters slowly now please.", { maxSentenceWords: 5 }).length, 1);
	// A closing quote after the period still ends the sentence.
	assert.equal(lintProse('Say go." she ran.', { maxParagraphSentences: 1 }).length, 1);
});

// --- finding shape ------------------------------------------------------------------

test("a finding quote is at most 60 characters, whitespace-normalized, no newline", () => {
	const multiline = `${words(10)}\n${words(10)}\n${words(10)}.`;
	const f = lintProse(multiline, {});
	assert.equal(f.length, 1);
	assert.ok(f[0].quote.length <= 60, `quote must fit 60 chars, got ${f[0].quote.length}`);
	assert.ok(f[0].quote.length > 0);
	assert.ok(!f[0].quote.includes("\n"), "a multi-line sentence quotes as one line");
	assert.ok(f[0].quote.startsWith("word0"), "the quote starts at the sentence");
	assert.equal(f[0].line, 1);
	assert.equal(f[0].endLine, 3, "the sentence spans three lines");
});

test("findings carry the line of the offending unit", () => {
	const f = lintProse("First line fine.\nSecond line fine too.\nThe third line has actually a banned term here.", {});
	assert.equal(f.length, 1);
	assert.equal(f[0].rule, "banned-word");
	assert.equal(f[0].line, 3);
});

test("a long sentence after a line break carries ITS line, not the previous one", () => {
	// Regression: a sentence starting on line 2 begins (in the unit text) on the newline
	// that ends line 1 — the finding must attribute it to line 2, never line 1.
	const f = lintProse(`First line is clean prose here.\n${words(30)}.`, {});
	assert.equal(f.length, 1);
	assert.equal(f[0].rule, "long-sentence");
	assert.equal(f[0].line, 2);
	assert.equal(f[0].endLine, 2);
});

// --- the Non-goals pin: no dictionary, no model ---------------------------------------

test("a fixture of dense technical nouns yields no finding (no dictionary check)", () => {
	const text = [
		"The balancer sends a health probe every two seconds. A failed probe drains the backend.",
		"Traffic shifts to a healthy peer. The ledger replays its log after a crash.",
		"",
		"Checkpoints cap the replay window. Operators read the metrics panel. Alerts name the host.",
		"Run `make check` after every change. The docs live at https://example.com/docs and stay short.",
	].join("\n");
	assert.deepEqual(lintProse(text, {}), [], "technical names are allowed in any case (spec Non-goals)");
});

// --- degenerate inputs ------------------------------------------------------------------

test("empty and whitespace-only input yields no finding", () => {
	assert.deepEqual(lintProse("", {}), []);
	assert.deepEqual(lintProse("\n\n   \n", {}), []);
});

// --- the totals surface (ticket #210 — the doctor's trend share denominator) ---------

test("lintProseWithTotals counts every sentence of the text — paragraphs, list items, table cells and the unterminated tail — and never the fences or headings (#210)", () => {
	const text = [
		"# Title heading",
		"",
		"Intro line one. Intro line two.",
		"",
		"- List item alpha.",
		"- List item beta.",
		"",
		"| cell one | cell two |",
		"| --- | --- |",
		"",
		"```js",
		"fenced = code; not prose;",
		"```",
		"",
		"Tail with no terminator at all",
	].join("\n");
	const r = lintProseWithTotals(text, {});
	assert.equal(r.totalSentences, 7, "2 intro + 2 list items + 2 table cells + 1 unterminated tail; the heading, the separator row and the fence contribute nothing");
	assert.deepEqual(r.findings, [], "the fixture holds no violation — the count is the surface under test");
	// The share ingredients: one long sentence among three is 1/3 — the count and the
	// findings come from ONE pass, so the denominator can never drift from the numerator's.
	const mix = `Short one here. Another short one here.\n\n${words(30)}.`;
	const m = lintProseWithTotals(mix, {});
	assert.equal(m.totalSentences, 3);
	assert.equal(m.findings.filter((f) => f.rule === "long-sentence").length, 1);
});

test("a structure-only text (heading, fence, table separator) yields zero sentences — the n/a denominator (#210)", () => {
	const text = ["# Only structure here", "", "```", "code words are not prose.", "```", "", "| --- | --- |", ""].join("\n");
	const r = lintProseWithTotals(text, {});
	assert.equal(r.totalSentences, 0, "structure carries no sentences — the doctor prints n/a, never a share over zero");
	assert.deepEqual(r.findings, []);
	assert.equal(lintProseWithTotals("", {}).totalSentences, 0, "the empty file is the zero shape too");
});

test("lintProse is the findings view of the same pass as lintProseWithTotals (one engine, no divergence) (#210)", () => {
	for (const text of ["", "Short one here. Another short one here.", `${words(30)}.`, "Actually banned.", "- One.\n- Two.\n- Three."]) {
		const r = lintProseWithTotals(text, {});
		assert.deepStrictEqual(lintProse(text, {}), r.findings, `the two views must agree on ${JSON.stringify(text.slice(0, 24))}`);
	}
});
// --- report budgets (spec 2026-12-13 §5, ticket #208) --------------------------

test("countReportWords counts the report's words without the fenced code (#208)", () => {
	const text = [
		"# Summary",
		"",
		"Intro text here.",
		"",
		"```",
		"secret code words that never count",
		"```",
		"",
		"Outro line.",
	].join("\n");
	// The heading holds 1 word (the # is punctuation), each sentence 3 and 2; the fence holds none.
	assert.equal(countReportWords(text), 6);
	assert.equal(countReportWords(""), 0, "the empty report counts zero");
	assert.equal(countReportWords("```\nonly a fence\n```"), 0, "a fence-only report counts zero");
});

test("countReportWords keeps the engine's word convention: inline code is one word, URLs and bare punctuation are none (#208)", () => {
	assert.equal(countReportWords("Run `npm ci` now."), 3, "two words plus one inline-code span");
	assert.equal(countReportWords("See https://example.com/x for details."), 3, "the URL is removed, its neighbours count");
	assert.equal(countReportWords("---\n—\n...\n"), 0, "punctuation-only lines carry no words");
	assert.equal(countReportWords("one\r\ntwo"), 2, "CRLF input counts like LF");
	assert.equal(countReportWords("- list item here\n| table cell words |"), 6, "list items and table rows count as text");
});

test("reportSkeleton keeps the headings and the contract lines, and nothing else (#208)", () => {
	const text = [
		"# Summary",
		"",
		"Prose that never renders in the skeleton.",
		"",
		"```",
		"STATUS: FAKE — a fenced template is not a contract line",
		"```",
		"",
		"## Details",
		"",
		"**STATUS: DONE**",
		"VERDICT: APPROVE",
		"VERIFICATION: ran the unit suite",
		"",
		"Closing prose line.",
	].join("\n");
	assert.deepEqual(reportSkeleton(text), [
		"# Summary",
		"## Details",
		"STATUS: DONE",
		"VERDICT: APPROVE",
		"VERIFICATION: ran the unit suite",
	]);
	assert.deepEqual(reportSkeleton(""), [], "the empty report has an empty skeleton");
	assert.deepEqual(reportSkeleton("STATUS: DONE"), ["STATUS: DONE"], "a lone marker line renders");
});

test("reportSkeleton never renders an indented block's contract lines as claims (#208)", () => {
	// The reviewer's own reproduction (review-208): a copied template an indented
	// child put into the report is not a contract line — fences are not the only
	// hiding place.
	assert.deepEqual(reportSkeleton("    STATUS: FAKE line"), [], "a lone indented marker renders nothing");
	assert.deepEqual(reportSkeleton("     STATUS: FAKE line"), [], "five spaces are the same indented block");
	const text = [
		"# Summary",
		"Real conclusion.",
		"",
		"    # Copied template heading",
		"    STATUS: FAKE line",
		"    VERDICT: PASS",
		"",
		"STATUS: DONE",
	].join("\n");
	assert.deepEqual(reportSkeleton(text), ["# Summary", "STATUS: DONE"], "only the real contract lines survive");
	// Review round 2: a tab IS an indented code block in Markdown (one tab = four
	// spaces), so the tab-indented variants of the same hiding place are claims never.
	assert.deepEqual(reportSkeleton("\tSTATUS: FAKE line"), [], "a tab-indented marker renders nothing");
	assert.deepEqual(reportSkeleton("\tVERDICT: PASS"), [], "a tab-indented verdict is not a claim");
	assert.deepEqual(reportSkeleton("\t# Copied heading"), [], "a tab-indented heading is not a claim");
});
