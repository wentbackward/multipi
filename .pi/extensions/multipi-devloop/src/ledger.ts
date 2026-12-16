/**
 * The spec ledger parser (spec 2026-12-12-spec-ledger §2, ticket #187): one markdown file
 * listing every PRD requirement with its state — one row per line, so a change is one line
 * and git merges parallel changes line by line. The line classification is pinned
 * IDENTICALLY in `dl_ledger_parse` (scripts/lib/common.sh — the gate and the doctor read
 * through it); tests/unit/ledger.test.ts pins both sides on the same fixture
 * (tests/fixtures/ledger-example.md, the spec §2 example verbatim plus one `###`
 * subsection), the agreement rule `depsFromBody` / `dl_deps_from_text` follow. Pure node.
 *
 * Classification (each line trimmed, in this order):
 *  - a UTF-8 BOM (U+FEFF) is removed from EVERY position before classification — a
 *    hand-edited file saved with a BOM parses exactly like the same file without one
 *    (the awk side strips the same bytes; JS trim alone would strip it at line edges
 *    only, and the two engines would diverge on WHERE a BOM sits)
 *  - empty                              -> skipped (a trailing newline is not content)
 *  - `<!-- multipi:ledger ... -->`      -> skipped anywhere (the file-identity marker)
 *  - `# ...` before the first section   -> skipped (the file title); an H1 later is
 *                                         malformed — a silent skip would hide corruption
 *  - `## `/`### ` + text                -> a section (level 2/3); `####` and deeper are
 *                                         malformed (the ledger has no deeper structure)
 *  - `- [ ] <text>`                     -> a gap row; `- [ ] <text> — #<n>` a ticketed
 *                                         row; `- [x] <text> — #<n>` a merged row. A
 *                                         merged row without its ticket number, or a row
 *                                         without its text, is malformed. The ticket is
 *                                         kept as the digit string AS WRITTEN — `#012`
 *                                         stays "012", an oversized id keeps every
 *                                         digit — so the two parsers never disagree on
 *                                         the number (no numeric coercion, either side).
 *  - `- <text>` under `## Out of scope` -> a plain note (no state, no ticket number);
 *                                         a plain bullet anywhere else is malformed.
 *  - anything else                      -> malformed, rejected with the line number named:
 *                                         prose, tables and stray headings have no place
 *                                         in the ledger, and the doctor names the line.
 * An enhancement row starts with `(new)` (a user steer, a verifier anomaly, a reviewer's
 * out-of-scope finding); the prefix stays in the row text — it is the gap like any other.
 */

/** The three row states — the only ones the format has (spec §2). */
export type LedgerRowState = "gap" | "ticketed" | "merged";

export interface LedgerRow {
	/** The requirement text as written (an enhancement keeps its `(new)` prefix). */
	text: string;
	state: LedgerRowState;
	/**
	 * The ticket number AS WRITTEN — the digit string after `#`, never numerically coerced:
	 * `#012` stays "012" and an oversized id keeps every digit, byte-identical to what
	 * dl_ledger_parse prints. null for a gap row.
	 */
	ticket: string | null;
}

export interface LedgerNote {
	/** A plain bullet under `## Out of scope` — never carries a state or a ticket number. */
	text: string;
}

export interface LedgerSection {
	level: 2 | 3;
	title: string;
	rows: LedgerRow[];
	notes: LedgerNote[];
	/**
	 * All rows merged (and at least one row): the section is done (`devloop_status` and the
	 * board show it). A rowless section — an `## Out of scope` with its bullets — is never
	 * done: a vacuous 0/0 would render as done everywhere.
	 */
	done: boolean;
}

export type LedgerParse =
	| { ok: true; sections: LedgerSection[] }
	| { ok: false; line: number; reason: string };

/** The file-identity marker (the spec §2 shape): `<!-- multipi:ledger prd=<prd> -->`. */
const MARKER = /^<!--\s*multipi:ledger(\s.*)?-->$/;
/** The ticket suffix of a ticketed/merged row: ` — #<n>` at the end of the line.
 * EXPORTED: the plan lint's ledger-section reader (ticket #191) classifies a plan's
 * `## Ledger` rows with the SAME grammar, so reader and parser never disagree on what
 * a numbered row is. */
export const TICKET_SUFFIX = /\s+—\s+#[0-9]+$/;
/** A heading title: the hashes, then white space, then non-white-space. */
const TITLE = /^\s+\S/;

const bad = (line: number, reason: string): LedgerParse => ({ ok: false, line, reason });

/** Parse a ledger file's text into its sections and rows (spec §2). A malformed line
 * rejects the WHOLE file with the line number named — the ledger is a contract, and a
 * half-read ledger is worse than a refused one. */
export function parseLedger(text: string): LedgerParse {
	const sections: LedgerSection[] = [];
	let cur: LedgerSection | null = null;
	// A U+FEFF carries no meaning in a ledger: removed everywhere before classification
	// (dl_ledger_parse strips the same three bytes) — line numbers are unaffected.
	const lines = text.replace(/\uFEFF/g, "").split("\n");
	for (let i = 0; i < lines.length; i++) {
		const n = i + 1;
		const t = lines[i].trim();
		if (t === "") continue;
		if (MARKER.test(t)) continue;
		if (t.startsWith("#")) {
			const k = /^#+/.exec(t)![0].length;
			const rest = t.slice(k);
			if (k >= 4) return bad(n, `a heading of level ${k} is not a section (only ## and ### are)`);
			if (k === 1) {
				if (cur === null && TITLE.test(rest)) continue; // the file title, before the first section
				return bad(n, "a # title line is allowed only before the first section heading");
			}
			if (!TITLE.test(rest)) return bad(n, "a section heading needs a title (## or ### plus text)");
			cur = { level: k === 2 ? 2 : 3, title: rest.trim(), rows: [], notes: [], done: false };
			sections.push(cur);
			continue;
		}
		if (t.startsWith("-")) {
			if (cur === null) return bad(n, "a row or bullet needs a section heading before it");
			if (t.startsWith("- [")) {
				const merged = t.startsWith("- [x] ");
				if (!merged && !t.startsWith("- [ ] "))
					return bad(n, "a malformed checkbox row (use - [ ] text, - [ ] text — #<n> or - [x] text — #<n>)");
				const body = t.slice(6);
				const suf = TICKET_SUFFIX.exec(body);
				let rowText = body;
				let ticket: string | null = null;
				if (suf) {
					rowText = body.slice(0, suf.index).trim();
					ticket = body.slice(suf.index).replace(/^[^#]*#/, "");
				}
				if (rowText === "") return bad(n, "a row needs its requirement text");
				if (merged && ticket === null) return bad(n, "a merged row must name its ticket (- [x] <requirement> — #<n>)");
				cur.rows.push({ text: rowText, state: merged ? "merged" : ticket !== null ? "ticketed" : "gap", ticket });
				continue;
			}
			if (t.startsWith("- ")) {
				const noteText = t.slice(2).trim();
				if (noteText === "") return bad(n, "a bullet needs its text");
				if (cur.title !== "Out of scope") return bad(n, "a plain bullet is allowed only under the Out of scope section");
				cur.notes.push({ text: noteText });
				continue;
			}
			return bad(n, "not a section, marker, row or bullet");
		}
		return bad(n, "not a section, marker, row or bullet");
	}
	for (const s of sections) s.done = s.rows.length > 0 && s.rows.every((r) => r.state === "merged");
	return { ok: true, sections };
}

/** The number of gap rows (unticketed) of a SUCCESSFULLY parsed ledger — the next-slice
 * drive's fuel (spec-ledger §4, ticket #191). A failed parse holds no countable rows;
 * the caller checks `.ok` before counting (the only call site in tools.ts does). */
export function countGapRows(p: Extract<LedgerParse, { ok: true }>): number {
	return p.sections.reduce((n, s) => n + s.rows.filter((r) => r.state === "gap").length, 0);
}

/** The file-read outcome of a display surface (ticket #193): text, or the reason there is
 * no text. `absent` splits the normal phase-0 state (no ledger file yet) from an
 * unreadable one (a directory, EACCES) — both degrade, they only WORD differently. */
export type LedgerFileRead = { ok: true; text: string } | { ok: false; absent: boolean };

/**
 * The `## Ledger` display lines shared by `devloop_status` and the board's posture
 * (ticket #193): the path and the gap count, then one line per section with a row —
 * `done` when EVERY row is `[x]`, `n/m merged` otherwise. A rowless section (an
 * `## Out of scope` carrying notes) renders nothing: it carries no state. A missing,
 * unreadable or unparseable ledger degrades to ONE warning line — the renderers never
 * fail on the ledger, and the warning never names more than the parser's own message.
 */
export function renderLedgerLines(ledgerPath: string, read: LedgerFileRead): string[] {
	if (!read.ok) {
		return read.absent
			? [`ledger: ${ledgerPath} — not seeded yet (no ledger file on disk)`]
			: [`ledger: ${ledgerPath} — unreadable`];
	}
	const p = parseLedger(read.text);
	if (!p.ok) return [`ledger: ${ledgerPath} — unparseable at line ${p.line}: ${p.reason}`];
	const lines = [`ledger: ${ledgerPath} — gaps: ${countGapRows(p)}`];
	for (const s of p.sections) {
		if (s.rows.length === 0) continue;
		const merged = s.rows.filter((r) => r.state === "merged").length;
		lines.push(`- ${s.title}: ${s.done ? "done" : `${merged}/${s.rows.length} merged`}`);
	}
	return lines;
}
