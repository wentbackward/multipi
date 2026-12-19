import assert from "node:assert/strict";
import test from "node:test";
import { lintProse, lintProseWithTotals, countReportWords, reportSkeleton, DEFAULT_MAX_PARAGRAPH_SENTENCES, DEFAULT_MAX_SENTENCE_WORDS } from "../../extension/src/prose.ts";

/**
 * The STE-lite prose lint engine (spec 2026-12-13-plain-language §1/§3, ticket #204;
 * buffered and ban-free since ticket #414). These tests pin the rule ids (long-sentence,
 * long-paragraph), the authored caps (25 / 6), the lint buffer ABOVE them (the flag is
 * strictly past cap + buffer: 30 words, 7 sentences), the absence of the banned-word
 * rule, and the counting contract — code fences, inline code, URLs, headings and table
 * separator rows are removed first, inline code counts as one word, a list item and a
 * table cell are each their own paragraph, and a sentence ends at `.`, `!`, `?`, a blank
 * line or a list item. Plus the Non-goals pin: a fixture of dense technical nouns yields
 * no finding (no dictionary, no model).
 */

/** n filler words ending in a period: "word0 word1 … word{n-1}." */
const sent = (n: number): string => Array.from({ length: n }, (_, i) => `word${i}`).join(" ") + ".";
/** n filler words, no terminator. */
const words = (n: number): string => Array.from({ length: n }, (_, i) => `word${i}`).join(" ");
/** n short sentences, one per line (a single paragraph — no blank line between). */
const para = (n: number): string => Array.from({ length: n }, (_, i) => `Sent ${i} here now.`).join("\n");

// --- rule 1: sentence length, with the buffer (#414) -------------------------------

test("a sentence within cap + buffer is clean; strictly past it is long-sentence (#414)", () => {
	assert.equal(DEFAULT_MAX_SENTENCE_WORDS, 25, "the §1 default is pinned");
	// The authored cap is 25 words; the lint flags only past 25 + 5 = 30 words.
	assert.deepEqual(lintProse(sent(25), {}), [], "the cap itself is clean");
	assert.deepEqual(lintProse(sent(28), {}), [], "inside the buffer is clean");
	assert.deepEqual(lintProse(sent(30), {}), [], "AT cap + buffer is clean — the flag is strictly past");
	const f = lintProse(sent(31), {});
	assert.equal(f.length, 1, "one word past the buffer fires");
	assert.equal(f[0].rule, "long-sentence");
	assert.equal(f[0].line, 1);
	assert.equal(f[0].endLine, 1);
	// A sentence well past the buffer still fails.
	assert.equal(lintProse(sent(35), {}).length, 1, "35 words is over any reading of the rule");
});

test("the buffer rides an explicit rule override too (#414)", () => {
	assert.deepEqual(lintProse("One two three.", { maxSentenceWords: 1 }), [], "3 ≤ 1 + 5: the buffer covers overrides");
	assert.equal(lintProse(`${words(8)}.`, { maxSentenceWords: 1 }).length, 1, "8 > 1 + 5 fires");
});

// --- rule 2: paragraph size, with the buffer (#414) ----------------------------------

test("a paragraph within cap + buffer is clean; strictly past it is long-paragraph (#414)", () => {
	assert.equal(DEFAULT_MAX_PARAGRAPH_SENTENCES, 6, "the §1 default is pinned");
	// The authored cap is 6 sentences; the lint flags only past 6 + 1 = 7 sentences.
	assert.deepEqual(lintProse(para(6), {}), [], "the cap itself is clean");
	assert.deepEqual(lintProse(para(7), {}), [], "AT cap + buffer is clean");
	const f = lintProse(para(8), {});
	assert.equal(f.length, 1);
	assert.equal(f[0].rule, "long-paragraph");
	assert.equal(f[0].line, 1);
	assert.equal(f[0].endLine, 8, "the finding spans the whole paragraph");
	// An explicit override obeys the same buffered boundary.
	assert.deepEqual(lintProse(para(2), { maxParagraphSentences: 1 }), [], "2 ≤ 1 + 1 is clean");
	assert.equal(lintProse(para(3), { maxParagraphSentences: 1 }).length, 1, "3 > 1 + 1 fires");
});

// --- the banned-word rule left the contract (#414) ------------------------------------

test("banned-era terms yield no finding — the rule left the contract (#414)", () => {
	assert.deepEqual(lintProse("This is actually fine. We utilize a very robust tool in order to ship, seamlessly and comprehensively.", {}), []);
	assert.deepEqual(lintProse("We note that robustness matters. Basically, going forward, leverage it — truly seamless.", {}), []);
});

// --- the counting contract ------------------------------------------------------------

test("code fences are removed before counting", () => {
	// Without the removal the 40-word fenced sentence would fire (40 > 30).
	assert.deepEqual(lintProse(`Short intro line.\n\`\`\`\n${sent(40)}\n\`\`\`\nShort outro.`), []);
});

test("inline code counts as ONE word (and cannot hide a sentence end)", () => {
	// 28 words + one code span + one word = 30, the buffered limit: clean only because
	// the span counts as ONE word (its content would add two more).
	const line = `${words(28)} \`git push --force-with-lease\` final.`;
	assert.deepEqual(lintProse(line, {}), []);
	assert.equal(lintProse(line, { maxSentenceWords: 24 }).length, 1, "one word past the buffered override fires");
	// A period INSIDE the code span does not end the sentence: the whole line stays
	// ONE sentence (a false split would leave three units over the limit of 1).
	assert.deepEqual(lintProse("Run `a.b.c` now.", { maxParagraphSentences: 1 }), []);
});

test("URLs are removed before counting", () => {
	// 30 words + a URL: clean only because the URL is removed (else 31 words fire).
	assert.deepEqual(lintProse(`${words(30)} https://example.com/q.`, {}), []);
	assert.deepEqual(lintProse("Read https://example.com/a/long/path/now and continue.", {}), []);
});

test("headings are removed before counting and break the paragraph", () => {
	// A 35-word terminator-less heading would merge with the line below if counted
	// (35 + 3 = 38 > 30).
	assert.deepEqual(lintProse(`# ${words(35)}\nBody sentence here.`, {}), []);
	// The heading line is a boundary: 4 + 4 sentences stay two clean paragraphs
	// (merged they would be 8 > 7).
	assert.deepEqual(lintProse("One. Two. Three. Four.\n# Heading here\nFive. Six. Seven. Eight.", {}), []);
});

test("table separator rows are removed and break the paragraph", () => {
	// The separator line carries no words, but if it rode the paragraph the eighth
	// sentence would join it: 8 > 7 would fire. Removed ⇒ 7 + 1, clean.
	assert.deepEqual(lintProse("One. Two. Three. Four. Five. Six. Seven.\n| --- | --- |\nEight.", {}), []);
});

// --- paragraph units: list items and table cells ----------------------------------

test("a list item is its own paragraph", () => {
	const items = Array.from({ length: 8 }, (_, i) => `- Item ${i} one.`).join("\n");
	assert.deepEqual(lintProse(items, {}), [], "eight one-sentence items: merged they would be 8 > 7 sentences");
	const f = lintProse(`- Fine item.\n- ${words(32)}.`, {});
	assert.equal(f.length, 1);
	assert.equal(f[0].rule, "long-sentence");
	assert.equal(f[0].line, 2, "the finding names the item's own line");
	assert.equal(lintProse(`- ${sent(35)}`, {}).length, 1, "a long sentence inside an item fires on the item");
});

test("a table cell is its own paragraph", () => {
	const row = "| Alpha. | Beta. | Gamma. | Delta. | Epsilon. | Zeta. | Eta. | Theta. |";
	assert.deepEqual(lintProse(row, {}), [], "eight one-sentence cells: the row as one paragraph would fire (8 > 7)");
	const f = lintProse(`| Fine one. | ${words(32)} |`, {});
	assert.equal(f.length, 1);
	assert.equal(f[0].rule, "long-sentence");
	assert.equal(f[0].line, 1);
});

// --- sentence ends ----------------------------------------------------------------

test("a sentence ends at . ! ? a blank line or a list item", () => {
	// The three punctuation terminators: 4 sentences, over an explicit limit of 1
	// (the buffer makes the effective limit 2).
	assert.equal(lintProse("Go. Stop! Wait? Done.", { maxParagraphSentences: 1 }).length, 1);
	// A blank line splits the paragraphs.
	assert.deepEqual(lintProse("One. Two. Three. Four.\n\nFive. Six. Seven. Eight.", {}), []);
	// A list item ends the sentence before it (and starts its own paragraph):
	// merged they would be 8 > 7 sentences.
	assert.deepEqual(lintProse("One. Two.\n- Three. Four. Five. Six. Seven. Eight.", {}), []);
	// A period before a DIGIT does not end (1.5 is one word, not a sentence end):
	// the whole 11-word sentence is ONE unit over the explicit limit of 5 (buffer:
	// 10); a false split at "1.5" would leave halves of 2 and 9 words — both clean.
	assert.equal(lintProse("Mix 1.5 liters now please stir the pot gently today ok.", { maxSentenceWords: 5 }).length, 1);
	// A closing quote after the period still ends the sentence: 3 sentences over a
	// limit of 1 (buffer: 2); a missed terminator would leave one sentence.
	assert.equal(lintProse('Say go." She ran. He watched.', { maxParagraphSentences: 1 }).length, 1);
});

// --- finding shape ------------------------------------------------------------------

test("a finding quote is at most 60 characters, whitespace-normalized, no newline", () => {
	const multiline = `${words(11)}\n${words(11)}\n${words(12)}.`;
	const f = lintProse(multiline, {});
	assert.equal(f.length, 1);
	assert.ok(f[0].quote.length <= 60, `quote must fit 60 chars, got ${f[0].quote.length}`);
	assert.ok(f[0].quote.length > 0);
	assert.ok(!f[0].quote.includes("\n"), "a multi-line sentence quotes as one line");
	assert.ok(f[0].quote.startsWith("word0"), "the quote starts at the sentence");
	assert.equal(f[0].line, 1);
	assert.equal(f[0].endLine, 3, "the sentence spans three lines");
});

test("a long sentence after a line break carries ITS line, not the previous one", () => {
	// Regression: a sentence starting on line 2 begins (in the unit text) on the newline
	// that ends line 1 — the finding must attribute it to line 2, never line 1.
	const f = lintProse(`First line is clean prose here.\n${words(32)}.`, {});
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

// --- whitespace-only tails are not sentences (#421) -------------------------------------

test("a whitespace-only tail after the last terminator is not a sentence — 7 sentences with a trailing space stay clean (#421)", () => {
	// Regression: the phantom tail counted as an eighth sentence (8 > 7 fired
	// long-paragraph on clean prose). A tab tail is whitespace the same way.
	assert.deepEqual(lintProse(`${para(7)} `, {}), [], "a trailing space after the last period");
	assert.deepEqual(lintProse(`${para(7)}\t`, {}), [], "a trailing tab");
	// A genuine 8-sentence paragraph still fires: the fix removes phantoms, never findings.
	const f = lintProse(`${para(8)} `, {});
	assert.equal(f.length, 1, "the real eighth sentence still fires");
	assert.equal(f[0].rule, "long-paragraph");
});

test("a text whose last character is a letter keeps its counted tail (#421)", () => {
	// Today's behavior pinned: an unterminated tail holding letters IS a sentence.
	assert.equal(lintProseWithTotals(`${para(2)} and a tail with no terminator`, {}).totalSentences, 3);
	// The same paragraph with a whitespace tail loses only the phantom.
	assert.equal(lintProseWithTotals(`${para(2)} `, {}).totalSentences, 2);
});

test("a URL-only line removed to one space leaves no phantom sentence (#421)", () => {
	// The URL removal leaves one space; after the last real terminator only
	// whitespace remains, so the paragraph counts its two real sentences.
	const r = lintProseWithTotals("One. Two.\nhttps://example.com\n", {});
	assert.equal(r.totalSentences, 2, "the URL line contributes nothing");
	assert.deepEqual(r.findings, []);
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
	const mix = `Short one here. Another short one here.\n\n${words(32)}.`;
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
	for (const text of ["", "Short one here. Another short one here.", `${words(32)}.`, "Nothing flagged here.", "- One.\n- Two.\n- Three."]) {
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
