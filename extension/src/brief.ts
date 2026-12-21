import { readFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { DECISIONS_DEFAULT, planRoundCounter } from "./config.ts";
import type { HeavyConfig, ProseConfig } from "./config.ts";
import { sha256 } from "./plan.ts";

// ---- the plain-language style block (spec 2026-12-13 §5, ticket #207) ------

/**
 * Resolve the style block every brief carries: the text of `<root>/templates/style.md`
 * plus a report-budget line when `prose.report_words` names the role. The GUIDANCE rides
 * every brief whatever the prose config — enforcement is opt-in (#417), guidance is not;
 * with `prose` false the block carries the text but no budget line. Undefined — and the
 * dispatch proceeds without a block — when the template is missing, unreadable or empty:
 * the block is guidance, never a dispatch precondition. An empty template is no block:
 * there is nothing to state.
 */
export function resolveStyleBlock(root: string, prose: ProseConfig | false, role: string): string | undefined {
	let text: string;
	try {
		text = readFileSync(path.join(root, "templates", "style.md"), "utf8");
	} catch {
		return undefined;
	}
	const body = text.replace(/\r\n/g, "\n").replace(/\s+$/, "");
	if (body.trim() === "") return undefined;
	const words = prose === false ? undefined : prose.reportWords[role];
	const budget = typeof words === "number"
		? `\n\nYour report has a budget of ${words} words. Code blocks do not count.`
		: "";
	return body + budget;
}

// ---- child context (ticket #285): the explicit, recorded preamble ------------
//
// A child inherits nothing from the operator's global pi context: the project rules
// ride the brief (the AGENTS.md of the directory the child runs in), and an operator
// preamble (`children.preamble`) rides ahead of the role brief. Both texts are hashed,
// so the dispatch entry can say exactly which text its child read.

/** The texts a child reads around its role brief. Each hash pins its text exactly. */
export interface ChildContext {
	/** The preamble file's text (`children.preamble`); absent when the key is unset. */
	preamble?: string;
	/** sha256 (hex) of `preamble`; absent exactly when `preamble` is absent. */
	preambleSha?: string;
	/** The text of `<cwd>/AGENTS.md`; absent when the file is missing or unreadable. */
	agents?: string;
	/** sha256 (hex) of `agents`; absent exactly when `agents` is absent. */
	agentsSha?: string;
}

export type ChildContextResolution = { ok: true; context: ChildContext } | { ok: false; error: string };

/** Path keys resolve like notes_dir/reports_dir (spec §6): absolute passes through, `~/`
 * expands to the home directory, relative resolves against baseDir (the repo root). */
function resolvePreamblePath(p: string, baseDir: string): string {
	if (path.isAbsolute(p)) return p;
	if (p.startsWith("~/")) return path.join(os.homedir(), p.slice(2));
	return path.resolve(baseDir, p);
}

/** The outcome of reading the configured preamble: the text with its hash (ok), or the
 * named ERROR of an unreadable set path. An unset key reads as ok with no text, and
 * touches no file. Discriminated on `ok`: a caller narrows once and never inspects the
 * other side's fields. */
type PreambleRead =
	| { ok: true; text?: string; sha?: string }
	| { ok: false; error: string };

/** Read the configured preamble, if any. The error line is the dispatch refusal's one
 * contract sentence; the gate probe and resolveChildContext share it, so the two never drift. */
function readPreamble(preamblePath: string | undefined, baseDir: string): PreambleRead {
	if (preamblePath === undefined || preamblePath === "") return { ok: true };
	const p = resolvePreamblePath(preamblePath, baseDir);
	try {
		const text = readFileSync(p, "utf8");
		return { ok: true, text, sha: sha256(text) };
	} catch (e) {
		return { ok: false, error: `children.preamble cannot be read: ${p} (${e instanceof Error ? e.message : String(e)}). No child is dispatched — fix the path or unset children.preamble.` };
	}
}

/**
 * The dispatch gate's probe (ticket #306): reads ONLY the configured children.preamble.
 * Unset — the common case — it touches no file at all. The gate gates the preamble; the
 * directory's AGENTS.md belongs to the brief wrap at spawn, where resolveChildContext reads
 * it. A set path that cannot be read returns the same named error resolveChildContext
 * returns, byte for byte: the refusal-before-side-effects contract of #285 is unchanged.
 */
export function probePreamble(preamblePath: string | undefined, baseDir: string): { ok: true } | { ok: false; error: string } {
	const pre = readPreamble(preamblePath, baseDir);
	return pre.ok ? { ok: true } : { ok: false, error: pre.error };
}

/**
 * Resolve what a child reads around its role brief. `preamblePath` is the configured
 * `children.preamble` value — absolute, `~/`, or relative to `baseDir` (the repo root). A set
 * path that cannot be read is an ERROR result naming the path: the dispatch refuses, the
 * child does not start. `agents` is `<cwd>/AGENTS.md` — the directory the child runs in —
 * read from there when it exists; missing or unreadable is absence, never an error (the
 * project rules are guidance, like the style block: a repo without one dispatches fine).
 */
export function resolveChildContext(cwd: string, preamblePath: string | undefined, baseDir: string): ChildContextResolution {
	const pre = readPreamble(preamblePath, baseDir);
	if (!pre.ok) return { ok: false, error: pre.error };
	let agents: string | undefined;
	let agentsSha: string | undefined;
	try {
		agents = readFileSync(path.join(cwd, "AGENTS.md"), "utf8");
		agentsSha = sha256(agents);
	} catch {
		/* missing or unreadable: the child runs without project rules */
	}
	return { ok: true, context: { preamble: pre.text, preambleSha: pre.sha, agents, agentsSha } };
}

/**
 * Wrap a role brief with the child context: the preamble first (verbatim), then the
 * project rules (the directory's AGENTS.md), a rule line, then the role brief itself.
 * An empty context returns the brief untouched — nothing to add, nothing added.
 */
export function applyChildContext(brief: string, cwd: string, context: ChildContext): string {
	const parts: string[] = [];
	if (context.preamble !== undefined) {
		parts.push(`## Operator preamble (children.preamble)\n${context.preamble}`);
	}
	if (context.agents !== undefined) {
		parts.push(`## Project rules — the AGENTS.md of the directory you run in (${path.join(cwd, "AGENTS.md")})\nFollow these rules; they override the brief below where they differ.\n\n${context.agents}`);
	}
	if (parts.length === 0) return brief;
	return `${parts.join("\n\n")}\n\n---\n\n${brief}`;
}

/** Lowercase [a-z0-9] runs, up to 3, joined with '-', capped at 24 chars. Deterministic. */
export function branchSlug(title: string): string {
	const words = title.toLowerCase().split(/[^a-z0-9]+/).filter(Boolean).slice(0, 3);
	const slug = words.join("-").slice(0, 24).replace(/-+$/, "");
	return slug || "work";
}

/** Issue worktree for a ticket: <worktreeDir>/issue-<ticket>; legacy sibling <repo>-<ticket> when no dir is configured. */
export function worktreePath(repoRoot: string, ticket: number, worktreeDir?: string): string {
	if (worktreeDir) return path.join(worktreeDir, `issue-${ticket}`);
	return path.join(path.dirname(repoRoot), `${path.basename(repoRoot)}-${ticket}`);
}

/**
 * The gate's heavy checks use ports portBase+portStep .. portBase+slots*portStep
 * (one per slot, slot numbers 1..slots). Implementers get slices strictly above that:
 * slice idx (0-based) = [portBase + slots*step + 1 + idx*step, ... + step].
 */
export function portRange(heavy: Pick<HeavyConfig, "portBase" | "portStep" | "slots">, idx: number): [number, number] {
	const start = heavy.portBase + heavy.slots * heavy.portStep + 1 + idx * heavy.portStep;
	return [start, start + heavy.portStep - 1];
}

export interface ImplementerBriefInput {
	ticket: number;
	title: string;
	worktree: string;
	branch: string;
	/** Dependency branch to base on (otherwise the remote base branch). */
	stackOn?: string;
	notes: string;
	fastCheck: string;
	/** Absolute path of scripts/heavy.sh. */
	heavy: string;
	remote: string;
	baseBranch: string;
	portRange: [number, number];
	/** True when re-dispatching into a worktree that already holds partial work. */
	resumed?: boolean;
	/** Latest comment on the ticket (verbatim) — reviewer findings and requirement changes ride here. */
	reviewNote?: string;
	/** The stored review report of this ticket when its verdict is outstanding (#172). */
	outstandingReview?: OutstandingReview;
	/** Repo path of the design direction file, when it exists on the base (spec 2026-12-09 §4.4). */
	designDirection?: string;
	/** The resolved ledger path (repo-relative) when `docs.prd` is set AND the ledger exists
	 * on the base (ticket #193): the brief then carries the tick-before-final-commit rule.
	 * Omitted when the feature is dormant or the base has no ledger (the phase-0 state). */
	ledger?: string;
	/** The resolved decisions-journal path (repo-relative, ticket #274): the brief names it
	 * wherever it names the journal. Omitted when the path cannot resolve (the brief then
	 * names the default — the writer answers a misconfigured path with its own named rc 2). */
	decisions?: string;
	/** The resolved plain-language style block (plain-language spec §5, #207); omitted only when the template is absent (#417: guidance rides every brief). */
	style?: string;
}

/** The review-mission state of a stored review report (#172): an outstanding non-APPROVE
 * verdict IS the mission of the re-dispatched implementer. */
export interface OutstandingReview {
	/** The last `VERDICT:` line's value (e.g. `CHANGES REQUIRED`); null when the report carries
	 * no parsable verdict (still running / crashed / truncated) — the review is outstanding either way. */
	verdict: string | null;
	/** Path of the stored review report — the child must read its findings from here. */
	path: string;
	/** Further stored reports with outstanding findings (more than one stage asked for changes). */
	also?: string[];
	/** Set when the outstanding findings come from review STAGES (their names), not the code review. */
	stages?: string[];
}

/**
 * The verdict a stored review report carries: the LAST parsable `VERDICT:` line wins (a real
 * report may append a usage footer after the verdict, and body quotes never decide), matched
 * against the reviewer's contract vocabulary exactly (`APPROVE` / `CHANGES` / `CHANGES REQUIRED`).
 * Null when no parsable verdict exists — an unparsable report leaves the review outstanding.
 */
export function parseReviewVerdict(report: string): string | null {
	let found: string | null = null;
	for (const line of report.split("\n")) {
		const m = /^VERDICT:\s*(APPROVE|CHANGES(?:\s+REQUIRED)?)\b/i.exec(line.trim());
		if (m) found = m[1].replace(/\s+/g, " ").toUpperCase();
	}
	return found;
}

export function assembleImplementerBrief(i: ImplementerBriefInput): string {
	const base = i.stackOn ? `${i.remote}/${i.stackOn}` : `${i.remote}/${i.baseBranch}`;
	// The decisions journal the child writes (ticket #274): the resolved docs.decisions path
	// when given, else the default — the child never learns WHICH config produced the name.
	const journal = i.decisions ?? DECISIONS_DEFAULT;
	const resume = i.resumed
		? `
## Resume: there is work in progress in this worktree
A previous run was interrupted. Before anything else: \`git status && git log --oneline -5\` to see what
exists, re-read the ticket (it may have changed), and either finish or discard invalidated work
(decision to ${journal}). Do not blindly redo committed work.
`
		: "";
	const review = i.reviewNote
		? `
## Latest ticket comment (READ IT — review findings and requirement changes are posted here)
${i.reviewNote}
`
		: "";
	// Review mission (#172): an outstanding non-APPROVE verdict IS the mission — the child must
	// implement the findings, never spend the round re-verifying prior work.
	const rv = i.outstandingReview;
	const verdictLine = rv
		? rv.verdict === null
			? `No parsable review verdict found in ${rv.path} — the review of this ticket is OUTSTANDING.`
			: rv.stages
				? `Stage verdict: ${rv.verdict} — the review stage(s) ${rv.stages.join(", ")} asked for changes; the findings are in ${[rv.path, ...(rv.also ?? [])].join(" and ")}.`
				: `Review verdict: ${rv.verdict} — the reviewer's findings are in ${rv.path}.`
		: "";
	const reviewMission = rv && rv.verdict !== "APPROVE"
		? `
## Review round — the outstanding review IS the mission
${verdictLine}
That review is YOUR mission this round: implement every MUST FIX and SHOULD FIX finding from it
on top of the existing work. An old STATUS: DONE report never outranks an outstanding review.
Do NOT spend the round re-validating prior work — a fix round that only re-verifies is a FAILED
round, and verify-only reports are disallowed as fix-round outcomes. Cite each finding you
address (finding + its commit) in a "## Findings addressed" section of your final report.
`
		: "";
	// The ledger tick instruction (#193): the ledger on the base makes the implementer a
	// writer of one row — tick it before the final commit, rc 1 is a normal outcome.
	const ledgerBlock = i.ledger
		? `
## Spec ledger — tick your rows before the final commit
The spec ledger lives at \`${i.ledger}\` (it exists on the base). Before your final commit run
\`scripts/ledger.sh tick ${i.ticket}\` in this worktree: it flips \`[ ]\` to \`[x]\` on the
ledger rows carrying \` — #${i.ticket}\` — and nothing else in the ledger changes. Commit the
changed ledger row together with your work. rc 1 ("nothing to tick") is a NORMAL outcome for
a ticket with no ledger row — report it and continue.
`
		: "";
	const styleBlock = i.style ? `${i.style}\n\n` : "";
	return `Implement ticket #${i.ticket}: ${i.title}
${review}${reviewMission}${ledgerBlock}
## Grounds you were given (from the orchestrator — authoritative)
- Worktree: ${i.worktree}   (branch ${i.branch}, based on ${base})
- Notes file (outside git, do NOT commit): ${i.notes}
${i.designDirection ? `- Design: ${designDirectionLine(i.designDirection)}\n` : ""}  Line 1: plain title, NO leading "#", e.g. "feat(scope): what changed (#${i.ticket})". Then a blank line,
  ## Summary, "Closes #${i.ticket}", ## Decisions (if any), ## Test evidence (exact commands + pass counts).
- Ports for any server you start: ${i.portRange[0]}..${i.portRange[1]} (the gate's range is yours to never touch)
- Fast check: ${i.fastCheck}
- Heavy-job queue: ${i.heavy}

${resume}
## Ground rules
- Work ONLY inside your worktree. Your shell cwd resets between commands: use absolute paths or prefix
  every command with \`cd ${i.worktree} &&\`.
- Read the project's AGENTS.md first and follow it; it overrides this brief where they differ.
- Never read, print or copy .env files, credential files, keys or tokens. Never write secrets or personal
  identifiers (real user names, account numbers, emails, private hostnames) into code, tests, docs, commits
  or notes. Use role words and placeholders.
- Never push to the base branch, never force-push a branch you did not create, never open, approve or
  merge a PR. The orchestrator owns PRs and merges.
- Never run anything that spends money, sends real orders or messages, deletes real data, or changes a
  production system. Fakes, fixtures and test environments only.

## Steps
1. \`cd ${i.worktree} && git status && git log --oneline -3\`: confirm you are on ${i.branch} based on ${base}.
2. Read the ticket AND its latest comments (\`gh issue view ${i.ticket}\`; the newest comment carries review findings) and the spec sections it cites, plus the code it touches.
3. TESTS FIRST. Turn every acceptance criterion into at least one named test whose name states the
   behaviour; add the edge cases that matter (empty input, boundaries, duplicates, out-of-order input,
   failure of each dependency). Replace external services with fakes. No network in unit tests. Run them
   and confirm they FAIL for the right reason. Commit: "test: what (Refs #${i.ticket})".
4. Implement the smallest change that meets the criteria. Commit at every green step: small Conventional
   Commits (feat/fix/refactor/chore/docs), each ending "Refs #${i.ticket}".
5. Where the spec is silent: choose the simplest option that fits. Append one entry to
   ${journal} through \`scripts/decision.sh add --ticket <n> "<text>"\` (date, decision,
   reason, alternatives), and continue. Never use the edit or write tool on ${journal};
   amend by appending an entry that starts \`Supersedes <date> #<n>:\`. Stop and report only for
   the project's stop conditions.
6. Self-review \`git diff ${base}...HEAD\` against the acceptance criteria and AGENTS.md: every criterion
   tested, no dead or commented-out code, no debug output, no secrets.
7. Run ONLY the tests for what you touched plus the fast check ("${i.fastCheck}"). Both green.
   Do NOT run the full suite, coverage gate, e2e or long builds — the batch gate does that once for all
   ready branches. If one heavy run is truly unavoidable, run it through: ${i.heavy} <command>
   (never a raw \`timeout\` wrapper).
8. Push the branch: \`git push -u ${i.remote} ${i.branch}\`.
9. Write the notes file at: ${i.notes} (format above).

${styleBlock}## Final report (short, then the status line)
Branch and head commit; tests added (which criterion each covers); commands run with results; decisions
recorded; anything left open. End the report with EXACTLY one of:
STATUS: DONE
STATUS: BLOCKED — <one-line reason>
Add a "## Questions" section (may say "none") listing anything that needs the orchestrator or the user.
`;
}

export interface ReviewerBriefInput {
	branch: string;
	baseBranch: string;
	remote: string;
	worktree: string;
	ticket: number;
	fastCheck: string;
	/** Set when the diff touches money, orders, auth, secrets, deletion, migrations — enables the deeper checklist. */
	safetyNote?: string;
	/** The resolved plain-language style block (plain-language spec §5, #207); omitted only when the template is absent (#417: guidance rides every brief). */
	style?: string;
}

export function assembleReviewerBrief(i: ReviewerBriefInput): string {
	const safety = i.safetyNote
		? `
## Deeper safety checklist — APPLIES (this change ${i.safetyNote})
- Every acting path has a guard, and a test proves the guard REFUSES (wrong mode/account/user, limit
  exceeded, missing confirmation).
- No path bypasses configured limits or the confirmation step, including retries, fallbacks, reconnects
  and error handlers.
- Failure is safe: on exception/timeout/partial response the system does nothing or rolls back — never
  acts twice (idempotency keys, duplicate detection).
- Outside inputs are validated before use; amounts, units, signs and rounding are explicit.
- Auditable logging without logging secrets; tests cover boundary values and refusal cases.
Any gap here is a MUST FIX.
`
		: "";
	const styleBlock = i.style ? `${i.style}\n\n` : "";
	return `Strictly review branch ${i.branch} (ticket #${i.ticket}) checked out at ${i.worktree}, against ${i.remote}/${i.baseBranch}.
Your review is INDEPENDENT of the implementer's self-review: assume nothing it says; check the diff.

## Steps
1. \`cd ${i.worktree} && git fetch -q && git diff ${i.remote}/${i.baseBranch}...HEAD --stat\`, then read EVERY
   changed file in full (not just hunks) and its callers.
2. Read the project's AGENTS.md, the ticket (\`gh issue view ${i.ticket}\`) and the spec sections it cites.
3. Check, in order:
   - CORRECTNESS against the spec and every acceptance criterion — name each criterion not met.
   - SAFETY AND DATA: secrets/personal identifiers anywhere; raw data never modified; destructive ops
     guarded; time zones explicit; errors not swallowed.
   - TESTS: each criterion has a test; tests check behaviour not internals; deterministic (no network,
     no wall clock, no sleeps, seeded randomness); the edge cases that matter are covered.
   - CLEAN CODE: small single-purpose functions, clear names, dependencies injected, no module state,
     complete types, no dead/commented-out code, no debug output.
   - SIMPLICITY: flag anything more complex than the ticket needs.
4. REPRODUCE, do not speculate: suspect a bug → write a throwaway test (obviously temporary name), run it,
   record the result, DELETE it. Finish with \`git status --porcelain\` EMPTY. Never commit.
5. Run the targeted tests of the changed modules and the fast check ("${i.fastCheck}"); report results.
   Do NOT run the full suite or e2e — the batch gate does that once for the whole train.
${safety}
${styleBlock}## Output
Exactly two lists:
- MUST FIX (blocks merge): file:line, problem, evidence (reproducing test output when you have one), fix.
- SHOULD FIX (does not block): file:line, suggestion.
End with EXACTLY one of:
VERDICT: APPROVE
VERDICT: CHANGES REQUIRED
`;
}

export interface VerifierBriefInput {
	task: string;
	worktree: string;
	/** The resolved plain-language style block (plain-language spec §5, #207); omitted only when the template is absent (#417: guidance rides every brief). */
	style?: string;
}

export function assembleVerifierBrief(i: VerifierBriefInput): string {
	const styleBlock = i.style ? `${i.style}\n\n` : "";
	return `You are a read-only auditor. Work at ${i.worktree}.

## Assignment
${i.task}

${styleBlock}## Rules
- READ-ONLY: never modify tracked or untracked files, never push, never change any system state.
- Spot-check real outputs against the ticket's expectation: data integrity, invariants, log plausibility,
  counts and ranges.
- Report anomalies WITH EVIDENCE (the exact command, the exact observed value, the expected value).
- End with EXACTLY one of:
STATUS: DONE
STATUS: BLOCKED — <one-line reason>
`;
}

// ---- scenario-writer ------------------------------------------------------

export interface ScenarioWriterBriefInput {
	ticket: number;
	title: string;
	/** The ticket body verbatim — its acceptance criteria and the spec sections it cite ride here. */
	body: string;
	/** Absolute path of the scenario store dir (outside the repository by design). */
	storeDir: string;
	/** Repo root the child runs at; cited spec paths resolve against it. */
	repoRoot: string;
	/** The resolved plain-language style block (plain-language spec §5, #207); omitted only when the template is absent (#417: guidance rides every brief). */
	style?: string;
}

export function assembleScenarioWriterBrief(i: ScenarioWriterBriefInput): string {
	const styleBlock = i.style ? `${i.style}\n\n` : "";
	return `Work at ${i.repoRoot}. You are writing the HOLDOUT SCENARIOS for ticket #${i.ticket} — the
end-to-end user scenarios it will later be judged against, before any implementation exists.

## Ticket
# ${i.ticket}: ${i.title}

${i.body}

## Grounds
- Scenario store (you write ONLY inside it): ${i.storeDir}
- Read the spec sections the ticket cites (relative to ${i.repoRoot}) in full before writing.

## Rules (non-negotiable)
- Write only inside the store. Never create, modify or delete anything outside ${i.storeDir} —
  no repo files, no worktree, no git mutations, no issues, no labels, no comments, no pushes.
- Never read the code: a scenario written from the implementation is contaminated — the store is
  the one thing the judged agents can be surprised by. Your inputs are the ticket, the spec
  sections it cites, and the existing scenario files in the store (id uniqueness, new vs changed).
- IF the store lies inside the repository (any part of ${i.storeDir} under ${i.repoRoot}): STOP,
  write nothing, and end with STATUS: BLOCKED — store lies inside the repository.
- One scenario per falsifiable behaviour the ticket promises. id: t${i.ticket}-<slug>
  (convention t<ticket>-<slug>; unique in the store). required: true for the ticket's CORE
  behaviour — its acceptance criteria; scored (required: false) for supporting behaviours.
  One Markdown file per scenario: frontmatter id/title/spec/tags/required, then the four body
  sections (User and goal / Preconditions and fixtures / Steps / Satisfied when in the USER's
  terms — observable behaviour, not internals). Created scenarios are new; modified ones changed.

${styleBlock}## Report
End your report with the scenario list — TITLES ONLY, one line per scenario; this list lands on
the issue and is what the human reviews in dark mode (the bodies stay in the store, never in the
report or the issue):

<id> — <title> (required|scored, new|changed)

Then, as the FINAL line of the report, EXACTLY one of:
STATUS: DONE
STATUS: BLOCKED — <one-line reason>
`;
}

/** One scenario line of the writer's report contract: `<id> — <title> (<kind>, <state>)`. */
export interface ScenarioLine {
	id: string;
	title: string;
	kind: "required" | "scored";
	state: "new" | "changed";
}

/**
 * Parse the scenario lines out of a writer report. The id must carry the ticket-number prefix
 * (`t<n>-`), the separator is an em dash, and the trailing `(<kind>, <state>)` flags the line;
 * anything after those flags (scenario body text) is discarded — the issue must get titles only.
 * Malformed lines are ignored; duplicate ids keep the first occurrence.
 */
export function parseScenarioLines(report: string): ScenarioLine[] {
	const line = /^(t\d+-[a-z0-9][a-z0-9-]*)\s+—\s+(.+?)\s*\((required|scored),\s*(new|changed)\)/;
	const seen = new Set<string>();
	const out: ScenarioLine[] = [];
	for (const raw of report.split("\n")) {
		const m = line.exec(raw.trim());
		if (!m) continue;
		const [, id, title, kind, state] = m;
		if (seen.has(id)) continue;
		seen.add(id);
		out.push({ id, title, kind: kind as ScenarioLine["kind"], state: state as ScenarioLine["state"] });
	}
	return out;
}

/**
 * Keep only the scenario lines belonging to `ticket` (id prefix `t<ticket>-`; the hyphen in
 * the prefix keeps e.g. `t7-` from matching `t71-`). A writer that reports a foreign id
 * cannot thereby pollute the ticket's dark-mode review list.
 */
export function scenarioLinesForTicket(ticket: number, lines: ScenarioLine[]): ScenarioLine[] {
	const prefix = `t${ticket}-`;
	return lines.filter((l) => l.id.startsWith(prefix));
}

/** The comment posted on the ticket: titles only (id, title, required, new/changed) — never the bodies. Foreign ids are dropped. */
export function buildScenarioComment(ticket: number, lines: ScenarioLine[]): string {
	const rows = scenarioLinesForTicket(ticket, lines).map((l) => `- ${l.id} \u2014 ${l.title} (${l.kind}, ${l.state})`).join("\n");
	return `Scenarios for ticket #${ticket} (titles only \u2014 this list is what is reviewed in dark mode; the bodies live in the scenario store):\n\n${rows}`;
}

// ---- analyst --------------------------------------------------------------
/** The two passes of a first analyst round (ticket #435): the foundation pass writes the
 * skeleton (no bodies); the tickets pass appends the bodies under the existing headings. */
export type AnalystPass = "foundation" | "tickets";

export interface AnalystBriefInput {
	/** The exact `multipi:vars` line every ticket must carry (config-variables spec §4.2). */
	stamp?: string;
	/** Absolute path of the spec to decompose (spec mode). */
	spec?: string;
	/** Operator feedback to turn into tickets (steering mode). */
	focus?: string;
	repoRoot: string;
	planPath: string;
	/** `owner/name` to pin on every gh call (gh defaults to the PARENT tracker in forks). */
	repoSlug?: string;
	/** `plan.design_direction` (a repo path): the plan must decide the look (spec 2026-12-09 §4.4). */
	designDirection?: string;
	/** The ledger slice (spec-ledger §4, ticket #191): the resolved `docs.ledger` path and the
	 * DETECTED slice mode ("first" — no ledger on the base: the plan carries a `## Ledger`
	 * section; "next" — the ledger is on the base: the plan takes the next gap rows and
	 * carries no section). The increment is UNCAPPED (ticket #440): the ticket count is the
	 * analyst's judgment under the quality rules, never a ceiling. ABSENT — no
	 * ledger sentence, no slice rule, no format block: a focus dispatch (unchanged, spec §4),
	 * `docs.prd` unset, or docs paths that do not resolve — the call site omits the whole
	 * ledger material then; the plan lint and the gate's ledger check own the fail-and-name
	 * surfaces (spec §1), and the brief never leaks a placeholder. */
	ledger?: { path: string; mode: "first" | "next" };
	/** A later round of the plan loop: what the previous plan owes (spec §4.3). */
	round?: PlanRoundMission;
	/** The wording-fix mission (ticket #416): the plan passed the structural lint; the
	 * prose findings are the WHOLE mission — adjust the named units only, keep everything
	 * else byte-stable. Wins over `round` when both are set. */
	wordingFix?: { round: number; maxRounds: number; findings: string[] };
	/** The pass of a two-pass round (ticket #435): "foundation" writes the skeleton (the
	 * ledger gap, the design direction, the out-of-scope list, the ticket titles — no
	 * bodies); "tickets" appends the bodies under the existing headings. Absent: the
	 * whole-plan brief (a first plan, a fix round, a wording fix). A pass never carries a
	 * round mission: passes belong to the FIRST round only. */
	pass?: AnalystPass;
	/** The resolved plain-language style block (plain-language spec §5, #207); omitted only when the template is absent (#417: guidance rides every brief). */
	style?: string;
}

/** The mission of a re-dispatched analyst: fix the previous plan, keep what was accepted. */
export interface PlanRoundMission {
	/** This round's number and the limit (`plan.max_rounds`; 0 = the cap is disabled, rendered `(no cap)`, ticket #410). */
	round: number;
	maxRounds: number;
	/** The lint errors of the previous plan. */
	lint: string[];
	/** Stored review reports with outstanding findings. */
	reports: string[];
	/** The prose findings of the previous plan (ticket #416): wording debt that never
	 * invalidates a round on its own. They ride a FULL round brief so one rewrite can
	 * clear everything at once; the lint re-judges them after the round. */
	prose?: string[];
}

export function assembleAnalystBrief(i: AnalystBriefInput): string {
	const styleBlock = i.style ? `${i.style}\n\n` : "";
	const assignment = i.spec
		? `Turn the spec at \`${i.spec}\` (relative to ${i.repoRoot}) into a complete implementation ticket plan.`
		: `Turn the following operator feedback into 1–3 implementation tickets (1 for a bug report, up to 3 if the feedback implies distinct work):\n\n"""\n${i.focus}\n"""`;
	const coverage = i.spec && !i.ledger
		? `
## Coverage
- <EVERY \`##\` and \`###\` heading of the spec: the heading text without the \`#\` marks> → <ticket title>[, <ticket title>…]
- <a heading no ticket covers> → out of scope: <reason>
(one line per heading; every ticket must appear in at least one line)
`
		: "";
	// The ledger material (spec-ledger §4, ticket #191): the slice rule of the DETECTED mode
	// ONLY — the other rule's text never appears — plus the `Ledger:` grammar every non-focus
	// brief carries. Rendered in place of the coverage block: the coverage rule moved to the
	// ledger when docs.prd is set.
	const ledgerBlock = i.ledger
		? `
## The ledger — this slice's rules
The spec ledger lives at \`${i.ledger.path}\`. One line per requirement; the state is on the line.
${i.ledger.mode === "first"
				? `This is the FIRST slice — the base has no ledger yet. The plan carries a \`## Ledger\` section: the FULL gap. One entry per PRD heading, in PRD order, carrying the PRD's own heading text (the \`##\`/\`###\` marker as in the PRD; markers and backticks are tolerated). Each entry carries its requirement rows as \`- [ ] <requirement>\` lines. An excluded heading instead appears as \`<heading> → out of scope: <reason>\` and carries no rows. The tickets cover only the FIRST slice: the ones with no unmet dependency first.`
				: `This is a LATER slice — the ledger is already on the base. Take the NEXT gap rows (\`- [ ]\` without a ticket number). The plan carries NO \`## Ledger\` section — the seed already wrote it.`}
Every ticket names the rows it covers with \`Ledger:\` lines: one \`Ledger:\` line per named row;
the value is the row's requirement text VERBATIM — the exact string after the \`- [ ] \` checkbox
prefix, trimmed; no checkbox in the value and no \` — #<n>\` suffix; several rows are several
repeated \`Ledger:\` lines; \`Ledger: none\` is the single exception form, for a ticket with no PRD
requirement. Every named row must be a gap row ${i.ledger.mode === "first" ? "of the plan's own `## Ledger` section" : "of the base ledger"}.
`
		: "";
	const design = i.designDirection
		? `
## Design direction
<The look of the product, decided by YOU now, once: the look in a few lines; the design tokens
(named colours, type sizes, spacing); what a reference screen must show. Where the spec gives
guidance or specifics (a palette, a brand, a reference), follow it and cite the spec line; for
the rest, choose and give a one-line reason. Ask no one.>

Design rules (linted): if ANY ticket is \`Visual: yes\`, the FIRST ticket of the plan is titled
"Design foundation …" and its acceptance criteria commit (1) this direction text, verbatim, to
\`${i.designDirection}\`; (2) ONE token file that holds every colour, type size and spacing
value; (3) a reference page that shows the tokens in use; (4) a project check that fails on a
literal colour value outside the token file, added to the project's checks. Every other
\`Visual: yes\` ticket depends on that ticket, directly or through its dependencies.
`
		: "";
	const r = i.round;
	const w = i.wordingFix;
	const roundBlock = w
		? `
## Wording fix (round ${planRoundCounter(w.round, w.maxRounds)}) — the plan passed the structural lint
Your plan is at \`${i.planPath}\`. Its STRUCTURE is accepted: the ticket set, the sections and
the content stay. The prose lint flags these units:
${w.findings.map((f) => `- ${f}`).join("\n")}
Adjust the WORDING of the named units only. Keep the structure, the ticket set and every
other line byte-for-byte: add no ticket, drop no ticket, retitle none, touch no section the
findings do not name. Edit the named units IN PLACE with the \`edit\` tool — never re-emit
the whole file; a NEW section appends via bash heredoc. When you rewrite plan text in bash,
never blind-append to the existing file — it duplicates content: rebuild the file instead,
the first section overwriting (\`>\`) and the remainder appending (\`>>\`). Verify each write landed.
`
		: r
			? `
## Plan round ${planRoundCounter(r.round, r.maxRounds)} — the previous plan IS the starting point
Your previous plan is at \`${i.planPath}\`. It was not accepted. Fix exactly what is listed here.
Edit the named units IN PLACE with the \`edit\` tool — never re-emit the whole file; a NEW
section appends via bash heredoc. When you rewrite plan text in bash, never blind-append to
the existing file — it duplicates content: rebuild the file instead, the first section
overwriting (\`>\`) and the remainder appending (\`>>\`). Verify each write landed.
${r.lint.length > 0 ? `\nLint errors (the machine):\n${r.lint.map((e) => `- ${e}`).join("\n")}\n` : ""}${r.reports.length > 0 ? `\nReview findings — read each report and act on every finding:\n${r.reports.map((p) => `- ${p}`).join("\n")}\n` : ""}${r.prose && r.prose.length > 0 ? `\nProse findings (wording — fix them in passing; a prose finding never invalidates the round on its own):\n${r.prose.map((p) => `- ${p}`).join("\n")}\n` : ""}
Keep the text of every OTHER ticket byte-for-byte: an unchanged ticket keeps its acceptance,
a changed one is reviewed again. Change a ticket only where a finding or a lint error needs it.
`
			: `
`;
	// The blocks every analyst brief shares (the whole-plan brief and the two passes alike):
	// the research steps, the bounded report sentence, the per-ticket tail lines, the lint
	// paragraph, the stamp trailer and the rules. Extracted so the pass briefs and the
	// whole-plan brief can never drift apart on the shared surface.
	const beforePlanning = `Before planning:
1. Read the project's AGENTS.md and the material above in full.
2. Skim the existing code enough to use its real vocabulary (module names, APIs, test layout).
3. List the open tickets (\`gh ${i.repoSlug ? "-R "+i.repoSlug+" " : ""}issue list --state open --json number,title\`) and treat their scope
   as ALREADY CLAIMED — do not re-propose it; you may propose tickets that depend on them.
   Never create, edit or label issues from here; only read.`;
	const reportBound = `Your report is a SHORT summary only — what you wrote and where, any
deviations, any open questions. Never paste the plan text into it.`;
	const ledgerFieldLine = i.ledger ? `Ledger: <the requirement text of one ledger row this ticket covers — one line per row; "none" when the ticket has no PRD requirement>\n` : "";
	const stampFieldLine = i.stamp ? `${i.stamp}\n` : "";
	const lintParagraph = `A machine lints this plan before anyone reads it: a ticket with no criterion, no Size or no
Visual line, a duplicate title, a title that holds \`,\` or \`;\` (they separate titles in
\`${i.ledger ? "Depends on" : "Depends on and Coverage"}\`), a \`Depends on\` that names no EARLIER ticket title (verbatim)
nor an open ticket \`#<n>\`, a missing section${i.ledger
	? i.ledger.mode === "first"
		? ", a PRD heading the \`## Ledger\` section omits, a \`Ledger:\` line that names no gap row of the plan's \`## Ledger\` section"
		: ", a \`Ledger:\` line that names no gap row of the base ledger"
	: i.spec ? ", a spec heading the coverage omits, a ticket no coverage line names" : ""} — each
sends the plan back to you. Then a reviewer scores every ticket alone, then the whole plan.`;
	const stampTrailer = i.stamp ? `\nEVERY ticket ends with this exact line, unchanged (the loop reads it; the lint fails a ticket without it):\n${i.stamp}\n` : "";
	const rules = `${styleBlock}Rules:
- Falsifiable acceptance criteria only — "improve"/"clean up"/"robust" are not criteria.
- Each ticket delivers ONE capability. It ends in a demonstrable state: a person can see or use
  it, or a committed test proves the capability works end-to-end. It is not a scaffold pass.
- Minimal-complete set for the Definition of Done: typical 4–12 tickets for a spec, 1–3 for
  feedback. Smaller is better if it is still complete.
- No ticket may depend on an out-of-scope item or on another team's work.
- READ-ONLY: no git mutations, no issues, no labels, no pushes. Bash is for inspection and
  \`gh issue list/view\` only. Never read or print secrets.
- End with EXACTLY one of:
STATUS: DONE
STATUS: BLOCKED — <one-line reason>
`;

	// ---- the two-pass round (ticket #435): the skeleton first, the bodies second --------
	if (i.pass === "foundation") {
		return `Work at ${i.repoRoot}.

## Assignment
${assignment}

## The two-pass round — this is the FOUNDATION pass
The plan is authored in two bounded passes. THIS pass writes the skeleton only:
${i.ledger ? "- the FULL ledger gap — the \`## Ledger\` section, per the slice rule below;\n" : ""}${i.designDirection ? "- the design direction — below;\n" : ""}- the out-of-scope list;
- every ticket TITLE, in dependency order, as a bare \`## Ticket: <title>\` heading.

NO ticket bodies in this pass: no Why, no acceptance criteria, no fields under a heading —
the TICKETS pass appends the bodies to this same file afterwards. A title you leave out is
a ticket the plan never gets.

${beforePlanning}

## Deliverable
Write the skeleton to \`${i.planPath}\` (outside git — never commit it) and author it INCREMENTALLY:
the file may hold a partial skeleton from an earlier attempt — start it with \`>\` (truncate),
then build it section by section with successive appends (\`>>\`): the opening sections first,
then the ticket headings, out of scope last. Never one giant heredoc; verify each append landed
with \`tail\`/\`wc -c\`. ${reportBound}

## Out of scope
- <spec/feedback item deliberately not ticketed, and why>
${coverage}${ledgerBlock}${design}
A machine lints the finished plan after the TICKETS pass appends the bodies. Your skeleton's
job is the outline: every heading, in dependency order, nothing under it yet.

${rules}`;
	}
	if (i.pass === "tickets") {
		return `Work at ${i.repoRoot}.

## Assignment
${assignment}

## The two-pass round — this is the TICKETS pass
The FOUNDATION pass already ran: the skeleton is on disk at \`${i.planPath}\` — the out-of-scope
list and every ticket TITLE as a bare \`## Ticket: <title>\` heading, in dependency order (plus
the sections the material below asks for). THIS pass adds the ticket BODIES: insert each body
under its existing heading — edit in place with bash (sed/python), or rebuild the file (the
first section \`>\`, the remainder \`>>\`); never blind-append a body past the file's end —
one ticket at a time, in outline order.

Do NOT rewrite the foundation: the sections already on disk stay byte-for-byte, except where
a finding or a lint error names them. Add no ticket, drop no ticket, retitle none.

${beforePlanning}

## Deliverable
Add each ticket's body under its heading in \`${i.planPath}\` (outside git — never commit it),
incrementally: one ticket at a time; verify each landed with \`tail\`/\`wc -c\` before the next.
Never one giant heredoc. ${reportBound} Exact body format, tickets in dependency order:

## Ticket: <imperative title, <= 10 words, no \`,\` and no \`;\`>
Why: <one or two sentences, anchored in the spec/feedback>
Acceptance criteria:
- [ ] <falsifiable: a test or a command proves it>
Depends on: <earlier ticket title in this plan, an open ticket #<n>, or "none">
Size: S|M   (S = one focused implementer pass)
Visual: yes|no   (yes = the ticket changes what a user sees)
${ledgerFieldLine}${stampFieldLine}${ledgerBlock}
${lintParagraph}
${stampTrailer}
${rules}`;
	}

	return `Work at ${i.repoRoot}.

## Assignment
${assignment}
${roundBlock}
${beforePlanning}

## Deliverable
Write the plan to \`${i.planPath}\` (outside git — never commit it) and author it INCREMENTALLY:
build the file section by section with successive bash appends (the opening sections first,
then each ticket, out of scope last). Never one giant heredoc; verify each append landed with
\`tail\`/\`wc -c\`. ${reportBound} Exact format, tickets in
dependency order:

## Ticket: <imperative title, <= 10 words, no \`,\` and no \`;\`>
Why: <one or two sentences, anchored in the spec/feedback>
Acceptance criteria:
- [ ] <falsifiable: a test or a command proves it>
Depends on: <earlier ticket title in this plan, an open ticket #<n>, or "none">
Size: S|M   (S = one focused implementer pass)
Visual: yes|no   (yes = the ticket changes what a user sees)
${ledgerFieldLine}${stampFieldLine}
After the tickets:

## Out of scope
- <spec/feedback item deliberately not ticketed, and why>
${coverage}${ledgerBlock}${design}
${lintParagraph}
${stampTrailer}
${rules}`;
}

// ---- generic role (project roles; spec 2026-12-09 §1.4) --------------------

/** The terminal-line contract of a role, stated verbatim in its brief. */
export function contractText(contract: "status" | "verdict" | "score", rubric: readonly string[] = []): string {
	if (contract === "verdict") {
		return `End with EXACTLY one of these as the LAST line:
VERDICT: APPROVE
VERDICT: CHANGES REQUIRED`;
	}
	if (contract === "score") {
		const items = rubric.length > 0 ? rubric.map((r) => `"${r}":<0..1>`).join(",") : `"<item>":<0..1>`;
		return `End with EXACTLY ONE JSON line as the LAST line (one line, no code fence):
{"scores":{${items}},"findings":[{"where":"<file or screen and element>","problem":"<what is wrong>","fix":"<what to change>"}]}
Each score is a number from 0 to 1. You report the scores; the tool decides the result. An
item you leave out counts as 0. Every finding names the place, the problem and the fix in
words — the reader may not be able to see an image.`;
	}
	return `End with EXACTLY one of these as the LAST line:
STATUS: DONE
STATUS: BLOCKED — <one-line reason>`;
}

export interface RoleBriefInput {
	role: string;
	contract: "status" | "verdict" | "score";
	/** The child's working directory (the repo root or the ticket's worktree). */
	cwd: string;
	baseBranch: string;
	ticket?: { number: number; title: string; body: string };
	branch?: string;
	task?: string;
	spec?: string;
	focus?: string;
	/** The stage's rubric (a `score` role scores exactly these items). */
	rubric?: readonly string[];
	/** Rubric items that only an image can prove — not scored in text mode. */
	needsImage?: readonly string[];
	/** The stage input directory and the files in it (spec §2.2). */
	stageOut?: string;
	stageFiles?: readonly string[];
	/** The role wants images but runs on a model that cannot see (spec §1.7). */
	textMode?: boolean;
	/** Repo path of the design direction file, when it exists on the base (spec §4.4). */
	designDirection?: string;
	/** The resolved plain-language style block (plain-language spec §5, #207); omitted only when the template is absent (#417: guidance rides every brief). */
	style?: string;
}

/** The design-direction rule every brief states once the file exists on the base (spec §4.4). */
export function designDirectionLine(p: string): string {
	return `Follow the design direction at \`${p}\`; take every colour, size and spacing value from the token file; write no literal value.`;
}

/**
 * The brief of a role with no dedicated assembler: the ticket, branch, base, working dir,
 * the task / spec / focus text, the stage inputs, and the role's terminal-line contract
 * stated verbatim. The role file's body stays the system prompt.
 */
export function assembleRoleBrief(i: RoleBriefInput): string {
	const out: string[] = [`You are the ${i.role} role of an autonomous dev loop. Work at ${i.cwd}.`, ""];
	if (i.ticket) {
		out.push(`## Ticket #${i.ticket.number}: ${i.ticket.title}`, i.ticket.body.trim() || "(no body)", "");
	}
	const grounds: string[] = [];
	if (i.branch) grounds.push(`- Branch: ${i.branch}`);
	grounds.push(`- Base branch: ${i.baseBranch}`);
	if (i.spec) grounds.push(`- Spec: ${i.spec}`);
	if (i.designDirection) grounds.push(`- Design: ${designDirectionLine(i.designDirection)}`);
	out.push("## Grounds", ...grounds, "");
	if (i.task) out.push("## Assignment", i.task, "");
	if (i.focus) out.push("## Focus", i.focus, "");
	if (i.stageOut) {
		out.push("## Stage inputs", `Directory: ${i.stageOut}`);
		const files = i.stageFiles ?? [];
		out.push(...(files.length > 0 ? files.map((f) => `- ${f}`) : ["(the directory is empty)"]), "");
	}
	const skipped = i.textMode ? (i.needsImage ?? []) : [];
	const rubric = (i.rubric ?? []).filter((r) => !skipped.includes(r));
	if (rubric.length > 0) out.push("## Rubric", ...rubric.map((r) => `- ${r}`), "");
	if (i.textMode) {
		out.push(
			"## Text mode",
			"You cannot see images. Judge from the source files and from the text files in the stage",
			"inputs. Do not score what you cannot check.",
			...(skipped.length > 0 ? [`These rubric items need an image and are NOT scored in this run: ${skipped.join(", ")}.`] : []),
			"",
		);
	}
	if (i.style) out.push(i.style, "");
	out.push("## Report", contractText(i.contract, rubric), "");
	return out.join("\n");
}
