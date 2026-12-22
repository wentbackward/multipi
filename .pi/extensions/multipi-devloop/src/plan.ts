/**
 * The plan loop's machine half (spec 2026-12-09 §4): parse the analyst's plan, lint it,
 * and keep the plan record that says which tickets and which plan are accepted. Pure node.
 */
import { createHash } from "node:crypto";
import { readFileSync, rmSync } from "node:fs";
import path from "node:path";
import { updateJsonFile } from "./state.ts";
import { TICKET_SUFFIX, type LedgerParse } from "./ledger.ts";
import { lintProse, PROSE_LINT_CHAR_CAP, renderFindingLines, type ProseRules } from "./prose.ts";

export const sha256 = (text: string): string => createHash("sha256").update(text).digest("hex");

export interface PlanTicket {
	title: string;
	/** Acceptance criteria (the `- [ ]` lines), without the checkbox. */
	criteria: string[];
	/** Dependency entries (`Depends on:`): earlier ticket titles of the plan and/or open
	 * tickets `#<n>` (ticket #190); `none` reads as []. */
	dependsOn: string[];
	/** The `Size:` value, or "" when the line is absent. */
	size: string;
	/** The `Visual:` value: true / false, or null when the line is absent or not yes|no. */
	visual: boolean | null;
	/** The ticket's whole text block (from its `## Ticket:` line), trimmed — what a reviewer
	 * sees and what the ticket record's sha is taken from. */
	text: string;
	/** The value of every `Ledger:` line in the ticket block, in order (spec-ledger §4,
	 * ticket #191): a named row's requirement text verbatim, or `none`. Empty when the
	 * ticket carries no such line. */
	ledgerLines: string[];
}

export interface CoverageLine {
	heading: string;
	/** Ticket titles the heading maps to; [] for an out-of-scope line. */
	tickets: string[];
	outOfScope: boolean;
}

/** One row of the plan's `## Ledger` section (spec-ledger §4, ticket #191). */
export interface PlanLedgerRow {
	/** The requirement text — the string after the checkbox prefix, with any ` — #<n>`
	 * suffix removed (the ledger.ts row grammar, single source). */
	text: string;
	/** "gap" (`- [ ]`, no ticket number) or "numbered" (a ` — #<n>` suffix, or `- [x]`):
	 * a numbered row is never one a planned ticket may name. */
	state: "gap" | "numbered";
}

/** One entry of the plan's `## Ledger` section: a PRD heading and its rows. */
export interface PlanLedgerEntry {
	/** The heading text, normalized the way the coverage parser normalizes it (no `#`
	 * marker, no backticks). */
	heading: string;
	/** `<heading> → out of scope: <reason>` — carries no rows; the seed ignores it. */
	outOfScope: boolean;
	rows: PlanLedgerRow[];
}

/** The plan's `## Ledger` section (null when the plan carries none). */
export interface PlanLedger {
	entries: PlanLedgerEntry[];
}

export interface Plan {
	tickets: PlanTicket[];
	hasOutOfScope: boolean;
	/** Null when the plan has no `## Coverage` section. */
	coverage: CoverageLine[] | null;
	/** The `## Ledger` section (spec-ledger §4, ticket #191); null when the plan carries none. */
	ledger: PlanLedger | null;
	/** The `## Design direction` text; null when the section is absent. */
	designDirection: string | null;
}

const norm = (s: string): string => s.trim().replace(/\s+/g, " ").toLowerCase();

/** Split a markdown text into `## ` sections (code fences never open a section). */
function sections(text: string): Array<{ head: string; body: string[] }> {
	const out: Array<{ head: string; body: string[] }> = [];
	let fenced = false;
	for (const line of text.split("\n")) {
		if (/^\s*(```|~~~)/.test(line)) fenced = !fenced;
		if (!fenced && /^## /.test(line)) out.push({ head: line.slice(3).trim(), body: [] });
		else if (out.length > 0) out[out.length - 1].body.push(line);
	}
	return out;
}

/** The heading text the way EVERY heading parser on this surface normalises it — the ONE
 * backtick rule (ticket #240): trim, surrounding backticks off, a leading `#` marker off,
 * backticks off again, trim. `specHeadings` (the PRD side) and the plan's line parsers share
 * this function: the coverage parser and the ledger entry reader. The seed reader's awk
 * `norm` in scripts/ledger.sh is the same rule. A heading therefore classifies alike on both
 * sides whichever spelling the plan line uses. */
const normHeading = (h: string): string =>
	h.trim().replace(/^`+/, "").replace(/`+$/, "").replace(/^#{1,6}[ \t]*/, "").replace(/^`+/, "").replace(/`+$/, "").trim();

/** The `##` and `###` headings of a spec, in order (headings inside code fences excluded).
 * The text is normalised by the shared `normHeading` rule: surrounding backticks and a
 * leading `#` marker are not part of a heading, so a backticked PRD heading matches the plan
 * line that spells the stripped text (ticket #240). */
export function specHeadings(specText: string): string[] {
	const out: string[] = [];
	let fenced = false;
	for (const line of specText.split("\n")) {
		if (/^\s*(```|~~~)/.test(line)) fenced = !fenced;
		const m = fenced ? null : /^#{2,3} +(.+?)\s*#*\s*$/.exec(line);
		if (m) out.push(normHeading(m[1]));
	}
	return out;
}

/** A KNOWN plan-section head ENDS the `## Ledger` section: entry heads carry `##` markers
 * of their own, so a plain "next `##`" rule would cut the section at its first entry (the
 * termination rule of scripts/ledger.sh's seed reader — ticket #191). */
const KNOWN_SECTION_HEAD = /^(ticket:|out of scope([^a-z0-9]|$)|coverage([^a-z0-9]|$)|design direction([^a-z0-9]|$))/i;
/** `<heading> → out of scope: <reason>` — the entry that excludes a heading. */
const OOS_ENTRY = /(→|->)[ \t]*out of scope([^a-z0-9]|$)/;
/** Read the plan's `## Ledger` section (spec-ledger §4, ticket #191). The SECTION rules
 * mirror scripts/ledger.sh's seed reader: the section opens at a heading whose
 * text is exactly "ledger" (case-insensitive) and ends at the next KNOWN plan-section
 * head. NOT fence-aware — exactly like the seed reader: lint and writer must agree on
 * what the section IS, even inside a code fence. The ROW reading goes BEYOND the seed
 * reader on purpose: it reads `- [ ]`/`- [x]` checkbox lines, and a ` — #<n>` suffix or
 * `[x]` classifies the row "numbered" — the seed reader skips every non-gap row, while
 * the lint must SEE them to refuse a ticket naming one. Rows before the first entry
 * head belong to no entry and are dropped (the seed writes them under nothing). */
function parsePlanLedger(text: string): PlanLedger | null {
	const entries: PlanLedgerEntry[] = [];
	let inLedger = false;
	let skipping = false;
	let cur: PlanLedgerEntry | null = null;
	for (const raw of text.split("\n")) {
		const head = /^(#+)[ \t]+(.*)$/.exec(raw);
		if (head) {
			const title = head[2].replace(/^[ \t]+/, "");
			if (!inLedger) {
				if (title.trim().toLowerCase() === "ledger") inLedger = true;
				continue;
			}
			if (KNOWN_SECTION_HEAD.test(title)) break;
			const h = normHeading(title);
			if (OOS_ENTRY.test(h.toLowerCase())) {
				skipping = true;
				// Normalize the heading part AFTER the split: a backticked heading
				// (`` `Auth` → out of scope: … ``) leaves a trailing backtick on the
				// pre-arrow part, and only normHeading removes it — the coverage parser
				// splits first, then normalizes, and the two must agree (review-191).
				entries.push({ heading: normHeading(h.split(/→|->/)[0]), outOfScope: true, rows: [] });
				continue;
			}
			skipping = false;
			cur = { heading: h, outOfScope: false, rows: [] };
			entries.push(cur);
			continue;
		}
		if (!inLedger || skipping || cur === null) continue;
		const row = /^[ \t]*- \[( |x|X)\][ \t]+(.*)$/.exec(raw);
		if (!row) continue;
		const bodyText = row[2].trim();
		if (bodyText === "") continue;
		const suffix = TICKET_SUFFIX.exec(bodyText);
		if (suffix) cur.rows.push({ text: bodyText.slice(0, suffix.index).trim(), state: "numbered" });
		else cur.rows.push({ text: bodyText, state: row[1] === " " ? "gap" : "numbered" });
	}
	return inLedger ? { entries } : null;
}

/** Parse the analyst's plan format (the brief in brief.ts states it). Never throws. */
export function parsePlan(text: string): Plan {
	const plan: Plan = { tickets: [], hasOutOfScope: false, coverage: null, ledger: null, designDirection: null };
	for (const s of sections(text)) {
		const ticket = /^Ticket:\s*(.*)$/i.exec(s.head);
		if (ticket) {
			const body = s.body;
			const field = (name: string): string | null => {
				const hit = body.map((l) => new RegExp(`^${name}:\\s*(.*)$`, "i").exec(l.trim())).find(Boolean);
				return hit ? hit[1].trim() : null;
			};
			const deps = field("Depends on");
			const visual = field("Visual")?.toLowerCase().split(/\s/)[0] ?? null;
			plan.tickets.push({
				title: ticket[1].trim(),
				criteria: body.map((l) => /^\s*- \[[ xX]\]\s*(.+)$/.exec(l)).filter((m): m is RegExpExecArray => m !== null).map((m) => m[1].trim()),
				dependsOn: !deps || /^none\b/i.test(deps) ? [] : deps.split(/\s*[;,]\s*/).map((d) => d.trim()).filter(Boolean),
				size: (field("Size") ?? "").split(/\s/)[0],
				visual: visual === "yes" ? true : visual === "no" ? false : null,
				text: [`## ${s.head}`, ...body].join("\n").trim(),
				ledgerLines: body
					.map((l) => /^ledger:\s*(.*)$/i.exec(l.trim()))
					.filter((m): m is RegExpExecArray => m !== null)
					.map((m) => m[1].trim()),
			});
		} else if (/^out of scope\b/i.test(s.head)) {
			plan.hasOutOfScope = true;
		} else if (/^coverage\b/i.test(s.head)) {
			plan.coverage = [];
			for (const l of s.body) {
				const m = /^\s*(?:[-*]\s*)?(.+?)\s*(?:→|->)\s*(.+)$/.exec(l);
				if (!m) continue;
				const target = m[2].trim();
				const oos = /^out of scope\b/i.test(target);
				// The heading text only: the shared `normHeading` rule (ticket #240) — the
				// analyst may copy `## Heading` verbatim from the spec, backticks included.
				const heading = normHeading(m[1]);
				plan.coverage.push({ heading, tickets: oos ? [] : target.split(/\s*[;,]\s*/).map((t) => t.trim()).filter(Boolean), outOfScope: oos });
			}
		} else if (/^design direction\b/i.test(s.head)) {
			plan.designDirection = s.body.join("\n").trim();
		}
	}
	plan.ledger = parsePlanLedger(text);
	return plan;
}

/**
 * The FOUNDATION pass's marker content on disk (ticket #435): the title outline (at least
 * one `## Ticket:` heading) plus the `## Ledger` section when the slice is first and the
 * `## Design direction` section when one is configured. True = the pass is done and the
 * tickets pass may append the bodies to the same file.
 */
export function foundationComplete(plan: Plan, o: { ledger: boolean; design: boolean }): boolean {
	if (o.ledger && plan.ledger === null) return false;
	if (o.design && plan.designDirection === null) return false;
	return plan.tickets.length > 0;
}

export interface LintOptions {
	/** The spec's `##`/`###` headings (normalised by the shared `normHeading` rule: no
	 * surrounding backticks, no leading `#` marker); undefined for a `focus` plan (no coverage classes). */
	specHeadings?: string[];
	/** `plan.design_direction` is set: the design rules of spec §4.4 apply. */
	design?: boolean;
	/** The exact `multipi:vars` line every ticket must carry (config-variables spec §4.2);
	 * undefined = no variable has a value, no rule. */
	stamp?: string;
	/** Variables that `plan.design_direction` names and that have no value: a config error. */
	unresolved?: string[];
	/** The numbers of the tracker's OPEN issues (ticket #190), read once by the call site:
	 * a `Depends on` entry `#<n>` that names no earlier ticket title passes when `n` is in this
	 * set, and fails naming the number when it is not. `null` — the tracker was unreadable at
	 * lint time — accepts `#<n>` entries structurally: runtime enforcement of dependency states
	 * lives in dispatch, never in the lint. Omitted (or the empty set): no open ticket is known,
	 * so a `#<n>` entry fails as unknown — a caller that never consults the tracker cannot
	 * smuggle an unverified dependency past the lint. */
	openIssues?: Set<number> | null;
	/** The prose rules of the configured `prose` block (plain-language spec 2026-12-13
	 * §4.1, ticket #205): every ticket block is linted with them, and each finding is an
	 * error naming the ticket. Absent, or `false` (the off-switch): no prose rule. */
	prose?: ProseRules | false;
	/** The ledger mode (spec-ledger §4, ticket #191), set by the call site only for a
	 * NON-focus dispatch whose `docs.prd` resolves:
	 *  - "first" — no ledger on the base: the plan must carry a `## Ledger` section whose
	 *    entries cover every `specHeadings` heading (an out-of-scope entry counts), the
	 *    `## Coverage` requirement steps aside, and every ticket's `Ledger:` lines must
	 *    name gap rows of the plan's own section;
	 *  - "later" — the base ledger exists: `## Coverage` is not required, a `## Ledger`
	 *    section is an error, and every ticket's `Ledger:` lines must name gap rows of
	 *    `base`. A base that parses with ZERO rows keeps the mode; its row errors name
	 *    the empty state. A base that does not parse REPLACES the row checks with the parse error
	 *    (the wording ledger.sh's rc 3 prints) — never a silent skip.
	 * Absent = no ledger mode: `docs.prd` unset (today's coverage lint, unchanged), a focus
	 * dispatch (exempt from BOTH modes, keyed off the focus parameter), or an unresolved
	 * docs path (the resolver's message rides `docsError`). */
	ledger?: { mode: "first" } | { mode: "later"; base: LedgerParse };
	/** The docs-resolution error (resolveDocsPaths): names the key and the variable. It
	 * REPLACES the ledger-mode and coverage checks — the same mechanism as `unresolved`
	 * for `plan.design_direction`: without a resolvable `docs.prd` there are no headings
	 * and no base rows to check, so the error never coexists with them. */
	docsError?: string;
}

/** Letters and digits only, lower case: what two headings share when only marks differ. */
const bare = (s: string): string => s.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, "");

function editDistance(a: string, b: string): number {
	let row = Array.from({ length: b.length + 1 }, (_, i) => i);
	for (let i = 1; i <= a.length; i++) {
		const next = [i];
		for (let j = 1; j <= b.length; j++) next[j] = Math.min(row[j] + 1, next[j - 1] + 1, row[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
		row = next;
	}
	return row[b.length];
}

/**
 * The coverage heading nearest to a spec heading, among the lines that match NO spec
 * heading (ticket #181): the same letters and digits, one text inside the other, or a small
 * edit distance. Undefined when no line is near.
 */
function nearCoverage(heading: string, unmatched: readonly string[]): string | undefined {
	const want = bare(heading);
	if (!want) return undefined;
	let best: { text: string; score: number } | undefined;
	for (const c of unmatched) {
		const got = bare(c);
		if (!got) continue;
		const score = got === want ? 0 : got.includes(want) || want.includes(got) ? 1 : 2 + editDistance(got, want);
		if (score > 2 + Math.max(2, Math.floor(want.length * 0.3))) continue;
		if (!best || score < best.score) best = { text: c, score };
	}
	return best?.text;
}

/** True when `title` names the design foundation ticket. */
export const isFoundation = (title: string): boolean => /^design foundation\b/i.test(title.trim());

/** `Ledger: none` — the single exception form (the seed reader's rule, case-insensitive). */
const isNoneForm = (v: string): boolean => /^none([^a-z0-9]|$)/i.test(v);

/**
 * The `Ledger:` line errors of one ticket (spec-ledger §4, ticket #191): the grammar (no
 * checkbox in the value, no ` — #<n>` suffix, no empty value, `none` never shares a ticket)
 * and the row match — every named row must be a GAP row of `rows`; `source` names the row
 * set in the error (the plan's own section, or the base ledger). A ticketed or merged row
 * is called out as such; an unknown text is named as no row at all.
 */
function ledgerLineErrors(t: PlanTicket, rows: readonly PlanLedgerRow[], source: string): string[] {
	const where = `ticket "${t.title}"`;
	const values = t.ledgerLines;
	if (values.length === 0) {
		return [`${where}: no \`Ledger:\` line and no \`Ledger: none\` — every planned ticket names the ledger rows it covers (\`Ledger: <requirement text>\`, one line per row) or carries \`Ledger: none\``];
	}
	const errors: string[] = [];
	const noneCount = values.filter(isNoneForm).length;
	if (noneCount > 0 && (noneCount !== values.length || values.length > 1)) {
		errors.push(`${where}: \`Ledger: none\` is the single exception form — it cannot share a ticket with named rows (keep \`Ledger: none\` alone, or drop it and name the rows)`);
	}
	const gaps = new Set(rows.filter((r) => r.state === "gap").map((r) => r.text));
	const numbered = new Set(rows.filter((r) => r.state !== "gap").map((r) => r.text));
	for (const v of values) {
		if (isNoneForm(v)) continue;
		if (v === "") {
			errors.push(`${where}: an empty \`Ledger:\` line — one line per named row: \`Ledger: <requirement text>\``);
		} else if (/^\s*(?:-\s*)?\[[ xX]\]/.test(v)) {
			errors.push(`${where}: \`Ledger:\` value "${v}" carries a checkbox — the value is the requirement text verbatim (the exact string after the \`- [ ] \` prefix)`);
		} else {
			const suffix = TICKET_SUFFIX.exec(v);
			if (suffix) {
				errors.push(`${where}: \`Ledger:\` value "${v}" carries a ticket suffix — drop \`${v.slice(suffix.index).trim()}\`: the value is the requirement text verbatim`);
			} else if (gaps.has(v)) {
				// a named gap row: accepted.
			} else if (numbered.has(v)) {
				errors.push(`${where}: \`Ledger:\` names "${v}", which is a ticketed or merged row — a planned ticket names a GAP row only (${source})`);
			} else {
				errors.push(`${where}: \`Ledger:\` names "${v}", which is no row of ${source}`);
			}
		}
	}
	return errors;
}

/** The requirement texts the plan's tickets claim (ticket #446): every `Ledger:` value
 * but `none`. A value matching no row errors on its own line and can never satisfy a gap
 * row here either (a value that matches a gap row IS a valid claim), so the raw set is
 * sound as the claim answer. */
function claimedRowTexts(tickets: readonly PlanTicket[]): Set<string> {
	const claimed = new Set<string>();
	for (const t of tickets) for (const v of t.ledgerLines) if (!isNoneForm(v)) claimed.add(v);
	return claimed;
}

/** The unclaimed-row error of ticket #446: names the row, the rule and the consequence. */
const unclaimedGapRowError = (text: string, source: string): string =>
	`ledger gap row "${text}": no ticket names it — every GAP row of ${source} must be claimed by a ticket's \`Ledger:\` line (a row nobody claims is a requirement dropped with the lint green)`;

/**
 * The ledger-mode lint (spec-ledger §4, ticket #191). Mode "first": the plan's own
 * `## Ledger` section must cover every heading (an out-of-scope entry counts), and the
 * tickets' rows are checked against it. Mode "later": the tickets' rows are checked
 * against the base ledger and a `## Ledger` section is refused; a base that does not
 * parse yields the parse error ALONE — the row checks can never run, and a silent skip
 * would let every `Ledger:` line pass.
 *
 * Both modes then run the #446 second direction on the mode's own row set: every GAP row
 * must be claimed by at least one ticket's `Ledger:` line; the error names the unclaimed
 * row. Ticketed or merged rows are exempt — the check pairs rows with tickets, it does
 * not re-ask what the ledger already answered.
 */
function ledgerModeErrors(plan: Plan, led: NonNullable<LintOptions["ledger"]>, heads: string[] | undefined): string[] {
	if (led.mode === "later") {
		if (!led.base.ok) return [`multipi: ledger: line ${led.base.line}: ${led.base.reason}`];
		const errors: string[] = [];
		if (plan.ledger) errors.push("the plan carries a `## Ledger` section — the ledger is on the base now: a later slice's plan has none (the seed already wrote it)");
		const rows: PlanLedgerRow[] = [];
		for (const s of led.base.sections) for (const r of s.rows) rows.push({ text: r.text, state: r.state === "gap" ? "gap" : "numbered" });
		// A base that exists but holds ZERO rows (a file hand-created before the first
		// seed lands): the mode stays "later", but the error names the empty state —
		// a plain "no row of the base ledger" reads as a bug when the file has no rows.
		const source = rows.length === 0 ? "the base ledger (the file exists but holds no rows)" : "the base ledger";
		for (const t of plan.tickets) errors.push(...ledgerLineErrors(t, rows, source));
		const claimed = claimedRowTexts(plan.tickets);
		for (const r of rows) if (r.state === "gap" && !claimed.has(r.text)) errors.push(unclaimedGapRowError(r.text, source));
		return errors;
	}
	const errors: string[] = [];
	if (!plan.ledger) {
		errors.push("the plan has no `## Ledger` section (docs.prd is set and the base has no ledger — the first slice writes the full gap there)");
	}
	if (plan.ledger && heads) {
		const covered = new Set(plan.ledger.entries.map((e) => norm(e.heading)));
		const wanted = new Set(heads.map(norm));
		const unmatched = plan.ledger.entries.map((e) => e.heading).filter((c) => !wanted.has(norm(c)));
		for (const h of heads) {
			if (covered.has(norm(h))) continue;
			const near = nearCoverage(h, unmatched);
			errors.push(`spec heading "${h}": the ledger section does not list it${near ? ` (found "${near}" — write the heading text only, exactly as in the PRD)` : ""}`);
		}
	}
	const rows = plan.ledger?.entries.flatMap((e) => e.rows) ?? [];
	for (const t of plan.tickets) errors.push(...ledgerLineErrors(t, rows, "the plan's `## Ledger` section"));
	const claimed = claimedRowTexts(plan.tickets);
	for (const r of rows) if (r.state === "gap" && !claimed.has(r.text)) errors.push(unclaimedGapRowError(r.text, "the plan's `## Ledger` section"));
	return errors;
}

/**
 * Lint a plan (spec §4.2). Returns TWO lists (ticket #416): `structural` — the errors
 * below, each naming the ticket or the heading, ANY of which is the result `plan-invalid`
 * — and `prose` — class (8)'s findings and the window cut, which NEVER invalidate a round
 * on their own (the loop dispatches a bounded wording-fix pass). Empty lists = green.
 * Classes: (1) a ticket with no criterion / Size / Visual; (2) a duplicate title;
 * (3) a dependency that names neither an EARLIER ticket of the plan (a title match counts
 * even for a `#<n>`-shaped entry) nor — for a `#<n>` entry that names no earlier title — an
 * open ticket (`openIssues`; `null` accepts it structurally); (4) no Out of scope /
 * Coverage section;
 * (5) a spec heading the coverage omits, or a coverage line naming no ticket of the plan;
 * (6) a ticket no coverage line names; (7) the design rules; (8) a prose finding of a
 * ticket block when `prose` carries rules (the finding names the ticket, the line inside
 * the block, the rule and the quote; a block past the shared 16384-character window is
 * linted to the cut, the cut a prose finding of its own; identical lines carry
 * `[hit i/m]`) — PROSE list;
 * (9) the ledger modes of spec-ledger §4 (ticket #191) — with `ledger`: the `## Ledger`
 * section and the tickets' `Ledger:` lines (mode "first"), or the base ledger's rows and
 * the refused section (mode "later"); in both modes every GAP row of the row set must be
 * claimed by some ticket's `Ledger:` line (ticket #446); `docsError` replaces classes 5,
 * 6 and 9 and the Coverage half of class 4 — the `## Out of scope` requirement stands
 * even with it.
 * Classes 5, 6 and the Coverage half of 4 apply only with `specHeadings`.
 */
export interface PlanLint {
	/** Structural errors — missing sections, empty or duplicate titles, depends-on
	 * resolution, stamps, coverage, out-of-scope, ledger mode, design rules, and config
	 * errors (unresolved variables). ANY of them is `plan-invalid`: the round dies and the
	 * analyst re-runs. */
	structural: string[];
	/** Prose findings (ticket #416): the lint-window cut and every lintProse-rendered
	 * line. Prose-only red NEVER invalidates the round — the loop dispatches a bounded
	 * wording-fix pass (spec §8 "The plan loop"). */
	prose: string[];
}

export function lintPlan(plan: Plan, o: LintOptions = {}): PlanLint {
	const errors: string[] = [];
	const prose: string[] = [];
	if (plan.tickets.length === 0) return { structural: ["the plan holds no `## Ticket:` section"], prose: [] };
	const seen: string[] = [];
	for (const t of plan.tickets) {
		const where = `ticket "${t.title}"`;
		if (!t.title) errors.push("a ticket has an empty title");
		if (/[,;]/.test(t.title)) errors.push(`${where}: a ticket title must not hold \`,\` or \`;\` (they separate titles in Depends on and Coverage)`);
		if (t.criteria.length === 0) errors.push(`${where}: no acceptance criterion (\`- [ ]\` line)`);
		if (!t.size) errors.push(`${where}: no \`Size:\` line`);
		if (t.visual === null) errors.push(`${where}: no \`Visual: yes|no\` line`);
		if (seen.includes(norm(t.title))) errors.push(`${where}: duplicate ticket title`);
		for (const d of t.dependsOn) {
			if (seen.includes(norm(d))) continue;
			const open = /^#(\d+)$/.exec(d);
			if (open) {
				const n = Number(open[1]);
				if (o.openIssues !== null && !o.openIssues?.has(n)) errors.push(`${where}: \`Depends on\` names #${n}, which is neither an earlier ticket of this plan nor an open ticket on the tracker`);
			} else {
				errors.push(`${where}: \`Depends on\` names "${d}", which is no earlier ticket of this plan`);
			}
		}
		// The prose rule (plain-language spec 2026-12-13 §4.1, ticket #205): the whole
		// ticket block is the subject; every finding names the ticket and its line inside.
		// The window is the shared #209 cap: a degenerate block is linted only to the cut,
		// and the cut is an error — a silent cap would read as a clean block. Findings
		// sharing one rendered line carry the #209 `[hit i/m]` marker (review-205 nit).
		if (o.prose) {
			const truncated = t.text.length > PROSE_LINT_CHAR_CAP;
			if (truncated) {
				prose.push(`${where}: the block is longer than the prose lint window — only the first ${PROSE_LINT_CHAR_CAP} characters were linted (trim the block)`);
			}
			const findings = lintProse(truncated ? t.text.slice(0, PROSE_LINT_CHAR_CAP) : t.text, o.prose);
			for (const line of renderFindingLines(findings, `${where}: `)) prose.push(line);
		}
		seen.push(norm(t.title));
	}
	if (o.stamp) {
		for (const t of plan.tickets) {
			if (!t.text.split("\n").some((l) => l.trim() === o.stamp)) errors.push(`ticket "${t.title}": the line \`${o.stamp}\` is missing (copy it verbatim from the brief)`);
		}
	}
	for (const name of o.unresolved ?? []) {
		errors.push(`plan.design_direction: cannot resolve \`{{${name}}}\` — the variable has no value (a config error: fix .devloop.json or the variable's file; the analyst cannot fix this)`);
	}
	if (o.docsError) errors.push(o.docsError);
	if (!plan.hasOutOfScope) errors.push("the plan has no `## Out of scope` section");
	if (o.ledger && !o.docsError) {
		errors.push(...ledgerModeErrors(plan, o.ledger, o.specHeadings));
	} else if (o.specHeadings && !o.docsError) {
		if (plan.coverage === null) errors.push("the plan has no `## Coverage` section");
		else {
			const titles = new Set(plan.tickets.map((t) => norm(t.title)));
			const covered = new Set(plan.coverage.map((c) => norm(c.heading)));
			const wanted = new Set(o.specHeadings.map(norm));
			const unmatched = plan.coverage.map((c) => c.heading).filter((c) => !wanted.has(norm(c)));
			for (const h of o.specHeadings) {
				if (covered.has(norm(h))) continue;
				const near = nearCoverage(h, unmatched);
				errors.push(`spec heading "${h}": the coverage section does not list it${near ? ` (found "${near}" — write the heading text only, exactly as in the spec)` : ""}`);
			}
			const named = new Set<string>();
			for (const c of plan.coverage) {
				for (const t of c.tickets) {
					if (!titles.has(norm(t))) errors.push(`coverage line "${c.heading}": names "${t}", which is no ticket of this plan`);
					named.add(norm(t));
				}
			}
			for (const t of plan.tickets) {
				if (!named.has(norm(t.title))) errors.push(`ticket "${t.title}": no coverage line names it (scope with no source in the spec)`);
			}
		}
	}
	if (o.design) {
		if (!plan.designDirection) errors.push("the plan has no `## Design direction` section (plan.design_direction is set)");
		const visual = plan.tickets.filter((t) => t.visual === true);
		if (visual.length > 0) {
			const first = plan.tickets[0];
			if (!isFoundation(first.title)) {
				errors.push(`ticket "${first.title}": the FIRST ticket must be the design foundation (title starting "Design foundation") because the plan has Visual: yes tickets`);
			} else {
				const text = first.text.toLowerCase();
				if (!/token/.test(text)) errors.push(`ticket "${first.title}": no acceptance criterion commits the token file`);
				if (!/literal/.test(text)) errors.push(`ticket "${first.title}": no acceptance criterion adds the check that fails on a literal colour value outside the token file`);
				// Every other visual ticket reaches the foundation through its dependencies.
				const byTitle = new Map(plan.tickets.map((t) => [norm(t.title), t]));
				const reaches = (t: PlanTicket, guard = new Set<string>()): boolean =>
					t.dependsOn.some((d) => {
						const k = norm(d);
						if (k === norm(first.title)) return true;
						const next = byTitle.get(k);
						if (!next || guard.has(k)) return false;
						guard.add(k);
						return reaches(next, guard);
					});
				for (const t of visual) {
					if (t !== first && !reaches(t)) errors.push(`ticket "${t.title}": Visual: yes but it does not depend on the design foundation "${first.title}"`);
				}
			}
		}
	}
	return { structural: errors, prose };
}

// ---- the plan record --------------------------------------------------------

/** A review result bound to the sha of what was reviewed. */
export interface ReviewMark {
	sha: string;
	result: "APPROVE" | "CHANGES";
	/** Path of the stored report (the findings of a CHANGES result). */
	report?: string;
}

/**
 * The wording-fix chain of a plan record (ticket #416): the last COMPLETED wording-fix
 * pass. `round` is the analyst round the pass ran in; `findings` are the prose findings it
 * left; `streak` counts the consecutive passes that left the SAME findings. A FULL analyst
 * round writes NO chain — the field drops off the record and the next fix pass restarts the
 * count. At PROSE_FIX_LIMIT the loop stops on the BLOCKED analyst path (proseFixStuck).
 */
export interface ProseFixChain {
	/** The analyst round the recorded fix pass ran in. */
	round: number;
	/** The prose findings the pass left. */
	findings: string[];
	/** Consecutive passes that left the SAME findings (1 = the findings moved). */
	streak: number;
}

/**
 * The analyst round's phase sub-state (ticket #435): where the two-pass chain of a first
 * round stands. The FOUNDATION pass writes the skeleton (the ledger gap, the design
 * direction, the out-of-scope list, the ticket titles — no bodies); the TICKETS pass
 * appends the bodies under the existing headings. `"foundation"` — the skeleton is on disk
 * and the tickets pass is pending; `"tickets"` — the round is recorded. ABSENT — a legacy
 * record predating #435 — reads as legacy and behaves exactly as before (the #416 `prose?`
 * precedent).
 */
export type PlanPhase = "foundation" | "tickets";

export interface PlanRecord {
	/** The analyst dispatch key (`analyst-<slug>`). */
	key: string;
	/** The spec path as dispatched; undefined for a `focus` plan. */
	spec?: string;
	/** sha256 of the spec file (or of the focus text). */
	sourceSha: string;
	planPath: string;
	/** sha256 of the plan file; "" when the analyst left no plan file. */
	planSha: string;
	state: "drafted" | "approved";
	/** Analyst rounds of this record (the first plan is round 1). */
	round: number;
	/** The lint errors of the current plan — STRUCTURAL only ([] = structurally green).
	 * Any of them is the result `plan-invalid`. */
	lint: string[];
	/** The prose findings of the current plan (ticket #416): the lint-window cut and every
	 * lintProse-rendered line ([] = prose green). Prose-only red never invalidates the
	 * round: the loop dispatches a bounded wording-fix pass. Absent on a record written
	 * before #416 — read it as []. */
	prose?: string[];
	/** The wording-fix chain of the current prose debt (ticket #416): the last COMPLETED
	 * fix pass — the round `round` it ran in, the `findings` it left, and `streak`, the
	 * number of consecutive passes that left the SAME findings. At PROSE_FIX_LIMIT the
	 * loop stops on the BLOCKED analyst path (proseFixStuck). A full analyst round clears
	 * it: the chain restarts with the next fix pass. */
	proseFix?: ProseFixChain;
	/** The analyst round's phase (ticket #435): the two-pass chain position. ABSENT — a
	 * legacy record, or a round outside the chain — dispatches exactly as before #435
	 * (the whole-plan brief); see `nextAnalystPass`. */
	phase?: PlanPhase;
	/** Per ticket stage, per normalised ticket title: the review of that ticket text. */
	tickets: Record<string, Record<string, ReviewMark>>;
	/** Per plan stage: the review of the whole plan. */
	plans: Record<string, ReviewMark>;
	/** The variable values resolved when the analyst was dispatched (the plan's stamp). */
	vars?: Record<string, string>;
	/** What the plan owed when the analyst of the NEXT round was dispatched (ticket #181):
	 * the no-progress stop compares the current round with it. */
	owed?: PlanOwed;
	at: number;
}

/** What sends the analyst back: the lint errors, and the reviews with CHANGES. */
export interface PlanOwed {
	/** The round this was taken at. */
	round: number;
	/** How many rounds in a row, this one included, owed exactly this (absent = 1). */
	streak?: number;
	lint: string[];
	/** `ticket:<normalised title>:<sha of the normalised ticket text>` for a planned ticket
	 * with CHANGES on its current text; `plan:<stage>:<plan sha>` for a plan stage with
	 * CHANGES on the current plan file. The content is in the key: a rewritten ticket is a
	 * different item, so many review turns on one ticket are never a repeat. */
	changes: string[];
}

export const PLAN_RECORD_FILE = "plan.json";
const RECORD_KEY = "plan";

export const ticketKey = (title: string): string => norm(title);

export function readPlanRecord(stateDir: string): PlanRecord | null {
	try {
		const o = JSON.parse(readFileSync(path.join(stateDir, PLAN_RECORD_FILE), "utf8")) as Record<string, PlanRecord>;
		const r = o?.[RECORD_KEY];
		return r && typeof r === "object" && typeof r.planPath === "string" && (r.state === "drafted" || r.state === "approved") ? r : null;
	} catch {
		return null;
	}
}

/** Locked read-modify-write of the plan record; `fn` returns the new record, or null to drop it. */
export function updatePlanRecord(stateDir: string, fn: (rec: PlanRecord | null) => PlanRecord | null): PlanRecord | null {
	return updateJsonFile<PlanRecord, PlanRecord | null>(stateDir, PLAN_RECORD_FILE, (all) => {
		const next = fn(all[RECORD_KEY] ?? null);
		if (next) all[RECORD_KEY] = next;
		else delete all[RECORD_KEY];
		return next;
	});
}

export function dropPlanRecord(stateDir: string): void {
	rmSync(path.join(stateDir, PLAN_RECORD_FILE), { force: true });
}

/** The stage names the plan loop runs, by hook point (config order; built-ins included by the caller). */
export interface PlanStages {
	ticket: Array<{ name: string; required: boolean }>;
	plan: Array<{ name: string; required: boolean }>;
}

/** What the plan loop owes next. */
export type PlanStep =
	| { kind: "approved" }
	| { kind: "analyst"; reason: string }
	| { kind: "prose-fix" }
	| { kind: "ticket-stage"; stage: string; pending: string[] }
	| { kind: "plan-stage"; stage: string };

/**
 * Decide the next step of the plan loop from the record and the CURRENT plan (spec §4.3):
 * lint red → the analyst; a ticket with CHANGES for its current text → the analyst; a
 * REQUIRED stage's CHANGES outranks the prose red (the round must carry the review
 * findings); prose-only red → the bounded wording-fix pass (ticket #416 — a prose finding
 * never invalidates the round); a ticket with no APPROVE for its current text → that
 * ticket stage; then, per plan stage, CHANGES for the current plan → the analyst, no
 * APPROVE → that plan stage; else approved. A NON-required stage never sends the analyst
 * back and never holds approval, but it still runs once (its findings are advice).
 */
export function nextPlanStep(rec: PlanRecord, plan: Plan, stages: PlanStages): PlanStep {
	if (rec.lint.length > 0) return { kind: "analyst", reason: `the plan lint is red (${rec.lint.length} error(s))` };
	// A REQUIRED stage's CHANGES outranks the prose red (ticket #416): the analyst round
	// carries the review findings, and the wording-fix brief quotes prose findings only.
	for (const st of stages.ticket) {
		const marks = rec.tickets[st.name] ?? {};
		const changes = plan.tickets.filter((t) => {
			const m = marks[ticketKey(t.title)];
			return m?.sha === sha256(t.text) && m.result === "CHANGES";
		});
		if (st.required && changes.length > 0) return { kind: "analyst", reason: `the ticket stage ${st.name} asked for changes on: ${changes.map((c) => `"${c.title}"`).join(", ")}` };
	}
	for (const st of stages.plan) {
		const m = rec.plans[st.name];
		if (st.required && m?.sha === rec.planSha && m.result === "CHANGES") return { kind: "analyst", reason: `the plan stage ${st.name} asked for changes` };
	}
	// Prose-only red: the structure is accepted, the wording is not — a bounded wording-fix
	// pass, never `plan-invalid` (ticket #416).
	if ((rec.prose ?? []).length > 0) return { kind: "prose-fix" };
	for (const st of stages.ticket) {
		const marks = rec.tickets[st.name] ?? {};
		const pending = plan.tickets.filter((t) => marks[ticketKey(t.title)]?.sha !== sha256(t.text)).map((t) => t.title);
		if (pending.length > 0) return { kind: "ticket-stage", stage: st.name, pending };
	}
	for (const st of stages.plan) {
		const m = rec.plans[st.name];
		if (!m || m.sha !== rec.planSha) return { kind: "plan-stage", stage: st.name };
	}
	return { kind: "approved" };
}

/** What an analyst dispatch runs (ticket #435): the whole-plan brief (`"full"` — a fix
 * round, a wording fix, a recorded round, or a legacy record), the FOUNDATION pass (a
 * fresh source: the skeleton first, no bodies), or the TICKETS pass (a foundation
 * checkpoint on disk: the chain resumes at the bodies). */
export type AnalystDispatchPass = "full" | "foundation" | "tickets";

/**
 * The chain router of an analyst dispatch (ticket #435): with no record the round starts
 * at the FOUNDATION pass; a record whose phase is `"foundation"` (the skeleton on disk,
 * the tickets pass never recorded) resumes at the TICKETS pass; a legacy record (no phase)
 * or a recorded round takes the whole-plan brief, exactly as before #435. A DEAD foundation
 * pass writes no checkpoint: the next dispatch routes to the FOUNDATION pass again, never
 * to the tickets pass.
 */
export function nextAnalystPass(rec: PlanRecord | null): AnalystDispatchPass {
	if (!rec) return "foundation";
	return rec.phase === "foundation" ? "tickets" : "full";
}

/** The no-progress key of a planned ticket: its title AND its text (case and white space ignored). */
export const ticketOwedKey = (t: PlanTicket): string => `ticket:${ticketKey(t.title)}:${sha256(norm(t.text))}`;

/** What the CURRENT plan of a record owes (required stages only), as a comparable snapshot. */
export function planOwes(rec: PlanRecord, plan: Plan, stages: PlanStages): PlanOwed {
	const changes = new Set<string>();
	for (const st of stages.ticket.filter((s) => s.required)) {
		const marks = rec.tickets[st.name] ?? {};
		for (const t of plan.tickets) {
			const m = marks[ticketKey(t.title)];
			if (m && m.sha === sha256(t.text) && m.result === "CHANGES") changes.add(ticketOwedKey(t));
		}
	}
	for (const st of stages.plan.filter((s) => s.required)) {
		const m = rec.plans[st.name];
		if (m && m.sha === rec.planSha && m.result === "CHANGES") changes.add(`plan:${st.name}:${rec.planSha}`);
	}
	return { round: rec.round, lint: [...rec.lint], changes: [...changes].sort() };
}

const sameSet = (a: readonly string[], b: readonly string[]): boolean => a.length === b.length && [...a].sort().join("\n") === [...b].sort().join("\n");

/**
 * The no-progress stop (ticket #181): NO_PROGRESS_ROUNDS rounds in a row owe exactly the
 * same — the same set of lint errors, and CHANGES on the same UNCHANGED content
 * (a ticket whose text the analyst did not change; a plan stage on an unchanged plan file).
 * A ticket that is rewritten and reviewed again is progress, however many turns it takes:
 * review turns are the purpose of the loop. Returns what repeated, or null. It applies at
 * any round; `plan.max_rounds` is only the backstop.
 */
export function noProgress(rec: PlanRecord, now: PlanOwed): PlanOwed | null {
	const streak = owedStreak(rec.owed, now);
	return streak >= NO_PROGRESS_ROUNDS ? { ...now, streak } : null;
}

/** Rounds in a row that must owe the same before the loop stops. Lenient on purpose: one
 * repeat can be a failed try at a fix; a stuck model repeats again. */
export const NO_PROGRESS_ROUNDS = 3;

/** Consecutive wording-fix passes that must leave the SAME prose findings before the loop
 * stops on the BLOCKED path (ticket #416): two — one is a failed try, two is a stuck model.
 * No infinite fix churn. */
export const PROSE_FIX_LIMIT = 2;

/**
 * The stuck wording-fix state (ticket #416): the prose debt is red AND PROSE_FIX_LIMIT
 * consecutive fix passes left the SAME findings. Null when the prose is green, no pass has
 * run, or the findings moved (a moved finding is progress, however many passes it took).
 * The findings it names are the CURRENT prose findings — the stubborn units the BLOCKED
 * stop must name.
 */
export function proseFixStuck(rec: PlanRecord): Pick<ProseFixChain, "findings" | "streak"> | null {
	const prose = rec.prose ?? [];
	if (prose.length === 0) return null;
	const f = rec.proseFix;
	if (!f || f.streak < PROSE_FIX_LIMIT) return null;
	return { findings: prose, streak: f.streak };
}

/** The streak of `now` given the snapshot of the round before it (1 = no repeat). */
export function owedStreak(before: PlanOwed | undefined, now: PlanOwed): number {
	if (!before || before.round !== now.round - 1) return 1;
	if (now.lint.length + now.changes.length === 0) return 1;
	return sameSet(before.lint, now.lint) && sameSet(before.changes, now.changes) ? (before.streak ?? 1) + 1 : 1;
}

/** The stored reports with outstanding findings for the CURRENT plan (the analyst's next mission). */
export function outstandingPlanFindings(rec: PlanRecord, plan: Plan): string[] {
	const out: string[] = [];
	for (const marks of Object.values(rec.tickets)) {
		for (const t of plan.tickets) {
			const m = marks[ticketKey(t.title)];
			if (m && m.sha === sha256(t.text) && m.result === "CHANGES" && m.report) out.push(m.report);
		}
	}
	for (const m of Object.values(rec.plans)) {
		if (m.sha === rec.planSha && m.result === "CHANGES" && m.report) out.push(m.report);
	}
	return [...new Set(out)];
}
