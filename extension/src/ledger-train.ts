/**
 * The ledger train-shape leg (ticket #215, extending spec 2026-12-12-spec-ledger §5):
 * git's line merge can ABSORB a ledger edit away without any conflict — the hunks never
 * touch, the union resolver never runs, and the train ships a ledger no row-level check
 * can see (the #189 review round 3 residual risk: "detecting deletion-loss after a clean
 * merge is a new gate check — a contract surface of its own"). Two shapes:
 *
 *  - RESURRECTION — one train branch deletes a ledger row; another branch's move hunk
 *    re-adds the same row elsewhere; git absorbs the pair cleanly and the train carries
 *    the deleted row. Every row-level check reads the rows THAT EXIST and stays vacuous.
 *  - DUPLICATION — opposing moves on cleanly-merging hunks yield TWO copies of one row
 *    (one ticket number, one requirement text); nothing reddens.
 *
 * The measurement is the STACK ITSELF, per branch's OWN range (the ledger_owner_branch
 * ranges of #189): S_0 = the base ledger, S_i = the rebased head of the i-th stacked
 * branch, S_n = the train's own file; branch i's own range is S_{i-1}..S_i. The
 * cumulative base..train-top comparison is NEVER used — it hides a per-branch deletion
 * whenever the train ends up carrying the row again (the ticket's shape 1 measured
 * wrongly is the ticket's shape 1 shipped).
 *
 * The verdicts, over row keys (the CANONICAL ticket number — leading zeros stripped, the
 * num_canon shape — plus the requirement text; the checkbox state is not part of the key,
 * so a tick is never a new row):
 *  - a key present at a branch's range base and ABSENT at its range top was DELETED by
 *    that branch; the same key carried by the train is a resurrection — the branch is
 *    named (the topmost deleting branch when several touched the key, the ledger_owner_
 *    branch philosophy: the one most recently responsible);
 *  - a key COUNTED twice or more on the train is a duplication — the branch whose OWN
 *    range raised the count (from below two to at least two) is named; when no branch's
 *    range did (the copy predates the train) the finding carries no branch;
 *  - a range snapshot that does not parse fails CLOSED naming the producer branch — an
 *    unreadable snapshot is never a green light (the ledger's posture, #189).
 *
 * Parsing rides parseLedger (extension/src/ledger.ts) — the single-source classification
 * dl_ledger_parse and the writers share — flattened over the sections in file order.
 *
 * CLI (this file run directly — the ledger-union.ts pattern):
 * `node ledger-train.ts <base-file> <branch-top-files...> -- <branch-names...>`
 * (n branch names, n+1 snapshots; the last snapshot IS the train's file). Prints one
 * finding line per verdict on stdout · rc 0 clean (no output) · rc 1 findings ·
 * rc 2 usage or an unreadable input file.
 */
import { readFileSync } from "node:fs";
import path from "node:path";
import { parseLedger } from "./ledger.ts";

/** One stacked branch: its name and the ledger text at the TOP of its OWN range. */
export interface TrainShapeBranch {
	/** The branch name as the gate stacks it (the train-ref tail, e.g. feat/215-res-a). */
	branch: string;
	/** The ledger file's text at the branch's rebased head (the range top). */
	text: string;
}

/** One verdict of the leg. `branch` names the accountable branch — null only for the
 * unparsable base and for a duplication that predates the train. */
export type TrainShapeFinding =
	| { kind: "resurrection"; branch: string; text: string; ticket: string | null }
	| { kind: "duplication"; branch: string | null; text: string; ticket: string | null; count: number }
	| { kind: "unparsable"; branch: string | null; line: number; reason: string };

/** The canonical ticket of a row: null reads "-", a digit string keeps its canonical
 * decimal (num_canon's shape — leading zeros stripped, never a numeric coercion). */
function canonTicket(ticket: string | null): string {
	if (ticket === null) return "-";
	return ticket.replace(/^0+([0-9])/, "$1");
}

/** The key of a row: the canonical ticket, a tab, the requirement text. Ticketless rows
 * key on "-" (two identical ticketless rows are one row written twice, like any twin). */
interface RowEntry {
	count: number;
	text: string;
	/** The canonical ticket (display form; "-" for a ticketless row). */
	ticket: string;
}

/** The count map of a parsed snapshot, or the parse failure the parser named. */
type Snapshot = { ok: true; counts: Map<string, RowEntry> } | { ok: false; line: number; reason: string };

/** Count the rows of one ledger text by key, in file order (parseLedger, flattened). */
function countRows(text: string): Snapshot {
	const parsed = parseLedger(text);
	if (!parsed.ok) return { ok: false, line: parsed.line, reason: parsed.reason };
	const counts = new Map<string, RowEntry>();
	for (const section of parsed.sections) {
		for (const row of section.rows) {
			const key = `${canonTicket(row.ticket)}\t${row.text}`;
			const entry = counts.get(key);
			if (entry) entry.count += 1;
			else counts.set(key, { count: 1, text: row.text, ticket: canonTicket(row.ticket) });
		}
	}
	return { ok: true, counts };
}

/** The keys a branch DELETED in its own range: present at the range base (count >= 1),
 * absent at the range top — in the base snapshot's file order. A MOVE is not a deletion
 * (the row stands at both ends, at a new position); a renumbering deletes one key and
 * adds another (the two never meet on the train). */
function deletedKeys(bottom: Map<string, RowEntry>, top: Map<string, RowEntry>): string[] {
	const keys: string[] = [];
	for (const key of bottom.keys()) {
		if (!top.has(key)) keys.push(key);
	}
	return keys;
}

/**
 * The train-shape verdicts over one stacked train. `base` is the ledger text at the
 * base ("" when the base carries no ledger — nothing to delete from); `branches` are
 * the stacked branches in stack order, each with its range-top text; the train is the
 * last branch's text. An empty chain measures nothing (vacuous, never a crash).
 */
export function ledgerTrainShape(base: string, branches: TrainShapeBranch[]): TrainShapeFinding[] {
	if (branches.length === 0) return [];
	// The chain of snapshots: S_0 (the base) then each branch's range top. The first
	// unparsable snapshot ends the verdict — below a file that cannot be read, no deletion
	// can be measured, and the fail-closed finding IS the verdict.
	const baseSnap = countRows(base);
	if (!baseSnap.ok) {
		return [{ kind: "unparsable", branch: null, line: baseSnap.line, reason: baseSnap.reason }];
	}
	const counts: Map<string, RowEntry>[] = [baseSnap.counts];
	for (let i = 0; i < branches.length; i++) {
		const snap = countRows(branches[i].text);
		if (!snap.ok) {
			return [{ kind: "unparsable", branch: branches[i].branch, line: snap.line, reason: snap.reason }];
		}
		counts.push(snap.counts);
	}
	const n = branches.length;
	const findings: TrainShapeFinding[] = [];

	// Resurrection: a key a branch deleted yet the train carries. Topmost-first — the
	// most recently deleting branch is the one the verdict names (one line per key).
	const trainCounts = counts[n];
	const claimed = new Set<string>();
	for (let i = n - 1; i >= 0; i--) {
		for (const key of deletedKeys(counts[i], counts[i + 1])) {
			if (claimed.has(key) || !trainCounts.has(key)) continue;
			claimed.add(key);
			const entry = counts[i].get(key)!;
			findings.push({ kind: "resurrection", branch: branches[i].branch, text: entry.text, ticket: entry.ticket === "-" ? null : entry.ticket });
		}
	}

	// Duplication: a key counted twice or more on the train. The accountable branch is the
	// topmost one whose OWN range raised the count to at least two; when no branch did, the
	// copies predate the train and the finding carries no branch.
	for (const [key, entry] of trainCounts) {
		if (entry.count < 2) continue;
		let branch: string | null = null;
		for (let i = n - 1; i >= 0; i--) {
			const top = counts[i + 1].get(key)?.count ?? 0;
			const bottom = counts[i].get(key)?.count ?? 0;
			if (top >= 2 && bottom < top) {
				branch = branches[i].branch;
				break;
			}
		}
		findings.push({ kind: "duplication", branch, text: entry.text, ticket: entry.ticket === "-" ? null : entry.ticket, count: entry.count });
	}
	return findings;
}

/** The ` — #<n>` display suffix of a row (empty for a ticketless row). */
const ticketSuffix = (ticket: string | null): string => (ticket === null ? "" : ` (#${ticket})`);

/** One verdict as the gate's line (the step tees these to the check log and the output —
 * the wording lives HERE, the single source, not in the bash wiring). */
export function formatTrainShapeFinding(f: TrainShapeFinding): string {
	switch (f.kind) {
		case "resurrection":
			return `ledger: row "${f.text}"${ticketSuffix(f.ticket)} was deleted by branch ${f.branch} but the train carries it — resurrection (branch ${f.branch}): git's line merge absorbed the row back over the deletion`;
		case "duplication":
			return `ledger: row "${f.text}"${ticketSuffix(f.ticket)} appears ${f.count} times on the train — a duplicated requirement (${f.branch === null ? "already duplicated on the base before the train" : `branch ${f.branch}`})`;
		case "unparsable":
			return f.branch === null
				? `ledger: the base ledger does not parse (line ${f.line}: ${f.reason}) — the train-shape leg cannot measure the train (fail-closed)`
				: `ledger: the ledger ${f.branch} produced does not parse (line ${f.line}: ${f.reason}) — the train-shape leg cannot measure the branches above it (fail-closed)`;
	}
}

// --- the CLI (this file run directly — the ledger-union.ts pattern) ----------------------------

const isCli = process.argv[1] !== undefined && path.basename(process.argv[1]) === "ledger-train.ts";

if (isCli) {
	const args = process.argv.slice(2);
	const sep = args.indexOf("--");
	const usage = (): never => {
		process.stderr.write("usage: ledger-train.ts <base-file> <branch-top-files...> -- <branch-names...>\n");
		process.exit(2);
	};
	if (sep < 1 || sep === args.length - 1 || args.indexOf("--", sep + 1) !== -1) usage();
	const files = args.slice(0, sep);
	const names = args.slice(sep + 1);
	if (names.length !== files.length - 1 || files.length < 2) usage();
	if (files.some((f) => f === "") || names.some((x) => x === "")) usage();
	let texts: string[];
	try {
		texts = files.map((f) => readFileSync(f, "utf8"));
	} catch (e) {
		process.stderr.write(`ledger-train: cannot read an input file: ${(e as Error).message}\n`);
		process.exit(2);
	}
	const branches: TrainShapeBranch[] = names.map((branch, i) => ({ branch, text: texts[i + 1] }));
	const findings = ledgerTrainShape(texts[0], branches);
	for (const f of findings) process.stdout.write(`${formatTrainShapeFinding(f)}\n`);
	process.exit(findings.length > 0 ? 1 : 0);
}