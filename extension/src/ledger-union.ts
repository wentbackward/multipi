/**
 * The ledger-row-union rebase resolver (spec 2026-12-12-spec-ledger §5, ticket #189):
 * when both sides of a rebase change the ledger, the resolved file has EVERY row of both
 * sides; a row that one side ticked is ticked; a row that one side gave a ticket number
 * keeps it — pinned precisely: a row is union-resolvable ONLY when the two sides' edits
 * compose as tick and/or number over OTHERWISE IDENTICAL requirement text. Anything else
 * is a semantic conflict the gate refuses with exit 3 and the branch named (the mixed
 * shape — one side reworded, the other ticked or numbered the same row — included: a
 * resolver that silently keeps one side drops the reword onto main unremarked, and only
 * a dropped tick would be caught by the gate's check (b)).
 *
 * The algorithm is a line-level three-way merge over the ledger grammar:
 *  - a longest-common-subsequence alignment of base↔ours and base↔theirs splits the file
 *    into STABLE chunks (a base line matched identically on both sides — emitted verbatim)
 *    and unstable REGIONS (the conflict hunks), each resolved on its own;
 *  - within a region, every base line is classified against the two sides: kept identically
 *    (rides), compose-edited by exactly one side (that edit applies), compose-edited by both
 *    (the composition below), lost by both (dropped only when no unexplained line sits in
 *    its gap — otherwise a reword masquerades as a deletion), or changed on one side against
 *    the other's edit or removal (REFUSED);
 *  - a compose edit is a row line whose requirement text is IDENTICAL to the base row's
 *    (the text after the checkbox, without the ` — #<n>` suffix) — the checkbox state and
 *    the ticket number are the only things an edit may change;
 *  - the composition of two edits on one row: the row is ticked when EITHER side ticked it
 *    (a dropped tick is the regression check (b) guards); the ticket is the number both
 *    sides agree on, the base's number when exactly one side changed it away from it (the
 *    changing side's number is the one that survives — a row one side numbered keeps it),
 *    or the surviving number when one side dropped its own; two sides giving two DIFFERENT
 *    numbers, neither the base's, is refused (an arbitrary pick would mis-assign the row to
 *    the wrong ticket — no check can see a mis-assigned number);
 *  - lines neither side derives from the base (insertions — new rows, headings, anything)
 *    survive at their gap position: the side's anchors (exact matches AND compose-edit
 *    consumptions) place them between the rows they sit between, ours first on a tie (the
 *    lower branch leads — the smoke-additive-both convention). An insertion gap inside a
 *    STABLE span (between two stably-matched base lines, no region open) resolves as a
 *    region over an EMPTY base slice, and a trailing gap after the last stable line flushes
 *    the same way — the stable leap never skips past a pending insertion (the review-189
 *    MUST FIX: the same-position add/add shape lost BOTH sides' rows). An inserted row
 *    whose requirement text is a base row SOME side's file no longer carries — the
 *    deletion-vs-move shape (the review-189 round-3 MUST FIX: a moved row came back as a
 *    pure insertion with status ok) — refuses, exactly like a reword. Removal is read from
 *    the FILES, never from a region's local drop (a region whose slot empties because the
 *    owning side moved the row is a MOVE artifact); a row both sides carry (a coordinated
 *    move) is in both files and the verdict cannot fire on it.
 *  - a deletion is NOT a tick or a number: a row one side removed against the other side's
 *    edit refuses, exactly like a reword.
 *
 * The row grammar recognized here is the MINIMAL subset of parseLedger's classification
 * (extension/src/ledger.ts) and dl_ledger_parse (scripts/lib/common.sh): a `- [ ] `/`- [x] `
 * row with the optional ` — #<n>` suffix. An UNRECOGNIZED line is opaque — it matches only
 * by exact content — which is what keeps a reword of anything (a heading, a note, prose)
 * out of the composable class.
 *
 * CLI (this file run directly — the vars-cli.ts pattern): `node ledger-union.ts <base>
 * <ours> <theirs>` prints the resolved file on stdout · rc 0 resolved · rc 1 semantic
 * conflict (the reason on stderr, NOTHING on stdout — the gate writes stdout to the
 * resolved-artifact path) · rc 2 usage or unreadable input.
 */
import { readFileSync } from "node:fs";
import path from "node:path";

/** The three row states (the parseLedger vocabulary). */
type RowState = "gap" | "ticketed" | "merged";

/** A recognized ledger row line. */
interface LedgerRow {
	/** The raw line (BOM-stripped). */
	line: string;
	state: RowState;
	/** The requirement text (the checkbox body, the ticket suffix stripped, trimmed). */
	text: string;
	/** The ticket number AS WRITTEN (the digit string, never coerced); null when absent. */
	ticket: string | null;
}

/** The ticket suffix of a ticketed/merged row: ` — #<n>` at the end of the line (the
 * same shape parseLedger's TICKET_SUFFIX pins), with OPTIONAL TRAILING WHITESPACE after
 * the number — dl_ledger_parse trims every line before classifying it, so `— #11  ` IS
 * `— #11` to the check, and the union must read the file the same way (review-189
 * SHOULD FIX: a raw-line suffix match blinded the union on trailing-space rows). */
const TICKET_SUFFIX = /\s+—\s+#([0-9]+)\s*$/;

/** Recognize a row line (the minimal parseLedger subset). A malformed row (no text, a
 * merged row without its ticket) or any non-row line is null — OPAQUE: it matches only by
 * exact content, which is what puts every reword outside the composable class. */
function rowOf(line: string): LedgerRow | null {
	const merged = line.startsWith("- [x] ");
	if (!merged && !line.startsWith("- [ ] ")) return null;
	let body = line.slice(6);
	let ticket: string | null = null;
	const m = TICKET_SUFFIX.exec(body);
	if (m) {
		// The capture group carries the number alone — trailing whitespace after it is
		// trim-posture, never part of the ticket.
		ticket = m[1];
		body = body.slice(0, m.index);
	}
	const text = body.trim();
	if (text === "") return null;
	if (merged && ticket === null) return null;
	return { line, state: merged ? "merged" : ticket !== null ? "ticketed" : "gap", text, ticket };
}

/** Render a row in the canonical ledger shape (the grammar the writers emit). */
function renderRow(state: RowState, text: string, ticket: string | null): string {
	const box = state === "merged" ? "- [x] " : "- [ ] ";
	return ticket !== null ? `${box}${text} — #${ticket}` : `${box}${text}`;
}

/** Split a file into lines (a trailing newline is not a line) and strip every U+FEFF
 * before anything else — the same posture parseLedger and dl_ledger_parse take, so a
 * BOM-bearing hand edit resolves exactly like the same file without one. */
function splitText(text: string): { lines: string[]; nl: boolean } {
	const nl = text.endsWith("\n");
	const body = nl ? text.slice(0, -1) : text;
	const lines = body === "" && !nl ? [] : body.split("\n");
	return { lines: lines.map((l) => l.replace(/\uFEFF/g, "")), nl };
}

const eq = (a: string[], b: string[]): boolean => a.length === b.length && a.every((v, i) => v === b[i]);

/**
 * For each index of `a`, the index of the matching element in `b` (-1 when unmatched),
 * from a maximum-common-subsequence alignment. Deterministic DP with a fixed tie-break;
 * O(|a|·|b|) is the honest cost — a ledger is a requirements list (hundreds of lines at
 * most), and the resolution must never depend on alignment luck.
 */
function lcsMatch(a: string[], b: string[]): number[] {
	const n = a.length;
	const m = b.length;
	const dp: number[][] = Array.from({ length: n + 1 }, () => new Array<number>(m + 1).fill(0));
	for (let i = n - 1; i >= 0; i--) {
		for (let j = m - 1; j >= 0; j--) {
			dp[i][j] = a[i] === b[j] ? dp[i + 1][j + 1] + 1 : Math.max(dp[i + 1][j], dp[i][j + 1]);
		}
	}
	const out = new Array<number>(n).fill(-1);
	let i = 0;
	let j = 0;
	while (i < n && j < m) {
		if (a[i] === b[j]) {
			out[i] = j;
			i++;
			j++;
		} else if (dp[i + 1][j] >= dp[i][j + 1]) {
			i++;
		} else {
			j++;
		}
	}
	return out;
}

/** A base-index ↔ side-index correspondence within a region: the exact matches (from the
 * alignments) PLUS every compose-edit consumption — a pseudo-anchor keeps an insertion's
 * gap position honest against a row the other side EDITED (not merely kept). */
interface Anchor {
	bi: number;
	si: number;
}

/** The gap key of a side position: the base index of the next anchor strictly after it,
 * -1 for the end gap (order-independent: the SMALLEST si greater than the position wins).
 * Two lines share a gap (an insertion and a base row, or two leftovers) exactly when
 * their keys agree. */
function gapKey(anchors: Anchor[], si: number): number {
	let bestSi = Infinity;
	let bestBi = -1;
	for (const a of anchors) {
		if (a.si > si && a.si < bestSi) {
			bestSi = a.si;
			bestBi = a.bi;
		}
	}
	return bestBi;
}

/** The gap key of a base line (the same numbering as gapKey on the side). */
function baseGapKey(anchors: Anchor[], bi: number): number {
	let best = -1;
	for (const a of anchors) {
		if (a.bi > bi && (best === -1 || a.bi < best)) best = a.bi;
	}
	return best;
}

export type LedgerUnionResult = { status: "ok"; text: string } | { status: "conflict"; reason: string };

/** The internal region outcome: the same verdict shape, carrying LINES (the caller joins
 * the regions and the stable chunks into the file) and the row texts it INSERTED (free
 * lines and foreign slice riders — the file-level deletion-vs-move guard reads them). */
type RegionResult = { status: "ok"; lines: string[]; inserted: string[] } | { status: "conflict"; reason: string };

/** Resolve a three-way ledger merge. `reason` names the row (its text) and the base line
 * number so the gate's refusal line is actionable for the human who resolves it. */
export function ledgerUnion(base: string, ours: string, theirs: string): LedgerUnionResult {
	const bs = splitText(base);
	const os = splitText(ours);
	const ts = splitText(theirs);
	const B = bs.lines;
	const O = os.lines;
	const T = ts.lines;
	const bo = lcsMatch(B, O);
	const bt = lcsMatch(B, T);

	const out: string[] = [];
	// The file-level deletion-vs-move guard (review-189 MUST FIX round 3): one side can drop
	// a base row while the OTHER side's copy of the SAME row surfaces elsewhere as a pure
	// insertion — a moved row: the deleting side's removal is consumed in a region whose
	// side-slices come out empty, and the moving side's copy re-enters at a gap flush (or as
	// a foreign slice rider, or a compose region's free line) that never consults the dropped
	// base row. The deleted row would come back with status ok (reproduced at unit AND gate
	// level, both movement directions — the gate certified the resurrection GREEN and the
	// ledger lied on main).
	//
	// The deletion side is FILE-LEVEL: a base row counts as removed only when SOME side's
	// file no longer carries its requirement text as a row (deleted, or reworded away — the
	// union's own "removed or reworded" vocabulary). Region-local drops are NOT evidence of
	// removal: a region whose base slot empties because the OWNING side moved the row
	// elsewhere in the same file is a MOVE artifact — counting it as a removal false-refuses
	// every one-sided move (a branch relocating a row while the other side leaves it be —
	// the most ordinary stacked-train shape there is). The file answers it directly: a
	// moved-but-kept row is in BOTH files; a deleted row is absent from the deleting side's.
	//
	// The insertion side is WALK-LEVEL: the texts the walk emits as not derived from the
	// region's base slice. The order of the removal and the insertion in the file is
	// immaterial — the move-to-top shape emits the insertion BEFORE the drop is flushed, the
	// move-down shape the reverse — so no per-flush adjacency check can see both; the
	// ambiguity is between the two EDITS, not between two positions. No side attribution is
	// needed on the insertion set: a row BOTH sides inserted (a coordinated move) is in both
	// files, never enters the removed set, and the verdict cannot fire on it.
	const removedRows = new Map<string, number>();
	const insertedRows = new Set<string>();
	{
		const oursTexts = new Set<string>();
		for (const l of O) {
			const r = rowOf(l);
			if (r) oursTexts.add(r.text);
		}
		const theirsTexts = new Set<string>();
		for (const l of T) {
			const r = rowOf(l);
			if (r) theirsTexts.add(r.text);
		}
		for (let bi = 0; bi < B.length; bi++) {
			const r = rowOf(B[bi]);
			if (r && (!oursTexts.has(r.text) || !theirsTexts.has(r.text)) && !removedRows.has(r.text)) {
				removedRows.set(r.text, bi + 1);
			}
		}
	}
	const rememberInserted = (texts: string[]): void => {
		for (const t of texts) insertedRows.add(t);
	};
	let i = 0;
	let oi = 0;
	let ti = 0;
	let rs = -1; // region start in B (-1: no region open)
	let ros = 0; // region start in O
	let rts = 0; // region start in T

	const flush = (endB: number, endO: number, endT: number): LedgerUnionResult | null => {
		const res = resolveRegion(B.slice(rs, endB), O.slice(ros, endO), T.slice(rts, endT), rs + 1);
		if (res.status === "conflict") return { status: "conflict", reason: res.reason };
		rememberInserted(res.inserted);
		out.push(...res.lines);
		return null;
	};

	/** Resolve a pending INSERTION gap with no base lines (between two stably-matched
	 * base lines, or after the last one) as a region over an empty base slice: the free-
	 * line assembly places ours first, deterministically. The stable leap below would
	 * otherwise skip straight past `oi`/`ti` and drop the lines (review-189 MUST FIX #1 —
	 * the same-position add/add shape). An empty base slice cannot conflict (there is no
	 * base row to classify); the check keeps the call sites uniform. */
	const flushInsertionGap = (endO: number, endT: number, baseNo: number): LedgerUnionResult | null => {
		const res = resolveRegion([], O.slice(oi, endO), T.slice(ti, endT), baseNo);
		if (res.status === "conflict") return { status: "conflict", reason: res.reason };
		// The gap's inserted rows join the guard's insertion set through the region's own
		// report (the base slice is empty, so every row the region emits is an insertion).
		rememberInserted(res.inserted);
		out.push(...res.lines);
		return null;
	};

	while (i < B.length) {
		if (bo[i] >= 0 && bt[i] >= 0) {
			if (rs >= 0) {
				const bad = flush(i, bo[i], bt[i]);
				if (bad) return bad;
				rs = -1;
			} else if (oi < bo[i] || ti < bt[i]) {
				// Insertions pending inside this stable span (no region open):
				// resolve the gap BEFORE the leap consumes the positions.
				const bad = flushInsertionGap(bo[i], bt[i], i + 1);
				if (bad) return bad;
			}
			out.push(B[i]);
			oi = bo[i] + 1;
			ti = bt[i] + 1;
			i++;
		} else {
			if (rs < 0) {
				rs = i;
				ros = oi;
				rts = ti;
			}
			i++;
		}
	}
	if (rs >= 0) {
		const bad = flush(B.length, O.length, T.length);
		if (bad) return bad;
	} else if (oi < O.length || ti < T.length) {
		// Trailing insertions after the last stable base line (the tail shape).
		const bad = flushInsertionGap(O.length, T.length, B.length + 1);
		if (bad) return bad;
	}

	const nl = bs.nl || os.nl || ts.nl;
	// The deletion-vs-move verdict (the guard's two sets): an inserted row — a gap-flush
	// emission, a region free line, or a foreign row riding a kept slice — whose requirement
	// text is a base row SOME side's file no longer carries is the ambiguity the `lost` gap
	// rule refuses inside a region ("a reword cannot be told from a deletion here") — here
	// told from a DELETION: one side removed the row, the other side's copy resurfaces as an
	// insertion. Refuse with the same named-reason shape so the gate exits 3 naming the
	// branch.
	for (const text of insertedRows) {
		const line = removedRows.get(text);
		if (line !== undefined) {
			return {
				status: "conflict",
				reason: `row "${text}": one side removed the row and the other side's copy resurfaces as an insertion — a deletion cannot be told from a move here (near base line ${line})`,
			};
		}
	}
	return { status: "ok", text: out.join("\n") + (nl ? "\n" : "") };
}

/** Resolve ONE unstable region. `baseNo` is the 1-based line number of the region's first
 * base line (the reasons name it so the human can find the spot). */
function resolveRegion(Bq: string[], Oq: string[], Tq: string[], baseNo: number): RegionResult {
	/** The requirement texts a kept slice carries that are NOT one of the region's own
	 * base-slice row texts: a FOREIGN row riding the slice — a moved or re-inserted row whose
	 * base line belongs to another region (possibly one whose side deleted it) — or a
	 * genuinely new row. Those are the region's insertions for the guard's set. A kept line
	 * whose text IS one of the region's base texts is base-derived and stays out (the
	 * duplicate-text shape: one region legitimately keeps the base row another drops). An
	 * empty base slice (a gap flush) marks every kept row — all of it is insertion. */
	const foreignOf = (kept: string[]): string[] => {
		const baseTexts = new Set<string>();
		for (const l of Bq) {
			const r = rowOf(l);
			if (r) baseTexts.add(r.text);
		}
		const texts: string[] = [];
		for (const l of kept) {
			const r = rowOf(l);
			if (r && !baseTexts.has(r.text)) texts.push(r.text);
		}
		return texts;
	};
	// Shortcut resolutions: one side's slice wins verbatim; its foreign rows are the
	// region's insertions. (Deletion is NOT read from the region — the guard reads it from
	// the FILES: a region-local drop is a move artifact when the owning side carries the
	// row elsewhere, and only the file answer is trustworthy.)
	if (eq(Oq, Tq)) return { status: "ok", lines: Oq.slice(), inserted: foreignOf(Oq) };
	if (eq(Oq, Bq)) return { status: "ok", lines: Tq.slice(), inserted: foreignOf(Tq) };
	if (eq(Tq, Bq)) return { status: "ok", lines: Oq.slice(), inserted: foreignOf(Oq) };

	const bo2 = lcsMatch(Bq, Oq);
	const bt2 = lcsMatch(Bq, Tq);
	const rowsB = Bq.map(rowOf);
	const rowsO = Oq.map(rowOf);
	const rowsT = Tq.map(rowOf);
	const usedO = new Set<number>();
	const usedT = new Set<number>();
	for (let bi = 0; bi < Bq.length; bi++) {
		if (bo2[bi] >= 0) usedO.add(bo2[bi]);
		if (bt2[bi] >= 0) usedT.add(bt2[bi]);
	}
	const leftO: number[] = [];
	for (let j = 0; j < Oq.length; j++) if (!usedO.has(j)) leftO.push(j);
	const leftT: number[] = [];
	for (let j = 0; j < Tq.length; j++) if (!usedT.has(j)) leftT.push(j);

	const anchored: (string | null)[] = new Array(Bq.length).fill(null);
	const consumedO = new Set<number>();
	const consumedT = new Set<number>();
	const anchorsO: Anchor[] = [];
	const anchorsT: Anchor[] = [];
	for (let bi = 0; bi < Bq.length; bi++) {
		if (bo2[bi] >= 0) anchorsO.push({ bi, si: bo2[bi] });
		if (bt2[bi] >= 0) anchorsT.push({ bi, si: bt2[bi] });
	}
	const conflict = (reason: string): RegionResult => ({ status: "conflict", reason: `${reason} (near base line ${baseNo})` });
	const rowName = (bi: number): string => {
		const r = rowsB[bi];
		return r ? `row "${r.text}"` : `line ${baseNo + bi}`;
	};

	/** The compose candidates for a base row on one side: the UNCONSUMED leftover rows
	 * whose requirement text is identical. More than one is the ambiguous shape. An
	 * opaque base line has no candidates (it never reaches the row branches). */
	const candidates = (bi: number, sideRows: (LedgerRow | null)[], left: number[], consumed: Set<number>): number[] => {
		const r = rowsB[bi];
		const hits: number[] = [];
		if (!r) return hits;
		for (const j of left) {
			if (consumed.has(j)) continue;
			const sr = sideRows[j];
			if (sr && sr.text === r.text) hits.push(j);
		}
		return hits;
	};

	const lost: number[] = [];
	for (let bi = 0; bi < Bq.length; bi++) {
		const bl = Bq[bi];
		const om = bo2[bi] >= 0;
		const tm = bt2[bi] >= 0;
		if (om && tm) {
			anchored[bi] = bl; // kept identically on both sides
			continue;
		}
		if (rowsB[bi] === null) {
			// An opaque line (heading, note, prose, a malformed row): exact content is the
			// only match — one side changing it while the other kept or changed it is a
			// reword the union cannot verify.
			if (om !== tm) return conflict(`${rowName(bi)} is not a row, and one side removed or reworded it`);
			lost.push(bi); // gone on both sides — the gap rule below decides drop vs reword
			continue;
		}
		const oc = candidates(bi, rowsO, leftO, consumedO);
		const tc = candidates(bi, rowsT, leftT, consumedT);
		if (om && !tm) {
			// Ours kept the row; theirs edited it — the edit applies when it composes.
			if (tc.length > 1) return conflict(`${rowName(bi)} has two candidate rows on their side — the union cannot pick`);
			if (tc.length === 0) return conflict(`${rowName(bi)}: our side kept the row, their side removed or reworded it`);
			anchored[bi] = Tq[tc[0]];
			consumedT.add(tc[0]);
			anchorsT.push({ bi, si: tc[0] });
			continue;
		}
		if (!om && tm) {
			if (oc.length > 1) return conflict(`${rowName(bi)} has two candidate rows on our side — the union cannot pick`);
			if (oc.length === 0) return conflict(`${rowName(bi)}: their side kept the row, our side removed or reworded it`);
			anchored[bi] = Oq[oc[0]];
			consumedO.add(oc[0]);
			anchorsO.push({ bi, si: oc[0] });
			continue;
		}
		// Changed on both sides.
		if (oc.length > 1 || tc.length > 1) return conflict(`${rowName(bi)} has two candidate rows on one side — the union cannot pick`);
		if (oc.length === 0 && tc.length === 0) {
			lost.push(bi); // deleted or reworded on both — the gap rule decides
			continue;
		}
		if (oc.length === 0 || tc.length === 0) {
			return conflict(`${rowName(bi)}: one side reworded or removed the row the other edited`);
		}
		// THE COMPOSITION. The texts are identical by construction (both candidates match
		// the base row's text). The ticket: the number both sides agree on; the base's
		// number when one side kept it and the other changed it (the changing side's
		// number survives — a row one side numbered keeps it); the surviving number when
		// one side dropped its own; two different numbers, neither the base's, refuse.
		const ro = rowsO[oc[0]]!;
		const rt = rowsT[tc[0]]!;
		const rb = rowsB[bi]!;
		const oT = ro.ticket;
		const tT = rt.ticket;
		const bT = rb.ticket;
		let ticket: string | null;
		if (oT === tT) ticket = oT;
		else if (oT === bT) ticket = tT;
		else if (tT === bT) ticket = oT;
		else if (oT === null || tT === null) ticket = oT ?? tT;
		else return conflict(`${rowName(bi)}: the two sides gave it different ticket numbers (#${oT} and #${tT})`);
		const state: RowState = ro.state === "merged" || rt.state === "merged" ? "merged" : ticket !== null ? "ticketed" : "gap";
		// A merged row must name its ticket: one side's merged row always does, so the
		// composed row recovers the number from the side that carried it.
		if (state === "merged" && ticket === null) ticket = oT ?? tT;
		anchored[bi] = renderRow(state, ro.text, ticket);
		consumedO.add(oc[0]);
		consumedT.add(tc[0]);
		anchorsO.push({ bi, si: oc[0] });
		anchorsT.push({ bi, si: tc[0] });
	}

	// The lost rows: a row both sides lost drops ONLY when no unexplained line (an
	// insertion that is not a compose candidate for any base row) sits in its gap — a
	// leftover there is a reword masquerading as a deletion, and the union refuses.
	const freeO = leftO.filter((j) => !consumedO.has(j));
	const freeT = leftT.filter((j) => !consumedT.has(j));
	for (const bi of lost) {
		const ko = baseGapKey(anchorsO, bi);
		const kt = baseGapKey(anchorsT, bi);
		if (freeO.some((j) => gapKey(anchorsO, j) === ko) || freeT.some((j) => gapKey(anchorsT, j) === kt)) {
			return conflict(`${rowName(bi)}: the two sides changed it differently — a reword cannot be told from a deletion here`);
		}
	}

	// Assemble: the anchored rows in base order, the insertions at their gap positions
	// (ours first on a tie — the lower branch leads).
	const byBoundary = new Map<number, string[]>();
	const put = (key: number, line: string): void => {
		const list = byBoundary.get(key);
		if (list) list.push(line);
		else byBoundary.set(key, [line]);
	};
	for (const j of freeO) put(gapKey(anchorsO, j), Oq[j]);
	for (const j of freeT) put(gapKey(anchorsT, j), Tq[j]);
	const lines: string[] = [];
	for (let bi = 0; bi < Bq.length; bi++) {
		const ins = byBoundary.get(bi);
		if (ins) lines.push(...ins);
		const a = anchored[bi];
		if (a !== null) lines.push(a);
	}
	const tail = byBoundary.get(-1);
	if (tail) lines.push(...tail);
	// The free lines the assembly placed (insertions neither side anchors to a base row): a
	// region can resurrect a row another region's file deletes right here, without any gap
	// flush being involved (the composite shape: the moved row rides a compose region's
	// free-line placement while the deleting side's file never carries it). Same ambiguity,
	// same verdict.
	const inserted: string[] = [];
	for (const j of freeO) {
		const r = rowOf(Oq[j]);
		if (r) inserted.push(r.text);
	}
	for (const j of freeT) {
		const r = rowOf(Tq[j]);
		if (r) inserted.push(r.text);
	}
	return { status: "ok", lines, inserted };
}

// --- the CLI (this file run directly — the vars-cli.ts pattern) ----------------------------

const isCli = process.argv[1] !== undefined && path.basename(process.argv[1]) === "ledger-union.ts";

if (isCli) {
	const [baseF, oursF, theirsF] = process.argv.slice(2);
	if (process.argv.length !== 5 || !baseF || !oursF || !theirsF) {
		process.stderr.write("usage: ledger-union.ts <base> <ours> <theirs>\n");
		process.exit(2);
	}
	let base: string;
	let ours: string;
	let theirs: string;
	try {
		base = readFileSync(baseF, "utf8");
		ours = readFileSync(oursF, "utf8");
		theirs = readFileSync(theirsF, "utf8");
	} catch (e) {
		process.stderr.write(`ledger-union: cannot read an input file: ${(e as Error).message}\n`);
		process.exit(2);
	}
	const res = ledgerUnion(base, ours, theirs);
	if (res.status === "conflict") {
		process.stderr.write(`ledger-union: ${res.reason}\n`);
		process.exit(1);
	}
	process.stdout.write(res.text);
}