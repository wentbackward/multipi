import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, readdirSync, statSync, writeFileSync, renameSync, unlinkSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { Type, type TSchema } from "typebox";
import { defineTool } from "@earendil-works/pi-coding-agent";
import type { AgentToolResult, AgentToolUpdateCallback, ToolDefinition } from "@earendil-works/pi-coding-agent";
import { allStages, loadConfig, planRoundCounter, proseRules, resolveDecisionsPath, resolveDocsPaths, resolvePaths, resolveState, repoSlugFromRemote, scenariosOn, type DevloopConfig, type Paths, type ProseConfig, type StageSpec } from "./config.ts";
import { decisionsCompact, journalEntries } from "./decision.ts";
import { changedLine, changedVar, scopeMismatch, sessionPaths } from "./sessionpaths.ts";
import { expand, expandAll, formatPairs, formatStamp, parseStamp, placeholders, resolveVars, specVar, varEnv, SPEC_VAR, type VarValues } from "./vars.ts";
import { dropPlanRecord, foundationComplete, lintPlan, nextAnalystPass, nextPlanStep, noProgress, owedStreak, outstandingPlanFindings, planOwes, parsePlan, readPlanRecord, sha256, specHeadings, ticketKey, ticketOwedKey, updatePlanRecord, proseFixStuck, type Plan, type PlanRecord, type PlanStages, type PlanStep, type ProseFixChain, type ReviewMark } from "./plan.ts";
import { countGapRows, parseLedger, renderLedgerLines, type LedgerParse } from "./ledger.ts";
import { TOOL_NAMES } from "./toolnames.ts";
import { readState, updateState, updateJsonFile, pruneDead, reconcileState, runningCount, unseenTerminals, ackTerminals, readSeen, terminalTime, isFocusedEntry, type DispatchEntry, type DispatchState } from "./state.ts";
import {
	branchSlug,
	worktreePath,
	portRange,
	assembleImplementerBrief,
	assembleReviewerBrief,
	assembleVerifierBrief, assembleRoleBrief,
	assembleAnalystBrief,
	assembleScenarioWriterBrief,
	parseReviewVerdict,
	parseScenarioLines,
	scenarioLinesForTicket,
	buildScenarioComment,
	resolveStyleBlock,
	resolveChildContext,
	probePreamble,
	applyChildContext,
	type OutstandingReview,
} from "./brief.ts";
import * as childreg from "./childreg.ts";
import { spawnPi, parentModelArg, type ChildResult } from "./child.ts";
import { contractOfName, discoverRoles, findRole, type BaseRoleSource, type RoleContract, type RoleDef } from "./roles.ts";
import { decideScore, parseScore, DEFAULT_SCORE_THRESHOLD } from "./score.ts";
import { OVERRULE_REASON_MIN, putReviewOverrule, reportHash, reviewOverruled, baseRef, branchRef, labelsApply, putStageRecord, readStageRecords, stageEntryKey, stageFingerprint, stageKey, stageSatisfied, stageState, stagesAt, type Fingerprint, type StageRecord, type StageState } from "./stages.ts";
import { freshDir, listFiles, materializeTrusted, runPrepare } from "./stageprep.ts";
import { resolveRoleModel, selectRoleModel, TEXT_MODE_MARK, type RegistryModel } from "./modelselect.ts";
import { ticketDeps, listOpenIssues, listClosedIssues, setLifecycleLabel, closeIssue, issueDepState, latestComment, issueComments, addComment, type Issue } from "./issues.ts";
import { countShouldFixRounds, acceptTailDue } from "./polish.ts";
import { scanStore, coveredTicketsFromScan } from "./scenarios.ts";
import { isLaneBranch } from "./maint.ts";
import {
	evaluateStopGate,
	runFastCheck,
	isDirty,
	counterPath,
	readCounter,
	writeCounter,
	resetCounter,
	driveStatePath,
	readClauseBlocks,
	writeClauseBlocks,
	resetDriveState,
	readLoopHolds,
	readGatePipeline,
	ticketFromBranch,
	classifyDrive,
	buildIssueInfos,
	resolveActiveHolds,
	terminalBlockersFrom,
	trainFills,
	renderTrainFills,
	type PlanWork,
	type StageWork,
} from "./stopgate.ts";
import { runGateTrain, type GateOutcome } from "./gate.ts";
import { runMergeTrain, type MergeOutcome } from "./merge.ts";
import { formatTarget, applyFormat } from "./formatter.ts";
import { lintProse, countReportWords, reportSkeleton, PROSE_LINT_CHAR_CAP, renderFindingLines } from "./prose.ts";
import { resolveToolTimeoutMs, timeoutText, withTimeout } from "./liveness.ts";

const HERE = path.dirname(fileURLToPath(import.meta.url));
/** This package's own scripts dir (the fallback when the host repo does not vendor the scripts). */
const PACKAGED_SCRIPTS = path.join(HERE, "..", "..", "scripts");
const PACKAGED_AGENTS = path.join(HERE, "..", "..", "agents");

export interface ToolContext {
	cwd: string;
	cfg: DevloopConfig;
	stateDir: string;
	/** `notesDir` and `reportsDir` are the SESSION's folders (spec 2026-12-10-state-dir-variables
	 * §3): the live session's record, else resolved now from the current project values. */
	paths: Paths;
	/** The variable values the session folders used, and whether they come from the record. */
	session: { vars: VarValues; recorded: boolean };
	scriptsDir: string;
	bundledAgentsDir: string;
	projectAgentsDir: string;
	/** The project role layer is read from the BASE BRANCH (spec 2026-12-09 §1.2); the
	 * working-tree `projectAgentsDir` serves only when the base ref does not resolve. */
	baseRoles: BaseRoleSource;
	/** `owner/name` of the configured remote — every gh call pins it (gh defaults to the PARENT tracker inside a fork). */
	repoSlug: string;
}

/** DEFAULT when no config resolves at all (spec 2026-11-15 §2: absent ⇒ 45). */
const DEFAULT_TOOL_TIMEOUT_MINUTES = 45;

/** Soft per-role duration hints for the receipt (a hint, not a timer — the child's silence
 * watchdog, the board's OVER BOUND tag and devloop_cancel are the real net for a stuck child). */
const EXPECTED_MINUTES: Record<string, number> = {
	implementer: 45,
	"code-reviewer": 15,
	verifier: 20,
	analyst: 15,
	"scenario-writer": 15,
};

/**
 * Explicit test seam (tools.test.ts single-construction pin): counts buildContext calls.
 * The bound probe and the guarded run historically constructed the context TWICE per
 * bounded tool call (a config read + a git subprocess each); the pin asserts exactly one.
 * One named object — production reads none of it (#65 round-4: no loose mutable exports).
 */
export const testSeams = {
	/** buildContext invocations (the single-construction pin counts deltas of this). */
	contextBuilds: 0,
	/** The per-role duration table: the unit test pins that each built-in role has its OWN
	 * key (a mistyped key falls back to 15 with no error). Read-only to callers. */
	expectedMinutes: EXPECTED_MINUTES,
};

export function buildContext(cwd: string): ToolContext {
	testSeams.contextBuilds += 1;
	const cfg = loadConfig(cwd);
	if (!cfg) throw new Error(`no .devloop.json found at or above ${cwd}`);
	const stateDir = resolveState(cwd);
	// Fail closed: an unresolved `notes_dir` / `reports_dir` throws here, so no tool runs.
	const sp = sessionPaths(cfg, stateDir);
	const p: Paths = { ...resolvePaths(cfg), notesDir: sp.paths.notes, reportsDir: sp.paths.reports };
	const repoScripts = path.join(cfg.root, "scripts");
	const scriptsDir = existsSync(path.join(repoScripts, "gate-train.sh")) ? repoScripts : PACKAGED_SCRIPTS;
	return {
		cwd,
		cfg,
		stateDir,
		paths: p,
		session: { vars: sp.paths.vars, recorded: sp.recorded },
		scriptsDir,
		bundledAgentsDir: process.env.MULTIPI_AGENTS_DIR ?? PACKAGED_AGENTS,
		projectAgentsDir: path.join(cfg.root, ".pi", "agents"),
		baseRoles: { root: cfg.root, branch: cfg.baseBranch, cacheDir: path.join(stateDir, "roles-base") },
		repoSlug: repoSlugFromRemote(cfg.root, cfg.remote),
	};
}

/** Per-invocation context resolution: tools act on the repo the agent is standing in.
 * `prebuilt` reuses runBounded's single construction (its bound probe already built it).
 */
async function runGuarded<T>(toolCtx: { cwd: string }, fn: (ctx: ToolContext) => Promise<AgentToolResult<T>>, prebuilt?: ToolContext): Promise<AgentToolResult<T>> {
	try {
		return await fn(prebuilt ?? buildContext(toolCtx.cwd));
	} catch (e) {
		// Confined cast: the error result intentionally carries no details payload.
		return { ...text(`devloop unavailable here: ${(e as Error).message}`), details: undefined, isError: true } as AgentToolResult<T>;
	}
}

/**
 * The bounded run (spec 2026-11-15 §2 — the unwedge): every devloop_* call races the
 * `.devloop.json` orchestrator.tool_timeout_minutes bound (MULTIPI_TOOL_TIMEOUT_MS seam,
 * 0 = disabled). On expiry the call RESOLVES with the reconciliation error text — it never
 * rejects and never hangs; the abandoned promise's side effects (a spawned child, a pushed
 * branch) continue, which is exactly what the text tells the operator to reconcile.
 */
async function runBounded<T>(name: string, toolCtx: { cwd: string }, fn: (ctx: ToolContext) => Promise<AgentToolResult<T>>): Promise<AgentToolResult<T>> {
	let ctx: ToolContext | undefined;
	try {
		ctx = buildContext(toolCtx.cwd);
	} catch {
		// config unreachable: the default bound; runGuarded rebuilds once to surface the message
	}
	const ms = resolveToolTimeoutMs(ctx?.cfg.orchestrator.toolTimeoutMinutes ?? DEFAULT_TOOL_TIMEOUT_MINUTES);
	const r = await withTimeout(() => runGuarded(toolCtx, fn, ctx), ms);
	if (r.status === "ok") return r.value;
	return { ...text(timeoutText(name, r.ms)), isError: true } as AgentToolResult<T>;
}

/**
 * The stored review report of a ticket, when its verdict is outstanding (#172): the report
 * exists and its last parsable VERDICT is anything but APPROVE (an absent or unparsable
 * report keeps the review outstanding — fail-closed). Undefined for a fresh ticket or an
 * APPROVE'd one, so the brief stays quiet.
 */
function storedOutstandingReview(ctx: ToolContext, ticket: number): OutstandingReview | undefined {
	const p = reportFilePath(ctx, `review-${ticket}`);
	let report: string;
	try {
		report = readFileSync(p, "utf8");
	} catch {
		return undefined; // no stored review for this ticket
	}
	const verdict = parseReviewVerdict(report);
	if (verdict === "APPROVE") return undefined;
	if (reviewOverruled(ctx.stateDir, ticket, report)) return undefined; // set aside by the orchestrator (#185)
	return { verdict, path: p };
}

/**
 * The outstanding mission of a re-dispatched implementer: the stored code review when its
 * verdict is outstanding (#172); else the review stages whose record says CHANGES (spec
 * 2026-12-09 §2.1) — an outstanding stage result is treated exactly like an outstanding
 * review verdict. A parked (non-required, budget-exhausted) stage is not a mission.
 */
/** True when the stored code review of the ticket ends in APPROVE, or the orchestrator overruled it (#185). */
function storedReviewApproved(ctx: ToolContext, ticket: number): boolean {
	try {
		const report = readFileSync(reportFilePath(ctx, `review-${ticket}`), "utf8");
		return parseReviewVerdict(report) === "APPROVE" || reviewOverruled(ctx.stateDir, ticket, report);
	} catch {
		return false;
	}
}

function storedOutstandingMission(ctx: ToolContext, ticket: number): OutstandingReview | undefined {
	const review = storedOutstandingReview(ctx, ticket);
	if (review) return review;
	const names = new Set(stagesAt(ctx.cfg.stages, "review").map((s) => s.name));
	const open = Object.values(readStageRecords(ctx.stateDir))
		.filter((r) => r.ticket === ticket && r.result === "CHANGES" && !r.parked && names.has(r.stage) && r.report)
		.sort((a, b) => a.stage.localeCompare(b.stage));
	if (open.length === 0) return undefined;
	return { verdict: "CHANGES REQUIRED", path: open[0].report!, also: open.slice(1).map((r) => r.report!), stages: open.map((r) => r.stage) };
}

export function noteFilePath(ctx: ToolContext, branch: string): string {
	return path.join(ctx.paths.notesDir, `pr-${branch.replaceAll("/", "_")}.md`);
}

/** Abort controllers for children this session spawned (session-lifetime registry). */
const controllers = new Map<string, AbortController>();

/** The child's full report file (the receipt names it; written on completion). */
export function reportFilePath(ctx: ToolContext, key: string): string {
	return path.join(ctx.paths.reportsDir, `${key}.md`);
}

/** Persist the child's full report beside the dispatch state, after any side-effect
 * warnings have been appended to the entry. Atomic (tmp + rename), like the state writers.
 * Carries a usage footer (the pre-#133 tool result showed it; the report file is the
 * post-mortem surface now). */
function writeReportFile(ctx: ToolContext, key: string, res: ChildResult): void {
	const e = readState(ctx.stateDir)[key];
	if (!e || e.status === "running") return;
	const p = reportFilePath(ctx, key);
	mkdirSync(path.dirname(p), { recursive: true });
	const u = res.usage;
	const footer = `\n\n[usage: tokens in/out ${u.input}/${u.output} · $${u.cost.toFixed(4)}]`;
	const tmp = `${p}.tmp.${process.pid}.${Date.now()}`;
	writeFileSync(tmp, e.report ? `${e.report.replace(/\n+$/, "")}${footer}\n` : `(no report)${footer}\n`);
	renameSync(tmp, p);
}

/** How many findings the dispatch warning shows (spec §4.4 item 4: "the count and the first 5 findings"). */
const PROSE_WARNING_SHOWN = 5;

/** The prose warning of an implementer dispatch (spec 2026-12-13 §4.4 item 4, ticket #209):
 * every ticket passes through dispatch, so the receipt lints the ticket body with the
 * configured rules and carries a WARNING block — the count and at most the first five
 * findings — while the dispatch proceeds regardless (tickets opened before the lint existed
 * must still run). `false` (the off-switch) and a clean body yield no lines. A body past
 * PROSE_LINT_CHAR_CAP is linted only up to the cap, and the block says so. */
function proseWarningLines(prose: ProseConfig | false, body: string, ticket: number): string[] | undefined {
	const rules = proseRules(prose);
	if (rules === false) return undefined;
	const truncated = body.length > PROSE_LINT_CHAR_CAP;
	const findings = lintProse(truncated ? body.slice(0, PROSE_LINT_CHAR_CAP) : body, rules);
	if (findings.length === 0 && !truncated) return undefined;
	const shown = renderFindingLines(findings, "  ").slice(0, PROSE_WARNING_SHOWN);
	const head = findings.length === 0
		? `WARNING prose: the ticket body of #${ticket} holds no finding(s)`
		: `WARNING prose: the ticket body of #${ticket} holds ${findings.length} finding(s)${findings.length > shown.length ? ` — showing the first ${shown.length}` : ""}:`;
	const lines = [head];
	if (truncated) lines.push(`  (body truncated: only the first ${PROSE_LINT_CHAR_CAP} characters were linted)`);
	lines.push(...shown);
	lines.push("The dispatch proceeds regardless. Rewrite the body, or set prose: false to silence the lint.");
	return lines;
}

/** Fire-and-poll receipt (ticket #133): the dispatch contract the orchestrator acts on.
 * The child key, ticket, role, branch, worktree, notes/plan path, the report file path and
 * a duration hint — the session is free again, the child keeps running. */
function dispatchReceipt(ctx: ToolContext, role: string, key: string, ticket: number | undefined, entry: DispatchEntry, extra: { notes?: string; plan?: string; warning?: string[] }): AgentToolResult<DispatchDetails | undefined> {
	const id = ticket !== undefined ? ` #${ticket}` : "";
	const branchPart = entry.branch ? ` (${entry.branch})` : "";
	const minutes = EXPECTED_MINUTES[role] ?? 15;
	const lines: string[] = [
		`DISPATCHED ${role}${id}${branchPart} -> running`,
		// The prose warning (ticket #209) rides right under the header: it is the one piece
		// of news the receipt adds beyond the standing plumbing lines.
		...(extra.warning ?? []),
		`  key: ${key}`,
	];
	if (entry.branch) lines.push(`  branch: ${entry.branch}`);
	lines.push(`  worktree: ${entry.worktree}`);
	if (entry.textMode) lines.push(`  mode: ${TEXT_MODE_MARK} (the role wants images; it judges from text only)`);
	if (extra.notes) lines.push(`  notes: ${extra.notes}`);
	if (extra.plan) lines.push(`  plan file: ${extra.plan}`);
	lines.push(`  report: ${reportFilePath(ctx, key)} (written when the child finishes)`);
	lines.push(`  expected: ~${minutes} min — the child runs in the BACKGROUND; this session stays free. Poll devloop_status to collect the report (at most once per turn); the watchdog wakes the session when a report lands.`);
	const details: DispatchDetails = {
		role,
		ticket,
		key,
		branch: entry.branch,
		worktree: entry.worktree,
		notes: extra.notes,
		reportPath: reportFilePath(ctx, key),
		expectedMinutes: minutes,
		status: "dispatched",
		aborted: false,
	};
	return { ...text(lines.join("\n")), details };
}

/** Role-specific side effects that run when the child reaches a terminal state. */
type CompletionFn = (ctx: ToolContext, key: string, entry: DispatchEntry, res: ChildResult, warns: string[]) => Promise<void>;

/** Wire the completion handler to the child's promise (fire-and-poll, #133): the terminal
 * state, the report file and the outcome-driven side effects land AFTER the receipt has
 * resolved — never inside the tool call. Failures are contained (a side effect that throws
 * must never surface as an unhandled rejection of a settled tool call). */
function attachCompletion(ctx: ToolContext, promise: Promise<ChildResult>, key: string, entry: DispatchEntry, completer?: CompletionFn): void {
	void promise.then((res) => completeChild(ctx, key, entry, completer, res), () => {
		/* spawnPi never rejects: a spawn failure resolves with exitCode 1 */
	});
}

async function completeChild(ctx: ToolContext, key: string, entry: DispatchEntry, completer: CompletionFn | undefined, res: ChildResult): Promise<void> {
	try {
		finishEntry(ctx, key, entry, res);
		const warns: string[] = [];
		if (completer) await completer(ctx, key, entry, res, warns);
		if (warns.length > 0) {
			// A side effect that failed (PR open, scenario comment) is surfaced where the report
			// is collected: appended to the entry's report, so the late-report tail shows it.
			updateState(ctx.stateDir, (s) => {
				const e = s[key];
				if (e && e.status !== "running") {
					e.report = `${e.report ?? ""}\n\nWARNING: ${warns.join("; ")}`.replace(/^\n+/, "");
				}
			});
		}
		writeReportFile(ctx, key, res);
	} catch (e) {
		console.error(`devloop child-complete handler error (${key}): ${(e as Error).message}`);
	}
}

/**
 * The work decides, not the words: a child that ended normally with no valid marker
 * (`no-status`) is `done` when its work proves the run. The entry is re-marked and the
 * report says why. Returns true when the entry is (now) done by the evidence.
 */
function provedDone(ctx: ToolContext, key: string, entry: DispatchEntry, evidence: string): boolean {
	let proved = false;
	updateState(ctx.stateDir, (s) => {
		const e = s[key];
		if (!e || e.startedAt !== entry.startedAt || e.status !== "no-status") return;
		e.status = "done";
		e.report = `${(e.report ?? "").replace(/\n+$/, "")}\n\nNOTE (decided by the tool): the report has no valid STATUS line. The work proves the run: ${evidence}. Taken as DONE.`;
		proved = true;
	});
	if (proved) entry.status = "done";
	return proved;
}

/** The evidence of a finished implementer run: everything is pushed (the worktree HEAD is
 * the remote branch head, ahead of the base) and the notes file was written in this run. */
function implementerEvidence(ctx: ToolContext, entry: DispatchEntry, branch: string): string | null {
	try {
		const rev = (args: string[], cwd: string): string => execFileSync("git", args, { cwd, stdio: ["ignore", "pipe", "pipe"] }).toString().trim();
		const remote = rev(["rev-parse", "--verify", "-q", `refs/remotes/${ctx.cfg.remote}/${branch}`], ctx.cfg.root);
		if (!remote || rev(["rev-parse", "HEAD"], entry.worktree) !== remote) return null;
		if (Number(rev(["rev-list", "--count", `refs/remotes/${ctx.cfg.remote}/${ctx.cfg.baseBranch}..${remote}`], ctx.cfg.root)) < 1) return null;
		const notes = noteFilePath(ctx, branch);
		if (statSync(notes).mtimeMs < entry.startedAt) return null;
		return `the branch ${branch} is pushed at ${remote.slice(0, 7)} (the worktree has the same head) and the notes file ${notes} was written in this run`;
	} catch {
		return null;
	}
}

/** Implementer completion: refresh the remote view, then the outcome-driven side effects
 * (PR + dl/in-review on DONE; dl/blocked on BLOCKED). The report's STATUS line is a claim;
 * with no claim, the pushed branch and the notes file decide (`implementerEvidence`). */
async function implementerCompletion(ctx: ToolContext, key: string, entry: DispatchEntry, res: ChildResult, warns: string[]): Promise<void> {
	const ticket = Number(key);
	git(["fetch", "-q", ctx.cfg.remote], ctx.cfg.root); // child pushed; refresh the main repo's view
	const branch = entry.branch ?? `feat/${ticket}`;
	let verdict: string = res.aborted ? "interrupted" : classifyReport(entry.role, res.finalText, entry.contract);
	if (verdict === "no-status") {
		const evidence = implementerEvidence(ctx, entry, branch);
		if (evidence && provedDone(ctx, key, entry, evidence)) verdict = "done";
	}
	if (verdict === "done") {
		try {
			const prOut = execFileSync("bash", [path.join(ctx.scriptsDir, "open-pr.sh"), branch], {
				cwd: ctx.cfg.root,
				env: process.env,
				stdio: ["ignore", "pipe", "pipe"],
			}).toString();
			// The report file is the record of the run: it names the PR that this step opened
			// (or found). The line is the script's own, so the two cannot differ.
			const prLine = prOut.split("\n").find((l) => l.startsWith("opened PR for ") || /^PR for .* exists$/.test(l));
			if (prLine) {
				updateState(ctx.stateDir, (st) => {
					const e = st[key];
					if (e && e.status !== "running") e.report = `${(e.report ?? "").replace(/\n+$/, "")}\n\nPR: ${prLine}`.replace(/^\n+/, "");
				});
			}
			// The try covers BOTH the PR open and the lifecycle label set; the warn names the
			// step neutrally (ticket #143 review round 2: a label failure after a successful
			// PR open must not read as a PR failure).
			setLifecycleLabel(ctx.repoSlug, ticket, "dl/in-review");
		} catch (e) {
			warns.push(`PR/label step failed: ${(e as Error).message.split("\n")[0]}`);
		}
	} else if (verdict === "blocked") {
		try {
			// dl/blocked REPLACES the in-flight state it pauses (ticket #143); the unblock
			// drops it and the re-dispatch re-sets dl/in-progress (skill §1.2).
			setLifecycleLabel(ctx.repoSlug, ticket, "dl/blocked");
		} catch {
			/* labelling is best-effort; the report carries the reason */
		}
	}
}

/** Scenario-writer completion: DONE posts the scenario TITLES (the dark-mode review list);
 * BLOCKED labels the ticket dl/blocked (the #11 rule, now running post-receipt). */
async function scenarioWriterCompletion(ctx: ToolContext, key: string, entry: DispatchEntry, res: ChildResult, warns: string[]): Promise<void> {
	const ticket = Number(key.replace("scenario-writer-", ""));
	const verdict = classifyReport(entry.role, res.finalText, entry.contract);
	if (verdict === "done" && !res.aborted) {
		// Only this ticket's own lines (t<ticket>-) may land on its review list; a writer
		// reporting a foreign id cannot pollute it.
		const lines = scenarioLinesForTicket(ticket, parseScenarioLines(res.finalText));
		if (lines.length > 0) {
			try {
				addComment(ctx.repoSlug, ticket, buildScenarioComment(ticket, lines));
			} catch (e) {
				warns.push(`could not comment the scenarios: ${(e as Error).message.split("\n")[0]}`);
			}
		}
	} else if (verdict === "blocked") {
		try {
			setLifecycleLabel(ctx.repoSlug, ticket, "dl/blocked");
		} catch {
			/* labelling is best-effort; the report carries the reason */
		}
	}
}

export interface DispatchDetails {
	role: string;
	ticket?: number;
	/** The dispatch-state key the child runs under (the devloop_cancel target). */
	key: string;
	branch?: string;
	worktree: string;
	/** The notes file path (implementer). */
	notes?: string;
	/** Where the child's full report lands on completion. */
	reportPath: string;
	/** Soft expected-duration hint (minutes). */
	expectedMinutes: number;
	status: "dispatched";
	aborted: false;
}

function text(result: string): { content: { type: "text"; text: string }[]; details: undefined } {
	return { content: [{ type: "text", text: result }], details: undefined };
}

function inFlightList(state: DispatchState): string {
	const rows = Object.entries(state)
		.filter(([, e]) => e.status === "running")
		.map(([k, e]) => `#${k} ${e.role} (${e.branch ?? e.worktree})`);
	return rows.length ? rows.join("; ") : "(none)";
}

/** Report tail for the late-report surface: the last few non-empty lines, bounded, the
 * terminal line (STATUS/VERDICT) at the end is what the orchestrator acts on. */
function reportTail(report: string | undefined, maxLines = 4, maxChars = 400): string {
	if (!report) return "(no report)";
	const lines = report.split("\n").map((l) => l.trimEnd()).filter((l) => l.trim() !== "");
	const tail = lines.slice(-maxLines).join("\n");
	return tail.length > maxChars ? `…${tail.slice(-maxChars)}` : tail;
}

/** Render the late-report section (non-table on purpose: the structural pin keeps the
 * operator board to its pipe tables). Empty input yields the (none) fallback line.
 * An over-budget report (ticket #208, spec §5) swaps its tail for the skeleton: the
 * budget note, the contract lines and the section headings, then the report path. The
 * full report stays in its file — only the orchestrator's context is protected. */
function lateReportsBlock(ctx: ToolContext, late: Array<[string, DispatchEntry]>): string[] {
	if (late.length === 0) return ["(none)"];
	const budgets = ctx.cfg.prose === false ? {} : ctx.cfg.prose.reportWords;
	const lines: string[] = [];
	for (const [k, e] of late) {
		// Numeric keys are tickets; ad-hoc keys (review-/analyst-/verifier-/scenario-writer-)
		// are not ticket numbers and name plainly (#121 review round 2).
		const id = /^\d+$/.test(k) ? `#${k}` : k;
		const when = e.endedAt ? new Date(e.endedAt).toISOString().slice(0, 16).replace("T", " ") : "?";
		lines.push(`- ${id} ${e.role} (${e.branch ?? e.worktree}) -> ${e.status} — ended ${when}`);
		const budget = budgets[e.role];
		if (e.reportWords !== undefined && budget !== undefined && e.reportWords > budget) {
			lines.push(`  report over budget: ${e.reportWords}/${budget} words`);
			for (const l of reportSkeleton(e.report ?? "")) lines.push(`  ${l}`);
			lines.push(`  report: ${reportFilePath(ctx, k)}`);
			continue;
		}
		for (const l of reportTail(e.report).split("\n")) lines.push(`  ${l}`);
	}
	return lines;
}

function git(args: string[], cwd: string): void {
	execFileSync("git", args, { cwd, stdio: "pipe" });
}

/** Default delay for the single retry when GitHub's issue list lags a just-created ticket.
 * Module-private: `listLagRetryMs` is the only consumer, and a named constant the tests
 * could not reach anyway (the wait is driven by the documented MULTIPI_LIST_LAG_RETRY_MS
 * seam) is not public API. */
const LIST_LAG_RETRY_MS_DEFAULT = 1500;

/**
 * The one bounded list-lag retry wait. Documented env seam `MULTIPI_LIST_LAG_RETRY_MS` (ms):
 * tests drive dispatch without the real 1.5 s wall-clock wait; unset or non-positive values
 * fall back to the 1500 ms default. (Supersedes the no-seam clause of the 2026-11-09
 * findOpenTicket DECISIONS entry — review of #11, round 2.)
 */
function listLagRetryMs(): number {
	const raw = Number(process.env.MULTIPI_LIST_LAG_RETRY_MS);
	return Number.isFinite(raw) && raw > 0 ? Math.floor(raw) : LIST_LAG_RETRY_MS_DEFAULT;
}

/**
 * Find an open ticket with one bounded retry. GitHub's list endpoint briefly lags a
 * just-created issue — precisely the moment at which the scenario-writer (and the
 * implementer) gets dispatched — so re-list once after a short wait before refusing.
 */
export async function findOpenTicket(repoSlug: string, ticket: number): Promise<Issue | undefined> {
	let issue = listOpenIssues(repoSlug).find((i) => i.number === ticket);
	if (!issue) {
		await new Promise((r) => setTimeout(r, listLagRetryMs()));
		issue = listOpenIssues(repoSlug).find((i) => i.number === ticket);
	}
	return issue;
}

/** A STATUS line: the WHOLE line is the marker (bold or italic marks around it are ignored). */
const STATUS_DONE = /^STATUS:\s*DONE$/;
const STATUS_BLOCKED = /^STATUS:\s*BLOCKED(?:\s*(?:—|–|-|:)\s*(.+))?$/;

/**
 * The STATUS claim of a report: the LAST line that is a whole STATUS line — exactly
 * `STATUS: DONE`, or `STATUS: BLOCKED — <reason>` with a real reason — outside a fenced
 * code block and outside a quote (`>`). Text after it (a "## Questions" section, a closing
 * sentence) does not change it. A template line (`STATUS: BLOCKED — <one-line reason>`, the
 * reason still a `<placeholder>`), the `STATUS: DONE` line right above such a template line
 * (the brief's two template lines, copied as a pair) and a marker inside a sentence never count.
 */
export function statusClaim(report: string): "done" | "blocked" | null {
	let fence: string | null = null;
	let claim: "done" | "blocked" | null = null;
	// The claim before the last DONE line, while that DONE line is still the previous
	// non-empty line: a template BLOCKED line right after it makes the pair a quoted template.
	let beforeDone: { claim: "done" | "blocked" | null } | null = null;
	for (const raw of report.split("\n")) {
		const line = raw.trim();
		if (line === "") continue;
		const f = /^(```|~~~)/.exec(line);
		if (f) {
			if (fence === null) fence = f[1];
			else if (fence === f[1]) fence = null;
			beforeDone = null;
			continue;
		}
		if (fence !== null || line.startsWith(">")) {
			beforeDone = null;
			continue;
		}
		const bare = line.replace(/^(?:\*\*|__|\*|_)(.*?)(?:\*\*|__|\*|_)$/, "$1").trim();
		const m = STATUS_BLOCKED.exec(bare);
		if (STATUS_DONE.test(bare)) {
			beforeDone = { claim };
			claim = "done";
			continue;
		}
		if (m && /^<[^>]*>$/.test((m[1] ?? "").trim())) {
			if (beforeDone) claim = beforeDone.claim;
		} else if (m) claim = "blocked";
		beforeDone = null;
	}
	return claim;
}

/**
 * Classification of a role report — what the report CLAIMS, against the role's contract:
 *  - implementer / scenario-writer / analyst / verifier: the last STATUS line (`statusClaim`)
 *  - code-reviewer: `VERDICT: APPROVE` | `VERDICT: CHANGES [REQUIRED]` as the last non-empty
 *    line (a finished review → done)
 *  - a project role: by its `contract` frontmatter key (`status` | `verdict` | `score`)
 * A report with no valid marker is `no-status`: the child ended, but it made no claim. That
 * is NOT a crash — `settledStatus` says `crashed` only when the process died.
 */
export function classifyReport(role: string, report: string, contract: RoleContract = contractOfName(role)): "done" | "blocked" | "no-status" {
	if (contract === "verdict") {
		const last = report.split("\n").map((l) => l.trim()).reverse().find((l) => l !== "") ?? "";
		return /^VERDICT:\s*(APPROVE\b|CHANGES(?:\s+REQUIRED)?\b)/.test(last) ? "done" : "no-status";
	}
	// score (spec 2026-12-09 §1.3): a valid score line is a FINISHED run (done) — the tool
	// decides APPROVE/CHANGES from the stage's rubric; an invalid line is a failed round.
	if (contract === "score") return parseScore(report) ? "done" : "no-status";
	return statusClaim(report) ?? "no-status";
}

/** Did the child PROCESS die (a non-zero exit, the watchdog kill, a transport error)? */
const childDied = (res: { exitCode: number; stopReason?: string; errorMessage?: string }): boolean =>
	res.exitCode !== 0 || res.stopReason === "error" || !!res.errorMessage;

/**
 * The terminal state of a child that was not interrupted: the report's claim when it makes
 * one; else `crashed` when the process died, and `no-status` when it ended normally with no
 * valid marker (the completion then looks at the work before anything is decided).
 */
export function settledStatus(role: string, res: { exitCode: number; finalText: string; stopReason?: string; errorMessage?: string }, contract?: RoleContract): "done" | "blocked" | "crashed" | "no-status" {
	const claim = classifyReport(role, res.finalText, contract);
	return claim === "no-status" && childDied(res) ? "crashed" : claim;
}

interface DispatchParams {
	role?: string;
	stage?: string;
	ticket?: number;
	branch?: string;
	worktree?: string;
	task?: string;
	spec?: string;
	focus?: string;
}

// ---- review stages (spec 2026-12-09 §2, §3) --------------------------------

/** One review stage as seen for one branch: its state and the facts behind it. */
interface StageView {
	stage: StageSpec;
	state: StageState;
	record?: StageRecord;
}

// ---- variables (spec 2026-12-09-config-variables) ---------------------------

/** The current values of the project variables (no `spec`); warnings are not repeated here. */
const projectValues = (ctx: ToolContext): VarValues => resolveVars(ctx.cfg).values;

/**
 * The values a ticket's steps use (§4.3, §4.4): the ticket's stamp when its body carries
 * one, else the CURRENT project values (`spec` is unset for an unstamped ticket).
 */
function ticketValues(ctx: ToolContext, body: string | null | undefined): VarValues {
	if (!varsInUse(ctx)) return {};
	return (body ? parseStamp(body) : null) ?? projectValues(ctx);
}

/**
 * Does this config use variables at all — a `vars` entry, or a placeholder in a key that
 * expands them? When it does not, nothing below runs: no stamp, no lint rule, no fingerprint
 * salt, no extra tracker call (config-variables spec, criterion 13).
 */
function varsInUse(ctx: ToolContext): boolean {
	if (Object.keys(ctx.cfg.vars).length > 0) return true;
	return [ctx.cfg.plan.designDirection ?? "", ...ctx.cfg.stages.flatMap((s) => [...(s.paths ?? []), ...(s.trustedPaths ?? [])])].some((t) => placeholders(t).length > 0);
}

/** The status line with the current project values ([] when the config defines no variable). */
function variablesLine(ctx: ToolContext): string[] {
	const names = Object.keys(ctx.cfg.vars).sort();
	if (names.length === 0) return [];
	const values = projectValues(ctx);
	return [`Variables: ${names.map((n) => `${n}=${Object.hasOwn(values, n) ? values[n] : "(unset)"}`).join(" ")}`];
}

/**
 * The status lines of the session folders (spec 2026-12-10-state-dir-variables §6): the
 * notes and reports paths, the values they used, and the one line of a changed value.
 */
function sessionFoldersLines(ctx: ToolContext): string[] {
	const pairs = formatPairs(ctx.session.vars);
	const change = changedVar(ctx.session, ctx.cfg);
	return [
		`Session folders (${ctx.session.recorded ? "recorded at session start" : "no session record: resolved now"}): notes ${ctx.paths.notesDir} · reports ${ctx.paths.reportsDir}${pairs ? ` · ${pairs}` : ""}`,
		...(change ? [`STOPPED: ${changedLine(change)}`] : []),
	];
}

/** A stage with its variables filled in for one ticket. */
interface ResolvedStage {
	paths?: string[];
	trustedPaths?: string[];
	/** Goes into the fingerprint: the values the stage used ("" = none). */
	salt: string;
	/** The `MULTIPI_VAR_*` exports of `prepare`. */
	env: Record<string, string>;
	/** Placeholders with no value: the stage is misconfigured for this ticket. */
	missing: string[];
}

const stageUsesVars = (stage: StageSpec): boolean => [...(stage.paths ?? []), ...(stage.trustedPaths ?? [])].some((p) => placeholders(p).length > 0);

/**
 * Fill a stage's `paths` and `trusted_paths` for one ticket (§3). `body` null = the ticket
 * body is unknown: a stage that uses a placeholder is then unresolved (fail closed). A loop
 * with no variable and no placeholder gets the stage back unchanged, with an empty salt.
 */
function resolveStage(ctx: ToolContext, stage: StageSpec, body: string | null): ResolvedStage {
	const uses = stageUsesVars(stage);
	if (!varsInUse(ctx) || (!uses && !stage.prepare)) return { paths: stage.paths, trustedPaths: stage.trustedPaths, salt: "", env: {}, missing: [] };
	const globs = [...(stage.paths ?? []), ...(stage.trustedPaths ?? [])];
	if (body === null && uses) return { salt: "", env: {}, missing: [...new Set(globs.flatMap(placeholders))] };
	const values = ticketValues(ctx, body);
	const paths = stage.paths ? expandAll(stage.paths, values) : undefined;
	const trusted = stage.trustedPaths ? expandAll(stage.trustedPaths, values) : undefined;
	// The values the stage USED: every value when `prepare` gets them as exports, else the
	// ones its globs name.
	const named = new Set(globs.flatMap(placeholders));
	const used = stage.prepare ? values : Object.fromEntries(Object.entries(values).filter(([k]) => named.has(k)));
	return {
		paths: paths?.texts,
		trustedPaths: trusted?.texts,
		salt: formatPairs(used),
		env: stage.prepare ? varEnv(values) : {},
		missing: [...new Set([...(paths?.missing ?? []), ...(trusted?.missing ?? [])])],
	};
}

/**
 * `ticketBody` null = the ticket body is unknown: a stage whose globs hold a `{{name}}`
 * placeholder reads `pending` (fail closed).
 * The state of every configured `review` stage for one branch. `ticketLabels` null = the
 * labels are unknown (the tracker was not asked or did not answer): a `labels` filter then
 * APPLIES (fail closed). A branch whose ref does not resolve reads `pending` (fail closed).
 */
function reviewStageViews(ctx: ToolContext, branch: string, ticket: number | null, ticketLabels: readonly string[] | null, state: DispatchState, records: Record<string, StageRecord>, ticketBody: string | null = null): StageView[] {
	const stages = stagesAt(ctx.cfg.stages, "review");
	if (stages.length === 0) return [];
	const ref = branchRef(ctx.cfg.root, ctx.cfg.remote, branch);
	const base = baseRef(ctx.cfg.root, ctx.cfg.remote, ctx.cfg.baseBranch);
	return stages.map((stage) => {
		const record = ticket !== null ? records[stageKey(stage.name, ticket)] : undefined;
		const running = ticket !== null && state[stageEntryKey(stage.name, ticket)]?.status === "running";
		let fp: Fingerprint | null = null;
		// A placeholder with no value (or an unknown ticket body): misconfigured — the stage
		// stays unsatisfied (config-variables spec §3), never skipped.
		const rs = resolveStage(ctx, stage, ticketBody);
		if (ref && rs.missing.length === 0) {
			try {
				fp = stageFingerprint(ctx.cfg.root, base, ref, rs.paths, rs.salt);
			} catch {
				fp = null;
			}
		}
		if (!fp) return { stage, state: running ? "running" : "pending", record };
		const applies = ticketLabels === null ? true : labelsApply(stage, ticketLabels);
		return { stage, state: stageState({ applies, fingerprint: fp.fingerprint, record, running }), record };
	});
}

/** The ticket a branch belongs to: its dispatch entry, else the `feat/<n>-…` convention. */
function ticketOfBranch(state: DispatchState, branch: string): number | null {
	const hit = Object.entries(state).find(([k, e]) => /^\d+$/.test(k) && e.branch === branch);
	return hit ? Number(hit[0]) : ticketFromBranch(branch);
}

/**
 * The gate's hard enforcement (spec §3.2 rule 1): the branches of a train that hold an
 * unsatisfied REQUIRED review stage, as `branch: stage (state), …` lines. Empty = the gate
 * may run. No stage configured = no work at all (no git, no tracker).
 */
export function pendingStageLines(ctx: ToolContext, branches: readonly string[]): string[] {
	const required = stagesAt(ctx.cfg.stages, "review").filter((s) => s.required);
	if (required.length === 0) return [];
	const state = readState(ctx.stateDir);
	const records = readStageRecords(ctx.stateDir);
	let issues: Issue[] | null = null;
	const inUse = varsInUse(ctx);
	if (required.some((s) => s.labels || (inUse && (stageUsesVars(s) || s.prepare)))) {
		try {
			issues = listOpenIssues(ctx.repoSlug);
		} catch {
			issues = null; // labels unknown: a labels filter applies (fail closed)
		}
	}
	const lines: string[] = [];
	for (const branch of branches) {
		// The lanes (tickets #283, #402): a dl/maint-* or dl/ledger-* branch rides the
		// gate with no ticket, no review and no stage record — the stage check has
		// nothing to ask of it (SPEC:1514). Every other branch keeps the fail-closed posture.
		if (isLaneBranch(branch)) continue;
		const ticket = ticketOfBranch(state, branch);
		const issue = issues && ticket !== null ? issues.find((i) => i.number === ticket) : undefined;
		const labels = issue?.labels ?? null;
		const open = reviewStageViews(ctx, branch, ticket, labels, state, records, issue?.body ?? null).filter((v) => v.stage.required && !stageSatisfied(v.state));
		if (open.length > 0) lines.push(`${branch}: ${open.map((v) => `${v.stage.name} (${v.state})`).join(", ")}`);
	}
	return lines;
}

/** How a stage state reads in the status (`changes (round n/max)`). */
function stageStateText(v: StageView): string {
	const mode = v.record?.textMode && (v.state === "approve" || v.state === "changes") ? ` · ${TEXT_MODE_MARK}` : "";
	if (v.state === "changes") return `changes (round ${v.record?.round ?? 1}/${v.stage.maxRounds})${mode}`;
	if (v.state === "overruled") return `overruled (was changes, round ${v.record?.round ?? 1}/${v.stage.maxRounds})`;
	return `${v.state}${mode}`;
}

/** A finished run that never had a child: a failed (or aborted) `prepare`. */
function syntheticResult(finalText: string, aborted: boolean): ChildResult {
	return { exitCode: 0, finalText, stderr: "", aborted, toolCalls: [], usage: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0, cost: 0, totalTokens: 0 } };
}

/** The report of a failed prepare, in the role's own terminal contract (a failed round). */
function prepareFailureReport(contract: RoleContract, stage: StageSpec, timedOut: boolean, tail: string): string {
	const what = timedOut ? `timed out after ${stage.prepareSeconds} s` : "failed";
	const body = `The stage could not prepare its inputs: \`prepare\` ${what}. No judge ran.\n\n## MUST FIX\n- The stage's prepare command must succeed on this branch. Log tail:\n\n${tail || "(no output)"}\n`;
	if (contract === "score") {
		return `${body}\n${JSON.stringify({ scores: {}, findings: [{ where: "stage prepare", problem: `the stage could not prepare its inputs (prepare ${what})`, fix: "make the prepare command succeed on this branch; the log tail is above" }] })}`;
	}
	return `${body}\nVERDICT: CHANGES REQUIRED`;
}

/**
 * Dispatch one REVIEW stage for a ticket (spec §2.2): decide applicability from the
 * content fingerprint, then — in the background, behind the fire-and-poll receipt — run
 * `prepare` and the role child. A stage child takes no implementer slot.
 */
async function dispatchStage(ctx: ToolContext, stage: StageSpec, role: SpawnRole, params: DispatchParams, signal: AbortSignal | undefined, onUpdate: AgentToolUpdateCallback<unknown> | undefined): Promise<AgentToolResult<DispatchDetails | undefined>> {
	const err = (m: string): AgentToolResult<DispatchDetails | undefined> => ({ ...text(m), isError: true });
	if (stage.at !== "review") return dispatchPlanStage(ctx, stage, role, signal, onUpdate);
	if (role.contract === "status") return err(`stage '${stage.name}': the role '${role.name}' has contract "status"; a review stage needs "verdict" or "score"`);
	if (role.contract === "score" && !stage.rubric) return err(`stage '${stage.name}': the role '${role.name}' has contract "score" but the stage has no rubric`);
	const ticket = params.ticket;
	if (ticket === undefined) return err(`stage '${stage.name}' requires \`ticket\``);
	const state = reconcileState(ctx.stateDir).state;
	const key = stageEntryKey(stage.name, ticket);
	if (state[key]?.status === "running") return err(`stage '${stage.name}' for #${ticket} is already running. In-flight: ${inFlightList(state)}`);
	const ticketEntry = state[String(ticket)];
	const branch = params.branch ?? ticketEntry?.branch;
	if (!branch) return err(`no known branch for ticket #${ticket}; pass \`branch\``);
	const worktree = ticketEntry?.worktree ?? worktreePath(ctx.cfg.root, ticket, ctx.paths.worktreeDir);
	const cwd = role.cwd === "worktree" ? worktree : ctx.cfg.root;
	if (!existsSync(cwd)) return err(`ticket #${ticket} has no worktree at ${cwd}; dispatch the implementer first`);
	const ref = branchRef(ctx.cfg.root, ctx.cfg.remote, branch);
	if (!ref) return err(`branch ${branch} does not exist (locally or on ${ctx.cfg.remote})`);
	const base = baseRef(ctx.cfg.root, ctx.cfg.remote, ctx.cfg.baseBranch);
	const issue = await findOpenTicket(ctx.repoSlug, ticket);
	if (!issue) return err(`ticket #${ticket} not found among open issues (already merged/closed?)`);
	const rs = resolveStage(ctx, stage, issue.body);
	if (rs.missing.length > 0) {
		return err(`stage '${stage.name}' is misconfigured for #${ticket}: cannot resolve ${rs.missing.map((m) => `{{${m}}}`).join(", ")} in its paths / trusted_paths (the variable has no value${parseStamp(issue.body) ? " in the ticket's multipi:vars line" : "; the ticket has no multipi:vars line, so the current project values apply"}). The stage stays unsatisfied.`);
	}
	let fp: Fingerprint;
	try {
		fp = stageFingerprint(ctx.cfg.root, base, ref, rs.paths, rs.salt);
	} catch (e) {
		return err(`stage '${stage.name}': cannot compare ${branch} with ${base}: ${e instanceof Error ? e.message.split("\n")[0] : String(e)}`);
	}
	const prev = readStageRecords(ctx.stateDir)[stageKey(stage.name, ticket)];
	const applies = labelsApply(stage, issue.labels);
	if (!applies || fp.fingerprint === "") {
		putStageRecord(ctx.stateDir, { stage: stage.name, ticket, branch, result: "skipped", round: prev?.round ?? 0, sha: fp.sha, fingerprint: "", at: Date.now() });
		const why = !applies ? `the ticket carries none of the labels ${stage.labels!.join(", ")}` : rs.paths ? `the branch changes no file matching ${rs.paths.join(", ")}` : "the branch changes no file";
		return text(`STAGE ${stage.name} #${ticket}: skipped — ${why}. No child was spawned; the stage is satisfied.`);
	}
	if (prev?.result === "APPROVE" && prev.fingerprint === fp.fingerprint) {
		return text(`STAGE ${stage.name} #${ticket}: already approved for this content (judged at ${prev.sha.slice(0, 9)}). No child was spawned.`);
	}
	if (prev?.result === "OVERRULED" && prev.fingerprint === fp.fingerprint) {
		return text(`STAGE ${stage.name} #${ticket}: overruled by the orchestrator for this content (judged at ${prev.sha.slice(0, 9)}). No child was spawned; the stage is satisfied until the content changes.`);
	}

	const entry: DispatchEntry = {
		pid: 0,
		role: role.name,
		branch,
		worktree: cwd,
		startedAt: Date.now(),
		status: "running",
		contract: role.contract,
		...(role.textMode ? { textMode: true } : {}),
	};
	persistEntry(ctx, key, entry);

	const run = async (): Promise<ChildResult> => {
		const stem = path.join(ctx.paths.logsDir, `stage-${stage.name}-${ticket}`);
		const outDir = freshDir(stem);
		if (stage.prepare) {
			const prepCtl = new AbortController();
			if (signal) {
				if (signal.aborted) prepCtl.abort();
				else signal.addEventListener("abort", () => prepCtl.abort(), { once: true });
			}
			controllers.set(key, prepCtl);
			const env: NodeJS.ProcessEnv = {
				...process.env,
				MULTIPI_STAGE_NAME: stage.name,
				MULTIPI_STAGE_TICKET: String(ticket),
				MULTIPI_STAGE_BASE: ctx.cfg.baseBranch,
				MULTIPI_STAGE_OUT: outDir,
				...rs.env,
			};
			delete env.MULTIPI_STAGE_TRUSTED;
			let prep;
			try {
				if (rs.trustedPaths) {
					const trusted = `${stem}.trusted`;
					materializeTrusted(ctx.cfg.root, base, rs.trustedPaths, trusted);
					env.MULTIPI_STAGE_TRUSTED = trusted;
				}
				prep = await runPrepare({
					command: stage.prepare,
					cwd,
					env,
					logPath: `${stem}.prepare.log`,
					seconds: stage.prepareSeconds,
					heavy: stage.prepareHeavy ? path.join(ctx.scriptsDir, "heavy.sh") : undefined,
					signal: prepCtl.signal,
					onSpawn: (pid) => {
						if (pid === undefined) return;
						updateState(ctx.stateDir, (st) => {
							if (st[key]?.status === "running") st[key].pid = pid;
						});
					},
				});
			} catch (e) {
				prep = { ok: false, timedOut: false, aborted: false, exitCode: 1, tail: `the trusted files could not be read from ${base}: ${e instanceof Error ? e.message.split("\n")[0] : String(e)}` };
			}
			controllers.delete(key);
			if (prep.aborted) return syntheticResult("", true);
			if (!prep.ok) return syntheticResult(prepareFailureReport(role.contract, stage, prep.timedOut, prep.tail), false);
		}
		return spawnAndTrack(ctx, key, role, {
			task: assembleRoleBrief({
				role: role.name,
				contract: role.contract,
				cwd,
				baseBranch: ctx.cfg.baseBranch,
				ticket: { number: issue.number, title: issue.title, body: issue.body },
				branch,
				task: params.task,
				focus: params.focus,
				rubric: stage.rubric,
				needsImage: stage.needsImage,
				stageOut: outDir,
				stageFiles: listFiles(outDir),
				textMode: role.textMode,
				designDirection: designDirectionOnBase(ctx, ticketValues(ctx, issue.body)),
				style: resolveStyleBlock(ctx.cfg.root, ctx.cfg.prose, role.name),
			}),
			worktree: cwd,
			signal,
			onUpdate,
			ticket,
			branch,
		}).promise;
	};
	attachCompletion(ctx, run(), key, entry, stageCompletion(stage, role, ticket, branch, fp, prev));
	return dispatchReceipt(ctx, role.name, key, ticket, entry, {});
}

/**
 * The TOOL's decision on one stage run, for a `verdict` or a `score` role. Null = not a
 * judgement (a crashed child): no record changes and the run is simply re-dispatched.
 * An invalid score line on a clean exit IS a judgement: a failed round.
 */
function judgeStageRun(stage: StageSpec, role: SpawnRole, res: ChildResult, status: DispatchEntry["status"]): { result: "APPROVE" | "CHANGES"; lines: string[] } | null {
	const lines: string[] = [];
	if (role.contract === "score") {
		const report = parseScore(res.finalText);
		if (!report && res.exitCode !== 0) return null;
		const skip = role.textMode ? (stage.needsImage ?? []) : [];
		const decision = decideScore(report, stage.rubric ?? [], stage.threshold ?? DEFAULT_SCORE_THRESHOLD, skip);
		if (!report) lines.push("The report did not end with a valid score line: a failed round.");
		if (decision.failed.length > 0) lines.push(`Rubric items below the pass mark ${stage.threshold}: ${decision.failed.map((f) => `${f} (${report && Object.hasOwn(report.scores, f) ? report.scores[f] : "no score"})`).join(", ")}`);
		if (skip.length > 0) lines.push(`Not scored (text mode): ${skip.join(", ")}`);
		if (report && decision.result === "CHANGES") {
			lines.push("", "## MUST FIX", ...(report.findings.length > 0 ? report.findings.map((f) => `- ${f.where}: ${f.problem} — fix: ${f.fix}`) : ["- (the judge listed no finding; raise the failed rubric items above)"]));
		}
		return { result: decision.result, lines };
	}
	if (status === "crashed" || status === "no-status") return null;
	return { result: parseReviewVerdict(res.finalText) === "APPROVE" ? "APPROVE" : "CHANGES", lines };
}

// ---- the plan loop (spec 2026-12-09 §4) -------------------------------------

/** The plan-loop stages in force: built-ins (unless replaced or `plan.review: false`) + the project's. */
function planStagesOf(ctx: ToolContext): PlanStages {
	const all = allStages(ctx.cfg);
	const pick = (at: "ticket" | "plan") => all.filter((s) => s.at === at).map((s) => ({ name: s.name, required: s.required }));
	return { ticket: pick("ticket"), plan: pick("plan") };
}

/** The repo path of the design direction file when it EXISTS ON THE BASE (spec §4.4), else undefined. */
function designDirectionOnBase(ctx: ToolContext, values: VarValues): string | undefined {
	const raw = ctx.cfg.plan.designDirection;
	if (!raw) return undefined;
	const e = expand(raw, values);
	if (e.missing.length > 0) return undefined; // misconfigured for this ticket: no path is named
	const p = e.text;
	try {
		execFileSync("git", ["-C", ctx.cfg.root, "cat-file", "-e", `${baseRef(ctx.cfg.root, ctx.cfg.remote, ctx.cfg.baseBranch)}:${p}`], { stdio: "ignore" });
		return p;
	} catch {
		return undefined;
	}
}

/**
 * The resolved ledger path (REPO-RELATIVE) when `docs.prd` is set AND the ledger EXISTS
 * on the base branch (ticket #193): the implementer brief carries the tick rule then.
 * Undefined when the feature is dormant, the docs keys cannot resolve, or the base has no
 * ledger — the brief stays silent (the phase-0 shape), never leaking a placeholder.
 */
function ledgerOnBase(ctx: ToolContext, values: VarValues): string | undefined {
	const docs = resolveDocsPaths(ctx.cfg, values ?? null);
	if (docs.status !== "ok") return undefined;
	const rel = path.relative(ctx.cfg.root, docs.ledger);
	if (rel === "" || rel.startsWith("..")) return undefined; // outside the repo: git cannot address it
	try {
		execFileSync("git", ["-C", ctx.cfg.root, "cat-file", "-e", `${baseRef(ctx.cfg.root, ctx.cfg.remote, ctx.cfg.baseBranch)}:${rel}`], { stdio: "ignore" });
		return rel;
	} catch {
		return undefined;
	}
}

/**
 * The resolved decisions-journal path (REPO-RELATIVE) for the implementer brief (ticket
 * #274): the brief names the journal the child actually writes. Undefined when the path
 * cannot resolve — the brief then names the default, and a misconfigured path is answered
 * by the writer's own named rc 2 (never a silent literal). Outside the repository the
 * absolute path is named as-is: the child writes it through the filesystem, not git.
 */
function decisionsRel(ctx: ToolContext, values: VarValues): string | undefined {
	const res = resolveDecisionsPath(ctx.cfg, values);
	if (res.status !== "ok") return undefined;
	const rel = path.relative(ctx.cfg.root, res.path);
	return rel === "" || rel.startsWith("..") ? res.path : rel;
}

const readText = (p: string): string | null => {
	try {
		return readFileSync(p, "utf8");
	} catch {
		return null;
	}
};

/** Read a docs file and CLASSIFY the failure (review-191 r3): absence (ENOENT — no file at
 * the path, the first slice's normal state) is a state; anything else (a directory at the
 * path, EACCES, …) is an error. Conflating the two guesses the slice mode over an existing
 * ledger; the named docsError never guesses. */
function readDocFile(p: string): { ok: true; text: string } | { ok: false; absent: boolean } {
	try {
		return { ok: true, text: readFileSync(p, "utf8") };
	} catch (err) {
		return { ok: false, absent: (err as NodeJS.ErrnoException).code === "ENOENT" };
	}
}

/**
 * The docsError-class message for docs entries that RESOLVE but cannot be read (review-191
 * rounds 2-3): one named error replaces the checks rather than guess — the `prd` leg
 * suspends the heading-coverage checks (round 2), the `ledger` leg suspends the mode checks
 * on the lint and the brief (round 3). The shared posture: name the paths, suspend the
 * checks, point at the path or the permissions.
 */
function unreadableDocsError(key: "prd" | "ledger", entries: readonly string[]): string | null {
	if (entries.length === 0) return null;
	const list = entries.map((p) => `\`${p}\``).join(", ");
	const what = entries.length === 1 ? "entry" : "entries";
	const suspends = key === "prd"
		? "the lint suspends the ledger checks rather than guess the heading coverage"
		: "the lint and the brief suspend the ledger checks rather than guess the mode";
	return `docs.${key} ${what} ${list} cannot be read — ${suspends} (fix the path or the permissions)`;
}

/** The resolved docs-ledger surface (spec-ledger §1/§4, ticket #191). */
interface DocsLedgerSurface {
	/** The resolved `docs.prd` entries (absolute). */
	prd: string[];
	/** The resolved `docs.ledger` path (absolute). */
	ledger: string;
	/** The parsed ledger AT THE RESOLVED PATH; null = no file there (the first slice: the
	 * seed has not run). Read from the WORKING TREE — the bytes the analyst child and the
	 * gate see; the merge step fast-forwards the root checkout onto the base after every
	 * train (merge-train.sh). */
	base: LedgerParse | null;
}

/**
 * The ONE read of `docs.prd`/`docs.ledger` the analyst brief, the plan lint and the stop
 * gate share (spec-ledger §4, ticket #191). `surface` null — no ledger material: a focus
 * dispatch (unchanged, spec §4: the exemption keys off the focus parameter, never off
 * docs.prd), `docs.prd` unset (the feature is dormant), the docs paths unresolvable —
 * `error` then carries the resolver's message, which names the key and the variable — or
 * the resolved `docs.ledger` path cannot be read (a directory, EACCES; review-191 r3) —
 * `error` then carries the named docsError. On every error the plan lint emits it IN PLACE
 * OF the ledger-mode and coverage checks, the brief omits the whole ledger material, and
 * the next-slice drive stays quiet: the mode is never guessed.
 */
function docsLedger(ctx: ToolContext, values: VarValues | undefined, focus: string | undefined): { surface: DocsLedgerSurface | null; error: string | null } {
	if (focus) return { surface: null, error: null };
	const docs = resolveDocsPaths(ctx.cfg, values ?? null);
	if (docs.status !== "ok") return { surface: null, error: docs.status === "error" ? docs.error : null };
	const read = readDocFile(docs.ledger);
	if (!read.ok && !read.absent) return { surface: null, error: unreadableDocsError("ledger", [docs.ledger]) };
	return { surface: { prd: docs.prd, ledger: docs.ledger, base: read.ok ? parseLedger(read.text) : null }, error: null };
}

/**
 * `{{spec}}` for a `focus` dispatch (config-variables spec §2.2): the value stamped on the
 * first open ticket the focus refers to (`#n`) that carries one; else unset. Best effort —
 * a tracker that does not answer leaves it unset. No tracker call unless the config uses
 * `{{spec}}` somewhere.
 */
function focusSpecVar(ctx: ToolContext, focus: string | undefined): string | undefined {
	const refs = [...(focus ?? "").matchAll(/#(\d+)/g)].map((m) => Number(m[1]));
	if (refs.length === 0) return undefined;
	try {
		const open = listOpenIssues(ctx.repoSlug);
		for (const n of refs) {
			const v = parseStamp(open.find((i) => i.number === n)?.body ?? "")?.[SPEC_VAR];
			if (v) return v;
		}
	} catch {
		/* unset */
	}
	return undefined;
}

/** The sha that identifies what a plan was made from: the spec file's content, or the focus text. */
function planSourceSha(ctx: ToolContext, spec: string | undefined, focus: string | undefined): string {
	if (spec) return sha256(readText(path.resolve(ctx.cfg.root, spec)) ?? "");
	return sha256(focus ?? "");
}

/**
 * Restart from any point (spec §4.3): the loop cannot know that a plan was abandoned, so it
 * reconciles. The record is KEPT when the plan file still matches it and the spec is
 * unchanged (the loop continues from the recorded step); it is DROPPED — with the reason —
 * when the plan file is missing or differs, or the spec file differs. A record whose analyst
 * is running is in flux and is left alone.
 */
export function reconcilePlanRecord(ctx: ToolContext, state: DispatchState): { rec: PlanRecord | null; dropped?: string } {
	const rec = readPlanRecord(ctx.stateDir);
	if (!rec) return { rec: null };
	if (state[rec.key]?.status === "running") return { rec };
	let reason: string | undefined;
	const planText = readText(rec.planPath);
	if (rec.planSha !== "" && planText === null) reason = "the plan file is missing";
	else if (rec.planSha !== "" && sha256(planText ?? "") !== rec.planSha) reason = "the plan file differs from the recorded plan";
	else if (rec.spec && planSourceSha(ctx, rec.spec, undefined) !== rec.sourceSha) reason = `the spec ${rec.spec} changed since the plan was made`;
	if (!reason) return { rec };
	dropPlanRecord(ctx.stateDir);
	console.warn(`devloop: plan record dropped: ${reason}`);
	return { rec: null, dropped: reason };
}

/** The current plan of a record (an absent file parses as an empty plan). */
const planOf = (rec: PlanRecord): Plan => parsePlan(readText(rec.planPath) ?? "");

/** The next step of the plan loop as an instruction; `stop` = the budget is spent (ask the user). */
function planNext(ctx: ToolContext, rec: PlanRecord, plan: Plan): { step: PlanStep; text: string; stop: boolean } {
	const step = nextPlanStep(rec, plan, planStagesOf(ctx));
	const max = ctx.cfg.plan.maxRounds;
	if (step.kind === "approved") return { step, stop: false, text: "the plan is APPROVED — raise its tickets (gh issue create, the ticket text verbatim, in plan order)." };
	if (step.kind === "analyst") {
		// The no-progress stop (ticket #181), at any round: three rounds in a row owe the same.
		const stuck = noProgress(rec, planOwes(rec, plan, planStagesOf(ctx)));
		if (stuck) {
			// Named in plan order: the lint errors, the tickets, then the plan stages.
			const items = [
				...stuck.lint,
				...plan.tickets.filter((t) => stuck.changes.includes(ticketOwedKey(t))).map((t) => `ticket "${t.title}" (its text did not change)`),
				...stuck.changes.filter((c) => c.startsWith("plan:")).map((c) => `the plan stage ${c.split(":")[1]} (the plan file did not change)`),
			];
			const shown = items.slice(0, 8).join("; ") + (items.length > 8 ? `; and ${items.length - 8} more` : "");
			return { step, stop: true, text: `${step.reason}, and round ${rec.round} made NO PROGRESS — ${stuck.lint.length > 0 ? "the same lint errors" : "CHANGES on the same unchanged items"} ${stuck.streak} rounds in a row: ${shown} — STOP: raise no ticket, tell the user what the plan still owes, and wait for a decision (the BLOCKED analyst path).` };
		}
		if (max > 0 && rec.round >= max) {
			return { step, stop: true, text: `${step.reason}, and plan.max_rounds (${max}) is reached — STOP: raise no ticket, tell the user what the plan still owes, and wait for a decision (the BLOCKED analyst path).` };
		}
		const again = rec.spec ? `devloop_dispatch {role: "analyst", spec: "${rec.spec}"}` : `devloop_dispatch {role: "analyst", focus: <the same feedback>}`;
		// The chain resume (ticket #435): the foundation checkpoint is on disk, the tickets
		// pass never recorded — the re-dispatch runs the TICKETS pass; the round stands.
		if (rec.phase === "foundation") {
			return { step, stop: false, text: `${step.reason} — the FOUNDATION pass is on disk (the round's skeleton): re-dispatch the analyst (${again}); it runs the TICKETS pass, inserting the bodies; round ${planRoundCounter(rec.round, max)} stands.` };
		}
		return { step, stop: false, text: `${step.reason} — re-dispatch the analyst (${again}); its brief carries the findings (round ${planRoundCounter(rec.round + 1, max)}).` };
	}
	if (step.kind === "prose-fix") {
		// Ticket #416: the structure is accepted, the wording is not — a bounded wording-fix
		// pass, never `plan-invalid`. Two consecutive passes leaving the SAME findings stop
		// the loop on the BLOCKED analyst path, naming the stubborn units.
		const prose = rec.prose ?? [];
		const stuck = proseFixStuck(rec);
		if (stuck) {
			const shown = stuck.findings.slice(0, 8).join("; ") + (stuck.findings.length > 8 ? `; and ${stuck.findings.length - 8} more` : "");
			return { step, stop: true, text: `the plan's prose lint is red and ${stuck.streak} consecutive wording-fix passes left the SAME findings — STOP: raise no ticket, tell the user these units stayed stubborn — ${shown} — and wait for a decision (the BLOCKED analyst path).` };
		}
		// The backstop binds the pass exactly as it binds every round (spec §8): a pass whose
		// findings MOVED keeps the streak at 1, so the stuck stop above can never fire — the
		// round budget is the only remaining bound. Without it the loop re-dispatches forever.
		if (max > 0 && rec.round >= max) {
			return { step, stop: true, text: `the plan's prose lint is red (${prose.length} finding(s)), and plan.max_rounds (${max}) is reached — STOP: raise no ticket, tell the user what the plan still owes, and wait for a decision (the BLOCKED analyst path).` };
		}
		const again = rec.spec ? `devloop_dispatch {role: "analyst", spec: "${rec.spec}"}` : `devloop_dispatch {role: "analyst", focus: <the same feedback>}`;
		return { step, stop: false, text: `the plan's prose lint is red (${prose.length} finding(s)) but its structure is GREEN — a wording-fix pass, not a new round: re-dispatch the analyst (${again}); its brief quotes the findings and keeps everything else byte-stable.` };
	}
	if (step.kind === "ticket-stage") return { step, stop: false, text: `${step.pending.length} planned ticket(s) await the ticket stage ${step.stage} — devloop_dispatch {stage: "${step.stage}"}.` };
	return { step, stop: false, text: `every planned ticket is accepted; the whole plan awaits the plan stage ${step.stage} — devloop_dispatch {stage: "${step.stage}"}.` };
}

/** Is a child of the plan loop (the analyst, or a ticket/plan stage) in flight? */
function planChildRunning(ctx: ToolContext, state: DispatchState, rec: PlanRecord): boolean {
	const names = allStages(ctx.cfg).filter((s) => s.at !== "review").map((s) => `stage-${s.name}`);
	// The chained tickets pass (ticket #435) runs under `<analyst key>-tickets`. Ticket
	// #438: a chain member is attributed by its `chainOf` tag — a foreign chain child
	// squatting this record's key (a spec slug ending in `-tickets`) is NOT this
	// record's child. An untagged entry reads by the legacy suffix rule, exactly as today.
	return Object.entries(state).some(([k, e]) => {
		if (e.status !== "running") return false;
		if (e.chainOf !== undefined) return e.chainOf === rec.key;
		return k === rec.key || k === `${rec.key}-tickets` || names.some((n) => k === n || k.startsWith(`${n}-t`));
	});
}

/** The stop gate's view of the plan loop: undefined unless a plan is drafted. */
function planWorkOf(ctx: ToolContext, state: DispatchState): PlanWork | undefined {
	const rec = reconcilePlanRecord(ctx, state).rec;
	if (!rec || rec.state !== "drafted") return undefined;
	const next = planNext(ctx, rec, planOf(rec));
	const fp = `${rec.round}:${rec.planSha.slice(0, 12)}:${next.step.kind}:${"pending" in next.step ? next.step.pending.length : 0}`;
	return planChildRunning(ctx, state, rec) || next.stop ? { fp } : { next: next.text, fp };
}

/** The status tool's `## Plan` section ([] when there is no plan record). */
function planStatusBlock(ctx: ToolContext, state: DispatchState): string[] {
	const { rec, dropped } = reconcilePlanRecord(ctx, state);
	if (!rec) return dropped ? ["## Plan", `plan record dropped: ${dropped} — start fresh (dispatch the analyst).`, ""] : [];
	const plan = planOf(rec);
	const next = planNext(ctx, rec, plan);
	const stages = planStagesOf(ctx);
	const prose = rec.prose ?? [];
	const show = (m: ReviewMark | undefined, sha: string): string => (m && m.sha === sha ? (m.result === "APPROVE" ? "accepted" : `changes (${m.report})`) : "pending");
	const rows = plan.tickets.map((t, idx) => `| ${idx + 1} | ${t.title} | ${stages.ticket.map((st) => `${st.name}: ${show(rec.tickets[st.name]?.[ticketKey(t.title)], sha256(t.text))}`).join("; ") || "-"} |`);
	const whole = stages.plan.map((st) => `${st.name}: ${show(rec.plans[st.name], rec.planSha)}`);
	return [
		"## Plan",
		`${rec.planPath} · ${rec.state.toUpperCase()} · round ${planRoundCounter(rec.round, ctx.cfg.plan.maxRounds)}${rec.phase === "foundation" ? " · FOUNDATION pass on disk — tickets pending" : ""} · lint ${rec.lint.length === 0 ? "green" : `RED (${rec.lint.length})`}${prose.length > 0 ? ` · prose RED (${prose.length})` : ""}${whole.length > 0 ? ` · ${whole.join("; ")}` : ""}`,
		...rec.lint.map((e) => `- ${e}`),
		...(prose.length > 0 ? ["prose findings (a wording fix, not plan-invalid):", ...prose.map((p) => `- ${p}`)] : []),
		...(rows.length > 0 ? ["| n | planned ticket | ticket stages |", "|---|---|---|", ...rows] : []),
		planChildRunning(ctx, state, rec) ? "Next: wait — a plan child is running." : `Next: ${next.text}`,
		"",
	];
}

/** Recompute `state` (drafted/approved) of the stored record from the current plan. */
function settlePlanState(ctx: ToolContext): PlanRecord | null {
	return updatePlanRecord(ctx.stateDir, (rec) => {
		if (!rec) return null;
		rec.state = nextPlanStep(rec, planOf(rec), planStagesOf(ctx)).kind === "approved" ? "approved" : "drafted";
		return rec;
	});
}

/**
 * The status tool's `## Ledger` section (ticket #193): [] when `docs.prd` is unset (the
 * feature is dormant); otherwise the header plus the SHARED render lines — the per-section
 * done/merged state, the gap count and the path, read from the WORKING TREE (the file the
 * implementer ticks). An absent, unreadable, unparseable ledger — or docs keys that cannot
 * resolve — degrades to ONE warning line: the status never fails on the ledger.
 */
function ledgerStatusBlock(ctx: ToolContext): string[] {
	const docs = resolveDocsPaths(ctx.cfg);
	if (docs.status === "off") return [];
	if (docs.status === "error") return ["", "## Ledger", `ledger: ${docs.error}`];
	const rel = path.relative(ctx.cfg.root, docs.ledger);
	const shown = rel === "" || rel.startsWith("..") ? docs.ledger : rel;
	return ["", "## Ledger", ...renderLedgerLines(shown, readDocFile(docs.ledger))];
}

/** Append a tool-decided block to a finished entry's stored report. */
function appendToReport(ctx: ToolContext, key: string, block: string): void {
	updateState(ctx.stateDir, (s) => {
		const e = s[key];
		if (e && e.status !== "running") e.report = `${(e.report ?? "").replace(/\n+$/, "")}\n${block}`;
	});
}

/**
 * The tracker's open issue numbers for the plan lint's `Depends on #<n>` rule (ticket
 * #190): ONE `gh issue list` read. `null` when the tracker cannot be read — the lint then
 * accepts `#<n>` entries structurally, because dependency states are enforced at dispatch
 * (the filed ticket body's own `Depends on` line), never in the lint.
 */
function openIssueNumbers(repoSlug: string): Set<number> | null {
	try {
		return new Set(listOpenIssues(repoSlug).map((i) => i.number));
	} catch {
		return null;
	}
}

/**
 * The plan lint at the analyst completion (spec §4.2): the docs surface, the covered
 * headings, the stamp and the open-issue set the lint needs — assembled ONCE for the
 * foundation checkpoint and the round recorder alike (ticket #435). `text` is the plan
 * file as it stands; a null text (no file) is the CALLER's error, never the lint's.
 */
function lintPlanText(ctx: ToolContext, text: string, spec: string | undefined, focus: string | undefined, values: VarValues): { lint: string[]; prose: string[] } {
	const plan = parsePlan(text);
	const specText = spec ? readText(path.resolve(ctx.cfg.root, spec)) : null;
	// The docs surface (spec-ledger §4, ticket #191): in ledger mode the covered headings
	// are EVERY docs.prd file's ##/### headings (the coverage rule moved to the ledger);
	// without docs.prd, the dispatched spec's headings, as today. A resolver error
	// replaces the checks: it rides as the lint error, and no mode check coexists.
	const docs = docsLedger(ctx, values, focus);
	// An entry that RESOLVES but cannot be read must not hollow out the heading list
	// silently: an empty list would pass ANY ledger section in mode 1 (review-191
	// round 2). One named docsError-class error replaces the mode checks instead —
	// the posture the unparseable base ledger takes.
	const unreadablePrd: string[] = [];
	const prdHeadings = docs.surface ? docs.surface.prd.flatMap((p) => {
		const t = readText(p);
		if (t === null) unreadablePrd.push(p);
		return t === null ? [] : specHeadings(t);
	}) : null;
	const headings = prdHeadings ?? (specText !== null ? specHeadings(specText) : undefined);
	const lintResult = lintPlan(plan, {
		specHeadings: docs.error ? undefined : headings,
		ledger: docs.error || !docs.surface ? undefined : docs.surface.base ? { mode: "later", base: docs.surface.base } : { mode: "first" },
		docsError: (docs.error ?? unreadableDocsError("prd", unreadablePrd)) ?? undefined,
		design: !!ctx.cfg.plan.designDirection,
		stamp: formatStamp(values) ?? undefined,
		unresolved: ctx.cfg.plan.designDirection ? expand(ctx.cfg.plan.designDirection, values).missing : [],
		openIssues: openIssueNumbers(ctx.repoSlug),
		prose: proseRules(ctx.cfg.prose),
	});
	// Ticket #416: `plan-invalid` is driven by the STRUCTURAL list alone; the prose
	// findings ride the wording-fix pass and never kill the round.
	return { lint: lintResult.structural, prose: lintResult.prose };
}

/**
 * The analyst finished (spec §4.2): lint the plan — the machine, no model time — and store
 * the plan record. A red STRUCTURAL lint is the result `plan-invalid`; the next step rides
 * the report. The prose findings (ticket #416) never invalidate the round on their own:
 * they ride a bounded wording-fix pass, and a pass that ran finalises the chain recorded
 * in the record (`wordingFix` carries the findings the pass was given). A BLOCKED,
 * interrupted or crashed analyst changes no record. An analyst that ended normally
 * with no valid STATUS line (`no-status`) is judged by its work: a plan file that CHANGED
 * in this run is the round's result (`before` = the file's text at dispatch, null = no
 * file), and the lint decides the rest as for any round.
 *
 * The ROUND STAY (ticket #435): a foundation checkpoint (phase `"foundation"`) already
 * claimed the round — the chained tickets pass records the round WITHOUT advancing it;
 * every other recording advances the round, as before. Every recorded round carries the
 * phase `"tickets"`: the round is recorded through the tickets pass.
 *
 * `recordKey`: the record's identity. The chained tickets child completes under
 * `<base>-tickets`, but the record it writes is the ANALYST's record — the base key — so
 * the next dispatch finds its own record and routes the chain onward.
 */
function analystCompletion(planPath: string, spec: string | undefined, focus: string | undefined, values: VarValues = {}, before?: string | null, wordingFix?: string[], recordKey?: string): CompletionFn {
	return async (ctx, key, entry) => {
		const recKey = recordKey ?? key;
		const text = readText(planPath);
		if (readState(ctx.stateDir)[key]?.status === "no-status" && before !== undefined && text !== null && text !== before) {
			provedDone(ctx, key, entry, `the plan file ${planPath} changed in this run`);
		}
		if (readState(ctx.stateDir)[key]?.status !== "done") return;
		const plan = parsePlan(text ?? "");
		const { lint, prose } = text === null
			? { lint: [`the analyst left no plan file at ${planPath}`], prose: [] }
			: lintPlanText(ctx, text, spec, focus, values);
		const sourceSha = planSourceSha(ctx, spec, focus);
		updatePlanRecord(ctx.stateDir, (prev) => {
			const same = prev && prev.key === recKey && prev.sourceSha === sourceSha;
			// The round stay (ticket #435): a foundation checkpoint already claimed the
			// round — the chained tickets pass records it without advancing.
			const round = same ? (prev.phase === "foundation" ? prev.round : prev.round + 1) : 1;
			// The wording-fix chain (ticket #416): a pass that ran finalises the chain —
			// findings equal to the ones it was given bump the streak, moved findings reset
			// it. A FULL round (or a different plan) writes NO chain: the field drops off
			// the record, and the next fix pass restarts the count. The marker is the
			// fixPass round record: the fix counter stays honest, and the no-progress stop
			// never miscounts a wording fix as a repeated round.
			let proseFix: ProseFixChain | undefined;
			if (same && wordingFix) {
				const advanced = [...prose].sort().join("\n") !== [...wordingFix].sort().join("\n");
				proseFix = { round, findings: prose, streak: advanced ? 1 : (prev!.proseFix?.streak ?? 0) + 1 };
			}
			return {
				key: recKey,
				spec,
				sourceSha,
				planPath,
				planSha: text === null ? "" : sha256(text),
				state: "drafted",
				round,
				lint,
				prose,
				phase: "tickets",
				...(proseFix ? { proseFix } : {}),
				tickets: same ? prev.tickets : {},
				plans: same ? prev.plans : {},
				...(Object.keys(values).length > 0 ? { vars: values } : {}),
				...(same && prev.owed ? { owed: prev.owed } : {}),
				at: Date.now(),
			};
		});
		const rec = settlePlanState(ctx)!;
		const next = planNext(ctx, rec, plan);
		appendToReport(ctx, key, [
			"",
			"## Plan loop (decided by the tool)",
			`Round ${planRoundCounter(rec.round, ctx.cfg.plan.maxRounds)} · ${plan.tickets.length} ticket(s) · lint ${lint.length === 0 ? "GREEN" : `RED — plan-invalid (${lint.length} error(s))`}${prose.length > 0 ? ` · prose RED (${prose.length} finding(s)) — a wording fix, the round stands` : ""}`,
			...lint.map((e) => `- ${e}`),
			...prose.map((e) => `- ${e}`),
			`Next: ${next.text}`,
		].join("\n"));
	};
}

/**
 * The FOUNDATION pass's completion (ticket #435): the pass is done when its marker content
 * is on disk (`foundationComplete`: the ledger section in first-slice mode, the design
 * direction when configured, the title outline). Done: write the round's checkpoint — the
 * record carries the phase, so the chain survives a dead tickets child — and CHAIN the
 * tickets child, which inserts the bodies and records the round. Dead: change no record
 * (the dead-analyst contract); the report names the re-dispatch, which runs the FOUNDATION
 * pass only, never the tickets pass.
 */
function foundationCompletion(
	planPath: string,
	spec: string | undefined,
	focus: string | undefined,
	values: VarValues,
	before: string | null | undefined,
	markers: { ledger: boolean; design: boolean },
	role: SpawnRole,
	ticketsTask: string,
	signal: AbortSignal | undefined,
	onUpdate: AgentToolUpdateCallback<unknown> | undefined,
): CompletionFn {
	return async (ctx, key, entry) => {
		const text = readText(planPath);
		if (readState(ctx.stateDir)[key]?.status === "no-status" && before !== undefined && text !== null && text !== before) {
			provedDone(ctx, key, entry, `the plan file ${planPath} changed in this run`);
		}
		if (readState(ctx.stateDir)[key]?.status !== "done") return;
		const plan = parsePlan(text ?? "");
		if (!foundationComplete(plan, markers)) {
			// Name ONLY the markers actually missing — an outline without the design section
			// is not the same failure as an empty file.
			const missing = [
				markers.ledger && plan.ledger === null ? "the ledger section" : null,
				markers.design && plan.designDirection === null ? "the design direction" : null,
				plan.tickets.length === 0 ? "the ticket-title outline" : null,
			].filter((m): m is string => m !== null);
			appendToReport(ctx, key, [
				"",
				"## Plan loop (decided by the tool)",
				text === null
					? `The FOUNDATION pass left no markers on disk — the plan file ${planPath} does not exist.`
					: `The FOUNDATION pass left no markers on disk — the plan file is missing: ${missing.join(", ")}.`,
				"No record is written; the round is not spent. Re-dispatch the analyst: the re-dispatch runs the FOUNDATION pass only, never the tickets pass.",
			].join("\n"));
			return;
		}
		// The checkpoint: the record keeps the chain position until the tickets pass records
		// the round. The lint is the REAL lint of the skeleton — an outline-only file lints
		// red (the loop stays on the analyst path), a complete skeleton lints honestly.
		const sourceSha = planSourceSha(ctx, spec, focus);
		const { lint, prose } = lintPlanText(ctx, text ?? "", spec, focus, values);
		updatePlanRecord(ctx.stateDir, (prev) => {
			const same = prev && prev.key === key && prev.sourceSha === sourceSha;
			return {
				key,
				spec,
				sourceSha,
				planPath,
				planSha: text === null ? "" : sha256(text),
				state: "drafted",
				round: same ? prev!.round : 1,
				lint,
				prose,
				phase: "foundation",
				tickets: same ? prev!.tickets : {},
				plans: same ? prev!.plans : {},
				...(Object.keys(values).length > 0 ? { vars: values } : {}),
				...(same && prev!.owed ? { owed: prev!.owed } : {}),
				at: Date.now(),
			};
		});
		// Chain the tickets pass: it inserts the bodies under the headings and records the
		// round — the round-stay rule of analystCompletion reads this checkpoint.
		const ticketsKey = `${key}-tickets`;
		// Ticket #438: never chain onto a key a running entry holds — a spec slug ending
		// in `-tickets` makes this chain's slot another spec's base key. Overwriting it
		// would trip the generation guard on the chained child's terminal write and its
		// round record would never land. The checkpoint stands (phase "foundation"): the
		// next dispatch resumes the tickets pass, and the running entry is untouched.
		if (readState(ctx.stateDir)[ticketsKey]?.status === "running") {
			appendToReport(ctx, key, [
				"",
				"## Plan loop (decided by the tool)",
				"The FOUNDATION pass is on disk — the markers are there and the title outline stands.",
				`The TICKETS pass was NOT chained: the key '${ticketsKey}' is held by a running entry (a spec slug ending in '-tickets' collides with a chain slot). The checkpoint stands — the next dispatch resumes the tickets pass.`,
			].join("\n"));
			return;
		}
		const ticketsEntry: DispatchEntry = { pid: 0, role: role.name, worktree: ctx.cfg.root, startedAt: Date.now(), status: "running", chainOf: key };
		persistEntry(ctx, ticketsKey, ticketsEntry);
		const ac = spawnAndTrack(ctx, ticketsKey, role, { task: ticketsTask, worktree: ctx.cfg.root, signal, onUpdate });
		// The chained child records under the BASE key: the record is the analyst's, not the
		// tickets child's — the next dispatch must find it and route the chain onward.
		attachCompletion(ctx, ac.promise, ticketsKey, ticketsEntry, analystCompletion(planPath, spec, focus, values, text, undefined, key));
		appendToReport(ctx, key, [
			"",
			"## Plan loop (decided by the tool)",
			"The FOUNDATION pass is on disk — the markers are there and the title outline stands.",
			`Chained the TICKETS pass (${ticketsKey}): it inserts the ticket bodies and records the round.`,
		].join("\n"));
	};
}

/**
 * Dispatch a `ticket` or a `plan` stage of the plan loop (spec §4.3). The loop's order is
 * enforced here: a stage runs only when `nextPlanStep` names it. A ticket stage spawns one
 * child per ticket that has no result for its current text (at most `implementers.max` at a
 * time, in the background); a plan stage spawns one child for the whole plan.
 */
async function dispatchPlanStage(ctx: ToolContext, stage: StageSpec, role: SpawnRole, signal: AbortSignal | undefined, onUpdate: AgentToolUpdateCallback<unknown> | undefined): Promise<AgentToolResult<DispatchDetails | undefined>> {
	const err = (m: string): AgentToolResult<DispatchDetails | undefined> => ({ ...text(m), isError: true });
	if (role.contract === "status") return err(`stage '${stage.name}': the role '${role.name}' has contract "status"; a stage needs "verdict" or "score"`);
	if (role.contract === "score" && !stage.rubric) return err(`stage '${stage.name}': the role '${role.name}' has contract "score" but the stage has no rubric`);
	const state = reconcileState(ctx.stateDir).state;
	const { rec, dropped } = reconcilePlanRecord(ctx, state);
	if (!rec) return err(`stage '${stage.name}': there is no plan record${dropped ? ` (plan record dropped: ${dropped})` : ""} — dispatch the analyst first`);
	const prefix = `stage-${stage.name}`;
	const busy = Object.entries(state).filter(([k, e]) => (k === prefix || k.startsWith(`${prefix}-t`)) && e.status === "running");
	if (busy.length > 0) return err(`stage '${stage.name}' is already running (${busy.map(([k]) => k).join(", ")}). In-flight: ${inFlightList(state)}`);
	const plan = planOf(rec);
	const next = planNext(ctx, rec, plan);
	const want = stage.at === "ticket" ? "ticket-stage" : "plan-stage";
	if (next.step.kind !== want || next.step.stage !== stage.name) {
		return err(`stage '${stage.name}' is not the next step of the plan loop. Next: ${next.text}`);
	}
	const design = plan.designDirection ? `\n\nThe plan's design direction (context):\n${plan.designDirection}` : "";
	const brief = (task: string): string =>
		assembleRoleBrief({ role: role.name, contract: role.contract, cwd: ctx.cfg.root, baseBranch: ctx.cfg.baseBranch, spec: rec.spec, task, rubric: stage.rubric, needsImage: stage.needsImage, textMode: role.textMode, style: resolveStyleBlock(ctx.cfg.root, ctx.cfg.prose, role.name) });

	if (next.step.kind === "plan-stage") {
		const key = prefix;
		const entry: DispatchEntry = { pid: 0, role: role.name, worktree: ctx.cfg.root, startedAt: Date.now(), status: "running", contract: role.contract };
		persistEntry(ctx, key, entry);
		const planSha = rec.planSha;
		const ac = spawnAndTrack(ctx, key, role, {
			task: brief(`Review the WHOLE ticket plan at \`${rec.planPath}\`${rec.spec ? ` against the spec \`${rec.spec}\`` : ""}. Every ticket in it was already accepted alone; judge the SET. Read the plan file in full.`),
			worktree: ctx.cfg.root,
			signal,
			onUpdate,
		});
		attachCompletion(ctx, ac.promise, key, entry, planStageCompletion(stage, role, (r, mark) => {
			r.plans[stage.name] = { ...mark, sha: planSha };
		}, `the whole plan (${plan.tickets.length} tickets)`));
		return dispatchReceipt(ctx, role.name, key, undefined, entry, { plan: rec.planPath });
	}

	// ---- ticket stage: one child per pending ticket, a bounded pool in the background.
	const pendingTitles = new Set(next.step.pending.map(ticketKey));
	const jobs = plan.tickets.map((t, idx) => ({ t, idx })).filter((j) => pendingTitles.has(ticketKey(j.t.title)));
	const runOne = async (job: (typeof jobs)[number]): Promise<void> => {
		const key = `${prefix}-t${job.idx + 1}`;
		const entry: DispatchEntry = { pid: 0, role: role.name, worktree: ctx.cfg.root, startedAt: Date.now(), status: "running", contract: role.contract };
		persistEntry(ctx, key, entry);
		const sha = sha256(job.t.text);
		const ac = spawnAndTrack(ctx, key, role, {
			task: brief(`Review ONE planned ticket (ticket ${job.idx + 1} of ${plan.tickets.length} in the plan at \`${rec.planPath}\`). Judge this ticket ALONE, as the implementer who will receive it and nothing else. Do not review the other tickets.\n\n${job.t.text}${design}`),
			worktree: ctx.cfg.root,
			signal,
			onUpdate,
		});
		const res = await ac.promise;
		await completeChild(ctx, key, entry, planStageCompletion(stage, role, (r, mark) => {
			(r.tickets[stage.name] ??= {})[ticketKey(job.t.title)] = { ...mark, sha };
		}, `ticket "${job.t.title}"`), res);
	};
	const queue = [...jobs];
	const worker = async (): Promise<void> => {
		for (let job = queue.shift(); job; job = queue.shift()) {
			if (signal?.aborted) return;
			await runOne(job);
		}
	};
	void Promise.all(Array.from({ length: Math.max(1, Math.min(ctx.cfg.implementers.max, jobs.length)) }, worker)).catch(() => {
		/* runOne never rejects: completeChild guards its own failures */
	});
	return text([
		`DISPATCHED stage ${stage.name} (${role.name}) -> ${jobs.length} ticket review(s), at most ${ctx.cfg.implementers.max} at a time`,
		...jobs.map((j) => `  ${prefix}-t${j.idx + 1}: "${j.t.title}"`),
		`  reports: ${ctx.paths.reportsDir}/${prefix}-t<n>.md (written as each child finishes)`,
		"  The children run in the BACKGROUND; this session stays free. Poll devloop_status to collect the reports; its Plan section names the next step.",
	].join("\n"));
}

/** Settle one plan-loop stage child: the tool decides, marks the record, appends the result. */
function planStageCompletion(stage: StageSpec, role: SpawnRole, mark: (rec: PlanRecord, m: Omit<ReviewMark, "sha">) => void, what: string): CompletionFn {
	return async (ctx, key, _entry, res) => {
		if (res.aborted) return;
		const cur = readState(ctx.stateDir)[key];
		if (!cur || cur.status === "interrupted") return;
		const judged = judgeStageRun(stage, role, res, cur.status);
		if (!judged) return;
		updatePlanRecord(ctx.stateDir, (rec) => {
			if (rec) mark(rec, { result: judged.result, report: reportFilePath(ctx, key) });
			return rec;
		});
		const rec = settlePlanState(ctx);
		appendToReport(ctx, key, [
			"",
			"## Stage result (decided by the tool)",
			`Stage ${stage.name} · ${what}`,
			...judged.lines,
			...(rec ? [`Plan: ${rec.state}`] : []),
			"",
			judged.result === "APPROVE" ? "VERDICT: APPROVE" : "VERDICT: CHANGES REQUIRED",
		].join("\n"));
	};
}

/**
 * Settle a stage run (spec §2.1, §3.2 rule 4): the TOOL decides the result, appends it to
 * the stored report in the reviewer's own vocabulary (so the #172 mission path reads a
 * stage report like a review report), stores the record, and applies the round budget.
 * An interrupted or crashed child changes no record — it is re-dispatched, not judged.
 */
function stageCompletion(stage: StageSpec, role: SpawnRole, ticket: number, branch: string, fp: Fingerprint, prev: StageRecord | undefined): CompletionFn {
	return async (ctx, key, _entry, res, warns) => {
		if (res.aborted) return;
		const cur = readState(ctx.stateDir)[key];
		if (!cur || cur.status === "interrupted") return;
		const judged = judgeStageRun(stage, role, res, cur.status);
		if (!judged) return;
		const { result, lines } = judged;
		const round = result === "CHANGES" ? (prev?.round ?? 0) + 1 : 0;
		const summary = [
			"",
			"## Stage result (decided by the tool)",
			`Stage ${stage.name} · ticket #${ticket} · judged commit ${fp.sha.slice(0, 9)}${result === "CHANGES" ? ` · round ${round}/${stage.maxRounds}` : ""}${role.textMode ? ` · ${TEXT_MODE_MARK}` : ""}`,
			...lines,
			"",
			result === "APPROVE" ? "VERDICT: APPROVE" : "VERDICT: CHANGES REQUIRED",
		].join("\n");
		updateState(ctx.stateDir, (s) => {
			const e = s[key];
			if (e && e.status !== "running") e.report = `${(e.report ?? "").replace(/\n+$/, "")}\n${summary}`;
		});
		const record: StageRecord = { stage: stage.name, ticket, branch, result, round, sha: fp.sha, fingerprint: fp.fingerprint, report: reportFilePath(ctx, key), at: Date.now(), ...(role.textMode ? { textMode: true } : {}) };
		if (result === "CHANGES" && round >= stage.maxRounds) {
			const findings = `${res.finalText.slice(-4000)}\n${summary}`;
			try {
				if (stage.required) {
					setLifecycleLabel(ctx.repoSlug, ticket, "dl/blocked");
					addComment(ctx.repoSlug, ticket, `devloop: BLOCKED — the required stage \`${stage.name}\` asked for changes ${round} time(s) (max_rounds ${stage.maxRounds}). A human decision is needed. The last findings:\n\n${findings}`);
				} else {
					addComment(ctx.repoSlug, ticket, `devloop: the non-required stage \`${stage.name}\` asked for changes ${round} time(s) (max_rounds ${stage.maxRounds}). Its findings are PARKED here and the ticket proceeds:\n\n${findings}`);
					record.parked = true;
				}
			} catch (e) {
				warns.push(`stage ${stage.name} budget action failed: ${e instanceof Error ? e.message : String(e)}`);
			}
		}
		putStageRecord(ctx.stateDir, record);
	};
}

/** What the dispatching session contributes to model selection. */
export interface DispatchSession {
	/** The parent session's live model as a `--model` value. */
	parentModel?: string;
	/** pi's model registry (`ctx.modelRegistry.getAvailable()`), reduced to what selection reads. */
	registry?: readonly RegistryModel[];
}

/** A role as it is spawned: the definition with its SELECTED model, thinking level and mode. */
type SpawnRole = RoleDef & { thinking?: string; textMode: boolean };

/** Bound of one model probe (spec §1.7). */
const PROBE_TIMEOUT_MS = 30_000;
/** Probe results, cached per model for the session (the process). */
const probeCache = new Map<string, boolean>();

/** One short headless pi run on `model`: true when it answers within the bound. */
async function probeModel(ctx: ToolContext, model: string): Promise<boolean> {
	const hit = probeCache.get(model);
	if (hit !== undefined) return hit;
	const ac = new AbortController();
	const timer = setTimeout(() => ac.abort(), PROBE_TIMEOUT_MS);
	const res = await spawnPi({ task: "Reply with the single word OK.", model, cwd: ctx.cfg.root, signal: ac.signal });
	clearTimeout(timer);
	const ok = !res.aborted && res.exitCode === 0 && res.finalText.trim() !== "";
	probeCache.set(model, ok);
	return ok;
}

async function dispatchImpl(ctx: ToolContext, params: DispatchParams, signal: AbortSignal | undefined, onUpdate: AgentToolUpdateCallback<unknown> | undefined, session: DispatchSession = {}): Promise<AgentToolResult<DispatchDetails | undefined>> {
	// A stage names its role (spec 2026-12-09 §2.2): a differing `role` argument is an error.
	let stage: StageSpec | undefined;
	if (params.stage !== undefined) {
		stage = allStages(ctx.cfg).find((s) => s.name === params.stage);
		if (!stage) {
			return { ...text(`Unknown stage '${params.stage}'. Configured stages: ${allStages(ctx.cfg).map((s) => `${s.name} (${s.at})`).join(", ") || "(none)"}`), isError: true };
		}
		if (params.role !== undefined && params.role !== stage.role) {
			return { ...text(`stage '${stage.name}' runs the role '${stage.role}'; the \`role\` argument '${params.role}' differs (omit it)`), isError: true };
		}
	}
	const roleName = stage?.role ?? params.role;
	if (!roleName) return { ...text("devloop_dispatch requires `role` (or `stage`)"), isError: true };
	// The session folders (spec 2026-12-10-state-dir-variables §3.3, §3.4). Both checks run
	// only when `notes_dir` / `reports_dir` name a variable: a loop without one is unchanged.
	if (Object.keys(ctx.session.vars).length > 0) {
		const change = changedVar(ctx.session, ctx.cfg);
		if (change) return { ...text(`no child is dispatched: ${changedLine(change)}. Children that already run finish into the recorded folders.`), isError: true };
		if (params.ticket !== undefined) {
			const other = scopeMismatch(ctx.session, parseStamp((await findOpenTicket(ctx.repoSlug, params.ticket))?.body ?? ""));
			if (other) {
				return { ...text(`ticket #${params.ticket} belongs to another scope: its multipi:vars line gives ${other.name}=${other.ticket}, and this session's notes and reports folders use ${other.name}=${other.session}. No child is dispatched; start a session for ${other.name}=${other.ticket} to work on it.`), isError: true };
			}
		}
	}
	const found = findRole(ctx.bundledAgentsDir, roleName, ctx.projectAgentsDir, ctx.baseRoles);
	if (!found) {
		return { ...text(`Unknown role '${roleName}'. Available roles: ${findRoleNames(ctx).join(", ") || "(none)"}`), isError: true };
	}
	if (found.name === "scenario-judge") {
		return { ...text("scenario-judge is spawned by the scenario stage of the gate; it is never dispatched."), isError: true };
	}
	// The preamble gate (#285, probe-only per #306): a configured children.preamble that
	// cannot be read is a dispatch error naming the path. It fires before model selection
	// (which may spawn a probe) and before any worktree/label side effect. The gate probes
	// ONLY the preamble: the directory's AGENTS.md is read where the brief wrap needs it,
	// at spawn. spawnAndTrack re-resolves the same path against the same base, so the
	// gate's verdict and the child's context always agree.
	const preambleGate = probePreamble(ctx.cfg.children.preamble, ctx.cfg.root);
	if (!preambleGate.ok) return { ...text(preambleGate.error), isError: true };
	// Model selection (spec 2026-12-09 §1.6/§1.7): config > frontmatter > parent; an
	// `inputs: image` role gets a probed vision model, else it runs in text mode.
	const override = ctx.cfg.roles[found.name];
	const choice = await selectRoleModel({
		resolved: resolveRoleModel(override?.model, found.model, session.parentModel),
		wantsImage: found.inputs === "image",
		registry: session.registry ?? [],
		probe: (m) => probeModel(ctx, m),
	});
	const role: SpawnRole = { ...found, model: choice.model, thinking: override?.thinking, textMode: choice.textMode };
	if (stage) return dispatchStage(ctx, stage, role, params, signal, onUpdate);

	// ---- verifier: free-form read-only task ---------------------------------
	if (role.name === "verifier") {
		if (!params.task) return { ...text("verifier requires a `task` description"), isError: true };
		const worktree = params.worktree ?? ctx.cfg.root;
		const key = `verifier-${params.ticket ?? Date.now().toString(36)}`;
		const entry: DispatchEntry = {
			pid: 0,
			role: role.name,
			branch: params.branch,
			worktree,
			startedAt: Date.now(),
			status: "running",
		};
		persistEntry(ctx, key, entry);
		const ac = spawnAndTrack(ctx, key, role, {
			task: assembleVerifierBrief({ task: params.task, worktree, style: resolveStyleBlock(ctx.cfg.root, ctx.cfg.prose, role.name) }),
			worktree,
			signal,
			onUpdate,
			ticket: params.ticket,
		});
		attachCompletion(ctx, ac.promise, key, entry);
		return dispatchReceipt(ctx, role.name, key, params.ticket, entry, {});
	}

	// ---- analyst: spec/feedback -> ticket plan (no ticket, no capacity slot) --
	if (role.name === "analyst") {
		if (!params.spec && !params.focus) return { ...text("analyst requires `spec` (a spec path) or `focus` (operator feedback)"), isError: true };
		const state = readState(ctx.stateDir);
		pruneDead(state);
		const slug = branchSlug(params.spec ? path.basename(params.spec) : "operator-feedback") || "analysis";
		const key = `analyst-${slug}`;
		// Ticket #438: attribute a running entry by its chain tag before refusing. An
		// entry is OWN when untagged (legacy reads as today) or tagged to THIS
		// dispatch's key — a chain entry's tag names its BASE, so an own tagged chain
		// child blocks the base's re-dispatch exactly as the legacy suffix rule does.
		// An entry tagged to ANOTHER base is a foreign chain child squatting this
		// analyst's key — a spec slug ending in `-tickets` collides with a chain slot —
		// so the dispatch refuses instead of overwriting the running entry. When the
		// foreign tag's base exists, the refusal names the holder; when the base has
		// vanished (doctor repair, a hand-edit), the entry cannot be attributed, and
		// the key stays held behind the plain refusal (fail closed).
		const atKey = state[key];
		const atChain = state[`${key}-tickets`];
		const holds = (e: DispatchEntry | undefined): boolean =>
			!!e && e.status === "running" && (e.chainOf === undefined || e.chainOf === key);
		let squat: string | undefined;
		let stranded = false;
		// A foreign tag at the BASE slot: another spec's chain child squatting.
		if (atKey?.status === "running" && atKey.chainOf !== undefined && atKey.chainOf !== key) {
			if (state[atKey.chainOf] !== undefined) squat = atKey.chainOf;
			else stranded = true;
		}
		// A foreign tag at the CHAIN slot: unreachable from system-written state — a
		// chain entry at `<key>-tickets` always carries `chainOf === key` — so this
		// branch only fires on hand-planted or corrupted state. Defence anyway.
		if (squat === undefined && atChain?.status === "running" && atChain.chainOf !== undefined && atChain.chainOf !== key) {
			if (state[atChain.chainOf] !== undefined) squat = atChain.chainOf;
			else stranded = true;
		}
		if (squat !== undefined) {
			return { ...text(`the key '${key}' is held by the running tickets chain of '${squat}' — a spec slug ending in '-tickets' collides with a chain slot: wait for that chain to finish, or rename one spec. In-flight: ${inFlightList(state)}`), isError: true };
		}
		if (stranded || holds(atKey) || holds(atChain)) {
			return { ...text(`an analyst for '${slug}' is already running. In-flight: ${inFlightList(state)}`), isError: true };
		}
		const planPath = path.join(ctx.paths.notesDir, `tickets-${slug}.md`);
		// A later round of the plan loop (spec §4.3): the same source, a plan that is not
		// accepted — the brief carries what it owes. A different source starts a new plan.
		const prevPlan = reconcilePlanRecord(ctx, state).rec;
		const sameSource = prevPlan && prevPlan.key === key && prevPlan.state === "drafted" && prevPlan.sourceSha === planSourceSha(ctx, params.spec, params.focus);
		// Ticket #416: the dispatch routes on the SAME decision the loop reports — the next
		// step of the record. A prose-only red with NO review debt is a WORDING-FIX pass:
		// the brief quotes the findings and keeps everything else byte-stable. A structural
		// red OR a required stage's CHANGES takes the full round mission (nextPlanStep's
		// order), which now also carries the prose findings so one rewrite can clear
		// everything at once — the review debt is never swallowed by a fix pass.
		const prevStep = sameSource && prevPlan ? nextPlanStep(prevPlan, planOf(prevPlan), planStagesOf(ctx)) : undefined;
		const fixMode = prevStep?.kind === "prose-fix";
		const round = sameSource && !fixMode
			? { round: prevPlan!.round + 1, maxRounds: ctx.cfg.plan.maxRounds, lint: prevPlan!.lint, reports: outstandingPlanFindings(prevPlan!, planOf(prevPlan!)), prose: prevPlan!.prose ?? [] }
			: undefined;
		const wordingFix = fixMode ? prevPlan!.prose ?? [] : undefined;
		// The pass this dispatch runs (ticket #435): a foundation checkpoint on disk resumes
		// the chain at the tickets pass — the round mission never preempts it; a fix round or
		// a wording fix is the whole-plan single child (spec §8: fix rounds remain whole-plan);
		// otherwise the chain router decides (a fresh source starts at the foundation pass).
		const routed = nextAnalystPass(sameSource ? prevPlan : null);
		const pass = routed === "tickets" ? "tickets" : fixMode || round ? "full" : routed;
		// The no-progress stop (ticket #181): record what the plan owes NOW, before the analyst
		// rewrites the plan file; the next round is compared with it.
		if (sameSource) {
			const now = planOwes(prevPlan, planOf(prevPlan), planStagesOf(ctx));
			const owed = { ...now, streak: owedStreak(prevPlan.owed, now) };
			updatePlanRecord(ctx.stateDir, (rec) => (rec && rec.key === key ? { ...rec, owed } : rec));
		}
		// Variables (config-variables spec §4.1): resolved ONCE, now, and put in the brief as
		// the stamp line every ticket of the plan carries.
		const resolved = varsInUse(ctx) ? resolveVars(ctx.cfg, { spec: params.spec ? specVar(params.spec) : focusSpecVar(ctx, params.focus) }) : { values: {}, warnings: [] };
		for (const w of resolved.warnings) console.warn(`devloop: ${w}`);
		const values = resolved.values;
		// The docs-ledger surface (spec-ledger §4, ticket #191): the brief states the slice
		// rule of the DETECTED mode; focus dispatches, an unset docs.prd and unresolvable
		// docs paths carry NO ledger material (the lint and the gate own the fail-and-name
		// surfaces, spec §1).
		const docs = docsLedger(ctx, values, params.focus);
		const ledgerSlice = docs.surface
			? { path: docs.surface.ledger, mode: docs.surface.base === null ? ("first" as const) : ("next" as const) }
			: undefined;
		// The plan file as it is NOW: the completion compares the result with it (the work
		// decides, not the words). A file that is already there stays in place.
		const planBefore = readText(planPath);
		const design = ctx.cfg.plan.designDirection ? expand(ctx.cfg.plan.designDirection, values) : undefined;
		const designInBrief = !!(design && design.missing.length === 0);
		// The common brief material: the two pass briefs share it with the whole-plan brief.
		const commonAnalyst = {
			spec: params.spec,
			focus: params.focus,
			repoRoot: ctx.cfg.root,
			planPath,
			repoSlug: ctx.repoSlug,
			designDirection: designInBrief ? design!.text : undefined,
			stamp: formatStamp(values) ?? undefined,
			ledger: ledgerSlice,
			style: resolveStyleBlock(ctx.cfg.root, ctx.cfg.prose, role.name),
		};
		const analystEntry: DispatchEntry = {
			pid: 0,
			role: role.name,
			worktree: ctx.cfg.root,
			startedAt: Date.now(),
			status: "running",
		};
		persistEntry(ctx, key, analystEntry);
		if (pass === "foundation") {
			const ac = spawnAndTrack(ctx, key, role, {
				task: assembleAnalystBrief({ ...commonAnalyst, pass: "foundation" }),
				worktree: ctx.cfg.root,
				signal,
				onUpdate,
			});
			attachCompletion(ctx, ac.promise, key, analystEntry, foundationCompletion(planPath, params.spec, params.focus, values, planBefore, { ledger: ledgerSlice?.mode === "first", design: designInBrief }, role, assembleAnalystBrief({ ...commonAnalyst, pass: "tickets" }), signal, onUpdate));
			return dispatchReceipt(ctx, role.name, key, undefined, analystEntry, { plan: planPath });
		}
		const ac = spawnAndTrack(ctx, key, role, {
			task: pass === "tickets"
				? assembleAnalystBrief({ ...commonAnalyst, pass: "tickets" })
				: assembleAnalystBrief({ ...commonAnalyst, round, wordingFix: wordingFix ? { round: prevPlan!.round + 1, maxRounds: ctx.cfg.plan.maxRounds, findings: wordingFix } : undefined }),
			worktree: ctx.cfg.root,
			signal,
			onUpdate,
		});
		attachCompletion(ctx, ac.promise, key, analystEntry, analystCompletion(planPath, params.spec, params.focus, values, planBefore, wordingFix));
		return dispatchReceipt(ctx, role.name, key, undefined, analystEntry, { plan: planPath });
	}

	// ---- scenario-writer: holdout scenarios for a ticket (repo root, no worktree, no capacity slot)
	if (role.name === "scenario-writer") {
		const ticket = params.ticket;
		if (ticket === undefined) return { ...text("scenario-writer requires `ticket`"), isError: true };
		if (!scenariosOn(ctx.cfg)) {
			return { ...text("the scenario store is off in this repo's config (a `scenarios` block or `factory: dark` turns it on) — there is nowhere to write the ticket's scenarios"), isError: true };
		}
		const key = `scenario-writer-${ticket}`; // distinct from the implementer's <ticket> key
		const state = readState(ctx.stateDir);
		pruneDead(state);
		if (state[key]?.status === "running") {
			return { ...text(`a scenario-writer for #${ticket} is already running. In-flight: ${inFlightList(state)}`), isError: true };
		}
		const issue = await findOpenTicket(ctx.repoSlug, ticket);
		if (!issue) return { ...text(`ticket #${ticket} not found among open issues (already merged/closed?)`), isError: true };
		const entry: DispatchEntry = {
			pid: 0,
			role: role.name,
			worktree: ctx.cfg.root,
			startedAt: Date.now(),
			status: "running",
		};
		persistEntry(ctx, key, entry);
		const brief = assembleScenarioWriterBrief({
			ticket,
			title: issue.title,
			body: issue.body,
			storeDir: ctx.paths.scenariosDir,
			repoRoot: ctx.cfg.root,
			style: resolveStyleBlock(ctx.cfg.root, ctx.cfg.prose, role.name),
		});
		const ac = spawnAndTrack(ctx, key, role, { task: brief, worktree: ctx.cfg.root, signal, onUpdate, ticket });
		attachCompletion(ctx, ac.promise, key, entry, scenarioWriterCompletion);
		return dispatchReceipt(ctx, role.name, key, ticket, entry, {});
	}

	// ---- code-reviewer: reviews an existing pushed branch -------------------
	if (role.name === "code-reviewer") {
		const state = readState(ctx.stateDir);
		pruneDead(state);
		const ticket = params.ticket;
		if (ticket === undefined) return { ...text("code-reviewer requires `ticket` (the branch defaults to the ticket's dispatch branch)"), isError: true };
		const entry = state[String(ticket)];
		const branch = params.branch ?? entry?.branch;
		if (!branch) return { ...text(`no known branch for ticket #${ticket}; pass \`branch\``), isError: true };
		const worktree = entry?.worktree ?? worktreePath(ctx.cfg.root, ticket, ctx.paths.worktreeDir);
		const key = `review-${ticket}`;
		const reviewEntry: DispatchEntry = {
			pid: 0,
			role: role.name,
			branch,
			worktree,
			startedAt: Date.now(),
			status: "running",
		};
		persistEntry(ctx, key, reviewEntry);
		const ac = spawnAndTrack(ctx, key, role, {
			task: assembleReviewerBrief({
				branch,
				baseBranch: ctx.cfg.baseBranch,
				remote: ctx.cfg.remote,
				worktree,
				ticket,
				fastCheck: ctx.cfg.fastCheck ?? "",
				style: resolveStyleBlock(ctx.cfg.root, ctx.cfg.prose, role.name),
			}),
			worktree,
			signal,
			onUpdate,
			ticket,
			branch,
		});
		attachCompletion(ctx, ac.promise, key, reviewEntry);
		return dispatchReceipt(ctx, role.name, key, ticket, reviewEntry, {});
	}

	// ---- a project role (or the bundled plan-reviewer, dispatched by hand): the generic
	// path (spec 2026-12-09 §1) — every role but the five with a dedicated path above/below.
	if (role.name !== "implementer") {
		const ticket = params.ticket;
		if (ticket === undefined && !params.task && !params.spec && !params.focus) {
			return { ...text(`${role.name} requires at least one of \`ticket\`, \`task\`, \`spec\` or \`focus\``), isError: true };
		}
		if (role.cwd === "worktree" && ticket === undefined) {
			return { ...text(`${role.name} runs in the ticket's worktree (cwd: worktree): pass \`ticket\``), isError: true };
		}
		const state = reconcileState(ctx.stateDir).state;
		const key = `${role.name}-${ticket ?? Date.now().toString(36)}`;
		if (state[key]?.status === "running") {
			return { ...text(`${role.name} for #${ticket} is already running. In-flight: ${inFlightList(state)}`), isError: true };
		}
		const ticketEntry = ticket !== undefined ? state[String(ticket)] : undefined;
		const branch = params.branch ?? ticketEntry?.branch;
		let cwd = ctx.cfg.root;
		if (role.cwd === "worktree") {
			cwd = ticketEntry?.worktree ?? worktreePath(ctx.cfg.root, ticket!, ctx.paths.worktreeDir);
			if (!existsSync(cwd)) {
				return { ...text(`ticket #${ticket} has no worktree at ${cwd}; dispatch the implementer first`), isError: true };
			}
		}
		let issue: Issue | undefined;
		if (ticket !== undefined) {
			issue = await findOpenTicket(ctx.repoSlug, ticket);
			if (!issue) return { ...text(`ticket #${ticket} not found among open issues (already merged/closed?)`), isError: true };
		}
		const entry: DispatchEntry = {
			pid: 0,
			role: role.name,
			branch,
			worktree: cwd,
			startedAt: Date.now(),
			status: "running",
			contract: role.contract,
			...(role.textMode ? { textMode: true } : {}),
		};
		persistEntry(ctx, key, entry);
		const ac = spawnAndTrack(ctx, key, role, {
			task: assembleRoleBrief({
				role: role.name,
				contract: role.contract,
				cwd,
				baseBranch: ctx.cfg.baseBranch,
				ticket: issue ? { number: issue.number, title: issue.title, body: issue.body } : undefined,
				branch,
				task: params.task,
				spec: params.spec,
				focus: params.focus,
				textMode: role.textMode,
				style: resolveStyleBlock(ctx.cfg.root, ctx.cfg.prose, role.name),
			}),
			worktree: cwd,
			signal,
			onUpdate,
			ticket,
			branch,
		});
		attachCompletion(ctx, ac.promise, key, entry);
		return dispatchReceipt(ctx, role.name, key, ticket, entry, {});
	}

	// ---- implementer: the full deterministic pipeline -----------------------
	const ticket = params.ticket;
	if (ticket === undefined) return { ...text("implementer requires `ticket`"), isError: true };

	// Local refusals first (no GitHub dependency): busy ticket, then capacity.
	// Persisted read-modify-write: dead running entries are reclaimed to crashed (with
	// endedAt) BEFORE the busy check, so an orphaned child (the dispatch tool bound resolved
	// while the child kept running, then died) frees its ticket and slot — the stale-
	// "already running" refusal of ticket #121 can no longer happen.
	const state = reconcileState(ctx.stateDir).state;
	const prev = state[String(ticket)];
	if (prev?.status === "running") {
		return { ...text(`ticket #${ticket} already has an implementer running. In-flight: ${inFlightList(state)}`), isError: true };
	}
	// The plan loop's enforcement (spec 2026-12-09 §4.3): no ticket goes to an implementer
	// while a plan is drafted. A reconciled-away record (abandoned plan) refuses nothing.
	const planRec = reconcilePlanRecord(ctx, state).rec;
	if (planRec?.state === "drafted") {
		return { ...text(`plan-pending: the ticket plan at ${planRec.planPath} is not approved yet, so no implementer starts. Next: ${planNext(ctx, planRec, planOf(planRec)).text}`), isError: true };
	}
	const runningImplementers = Object.entries(state).filter(([, e]) => e.status === "running" && e.role === "implementer");
	const cap = ctx.cfg.implementers.max;
	if (runningImplementers.length >= cap) {
		return { ...text(`capacity full: ${runningImplementers.length}/${cap} implementers in flight: ${inFlightList(state)}. Wait for a report (or cancel a ticket) and dispatch again.`), isError: true };
	}

	// Startability rule (spec §4): with the store on, a ticket needs a valid t<ticket>- scenario
	// BEFORE any implementation can start. Local refusal (the scan is a plain read), placed with
	// the other local refusals so no worktree/label/GitHub side effect precedes it. An UNREADABLE
	// store covers nothing (fail-closed) — a broken store never starts work it cannot verify.
	if (scenariosOn(ctx.cfg) && !coveredTicketsFromScan(scanStore(ctx.paths.scenariosDir)).includes(ticket)) {
		return {
			...text(`ticket #${ticket} is not startable: the scenario store holds no valid t${ticket}- scenario covering it (dark-factory spec §4). Dispatch the scenario-writer for #${ticket} first, then re-dispatch the implementer.`),
			isError: true,
		};
	}

	const issue = await findOpenTicket(ctx.repoSlug, ticket);
	if (!issue) return { ...text(`ticket #${ticket} not found among open issues (already merged/closed?)`), isError: true };
	// The merged-dependency rule (ticket #186): a local refusal that precedes every side
	// effect — an unmerged dependency holds the ticket before any worktree, branch or label.
	const depRefusal = unmergedDepsRefusal(ctx, state, ticket, issue);
	if (depRefusal) return { ...text(depRefusal), isError: true };
	const slug = branchSlug(issue.title);
	const branch = prev?.branch ?? (slug ? `feat/${ticket}-${slug}` : `feat/${ticket}`);
	const worktree = prev?.worktree ?? worktreePath(ctx.cfg.root, ticket, ctx.paths.worktreeDir);
	ensureWorktree(ctx, branch, worktree, !prev);
	setLifecycleLabel(ctx.repoSlug, ticket, "dl/in-progress");

	const key = String(ticket);
	const entry: DispatchEntry = {
		pid: 0,
		role: role.name,
		branch,
		worktree,
		startedAt: Date.now(),
		status: "running",
	};
	const idx = runningImplementers.length; // this child's port slice position
	const reviewNote = latestComment(ctx.repoSlug, ticket);
	// Review mission (#172): a stored review report whose verdict is outstanding (non-APPROVE,
	// or no parsable verdict) states the mission in the brief — the fix round implements findings.
	const outstandingReview = storedOutstandingMission(ctx, ticket);
	const brief = assembleImplementerBrief({
		ticket,
		title: issue.title,
		worktree,
		branch,
		notes: noteFilePath(ctx, branch),
		fastCheck: ctx.cfg.fastCheck ?? "",
		heavy: path.join(ctx.scriptsDir, "heavy.sh"),
		remote: ctx.cfg.remote,
		baseBranch: ctx.cfg.baseBranch,
		portRange: portRange(ctx.cfg.heavy, idx),
		resumed: !!prev,
		reviewNote,
		outstandingReview,
		designDirection: designDirectionOnBase(ctx, ticketValues(ctx, issue.body)),
		ledger: ledgerOnBase(ctx, ticketValues(ctx, issue.body)),
		decisions: decisionsRel(ctx, ticketValues(ctx, issue.body)),
		style: resolveStyleBlock(ctx.cfg.root, ctx.cfg.prose, role.name),
	});
	persistEntry(ctx, key, entry);
	const ac = spawnAndTrack(ctx, key, role, { task: brief, worktree, signal, onUpdate });
	attachCompletion(ctx, ac.promise, key, entry, implementerCompletion);
	return dispatchReceipt(ctx, role.name, key, ticket, entry, { notes: noteFilePath(ctx, branch), warning: proseWarningLines(ctx.cfg.prose, issue.body, ticket) });
}

function findRoleNames(ctx: ToolContext): string[] {
	return discoverRoles(ctx.bundledAgentsDir, ctx.projectAgentsDir, ctx.baseRoles).map((r) => r.name);
}

/** Spawn the child under an AbortController; wire the external signal and the cancel registry. */
function spawnAndTrack(
	ctx: ToolContext,
	key: string,
	role: { name: string; filePath: string; tools?: string[]; model?: string; thinking?: string; contract?: RoleContract },
	opts: { task: string; worktree: string; signal?: AbortSignal; onUpdate?: AgentToolUpdateCallback<unknown>; ticket?: number; branch?: string; parentModel?: string },
): { promise: Promise<ChildResult>; controller: AbortController } {
	const controller = new AbortController();
	if (opts.signal) {
		if (opts.signal.aborted) controller.abort();
		else opts.signal.addEventListener("abort", () => controller.abort(), { once: true });
	}
	controllers.set(key, controller);
	childreg.addChild({
		key,
		role: role.name,
		ticket: opts.ticket,
		branch: opts.branch,
		worktree: opts.worktree,
		startedAt: Date.now(),
		status: "running",
		turns: 0,
		usage: { input: 0, output: 0, cost: 0, totalTokens: 0 },
		activity: "starting",
		events: [{ at: Date.now(), kind: "start", text: "dispatched" }],
	});
	let lastTurnText = "";
	let lastActivity = "";
	// #285: the child context — the operator preamble and the directory's AGENTS.md — wraps
	// the role brief, and the entry records the sha256 of both texts: the run can say exactly
	// which text its child read. The dispatch gate already refused an unreadable preamble; a
	// file vanishing in the milliseconds between gate and spawn degrades to "no context, no
	// hash" — the record then still says exactly what the child got.
	const cc = resolveChildContext(opts.worktree, ctx.cfg.children.preamble, ctx.cfg.root);
	let task = opts.task;
	if (cc.ok) {
		const { preambleSha, agentsSha } = cc.context;
		if (preambleSha !== undefined || agentsSha !== undefined) {
			updateState(ctx.stateDir, (st) => {
				const e = st[key];
				if (e?.status === "running") {
					if (preambleSha !== undefined) e.preambleSha = preambleSha;
					if (agentsSha !== undefined) e.agentsSha = agentsSha;
				}
			});
		}
		task = applyChildContext(opts.task, opts.worktree, cc.context);
	}
	const promise = spawnPi({
		task,
		appendSystemPrompt: role.filePath,
		tools: role.tools,
		model: role.model,
		// #130 / spec §6.1: without a role model the child rides the parent session's
		// model; neither set ⇒ no --model (the settings-default fast path).
		parentModel: opts.parentModel,
		thinking: role.thinking,
		role: role.name,
		cwd: opts.worktree,
		signal: controller.signal,
		silenceMs: ctx.cfg.childSilenceMinutes * 60_000,
		onSpawn: (pid) => {
			if (pid === undefined) return;
			updateState(ctx.stateDir, (st) => {
				if (st[key]?.status === "running") st[key].pid = pid;
			});
		},
		onUpdate: (p) => {
			const st = p.status;
			const line = st ? `\n[${role.name} ${statusStamp(st.elapsedMs)} · tok ${compactTokens(st.usage.totalTokens)} · $${st.usage.cost.toFixed(2)} · ${st.activity}]` : "";
			opts.onUpdate?.({ content: [{ type: "text", text: `${p.finalText}${line}` }], details: { ...p, status: st } });
			// Live registry (widget bar + /devloop-agents): progress + a bounded event ring.
			if (st) {
				const events: childreg.ChildEvent[] = [];
				if (p.finalText !== lastTurnText && p.finalText) {
					events.push({ at: Date.now(), kind: "turn", text: p.finalText.slice(-300) });
					lastTurnText = p.finalText;
				}
				if (st.activity !== lastActivity) {
					events.push({ at: Date.now(), kind: "tool", text: st.activity });
					lastActivity = st.activity;
				}
				childreg.updateChild(key, {
					turns: st.turns,
					usage: { input: st.usage.input, output: st.usage.output, cost: st.usage.cost, totalTokens: st.usage.totalTokens },
					activity: st.activity,
				}, events.length ? events[0] : undefined);
				for (const e of events.slice(1)) childreg.updateChild(key, {}, e);
			}
		},
	}).then((res) => {
		controllers.delete(key);
		const now = Date.now();
		const status = res.aborted ? "interrupted" : settledStatus(role.name, res, role.contract);
		childreg.updateChild(key, { status, endedAt: now }, { at: now, kind: "end", text: `finished (${status}, $${res.usage.cost.toFixed(2)})` });
		return res;
	});
	return { promise, controller };
}

/** Record a freshly-created dispatch entry as running (idempotent per key). */
function persistEntry(ctx: ToolContext, key: string, entry: DispatchEntry): void {
	updateState(ctx.stateDir, (state) => {
		// (#121 review M1) The fresh entry is the entry: every caller passes a complete one,
		// and the old merge carried the PREVIOUS generation's terminal fields (stale
		// endedAt/report/error/stopReason) into the new running entry — when that generation
		// was itself reaped, reapDead's `endedAt ??= now` kept the stale value, terminalTime
		// equaled the already-acked time, and the second orphan never resurfaced. The pid
		// stamp is a separate updateState, so the merge bought nothing.
		state[key] = { ...entry };
	});
}

/** Record the terminal state of a dispatch entry (state key = ticket or ad-hoc). */
export function finishEntry(ctx: ToolContext, key: string, entry: DispatchEntry, res: { exitCode: number; finalText: string; aborted: boolean; stopReason?: string; errorMessage?: string; stderr: string }, signal?: AbortSignal): void {
	updateState(ctx.stateDir, (state) => {
		// Generation guard (#121): the reap-then-re-dispatch race. This entry belongs to the
		// generation that STARTED with this startedAt; if the key now carries a different
		// startedAt, a re-dispatch took over while the old child's finish was in flight, and a
		// stale terminal would stomp the new child's running entry.
		const cur = state[key];
		if (cur && cur.startedAt !== entry.startedAt) return;
		entry.report = res.finalText || res.stderr || res.errorMessage || "";
		// The report-budget count (ticket #208, spec §5): the child's report words without
		// code fences. `prose: false` is the off-switch — no count, no budget, no swap. A
		// ctx without cfg (the minimal-ctx callers) reads as the config default: ON.
		if (ctx.cfg?.prose !== false) entry.reportWords = countReportWords(entry.report);
		entry.stopReason = res.stopReason;
		if (res.errorMessage) entry.error = res.errorMessage;
		// The report's claim, against the role's contract (`classifyReport`). No valid marker:
		// `crashed` only when the process died, else `no-status` (the completion checks the work).
		entry.status = res.aborted || signal?.aborted ? "interrupted" : settledStatus(entry.role, res, entry.contract);
		entry.endedAt = Date.now();
		// Keep the live pid recorded at spawn time (the entry object still carries the 0 placeholder).
		// Same for the #285 context hashes: spawnAndTrack stamps them onto the STATE entry, the
		// in-memory object never saw them — the spread must carry both over, or the record dies
		// with the running entry.
		state[key] = {
			...entry,
			pid: state[key]?.pid ?? entry.pid,
			preambleSha: state[key]?.preambleSha ?? entry.preambleSha,
			agentsSha: state[key]?.agentsSha ?? entry.agentsSha,
		};
	});
}

/** mm:ss (or h:mm:ss) for a child's elapsed time. */
function statusStamp(ms: number): string {
	const s = Math.floor(ms / 1000);
	const h = Math.floor(s / 3600), m = Math.floor((s % 3600) / 60), sec = s % 60;
	const mmss = `${String(m).padStart(2, "0")}:${String(sec).padStart(2, "0")}`;
	return h ? `${h}:${mmss}` : mmss;
}

/** 123456 -> "123k" for the status line. */
function compactTokens(n: number): string {
	return n >= 1000 ? `${Math.round(n / 100) / 10}k` : String(n);
}

function ensureWorktree(ctx: ToolContext, branch: string, worktree: string, fresh: boolean): void {
	if (existsSync(worktree)) return; // re-dispatch: reuse
	git(["fetch", "-q", ctx.cfg.remote], ctx.cfg.root);
	if (fresh) {
		try {
			git(["rev-parse", "--verify", "-q", `refs/remotes/${ctx.cfg.remote}/${branch}`], ctx.cfg.root);
			git(["worktree", "add", "-B", branch, worktree, `refs/remotes/${ctx.cfg.remote}/${branch}`], ctx.cfg.root);
		} catch {
			git(["worktree", "add", "-b", branch, worktree, `refs/remotes/${ctx.cfg.remote}/${ctx.cfg.baseBranch}`], ctx.cfg.root);
		}
	} else {
		git(["worktree", "add", worktree, branch], ctx.cfg.root);
	}
}

// ---------------------------------------------------------------------------
// Cancel
// ---------------------------------------------------------------------------

/**
 * Ticket #171: the pid guard for EVERY kill site. `process.kill(0, …)` signals the CALLER's
 * own process group and a negative pid signals a process group, so a pid<=0 entry — the spawn
 * placeholder that never landed — must never reach process.kill. Same rule as `isAlive`
 * (state.ts) and `lv_pid_alive` (scripts/lib/liveness.sh): pid <= 0 is not a process.
 */
function canSignal(pid: number): boolean {
	return pid > 0;
}

/**
 * Overrule a reviewer (ticket #185): the orchestrator sets aside a CHANGES REQUIRED verdict
 * of the code review (no `stage`) or of one review stage, with a reason. It needs a verdict
 * to overrule — it never pre-empts a review that did not run — and it leaves one comment on
 * the ticket BEFORE it records anything (no audit trail, no overrule). It sets no label and
 * it cannot touch the batch gate, the scenario stage or the plan loop.
 */
export async function overruleImpl(ctx: ToolContext, params: { ticket: number; stage?: string; reason: string }): Promise<AgentToolResult<undefined>> {
	const err = (m: string): AgentToolResult<undefined> => ({ ...text(m), isError: true });
	const ticket = params.ticket;
	const reason = (params.reason ?? "").replace(/\s+/g, " ").trim();
	if (reason.length < OVERRULE_REASON_MIN) return err(`OVERRULE REFUSED — the reason is too short (${reason.length} of at least ${OVERRULE_REASON_MIN} characters). Say why the verdict is set aside.`);
	const state = reconcileState(ctx.stateDir).state;
	if (state[String(ticket)]?.status === "running") return err(`OVERRULE REFUSED — the implementer of #${ticket} is running. Wait for its report.`);
	if (state[`review-${ticket}`]?.status === "running") return err(`OVERRULE REFUSED — the code review of #${ticket} is running. Wait for its report.`);
	const comment = (what: string, report: string | undefined): string | null => {
		try {
			addComment(ctx.repoSlug, ticket, `devloop: OVERRULED — the orchestrator set aside the CHANGES REQUIRED verdict of ${what}.\n\nReason: ${reason}\n\nThe report that was set aside: ${report ?? "(no report file)"}`);
			return null;
		} catch (e) {
			return e instanceof Error ? e.message.split("\n")[0] : String(e);
		}
	};
	if (params.stage === undefined) {
		const p = reportFilePath(ctx, `review-${ticket}`);
		let report: string;
		try {
			report = readFileSync(p, "utf8");
		} catch {
			return err(`OVERRULE REFUSED — #${ticket} has no stored code review. There is no verdict to overrule; dispatch the code-reviewer.`);
		}
		const verdict = parseReviewVerdict(report);
		if (verdict === "APPROVE") return err(`OVERRULE REFUSED — the code review of #${ticket} is APPROVE. There is nothing to overrule.`);
		if (verdict === null) return err(`OVERRULE REFUSED — the stored code review of #${ticket} has no verdict. Dispatch the code-reviewer again.`);
		if (reviewOverruled(ctx.stateDir, ticket, report)) return text(`OVERRULED already: the code review of #${ticket}. Nothing was changed.`);
		const failed = comment("the code review", p);
		if (failed) return err(`OVERRULE REFUSED — the ticket comment could not be written (${failed}). An overrule needs its record on the ticket; nothing was changed.`);
		putReviewOverrule(ctx.stateDir, { ticket, reportHash: reportHash(report), reason, at: Date.now() });
		return text(`OVERRULED: the code review of #${ticket} (${verdict}). It counts as passed until a new review of the ticket lands. The reason is on the ticket. Next: run the required stages, if any, then label dl/approved.`);
	}
	const stage = stagesAt(ctx.cfg.stages, "review").find((s) => s.name === params.stage);
	if (!stage) return err(`OVERRULE REFUSED — no review stage named '${params.stage}'. Known: ${stagesAt(ctx.cfg.stages, "review").map((s) => s.name).join(", ") || "(none)"}. The plan stages and the gate cannot be overruled.`);
	if (state[stageEntryKey(stage.name, ticket)]?.status === "running") return err(`OVERRULE REFUSED — stage '${stage.name}' for #${ticket} is running. Wait for its report.`);
	const branch = state[String(ticket)]?.branch;
	if (!branch) return err(`OVERRULE REFUSED — no known branch for ticket #${ticket}.`);
	const issue = await findOpenTicket(ctx.repoSlug, ticket);
	if (!issue) return err(`OVERRULE REFUSED — ticket #${ticket} not found among open issues (already merged/closed?)`);
	const records = readStageRecords(ctx.stateDir);
	const view = reviewStageViews(ctx, branch, ticket, issue.labels, state, records, issue.body).find((v) => v.stage.name === stage.name);
	if (!view) return err(`OVERRULE REFUSED — stage '${stage.name}' has no state for #${ticket}.`);
	if (view.state === "overruled") return text(`OVERRULED already: stage ${stage.name} of #${ticket}, for this content. Nothing was changed.`);
	if (view.state !== "changes" || !view.record) {
		return err(`OVERRULE REFUSED — stage '${stage.name}' of #${ticket} is ${view.state}, not changes. Only a CHANGES result for the current content can be overruled${view.state === "pending" ? `; run it first: devloop_dispatch {stage: "${stage.name}", ticket: ${ticket}}` : ""}.`);
	}
	const failed = comment(`the review stage \`${stage.name}\` (round ${view.record.round}/${stage.maxRounds})`, view.record.report);
	if (failed) return err(`OVERRULE REFUSED — the ticket comment could not be written (${failed}). An overrule needs its record on the ticket; nothing was changed.`);
	putStageRecord(ctx.stateDir, { ...view.record, result: "OVERRULED", reason, at: Date.now() });
	return text(`OVERRULED: stage ${stage.name} of #${ticket}. The stage is satisfied for this content; a change of the content makes it pending again. The reason is on the ticket. Next: if this stage set the ticket dl/blocked, set it back to dl/in-review; when every required stage is satisfied, label dl/approved.`);
}

export function cancelImpl(ctx: ToolContext, key: string): AgentToolResult<undefined> {
	const state = readState(ctx.stateDir);
	pruneDead(state);
	const entry = state[key];
	if (!entry) return { ...text(`no dispatch known for '${key}'`), isError: true };
	if (entry.status !== "running") return { ...text(`dispatch '${key}' is ${entry.status}, not running`), isError: true };
	const controller = controllers.get(key);
	let signalled = false;
	if (controller) {
		controller.abort();
		signalled = true;
	} else if (canSignal(entry.pid)) {
		try {
			process.kill(entry.pid, "SIGTERM");
		} catch {
			/* process already gone; status below records the intent */
		}
		signalled = true;
	}
	updateState(ctx.stateDir, (s) => {
		const e = s[key];
		if (e && e.status === "running") {
			e.status = "interrupted";
			e.endedAt = Date.now();
		}
	});
	// A pid<=0 entry has no process to signal (#171): the state update above is the whole
	// action — the same reclaim pruneDead's grace window would apply 60 s later, sooner.
	return signalled
		? { ...text(`cancel sent for '${key}' (pid ${entry.pid || "?"}); the worktree is kept for a re-dispatch`) }
		: { ...text(`no live child for '${key}' (pid ${entry.pid} is not a signalable pid — a spawn placeholder that never landed); marked interrupted, the worktree is kept for a re-dispatch`) };
}

// ---------------------------------------------------------------------------
// Pause / handoff (operator-initiated stop for loops that run for days)
// ---------------------------------------------------------------------------

export interface HandoffChild {
	key: string;
	role: string;
	ticket?: number;
	branch?: string;
	worktree: string;
	startedAt: number;
	note: string;
	head?: string;
	/** dirty files in the worktree at pause time (undefined = not determined) */
	dirty?: number;
}

export interface HandoffBoardRow {
	number: number;
	title: string;
	labels: string;
}

/** Pure: build the HANDOFF.md document. */
export function buildHandoff(opts: { pausedAt: number; children: HandoffChild[]; board: HandoffBoardRow[] }): string {
	const lines: string[] = [];
	lines.push("# Devloop handoff — loop paused by operator");
	lines.push("");
	lines.push(`Paused: ${new Date(opts.pausedAt).toISOString()}`);
	lines.push("");
	if (opts.children.length === 0) {
		lines.push("No children were running at pause time (idle checkpoint).");
	} else {
		lines.push("The children below were interrupted at the operator's request. Worktrees and");
		lines.push("branches are intact; committed work sits on the branch.");
		lines.push("");
		lines.push("| ticket | role | branch | elapsed | note | HEAD | dirty |")
		lines.push("|---|---|---|---|---|---|---|");
		for (const c of opts.children) {
			lines.push(`| ${c.ticket ?? "—"} | ${c.role} | ${c.branch ?? "—"} | ${childreg.formatElapsed(opts.pausedAt - c.startedAt)} | ${c.note} | ${c.head ?? "—"} | ${c.dirty === undefined ? "—" : String(c.dirty)} |`);
		}
	}
	lines.push("");
	lines.push("## Board at pause time");
	lines.push("");
	if (opts.board.length === 0) lines.push("(no open issues)");
	else {
		lines.push("| # | title | labels |");
		lines.push("|---|---|---|");
		for (const b of opts.board) lines.push(`| ${b.number} | ${b.title} | ${b.labels || "—"} |`);
	}
	lines.push("");
	lines.push("## Resume");
	lines.push("");
	lines.push("1. Start a fresh pi session in this repo and say \"keep going\".");
	lines.push("2. Step 0 re-dispatches the interrupted children (same ticket -> same worktree) and the");
	lines.push("   pipeline continues from the labels (review -> gate -> merge).");
	lines.push("3. Do not re-plan work that is already committed; each new child inspects its worktree first.");
	lines.push("");
	lines.push("This file is overwritten on the next pause.");
	return lines.join("\n") + "\n";
}

function gitHeadAndDirty(worktree: string): { head?: string; dirty?: number } {
	try {
		const head = execFileSync("git", ["-C", worktree, "rev-parse", "--short", "HEAD"], { stdio: "pipe" }).toString().trim();
		const porcelain = execFileSync("git", ["-C", worktree, "status", "--porcelain"], { stdio: "pipe" }).toString();
		const dirty = porcelain.split("\n").filter((l) => l.trim().length > 0).length;
		return { head, dirty };
	} catch {
		return {};
	}
}

const PAUSE_EXIT_GRACE_MS = 15_000;

export async function pauseImpl(ctx: ToolContext): Promise<AgentToolResult<undefined>> {
	const state = readState(ctx.stateDir);
	pruneDead(state);
	const runningKeys = Object.keys(state).filter((k) => state[k]?.status === "running");
	const now = Date.now();

	// 1) Terminate every running child (worktrees are kept).
	for (const key of runningKeys) {
		const controller = controllers.get(key);
		if (controller) controller.abort();
		else if (canSignal(state[key]!.pid)) {
			// The pid guard (#171): a pid<=0 entry has no process to signal — the loop below
			// still marks it interrupted, the same reclaim pruneDead would apply later.
			try {
				process.kill(state[key]!.pid, "SIGTERM");
			} catch {
				/* already gone */
			}
		}
	}
	for (const key of runningKeys) {
		updateState(ctx.stateDir, (s) => {
			const e = s[key];
			if (e && e.status === "running") {
				e.status = "interrupted";
				e.endedAt = Date.now();
			}
		});
	}

	// 2) Bounded wait for the processes to actually die.
	const deadline = Date.now() + PAUSE_EXIT_GRACE_MS;
	while (childreg.runningChildren().length > 0 && Date.now() < deadline) {
		await new Promise((r) => setTimeout(r, 500));
	}
	const laggards = childreg.runningChildren().map((c) => c.key);

	// 3) Per-child forensics (re-read: statuses are now 'interrupted') + board snapshot.
	const after = readState(ctx.stateDir);
	pruneDead(after);
	const interruptedKeys = Object.keys(after).filter((k) => after[k]?.status === "interrupted");
	const children: HandoffChild[] = interruptedKeys.map((key) => {
		const e = after[key]!;
		return {
			key,
			role: e.role,
			ticket: /^\d+$/.test(key) ? Number(key) : undefined,
			branch: e.branch,
			worktree: e.worktree,
			startedAt: e.startedAt,
			note: laggards.includes(key) ? "PAUSE DID NOT KILL IT" : runningKeys.includes(key) ? "paused now" : "earlier interruption",
			...gitHeadAndDirty(e.worktree),
		};
	});
	let board: HandoffBoardRow[] = [];
	let boardError: string | undefined;
	try {
		board = listOpenIssues(ctx.repoSlug).map((i) => ({ number: i.number, title: i.title, labels: i.labels.join(", ") }));
	} catch (e) {
		boardError = (e as Error).message;
	}

	// 4) Write HANDOFF.md (the durable record; the comments are the ping).
	mkdirSync(ctx.paths.notesDir, { recursive: true });
	const handoffPath = path.join(ctx.paths.notesDir, "HANDOFF.md");
	writeFileSync(handoffPath, buildHandoff({ pausedAt: now, children, board }));

	// 5) One-line comment on each ticket interrupted by this pause.
	const commented: number[] = [];
	for (const key of runningKeys) {
		if (!/^\d+$/.test(key)) continue;
		const n = Number(key);
		try {
			addComment(ctx.repoSlug, n, `⏸ Paused by operator at ${new Date(now).toISOString()} — the child was interrupted; its worktree and branch are kept. It will be re-dispatched on resume (see HANDOFF.md in the loop notes).`);
			commented.push(n);
		} catch {
			/* non-fatal: the handoff file is the record */
		}
	}

	const parts: string[] = [];
	parts.push(runningKeys.length > 0 ? `Paused: interrupted ${runningKeys.length} child(ren): ${runningKeys.join(", ")}` : "Paused: no children were running (idle checkpoint)");
	if (laggards.length > 0) parts.push(`WARNING: ${laggards.join(", ")} did not die within ${PAUSE_EXIT_GRACE_MS / 1000}s — kill by pid or re-run devloop_cancel`);
	if (boardError) parts.push(`board snapshot unavailable: ${boardError}`);
	parts.push(`handoff: ${handoffPath}`);
	if (commented.length > 0) parts.push(`commented tickets: ${commented.join(", ")}`);
	parts.push('Resume: fresh pi session in this repo + "keep going" (step 0 reads the handoff).');
	return { ...text(parts.join("; ")) };
}

// ---------------------------------------------------------------------------
// Stop gate (called from the agent_before_settle hook; also unit/smoke tested)
// ---------------------------------------------------------------------------
export async function evaluateSettle(cwd: string): Promise<{ entries: { type: "custom_message"; customType: string; content: string; display: boolean }[]; continue: boolean } | undefined> {
	try {
		const ctx = buildContext(cwd);
		const cfg = ctx.cfg;
		const [fc, issues, closedIssues] = await Promise.all([runFastCheck(cfg.fastCheck ?? null, ctx.cfg.root), listOpenIssues(ctx.repoSlug), listClosedIssues(ctx.repoSlug)]);
		// The merged-dependency rule (ticket #186): done = closed + dl/merged. The raw closed
		// list stays for the hold-expiry axis; the drive classification reads `merged`.
		const closed = closedIssues.map((i) => i.number);
		const merged = closedIssues.filter((i) => i.labels.includes("dl/merged")).map((i) => i.number);
		// Reclaimed (persisted) state: a child that died out from under a bounded dispatch is
		// crashed here, not phantom-running — its slot and its ticket free for the drive below.
		const { state } = reconcileState(ctx.stateDir);
		const running = Object.values(state).filter((e) => e.status === "running" && e.role === "implementer").length;
		// Phased loop drive (ticket #147): each open issue carries its own facts (phase labels,
		// its implementer entry's status, whether its review is RUNNING) so the gate classifies
		// the drive clauses — dispatchable / delivered-awaiting-review / approved-awaiting-gate /
		// gated-awaiting-merge — and every clause names the tickets it counts. A child in
		// flight (implementer or running review) drives NOTHING: the 2026-11-25 livelock
		// miscounted in-pipeline tickets as "startable" and re-injected one identical message
		// per settle. A terminal entry (crashed/interrupted/blocked) still drives the dispatch
		// clause, and a done entry with no RUNNING review drives the review clause (the #121/
		// #124 shapes, now owned by the classification in stopgate.ts).
		const storeOn = scenariosOn(cfg);
		// Repeat-breaker state (tickets #147, #184): one count for each drive clause, persisted
		// next to the bounded counter file. A new orchestrator session clears it.
		const dpath = driveStatePath(ctx.cfg.root);
		const dcounts = readClauseBlocks(dpath);
		// Declared orchestrator holds (ticket #164): the raw registry read (missing/corrupt ⇒
		// []) plus the expiry facts — every ticket whose dispatch entry is terminal. Expiry is
		// evaluated inside the gate, BEFORE any suppression (the anti-masking invariant).
		const holdBlockersTerminal = terminalBlockersFrom(state);
		// Required review stages (spec 2026-12-09 §3.2 rule 2): for each in-review ticket whose
		// code review is APPROVE and whose branch is at rest, the stages that still owe work.
		// A ticket whose implementer finished AFTER its review landed while a stage asked for
		// changes is a stage fix round: its old APPROVE is stale, so it leaves the gate
		// pipeline and the ordinary "await the reviewer" clause drives the re-review first.
		const planWork = planWorkOf(ctx, state);
		// The next-slice drive (spec-ledger §4, ticket #191): docs.prd set and the base
		// ledger parsed → the gate decides from the gap count (a settle is no dispatch: the
		// focus exemption does not apply here).
		const docsSurface = docsLedger(ctx, undefined, undefined);
		const baseLedger = docsSurface.surface?.base ?? null;
		const nextSlice = baseLedger && baseLedger.ok && docsSurface.surface ? { spec: docsSurface.surface.prd[0], gapRows: countGapRows(baseLedger) } : undefined;
		const stageWork: StageWork[] = [];
		const staleReview = new Set<number>();
		if (stagesAt(cfg.stages, "review").some((s) => s.required)) {
			const records = readStageRecords(ctx.stateDir);
			for (const i of issues) {
				if (i.labels.includes("dl/blocked") || !i.labels.includes("dl/in-review")) continue;
				const impl = state[String(i.number)];
				const rev = state[`review-${i.number}`];
				if (!impl?.branch || impl.status === "running" || rev?.status === "running") continue;
				if (!storedReviewApproved(ctx, i.number)) continue;
				const views = reviewStageViews(ctx, impl.branch, i.number, i.labels, state, records, i.body).filter((v) => v.stage.required);
				const fixRound = (impl.endedAt ?? 0) > (rev?.endedAt ?? 0) && views.some((v) => v.record?.result === "CHANGES" && v.state !== "changes");
				if (fixRound) {
					staleReview.add(i.number);
					continue;
				}
				for (const v of views) {
					if (v.state === "pending" || v.state === "changes") stageWork.push({ ticket: i.number, stage: v.stage.name, state: v.state });
				}
			}
		}
		const depsOf = ticketDeps(ctx.repoSlug);
		const decision = evaluateStopGate({
			fastCheckPassed: fc.passed,
			fastCheckTail: fc.tail,
			dirty: isDirty(ctx.cfg.root),
			requireCleanTree: cfg.stopGate.requireCleanTree,
			maxBlocks: cfg.stopGate.maxBlocks,
			currentBlocks: readCounter(counterPath(ctx.cfg.root)),
			issues: buildIssueInfos(issues, state, depsOf),
			closed,
			merged,
			inFlight: Object.entries(state)
				.filter(([, e]) => e.status === "running" && e.role === "implementer")
				.map(([k]) => Number(k))
				.filter((n) => Number.isFinite(n)),
			running,
			cap: cfg.implementers.max,
			scenariosOn: storeOn,
			covered: storeOn ? coveredTicketsFromScan(scanStore(ctx.paths.scenariosDir)) : [],
			clauseBlocks: dcounts,
			now: Date.now(),
			holds: readLoopHolds(ctx.stateDir),
			holdBlockersTerminal,
			// The gate pipeline (ticket #176): APPROVE'd reviews + train-record riders read
			// from the state dir; the gate applies them to the review clause only.
			gatePipeline: readGatePipeline(ctx.stateDir, ctx.paths.reportsDir).filter((n) => !staleReview.has(n)),
			stageWork,
			planWork,
			nextSlice,
			trainMax: cfg.gate.trainMax,
		});
		// The clause counts that stay: only the keys that exist now (ticket #184). A clause
		// whose tickets changed has a new key, so its count starts again.
		const keep = (live: string[]): Record<string, number> => Object.fromEntries(Object.entries(dcounts).filter(([k]) => live.includes(k)));
		if (decision.action === "pass") {
			if (decision.gaveUp) {
				// The exhausted red-fast-check/dirty clause gives up BEFORE the drive is read:
				// the clause counts stay as they are.
				resetCounter(counterPath(ctx.cfg.root));
			} else {
				writeClauseBlocks(dpath, keep(decision.liveKeys ?? []));
			}
			// The audit line rides the console — never the bounded-counter file.
			if (decision.audit) console.error(decision.audit);
			return undefined; // let the agent settle
		}
		if (decision.bumpCounter) {
			const cp = counterPath(ctx.cfg.root);
			writeCounter(cp, readCounter(cp) + 1);
		} else if (decision.keys) {
			// A drive block: each clause in the message has one more nudge.
			const next = keep(decision.liveKeys ?? []);
			for (const k of decision.keys) next[k] = (next[k] ?? 0) + 1;
			writeClauseBlocks(dpath, next);
		}
		return {
			entries: [{ type: "custom_message", customType: "devloop-stop-gate", content: decision.message, display: true }],
			continue: true,
		};
	} catch (e) {
		// A broken gate must never wedge the agent: fail open, report loudly.
		console.error(`devloop stop-gate error (settling anyway): ${(e as Error).message}`);
		return undefined;
	}
}

/** A new orchestrator session gets every drive instruction again (ticket #184): the
 * clause counts of the session before it are cleared. Best effort. */
export function resetDriveRepeat(root: string): void {
	try {
		resetDriveState(driveStatePath(root));
	} catch {
		/* not a git repository, or no state: nothing to clear */
	}
}

// ---------------------------------------------------------------------------
// Format-on-edit (tool_result hook)
// ---------------------------------------------------------------------------
export async function formatEditedFile(cwd: string, filePath: string): Promise<void> {
	const ctx = buildContext(cwd);
	const target = formatTarget({ format: ctx.cfg.format ?? null, formatExtensions: ctx.cfg.formatExtensions ?? null }, filePath);
	if (!target) return;
	const res = await applyFormat(target, path.dirname(filePath));
	if (!res.ok) console.error(`devloop format failed for ${filePath}: ${res.stderr.trim()}`);
}

// ---------------------------------------------------------------------------
// Tool registrations
// ---------------------------------------------------------------------------
// The registered control-plane tool names live in ./toolnames.ts (the single
// source of truth shared with the provider tool-name grammar probe, #107)
// and are re-exported verbatim below for existing importers.
export { TOOL_NAMES } from "./toolnames.ts";

const DispatchSchema = Type.Object({
	role: Type.Optional(Type.String({ description: "implementer | code-reviewer | verifier | analyst | scenario-writer | <project role>" })),
	stage: Type.Optional(Type.String({ description: "A configured review stage to run for the ticket (the role comes from the stage; omit role)" })),
	ticket: Type.Optional(Type.Number({ description: "Issue number (required for implementer, code-reviewer and scenario-writer)" })),
	branch: Type.Optional(Type.String({ description: "Branch override (code-reviewer)" })),
	worktree: Type.Optional(Type.String({ description: "Worktree for verifier (defaults to the repo root)" })),
	task: Type.Optional(Type.String({ description: "Free-form assignment (verifier)" })),
	spec: Type.Optional(Type.String({ description: "Spec path to decompose into a ticket plan (analyst)" })),
	focus: Type.Optional(Type.String({ description: "Operator feedback to turn into 1-3 tickets (analyst, steering mode)" })),
});

type Params<S extends TSchema> = import("typebox").Static<S>;

/** pi's available models, reduced to what model selection reads. Any failure (no registry
 * on the context, a throwing read) is an empty list: selection then falls back to text mode. */
function registryModels(toolCtx: unknown): RegistryModel[] {
	try {
		const reg = (toolCtx as { modelRegistry?: { getAvailable?: () => unknown } } | undefined)?.modelRegistry;
		const all = reg?.getAvailable?.();
		if (!Array.isArray(all)) return [];
		return all
			.filter((m): m is { provider: string; id: string; input?: unknown } => typeof m === "object" && m !== null && typeof (m as { provider?: unknown }).provider === "string" && typeof (m as { id?: unknown }).id === "string")
			.map((m) => ({ provider: m.provider, id: m.id, input: Array.isArray(m.input) ? m.input.filter((x): x is string => typeof x === "string") : [] }));
	} catch {
		return [];
	}
}

// ---------------------------------------------------------------------------
// The merged-dependency rule and the merge bookkeeping (ticket #186).
// Done = MERGED: the issue is closed AND carries dl/merged (or the dependency's
// implementer is in flight — the stacking allowance, unchanged). devloop_dispatch
// refuses an implementer while a dependency is unmerged (local-first, fail-closed);
// devloop_merge books the merge itself (label + close); devloop_status retries the
// pending bookkeeping and renders the marker.
// ---------------------------------------------------------------------------

/** The merge follow-ups ledger (ticket #186): a merge that HAPPENED whose issue bookkeeping
 * (dl/merged label + close) is pending, or was completed out of band and awaits verification.
 * Keyed by ticket number; `<state>/merge-followups.json`. The dispatch dependency check reads
 * it as a local "merged" answer; devloop_status retries the entries until they are done. */
const MERGE_FOLLOWUPS = "merge-followups.json";

export interface MergeFollowup {
	branch: string;
	mergedAt: number;
}

/** Read the follow-ups ledger; missing/corrupt reads as empty (a lost ledger costs a tracker
 * query in the dependency check, never a wrong answer). */
function readFollowups(stateDir: string): Record<string, MergeFollowup> {
	try {
		const o: unknown = JSON.parse(readFileSync(path.join(stateDir, MERGE_FOLLOWUPS), "utf8"));
		return typeof o === "object" && o !== null && !Array.isArray(o) ? (o as Record<string, MergeFollowup>) : {};
	} catch {
		return {};
	}
}

/** The branches the train records mark MERGED: field 1 is the branch, field 4 the state —
 * merge-train.sh writes "merged" only after the PR is verified MERGED. The scan covers the
 * global `<state>/train-green.txt` AND the per-train ledger `<state>/trains/` (ticket #251):
 * merge progress lands on the accepted entry, while the global slot keeps its gate-time rows
 * until the train is fully merged — reading only the slot would answer a stale "pending".
 * The dispatch dependency check's local-first answer (ticket #186): the records cover
 * the latest green train; older merges are the tracker's business. */
function mergedTrainBranches(stateDir: string): Set<string> {
	const out = new Set<string>();
	const scan = (file: string) => {
		try {
			for (const line of readFileSync(file, "utf8").split("\n")) {
				const f = line.trim().split(/\s+/);
				if (f.length >= 4 && f[3] === "merged" && f[0]) out.add(f[0]);
			}
		} catch {
			/* no record */
		}
	};
	scan(path.join(stateDir, "train-green.txt"));
	let entries: string[];
	try {
		entries = readdirSync(path.join(stateDir, "trains"));
	} catch {
		entries = [];
	}
	for (const e of entries) {
		if (e.endsWith(".txt")) scan(path.join(stateDir, "trains", e));
	}
	return out;
}

/**
 * The newest <state>/trains/ ledger entry (ticket #251) whose branch SET equals `branches`,
 * or null. Display staging reads it instead of the global slot during a partial-merge window
 * (ticket #266): the merge writes per-branch progress on the entry and consumes the slot only
 * at full-merge complete, so mid-window the slot still carries the gate-time pending rows.
 * The branch SET — not #251's order-sensitive pending-row match — keeps another train's entry
 * from bleeding in. Entry names carry a fixed-width epoch-ms ts prefix: the lexicographic
 * last match is the newest. Fail-soft: an absent directory, an unreadable entry or an empty
 * branch list all read as "no entry" — the slot answers, the status never fails on it.
 */
function newestMatchingTrainEntry(stateDir: string, branches: string[]): string | null {
	const want = [...new Set(branches.filter((b) => b !== ""))].sort();
	if (want.length === 0) return null;
	let names: string[];
	try {
		names = readdirSync(path.join(stateDir, "trains")).filter((e) => e.endsWith(".txt")).sort();
	} catch {
		return null;
	}
	let newest: string | null = null;
	for (const name of names) {
		let text: string;
		try {
			text = readFileSync(path.join(stateDir, "trains", name), "utf8");
		} catch {
			continue; // unreadable entry: never a match, never an error
		}
		const got = [...new Set(text.split("\n").map((l) => l.trim().split(/\s+/)[0]).filter((b) => b !== ""))].sort();
		if (got.length === want.length && got.every((b, i) => b === want[i])) newest = path.join(stateDir, "trains", name);
	}
	return newest;
}

/** The first line of a gh failure (the result text names the reason in one line). */
function ghErrMsg(e: unknown): string {
	const stderr = (e as { stderr?: NodeJS.ArrayBufferView } | null)?.stderr?.toString();
	return (stderr ?? String(e)).split("\n")[0];
}

/** The merge-close comment of one ticket (the bookkeeping and its retry say the same thing). */
function mergeCloseComment(ctx: ToolContext, branch: string): string {
	return `Merged into ${ctx.cfg.baseBranch} by devloop_merge (branch ${branch}). Done = merged: the ticket is closed and labelled dl/merged.`;
}

/**
 * The merged-dependency refusal (ticket #186, spec §6): a dependency counts as done only when
 * its ticket is MERGED (closed AND carrying dl/merged) — or its implementer is in flight (the
 * stacking allowance, unchanged). LOCAL-FIRST: the dispatch state answers first (a running
 * implementer entry; the merged-train record's branch; a merge follow-up), the tracker answers
 * only the dependencies the state cannot, and a dependency NEITHER can answer refuses the
 * dispatch (fail-closed — an unreachable tracker is never a pass). The two dependency sources
 * (body line and "blocked by" edges, #182) are unchanged. Returns the refusal text, or null
 * when every dependency is done.
 */
function unmergedDepsRefusal(ctx: ToolContext, state: DispatchState, ticket: number, issue: Issue): string | null {
	const deps = ticketDeps(ctx.repoSlug)(issue);
	if (deps.length === 0) return null;
	const trains = mergedTrainBranches(ctx.stateDir);
	const followups = new Set(Object.keys(readFollowups(ctx.stateDir)));
	const unmerged: string[] = [];
	const unknown: number[] = [];
	for (const d of deps) {
		const entry = state[String(d)];
		if (entry?.role === "implementer" && entry.status === "running") continue; // the stacking allowance
		const branch = entry?.branch;
		if (branch !== undefined && trains.has(branch)) continue; // the dispatch state's merged-train record
		if (followups.has(String(d))) continue; // merged by the loop; bookkeeping pending or done
		const ts = issueDepState(ctx.repoSlug, d);
		if (ts === null) {
			unknown.push(d);
			continue;
		}
		if (ts.closed && ts.merged) continue;
		unmerged.push(`#${d} (${ts.closed ? "closed, not merged" : "open"})`);
	}
	if (unmerged.length === 0 && unknown.length === 0) return null;
	const parts: string[] = [];
	if (unmerged.length > 0) parts.push(`unmerged dependencies: ${unmerged.join(", ")}`);
	if (unknown.length > 0) parts.push(`dependencies the loop cannot verify: ${unknown.map((d) => `#${d}`).join(", ")} (the tracker could not answer their state, and the dispatch state holds no record)`);
	return (
		`deps-unmerged: ticket #${ticket} has ${parts.join("; ")}. A dependency counts as done only when its ticket is merged (closed and labelled dl/merged) or its implementer is in flight.` +
		(unknown.length > 0 ? " The dispatch is refused fail-closed: a dependency neither source can answer is never assumed done." : "") +
		" Merge them first — or, when a ticket was closed by hand with the work really done, the operator labels it dl/merged."
	);
}

/**
 * The merge bookkeeping (ticket #186, spec §6): devloop_merge records the merge ITSELF — every
 * merged branch's ticket (branch → ticket from the dispatch state, else the branch's feat/<n>
 * name) is labelled dl/merged (setLifecycleLabel) and closed (closeIssue). A label/close failure
 * does NOT change the merge outcome: it is reported in the result and ledgred in
 * `<state>/merge-followups.json` for the devloop_status retry. Returns the result lines
 * (follow-ups and unresolvable branches; empty when every ticket booked cleanly).
 */
function bookMergedTickets(ctx: ToolContext, branches: string[]): string[] {
	const state = readState(ctx.stateDir);
	const lines: string[] = [];
	for (const branch of branches) {
		const ticket = ticketOfBranch(state, branch);
		if (ticket === null) {
			lines.push(`MERGE NOTE: ${branch} resolves to no ticket — nothing to label or close.`);
			continue;
		}
		let labelErr: string | null = null;
		let closeErr: string | null = null;
		try {
			setLifecycleLabel(ctx.repoSlug, ticket, "dl/merged");
		} catch (e) {
			labelErr = ghErrMsg(e);
		}
		try {
			closeIssue(ctx.repoSlug, ticket, mergeCloseComment(ctx, branch));
		} catch (e) {
			closeErr = ghErrMsg(e);
		}
		if (labelErr === null && closeErr === null) continue;
		updateJsonFile<MergeFollowup, null>(ctx.stateDir, MERGE_FOLLOWUPS, (o) => {
			o[String(ticket)] = { branch, mergedAt: Date.now() };
			return null;
		});
		const what = [labelErr !== null ? "the dl/merged label failed" : "", closeErr !== null ? "the close failed" : ""].filter(Boolean).join(" and ");
		lines.push(`MERGE FOLLOW-UP #${ticket} (${branch}): ${what} — the merge stands; devloop_status retries until the issue is closed and labelled dl/merged. (${labelErr ?? closeErr})`);
	}
	return lines;
}

/**
 * Retry the pending merge follow-ups (ticket #186): each ledgred ticket is re-read from the
 * tracker FIRST (an operator's manual label/close completes it too), the missing parts are
 * attempted, a completed entry leaves the ledger, a still-failing one stays for the next
 * status. Returns the result lines (empty when the ledger is empty).
 */
function retryMergeFollowups(ctx: ToolContext): string[] {
	const pending = readFollowups(ctx.stateDir);
	const keys = Object.keys(pending);
	if (keys.length === 0) return [];
	const lines: string[] = [];
	const done: string[] = [];
	for (const k of keys) {
		const n = Number(k);
		const st = issueDepState(ctx.repoSlug, n);
		if (st === null) {
			lines.push(`#${k}: still pending — the tracker could not be reached`);
			continue;
		}
		const needsLabel = !st.merged;
		const needsClose = !st.closed;
		if (!needsLabel && !needsClose) {
			done.push(k);
			lines.push(`#${k}: closed and labelled dl/merged (verified by devloop_status)`);
			continue;
		}
		let err: string | null = null;
		if (needsLabel) {
			try {
				setLifecycleLabel(ctx.repoSlug, n, "dl/merged");
			} catch (e) {
				err = ghErrMsg(e);
			}
		}
		if (needsClose && err === null) {
			try {
				closeIssue(ctx.repoSlug, n, mergeCloseComment(ctx, pending[k]?.branch ?? ""));
			} catch (e) {
				err = ghErrMsg(e);
			}
		}
		if (err !== null) {
			lines.push(`#${k}: still pending (${err})`);
		} else {
			done.push(k);
			lines.push(`#${k}: closed and labelled dl/merged (retried by devloop_status)`);
		}
	}
	if (done.length > 0) {
		updateJsonFile<MergeFollowup, null>(ctx.stateDir, MERGE_FOLLOWUPS, (o) => {
			for (const k of done) delete o[k];
			return null;
		});
		// An emptied ledger leaves no file (the state dir's no-content discipline).
		if (Object.keys(readFollowups(ctx.stateDir)).length === 0) {
			try {
				unlinkSync(path.join(ctx.stateDir, MERGE_FOLLOWUPS));
			} catch {
				/* already gone */
			}
		}
	}
	return lines;
}

export function makeTools(instructions?: string): Array<ToolDefinition<TSchema, any, any>> {
	const dispatch = defineTool({
		name: TOOL_NAMES.dispatch,
		label: "Dispatch dev-loop role agent",
		promptGuidelines: instructions ? [instructions] : undefined,
		description:
			"Dispatch one role agent (implementer / code-reviewer / verifier / analyst / scenario-writer, or a project role from the base branch's .pi/agents) as an isolated headless child. A project role takes a ticket and/or a free-form task and runs at the repo root (or in the ticket's worktree when its file says cwd: worktree). Implementer runs in its own git worktree; analyst and scenario-writer run at the repo root (no worktree, no capacity slot). For implementer and scenario-writer pass the ticket; everything else (branch, worktree, ports, notes path, brief) is computed deterministically. FIRE-AND-POLL: spawns the child and returns a RECEIPT immediately (child key, branch, worktree, notes path, report file path, expected duration) — the child keeps running in the background and the session stays free; the report is collected at the next devloop_status (presented exactly once; the watchdog wakes the session when a report lands). At most N implementers run concurrently (N = implementers.max, defaulting to heavy.slots); a further dispatch is refused with the in-flight list. An implementer dispatch is refused with `deps-unmerged` while any of the ticket's dependencies is not merged (closed and labelled dl/merged) and not in flight; the resolution is local-first (the dispatch state's merged-train record and the merge follow-ups ledger answer before the tracker) and fail-closed when neither source can answer a dependency.",
		parameters: DispatchSchema,
		execute: (_id, params: Params<typeof DispatchSchema>, signal, onUpdate, toolCtx) => {
			// The child outlives the tool call (fire-and-poll, #133): once the receipt resolves,
			// further onUpdate calls would hit a settled call — drop them, never throw.
			let live = true;
			const guarded: AgentToolUpdateCallback<unknown> | undefined = onUpdate
				? (u) => {
					if (!live) return;
					try {
						onUpdate(u);
					} catch {
						/* settled tool call: post-receipt updates are dropped, not fatal */
					}
				}
				: undefined;
			return runBounded(TOOL_NAMES.dispatch, toolCtx, (c) => dispatchImpl(c, params, signal, guarded, { parentModel: parentModelArg(toolCtx.model), registry: registryModels(toolCtx) })).finally(() => {
				live = false;
			});
		},
	});

	const cancelSchema = Type.Object({
		ticket: Type.Number({ description: "Ticket whose child should be cancelled" }),
	});
	const cancel = defineTool({
		name: TOOL_NAMES.cancel,
		label: "Cancel dev-loop child",
		description: "Kill the child currently working on a ticket (the worktree and branch are kept; re-dispatch resumes).",
		parameters: cancelSchema,
		execute: (_id, params: Params<typeof cancelSchema>, _s, _u, toolCtx) => runBounded(TOOL_NAMES.cancel, toolCtx, (c) => Promise.resolve(cancelImpl(c, String(params.ticket)))),
	});

	const branchesSchema = Type.Object({
		branches: Type.Array(Type.String(), { description: "Branch names, in the exact order to gate/merge" }),
	});
	const gate = defineTool({
		name: TOOL_NAMES.gate,
		label: "Run batch gate",
		description:
			"Run the batch gate: stack the given branches (in order) on the latest base in the gate worktree and run every configured check once. Returns green / red (with failing output tail) / conflict (named branch) / error.",
		parameters: branchesSchema,
		execute: (_id, params: Params<typeof branchesSchema>, _s, _u, toolCtx) =>
			runBounded(TOOL_NAMES.gate, toolCtx, async (ctx) => {
				// Hard enforcement of required review stages (spec 2026-12-09 §3.2): a local
				// refusal that precedes the script, every check and every remote call of the gate.
				const pending = pendingStageLines(ctx, params.branches);
				if (pending.length > 0) {
					const tail = pending.join("\n");
					return {
						...text(`GATE REFUSED — stage-pending: a required review stage is not satisfied for the current content of these branches. Nothing was checked.\n${tail}\nRun devloop_dispatch {stage, ticket} for each pending stage (a "changes" stage first needs the implementer's fix round, or devloop_overrule when its findings give no path forward), then gate again.`),
						details: { status: "error", tail, exitCode: 0, refusal: "stage-pending" } as GateOutcome,
						isError: true,
					};
				}
				const out = await runGateTrain({ scriptsDir: ctx.scriptsDir, repoRoot: ctx.cfg.root, branches: params.branches });
				const label =
					out.status === "green"
						? "GATE GREEN — the train is gated. Record the label dl/gated on the covered tickets, then devloop_merge with the same branches, same order."
						: out.status === "red"
						  ? "GATE RED — nothing merges. Read the tail, dispatch the owning implementer to fix, re-push, re-gate."
						  : out.status === "conflict"
							? `GATE CONFLICT at ${out.branch ?? "?"} — drop it from the train (gate the rest, or have the implementer rebase), then re-gate.`
							: "GATE ERROR — inspect the tail; this is usually a usage/config problem.";
				return { ...text(`${label}\n${out.tail}`), details: out, ...(out.status !== "green" ? { isError: true } : {}) };
		}),
	});

	const merge = defineTool({
		name: TOOL_NAMES.merge,
		label: "Merge gated train",
		description:
			"Merge a previously gated train: replays each branch on the current base, verifies the tree is exactly the gated tree, squashes each PR in order, deletes branches. Refusals: replay-conflict / tree-differs (re-gate) / notes-missing / branch-changed / pr-not-merged / not-gated-green. On success the tool books the merge itself (ticket #186): every merged branch's ticket is labelled dl/merged and closed; a label/close failure is reported in the result (MERGE FOLLOW-UP) and retried by devloop_status — the merge outcome never changes.",
		parameters: branchesSchema,
		execute: (_id, params: Params<typeof branchesSchema>, _s, _u, toolCtx) =>
			runBounded(TOOL_NAMES.merge, toolCtx, async (ctx) => {
				const out = await runMergeTrain({ scriptsDir: ctx.scriptsDir, repoRoot: ctx.cfg.root, branches: params.branches });
				if (out.status !== "merged") {
					const label = `MERGE REFUSED (${out.status}) — nothing was merged. ${out.status === "tree-differs" || out.status === "branch-changed" || out.status === "replay-conflict" ? "Re-gate the train first." : ""}`;
					return { ...text(`${label}\n${out.tail}`), details: out, isError: true };
				}
				// The merge bookkeeping (ticket #186): the tool records the merge ITSELF —
				// label dl/merged + close each merged branch's ticket. A bookkeeping failure
				// does not change the outcome: it is reported and ledgred for the status retry.
				const followups = bookMergedTickets(ctx, out.merged);
				const label = followups.length === 0
					? `MERGED ${out.merged.join(", ")} — the tickets are closed and labelled dl/merged.`
					: `MERGED ${out.merged.join(", ")}`;
				const body = followups.length === 0 ? `${label}\n${out.tail}` : `${label}\n${followups.join("\n")}\n${out.tail}`;
				return { ...text(body), details: out };
		}),
	});

	const status = defineTool({
		name: TOOL_NAMES.status,
		label: "Dev-loop status",
		description: "Show the loop's current state: in-flight children, open tickets with dl/ labels, capacity, and the last green gate record. Reclaims orphaned children (a dead pid reclassifies running -> crashed, freeing the slot and allowing a re-dispatch) and lists the children that reached a terminal state since the last status (late reports, with their report tail — an over-budget report swaps its tail for the contract lines, the section headings, the report path and the budget note). Counts the over-budget reports per role over the dispatch history, suppressed at zero. Retries pending merge follow-ups (ticket #186: a merged train's issue bookkeeping — dl/merged label and close — that failed at merge time; the section renders until each entry is closed and labelled). The open-tickets table marks a MERGED dependency with ✓ (done = closed + dl/merged). The children table defaults to scope 'focused' — in-flight children, anomalous terminals (crashed/interrupted/blocked) and terminals within the last 48 h; pass scope: 'full' for the complete children history. Whenever `docs.prd` is set a `## Ledger` section renders the spec ledger's per-section done/merged state, the gap count and the path; an absent, unreadable or unparseable ledger degrades to one warning line — the status never fails on it.",
		parameters: Type.Object({
			scope: Type.Optional(Type.String({ description: "'focused' (default): the children table keeps current work only (in-flight, anomalous and last-48h terminals; a note names the hidden count). 'full': the complete children history table. Every other section is identical." })),
		}),
		execute: (_id: string, params: unknown, _s: AbortSignal | undefined, _u: unknown, toolCtx: { cwd: string }): Promise<AgentToolResult<undefined>> =>
			runBounded(TOOL_NAMES.status, toolCtx, async (ctx) => {
				// scope validation (the parameter schema is advisory at this seam): an unknown
				// scope is a usage error, never a silent guess at either table.
				const scope = (params as { scope?: unknown } | undefined)?.scope ?? "focused";
				if (scope !== "focused" && scope !== "full") {
					return { ...text(`unknown scope ${JSON.stringify(scope)} — use "focused" (default: in-flight, anomalous and last-48h terminals) or "full" (the complete children history)`), isError: true };
				}
				const now = Date.now();
				// The reconcile pass: dead running entries are reclassified crashed WITH endedAt
				// and persisted, so this status (and the board, and the next dispatch) all agree
				// the slot is free. Late reports surface the terminals since the last status, then
				// ack them (a re-terminal of the same child carries a new endedAt and resurfaces).
				const { state } = reconcileState(ctx.stateDir, now);
				// The superseded chain member (ticket #435): the tickets child of an analyst
				// chain is an INTERMEDIATE terminal — when its base entry carries a strictly
				// newer generation (a later round recorded on the base), the base's report
				// supersedes the chain's interim verdict: the tickets entry leaves the late
				// view without surfacing and is acked with the rest — its verdict lives in
				// the plan record and in its own report file. Mid-chain (the base OLDER than
				// the tickets child) both surface: the chain message and the round verdict.
				const lateAll = unseenTerminals(state, readSeen(ctx.stateDir));
				const superseded = lateAll.filter(([k, e]) => {
					// Ticket #438: attribute the chain base by the entry's `chainOf` tag —
					// the key's `-tickets` suffix proves nothing (a spec slug can end in
					// `-tickets`). The tag must name a real base: the base entry below has
					// to exist. An untagged entry reads by the suffix rule, exactly as today.
					const baseKey = e.chainOf !== undefined
						? e.chainOf
						: k.endsWith("-tickets") ? k.slice(0, -"-tickets".length) : null;
					if (baseKey === null) return false;
					const base = state[baseKey];
					return !!base && base.status !== "running" && terminalTime(base) > terminalTime(e);
				});
				const supKeys = new Set(superseded.map(([k]) => k));
				const late = lateAll.filter(([k]) => !supKeys.has(k));
				// (#208) The per-role over-budget counts over the WHOLE dispatch history: every
				// entry carrying a persisted count past its role's budget. Suppressed at zero;
				// the board renders the same count from the same file.
				const budgets = ctx.cfg.prose === false ? {} : ctx.cfg.prose.reportWords;
				const overByRole = new Map<string, number>();
				for (const e of Object.values(state)) {
					const b = budgets[e.role];
					if (e.reportWords === undefined || b === undefined || e.reportWords <= b) continue;
					overByRole.set(e.role, (overByRole.get(e.role) ?? 0) + 1);
				}
				const overBudgetLine = [...overByRole.entries()].map(([r, c]) => (c === 1 ? `1 ${r}` : `${c} ${r}s`)).join(", ");
				// (#212, #280) decisions: compact — an informational line: the journal's
				// live entries past the prose.decision_entries TRIGGER report the trigger
				// state only (plain-language spec §7.2). The GATE compacts an over-trigger
				// journal on the next train — no ticket is ever raised for it. The journal
				// is the RESOLVED docs.decisions path (ticket #274). Suppressed at
				// prose: false, within the trigger, when the path cannot resolve, or when
				// the journal cannot be read — a display line never fails the status.
				let compactNote: string | null = null;
				if (ctx.cfg.prose !== false) {
					const journal = resolveDecisionsPath(ctx.cfg);
					if (journal.status === "ok") {
						try {
							const entries = journalEntries(readFileSync(journal.path, "utf8"));
							if (decisionsCompact(entries, ctx.cfg.prose.decisionEntries)) {
								compactNote = `decisions: compact — ${entries.length} entries over the prose.decision_entries trigger (${ctx.cfg.prose.decisionEntries}): the gate compacts to prose.decision_keep (${ctx.cfg.prose.decisionKeep}) on the next train`;
							}
						} catch {
							/* no journal to measure — no line */
						}
					}
				}
				// (#186) Retry the pending merge follow-ups BEFORE rendering: the lines below
				// reflect this retry's outcome (completed entries leave the ledger here).
				const followupLines = retryMergeFollowups(ctx);
				// (#167) The dispatch.json read path is untouched: only the RENDER filters.
				// focused = in-flight + anomalous terminals + terminals within the recent window;
				// full = the legacy complete table.
				const allKids = Object.entries(state);
				const kidsEntries = scope === "focused" ? allKids.filter(([, e]) => isFocusedEntry(e, now)) : allKids;
				const hidden = allKids.length - kidsEntries.length;
				const kids = kidsEntries
					.map(([k, e]) => `| #${k} | ${e.role} | ${e.branch ?? "-"} | ${e.status}${e.textMode ? ` (${TEXT_MODE_MARK})` : ""} | ${new Date(e.startedAt).toISOString().slice(0, 16).replace("T", " ")} |`)
					.join("\n");
				const openIssues = listOpenIssues(ctx.repoSlug);
				const depsOf = ticketDeps(ctx.repoSlug);
				// (#186) The closed list feeds the merged set below AND the hold-expiry axis
				// (#164) of the fill line below.
				const closedIssues = listClosedIssues(ctx.repoSlug);
				// (#186) The merged set feeds the depends column: a dependency is DONE only when
				// its ticket is closed AND carries dl/merged (the merge bookkeeping's fact).
				const mergedSet = new Set(closedIssues.filter((i) => i.labels.includes("dl/merged")).map((i) => i.number));
				// (#286, #317) The train fill state: the SAME pure rule, the SAME issue-fact
				// builder (buildIssueInfos) and the SAME hold resolution (resolveActiveHolds)
				// the stop gate applies. An approved branch waits while a related ticket
				// (shared dl/area/* or a dependency edge) is dl/in-review, below gate.train_max.
				// An active until-closed hold withholds its tickets from the set, as at the gate.
				// The line names why the gate clause is quiet; structurally, it cannot disagree.
				const fillIssues = buildIssueInfos(openIssues, state, depsOf);
				const inFlightNums = Object.entries(state)
					.filter(([, e]) => e.status === "running" && e.role === "implementer")
					.map(([k]) => Number(k))
					.filter((n) => Number.isFinite(n));
				const holdView = resolveActiveHolds(readLoopHolds(ctx.stateDir), closedIssues.map((i) => i.number), terminalBlockersFrom(state));
				const fills = trainFills(classifyDrive(fillIssues, [...mergedSet], inFlightNums).approved.filter((n) => !holdView.all.has(n)), fillIssues, ctx.cfg.gate.trainMax);
				const fillLine = renderTrainFills(fills);
				// Review stages (spec 2026-12-09 §3.2 rule 3): per in-review ticket, each applicable
				// stage and its state. The section exists only when a review stage is configured.
				const stageRows: string[] = [];
				if (stagesAt(ctx.cfg.stages, "review").length > 0) {
					const records = readStageRecords(ctx.stateDir);
					for (const i of openIssues) {
						if (!i.labels.includes("dl/in-review") && !i.labels.includes("dl/approved")) continue;
						const branch = state[String(i.number)]?.branch;
						if (!branch) continue;
						for (const v of reviewStageViews(ctx, branch, i.number, i.labels, state, records, i.body)) {
							stageRows.push(`| #${i.number} | ${v.stage.name} | ${v.stage.required ? "yes" : "no"} | ${stageStateText(v)} |`);
						}
					}
				}
				const stagesBlock = stagesAt(ctx.cfg.stages, "review").length > 0
					? ["## Stages (in-review tickets)", "| # | stage | required | state |", "|---|---|---|---|", ...(stageRows.length > 0 ? stageRows : ["| - | (none) | - | - |"]), ""]
					: [];
				const issues = openIssues
					.map((i) => {
						const labels = i.labels.filter((l) => l.startsWith("dl/"));
						const labelNames = labels.join(", ") || "-";
						const deps = depsOf(i).map((d) => `#${d}${mergedSet.has(d) ? "✓" : ""}`).join(" ");
						// Polish depth (ticket #105): only a ticket in the review window can accrue
						// should-fix rounds; a tracker blip there degrades to "-" (status never fails
						// on an auxiliary probe) and an at-cap depth is flagged for the accept-tail branch.
						let polish = "-";
						if (labels.includes("dl/in-review") || labels.includes("dl/approved")) {
							try {
								const rounds = countShouldFixRounds(issueComments(ctx.repoSlug, i.number));
								polish = `${rounds}/${ctx.cfg.review.maxFollowupDepth}${acceptTailDue(rounds, ctx.cfg.review.maxFollowupDepth) ? " cap" : ""}`;
							} catch {
								/* depth unknown; the row still renders */
							}
						}
						return `| #${i.number} | ${i.title} | ${labelNames} | ${deps || "-"} | ${polish} |`;
					})
					.join("\n");
				const running = Object.values(state).filter((e) => e.status === "running" && e.role === "implementer").length;
				const trainFile = path.join(ctx.stateDir, "train-green.txt");
				let train = "(no gated train)";
				try {
					const slot = readFileSync(trainFile, "utf8");
					// Partial-merge window (#266): stage from the newest matching ledger entry
					// when one exists — the slot still carries the gate-time pending rows
					// mid-window. Fields 1-4 only: the entry's field 5 (the base oid) is the
					// operators' and guards' fact, not display content.
					const entry = newestMatchingTrainEntry(
						ctx.stateDir,
						slot.split("\n").map((l) => l.trim().split(/\s+/)[0]),
					);
					let rows: string;
					try {
						rows = entry !== null ? readFileSync(entry, "utf8") : slot;
					} catch {
						rows = slot; // an unreadable entry never shadows the slot
					}
					train = rows
						.split("\n")
						.filter((l) => l.trim() !== "")
						.map((l) => l.trim().split(/\s+/).slice(0, 4).join(" "))
						.join(" | ");
				} catch {
					/* no record */
				}
				// (#121 review M2) The ack is the LAST fallibility-free step: the tracker calls
				// above can error the tool after the report is rendered — if the ledger were
				// updated first, a gh blip would consume the late report and it would never
				// surface again. Building the text first means an errored status re-lists it next.
				if (late.length > 0 || superseded.length > 0) {
					ackTerminals(ctx.stateDir, Object.fromEntries([...late, ...superseded].map(([k, e]) => [k, terminalTime(e)])));
				}
				return text(
					[`# devloop status`, "", `Implementers in flight: ${running}/${ctx.cfg.implementers.max}`, ...(fillLine ? [fillLine] : []), ...variablesLine(ctx), ...sessionFoldersLines(ctx), ...(compactNote ? [compactNote] : []), "", "## Children", "| ticket | role | branch | status | since |", "|---|---|---|---|---|", kids || "| - | - | - | (none) | - |", ...(hidden > 0 ? [`(${hidden} historical ${hidden === 1 ? "row" : "rows"} not shown — the focused view keeps in-flight, anomalous and last-48h terminals; call devloop_status with scope="full" for the complete children history)`] : []), "", "## Late reports (terminal since your last status)", ...lateReportsBlock(ctx, late), ...(overBudgetLine ? ["", `Over-budget reports: ${overBudgetLine}`] : []), ...(followupLines.length > 0 ? ["", "## Merge follow-ups (devloop_merge bookkeeping)", ...followupLines] : []), "", "## Open tickets", "| # | title | dl/ labels | depends | polish |", "|---|---|---|---|---|", issues || "| - | (none) | - | - | - |", "", ...stagesBlock, ...planStatusBlock(ctx, state), ...ledgerStatusBlock(ctx), `## Last green gate`, train, ""].join("\n"),
				);
		}),
	});

	const pause = defineTool({
		name: TOOL_NAMES.pause,
		label: "Pause dev-loop",
		description:
			"Operator pause: terminate every running child (worktrees kept), write HANDOFF.md (per-child positions + board snapshot) in the notes dir, and comment on the interrupted tickets. On resume (fresh session + 'keep going'), step 0 reads the handoff and re-dispatches the interrupted children.",
		parameters: Type.Object({}),
		execute: (_id, _params, _s, _u, toolCtx) => runBounded(TOOL_NAMES.pause, toolCtx, (c) => pauseImpl(c)),
	});

	const overruleSchema = Type.Object({
		ticket: Type.Number({ description: "Ticket whose reviewer verdict is overruled" }),
		stage: Type.Optional(Type.String({ description: "Name of the review stage to overrule; omit to overrule the code review" })),
		reason: Type.String({ description: "Why the verdict is set aside (at least 20 characters; it is recorded on the ticket)" }),
	});
	const overrule = defineTool({
		name: TOOL_NAMES.overrule,
		label: "Overrule a reviewer",
		description:
			"Overrule a CHANGES REQUIRED verdict of the code review (no stage) or of one review stage (stage) for a ticket, with a reason. Use it when the findings give no path forward (nothing to fix, or the content belongs to another ticket) or are not critical. Never use it for a correctness or security finding, or to save time. Needs an existing CHANGES verdict for the current content; records the reason as a comment on the ticket; the result reads OVERRULED and counts as passed until the content (stage) or the review report (code review) changes. Cannot overrule the batch gate, the scenario stage or the plan loop. Sets no label.",
		parameters: overruleSchema,
		execute: (_id, params: Params<typeof overruleSchema>, _s, _u, toolCtx) => runBounded(TOOL_NAMES.overrule, toolCtx, (c) => overruleImpl(c, params)),
	});

	return [dispatch, cancel, pause, gate, merge, status, overrule];
}

// Re-export for index.ts and tests.
export { runningCount };
