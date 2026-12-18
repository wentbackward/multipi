/**
 * The shell's entry to the append-only decisions journal (spec 2026-12-13-plain-language
 * §7.1, ticket #211; resolved path, ticket #274): `node decision-cli.ts add --ticket <n> "<text>"`
 * validates ONE entry and appends it at the end of the RESOLVED journal — `docs.decisions`
 * when the config sets one, else <repo-root>/docs/DECISIONS.md (resolveDecisionsPath,
 * config.ts; an in-repo journal maps into the CURRENT checkout — the ledger's tick
 * precedent — so the entry rides the child's branch) — the journal is append-only, so
 * this writer never touches an old line. The date is today, or MULTIPI_DECISION_NOW when
 * that seam is set (a YYYY-MM-DD calendar date; malformed — bad shape OR a date the
 * calendar does not hold — is a usage error, a bad date would poison the journal's order
 * — empty counts as unset).
 *
 * The verdict rides the ONE engine (decision.ts → prose.ts): an entry over
 * `prose.decision_words` words or with a prose-lint finding is refused (rc 1) with
 * the findings printed, and the file stays byte-unchanged. `prose: false` skips the
 * content checks — the off-switch covers every part of the spec — and still appends.
 *
 * rc: 0 appended · 1 refused (findings printed) · 2 usage, config or write failure —
 * bad arguments, missing --ticket, empty text, not inside a repository, no .devloop.json,
 * an unresolvable docs.decisions placeholder (the error names the key and the variable),
 * a malformed MULTIPI_DECISION_NOW, no node/engine (the script wrapper answers that last
 * one), or a journal that cannot be read or written (IO failure — never a content refusal).
 * A stamped child (MULTIPI_CHILD) writing from the MAIN checkout is also rc 2 (ticket
 * #281): the refusal names the checkout and the journal, and nothing is written.
 */
import { spawnSync } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync, readFileSync } from "node:fs";
import path from "node:path";
import { loadConfig, proseRules, resolveDecisionsPath, type DevloopConfig } from "./config.ts";
import { buildDecisionEntry, checkDecisionEntry } from "./decision.ts";
import { renderFindingLines } from "./prose.ts";

function usage(msg: string): never {
	console.error(`decision: ${msg}`);
	console.error('usage: decision.sh add --ticket <n> "<text>"');
	process.exit(2);
}

const argv = process.argv.slice(2);
if (argv.length === 0) usage("no subcommand");
if (argv[0] !== "add") usage(`unknown subcommand: ${argv[0]}`);

let ticket: string | null = null;
let ticketSeen = 0;
const rest: string[] = [];
for (let i = 1; i < argv.length; i++) {
	const a = argv[i];
	if (a === "--ticket") {
		const v = argv[i + 1];
		if (v === undefined || v === "" || v.startsWith("-")) usage("--ticket needs a value");
		ticket = v;
		ticketSeen++;
		i++;
	} else if (a.startsWith("-")) {
		// A token carrying a space is never an option (options are single words). The
		// predictable shape is a RENDERED journal line pasted as the text (#354): the
		// bare "unknown option" blamed the option parser for a content mistake and a
		// child walked away. The refusal names the prefix the writer adds itself.
		if (/\s/.test(a)) {
			usage(`unknown option: ${a} — an option never carries a space. A journal line beginning "- " is entry text: pass it without that prefix — the writer adds it`);
		}
		// A lone dash (#356): the shell splits an unquoted pasted journal line into
		// tokens, and "-" arrives alone. No space sits inside the token, so the spaced
		// shape above never fires. The scanner cannot tell which shape came, so the
		// refusal names both remedies: quote the text, or drop the pasted "- " prefix.
		if (a === "-") {
			usage(`unknown option: - — a lone dash is not an option. The fix is one of two: quote your entry text as ONE argument, or drop a pasted "- " prefix — the writer adds it`);
		}
		usage(`unknown option: ${a}`);
	} else rest.push(a);
}
if (ticketSeen > 1) usage("--ticket appears more than once");
if (ticket === null) usage("missing --ticket");
if (!/^[1-9][0-9]*$/.test(ticket)) usage(`--ticket must be a positive decimal, got: ${ticket}`);
if (rest.length === 0) usage("exactly one <text> argument is required");
if (rest.length > 1) {
	// Word-split text (#354): the shell split ONE intended argument into pieces, and
	// the bare argument count never said to QUOTE — a child can conclude the writer
	// cannot take the text at all. The refusal names the quoted form.
	usage(`${rest.length} text arguments given — the entry text is ONE quoted argument (the shell split it apart)`);
}
if (/[\r\n]/.test(rest[0])) usage("the text must be a single line — one entry, one line");
const text = rest[0].trim();
if (text === "") usage("empty text");

const seam = process.env.MULTIPI_DECISION_NOW ?? "";
let date: string;
if (seam === "") {
	const d = new Date();
	date = `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, "0")}-${String(d.getDate()).padStart(2, "0")}`;
} else if (/^\d{4}-\d{2}-\d{2}$/.test(seam)) {
	// Shape passed — now the CALENDAR (review-211 round 2 finding 1): a month-13 or
	// Feb-30 date must die HERE, because the journal is append-only and a poison date
	// sorts after every valid date permanently. Date.UTC normalizes the overflow;
	// the round-trip refuses it (years outside 0..9999 fail the round-trip too).
	const [yy, mm, dd] = seam.split("-").map(Number);
	const dt = new Date(Date.UTC(yy, mm - 1, dd));
	if (dt.getUTCFullYear() !== yy || dt.getUTCMonth() !== mm - 1 || dt.getUTCDate() !== dd) {
		usage(`MULTIPI_DECISION_NOW is not a calendar date, got: ${seam}`);
	}
	date = seam;
} else {
	usage(`MULTIPI_DECISION_NOW is not a YYYY-MM-DD date, got: ${seam}`);
}

const root = spawnSync("git", ["rev-parse", "--show-toplevel"], { encoding: "utf8" });
if (root.status !== 0) usage("not inside a git repository");
const repoRoot = root.stdout.trim();
let cfg: DevloopConfig | null = null;
try {
	cfg = loadConfig(repoRoot);
} catch (e) {
	// A refused config (duplicate check names, #309): the pinned rc-2 config error,
	// carrying the loader's named defect instead of a missing-config guess.
	console.error(`decision: ${e instanceof Error ? e.message : String(e)}`);
	process.exit(2);
}
if (!cfg) usage(`no .devloop.json found at or above ${repoRoot}`);

// The journal path is RESOLVED (docs.decisions, ticket #274) — an unresolved placeholder
// is a config failure (rc 2) naming the key and the variable, never a literal path.
const journal = resolveDecisionsPath(cfg);
if (journal.status === "error") usage(journal.error);
// The resolved path anchors at cfg.root — the MAIN worktree (loadConfig's mainRoot).
// The writer runs in the CURRENT checkout, so the path maps into it the way the
// ledger's tick does (scripts/ledger.sh). An implementer writes its OWN worktree's
// journal, never the main root's copy. The entry rides the child's branch, the gate
// sees it, and the main tree stays clean. A journal configured outside the repository
// has no per-worktree form: it is written as is.
let file = journal.path;
const relToMain = path.relative(cfg.root, file);
if (relToMain !== "" && !relToMain.startsWith("..") && !path.isAbsolute(relToMain)) {
	file = path.join(repoRoot, relToMain);
}
// The failure message names the journal the way the repo sees it: repo-relative inside
// the repository (today's wording for the default path), absolute outside it.
const relJournal = path.relative(repoRoot, file);
const shownJournal = relJournal !== "" && !relJournal.startsWith("..") ? relJournal : file;

// Child isolation (ticket #281): a stamped child must never write the MAIN checkout.
// Its journal copy belongs to its linked worktree — writing from the main checkout
// loses the entry from the branch and leaves the main tree dirty (the #274 incident).
// The refusal names the checkout and the journal by ABSOLUTE path — a refusal, not a
// log line, so both paths are unambiguous — and exits 2 like every other refusal-to-run.
// It fires before any content verdict: the location is wrong regardless of the entry.
// An empty MULTIPI_CHILD counts as unset; without the stamp the operator may write
// from the main checkout, unchanged.
if (process.env.MULTIPI_CHILD && repoRoot === cfg.root) {
	usage(
		`MULTIPI_CHILD is set and ${repoRoot} is the main checkout, not a linked worktree — ` +
		`refusing to write ${file} from it. Run decision.sh from the ticket's worktree.`
	);
}

const entry = buildDecisionEntry(date, ticket, text);
if (cfg.prose !== false) {
	const rules = proseRules(cfg.prose);
	if (rules === false) usage("the prose rules did not resolve"); // unreachable: the off-switch is excluded above
	const verdict = checkDecisionEntry(entry, rules, cfg.prose.decisionWords);
	if (!verdict.ok) {
		if (verdict.words > cfg.prose.decisionWords) {
			console.log(`decision: the entry is ${verdict.words} words — over the prose.decision_words budget (${cfg.prose.decisionWords})`);
		}
		for (const line of renderFindingLines(verdict.findings, "decision: ")) console.log(line);
		process.exit(1);
	}
}

let prefix = "";
// Every touch of the journal is wrapped: an IO failure (read-only fs, bad permissions,
// the path is not a plain file) is rc 2 like any other refusal-to-run. rc 1 stays
// exclusively a CONTENT refusal, so a throw here must never escape as one.
try {
	if (existsSync(file)) {
		const buf = readFileSync(file);
		// An old file without a trailing newline keeps its bytes; the separator rides
		// between the old content and the new entry (the old file stays a byte prefix).
		if (buf.length > 0 && buf[buf.length - 1] !== 0x0a) prefix = "\n";
	}
	mkdirSync(path.dirname(file), { recursive: true });
	appendFileSync(file, prefix + entry + "\n");
} catch (err) {
	const msg = err instanceof Error ? err.message : String(err);
	console.error(`decision: could not read or write ${shownJournal} — ${msg}`);
	process.exit(2);
}
console.log(entry);
