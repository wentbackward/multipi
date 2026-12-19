import { spawnSync } from "node:child_process";
import { expand, expandAll, parseVarsBlock, resolveVars, type VarDef, type VarValues } from "./vars.ts";
import { DEFAULT_BANNED, DEFAULT_MAX_PARAGRAPH_SENTENCES, DEFAULT_MAX_SENTENCE_WORDS, type ProseRules } from "./prose.ts";
import { COMPACTION_HARD_RESERVE } from "./compaction.ts";
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import os from "node:os";

export interface CheckSpec { name: string; command: string; heavy: boolean; summary?: string; /** Keeps the check out of the gate's parallel set (ticket #288); it runs alone. Default false. */ serial: boolean; /** Stall guard bound in minutes (fractional allowed); absent when missing, zero, negative or malformed (ticket #288). */ stallMinutes?: number; }
export interface HeavyConfig {
	slots: number;
	memoryMax?: string;
	portEnv?: string;
	portBase: number;
	portStep: number;
	cleanTemp: string[];
	cleanTempMinutes: number;
	pollSeconds: number;
}
/** The implementer capacity (ticket #287): the in-flight implementers of `devloop_dispatch`,
 * the stop gate, the board census, the plan-loop ticket review and the ledger slice cap
 * (2 × it). `heavy.slots` stays the machine-wide heavy-JOB limit of `heavy.sh` and the gate;
 * the two limits have different costs and are configured apart. */
export interface ImplementersConfig {
	max: number;
}
/** The compaction-deferral knobs (ticket #408): when the `session_before_compact`
 * hook cancels. `deferMidWave` false makes the hook never cancel (compaction is
 * pure threshold behaviour); `hardReserve` sets the ceiling (contextWindow minus
 * the reserve). Both default to the #405 hardcoded behaviour. */
export interface CompactionConfig {
	deferMidWave: boolean;
	hardReserve: number;
}
export interface StopGateConfig { requireCleanTree: boolean; maxBlocks: number; }
/** The gate block (ticket #286): train-composition settings. */
export interface GateConfig {
	/** The most branches in one gate train. The stop-gate fill rule holds an approved
	 * branch while a related ticket is dl/in-review and fewer branches wait than this. */
	trainMax: number;
}
/** The default gate.train_max (ticket #286): three branches per train. */
export const DEFAULT_TRAIN_MAX = 3;
export interface MergeConfig { method: string; deleteBranch: boolean; }

/** Orchestrator-side bounds (spec 2026-11-15 §2): the devloop_* tool-call ceiling. */
export interface OrchestratorConfig {
	/** Minutes before a devloop_* tool call resolves with a timeout error (default 45). */
	toolTimeoutMinutes: number;
}

/** Review-loop budget (ticket #105): the per-ticket should-fix follow-up cap. */
export interface ReviewConfig {
	/** Max should-fix re-dispatches per ticket before the tail is accepted (accept-tail, skill §4). */
	maxFollowupDepth: number;
}

/** The polish budget default (ticket #105): two should-fix rounds, then the tail is accepted. */
export const DEFAULT_MAX_FOLLOWUP_DEPTH = 2;

/** The loop's label state machine — the ONLY loop state (GitHub issue labels), pinned here as the
 * single vocabulary so code, docs/SPEC.md and the freshness pin (tests/unit/spec-freshness.test.ts)
 * cannot drift (ticket #110). The flow: in-progress → in-review → approved → gated → merged,
 * with blocked reachable from any phase. A new label enters here AND in SPEC.md in the same change. */
export const LOOP_LABELS = ["dl/in-progress", "dl/in-review", "dl/approved", "dl/gated", "dl/merged", "dl/blocked"] as const;

/** The documented label FAMILY heads (the complement to `LOOP_LABELS`, ticket #143).
 * Family labels CLASSIFY — the affected area of a ticket — and are NOT part of the
 * lifecycle state machine: the doctor's lifecycle scan (and the label-driven loop
 * logic) exempts them. The spec-freshness drift sweep accepts a family HEAD token
 * (`dl/area`) as covered by its head + "/", so every `dl/area/<x>` label is exempt
 * without being enumerated one by one. Pure data; no behaviour. */
export const LOOP_LABEL_FAMILIES = ["dl/area/"] as const;

/** Every key of `.devloop.json` the loop ACCEPTS — the single source of truth for the config
 * schema (ticket #110). Dot-path form, nested groups listed before their leaves; `checks[].*`
 * are the element keys of the `checks` array. `cleanup.stale_days` is read shell-side by
 * `scripts/cleanup-worktrees.sh` (via the shared `cfg` reader) — it is part of the same
 * `.devloop.json` surface even though the TS parser does not consume it. Adding a key the
 * parser (or a loop script) honours WITHOUT adding it here AND in docs/SPEC.md's configuration
 * table is what the config-key freshness pin makes red. Residual, by design (the conservative
 * mandate): the pin enforces equivalence between THIS LIST and the SPEC table, not between
 * the list and the parser — a key omitted from BOTH list and SPEC stays green; the list's
 * own completeness is held by review, and each parser-accepting site adds its keys here. */
export const DEVLOOP_CONFIG_KEYS = [
	"base_branch",
	"remote",
	"fast_check",
	"format",
	"format_extensions",
	"checks",
	"checks[].name",
	"checks[].command",
	"checks[].heavy",
	"checks[].serial",
	"checks[].stall_minutes",
	"checks[].summary",
	"gate",
	"gate.train_max",
	"gate_setup",
	"gate_worktree",
	"worktree_dir",
	"factory",
	"scenarios",
	"scenarios.dir",
	"scenarios.run",
	"scenarios.run_seconds",
	"scenarios.judge",
	"scenarios.judge_seconds",
	"scenarios.pass",
	"scenarios.min_satisfaction",
	"scenarios.sealed",
	"child_silence_minutes",
	"children",
	"children.preamble",
	"notes_dir",
	"reports_dir",
	"logs_dir",
	"heavy",
	"heavy.slots",
	"heavy.memory_max",
	"heavy.port_env",
	"heavy.port_base",
	"heavy.port_step",
	"heavy.clean_temp",
	"heavy.clean_temp_minutes",
	"heavy.poll_seconds",
	"implementers",
	"implementers.max",
	"compaction",
	"compaction.defer_mid_wave",
	"compaction.hard_reserve",
	"stop_gate",
	"stop_gate.require_clean_tree",
	"stop_gate.max_blocks",
	"merge",
	"merge.method",
	"merge.delete_branch",
	"policy",
	"policy.posture",
	"policy.repos",
	"policy.secondaries",
	"policy.token_ttl_minutes",
	"orchestrator",
	"orchestrator.tool_timeout_minutes",
	"review",
	"review.max_followup_depth",
	"cleanup",
	"cleanup.stale_days",
	"deploy",
	"roles",
	"roles.<name>.model",
	"roles.<name>.thinking",
	"stages",
	"stages[].name",
	"stages[].role",
	"stages[].at",
	"stages[].required",
	"stages[].paths",
	"stages[].labels",
	"stages[].rubric",
	"stages[].threshold",
	"stages[].needs_image",
	"stages[].prepare",
	"stages[].prepare_seconds",
	"stages[].prepare_heavy",
	"stages[].trusted_paths",
	"stages[].max_rounds",
	"plan",
	"plan.review",
	"plan.max_rounds",
	"plan.design_direction",
	"docs",
	"docs.prd",
	"docs.ledger",
	"docs.decisions",
	"prose",
	"prose.max_sentence_words",
	"prose.max_paragraph_sentences",
	"prose.banned",
	"prose.paths",
	"prose.report_words",
	"prose.report_words.<role>",
	"prose.decision_words",
	"prose.decision_entries",
	"prose.decision_keep",
	"vars",
	"vars.<name>",
	"vars.<name>.file",
] as const;

/** Permission-policy posture (permission-policy spec §3): what an UNMATCHED call does. */
export type PolicyPosture = "allow" | "ask";

/** Permission-policy knobs (permission-policy spec §6/§7.3/§11-P1). The `policy` block of .devloop.json.
 * Rule arrays live in the sibling permissions.json (loaded by extension/src/policy.ts). */
export interface PolicyConfig {
	/** Default-allow with curated deny/ask classes (operator-confirmed); "ask" is the strict flip (future). */
	posture: PolicyPosture;
	/** Repo allowlist: "self" or absolute MAIN-repo ROOTS (spec §7.1) — the parent of the
	 * .git common dir, i.e. what rev-parse resolves every acting checkout TO. A linked
	 * WORKTREE path is an inert entry: it parses (it is absolute) but never matches, because
	 * the evaluator compares resolved main roots against these (schema note, ticket #55). */
	repos: string[];
	/** Foreign absolute MAIN-repo ROOTS where a mutation ASKS instead of denying (spec §7.1)
	 * — the same main-root, not worktree-path, convention as `repos`. */
	secondaries: string[];
	/** Ask-token TTL in minutes (spec §6; consumed by the phase-2 mint). */
	tokenTtlMinutes: number;
}

/** Confirmed defaults (operator 2026-11-09): default-allow, self-only, no secondaries, 10 min TTL. */
export const DEFAULT_POLICY: PolicyConfig = { posture: "allow", repos: ["self"], secondaries: [], tokenTtlMinutes: 10 };

/** Operating mode preset (dark-factory spec §1); see scenariosOn for the defaults it sets. */
export type FactoryMode = "collaborative" | "dark";

/** Scenario store settings (dark-factory spec §2). The block's mere presence turns the store on. */
export interface ScenariosConfig {
	dir?: string;
	run?: string;
	runSeconds: number;
	judge?: string;
	judgeSeconds: number;
	pass: number;
	minSatisfaction: number;
	sealed: number;
}

/** The children block (ticket #285): what every child reads around its role brief. */
export interface ChildrenConfig {
	/** Path to the operator preamble text (absolute, `~/`, or relative to the repo root).
	 * Unset = no preamble; a set path that cannot be read refuses the dispatch. */
	preamble?: string;
}

export interface DevloopConfig {
	/** Main worktree root (where .devloop.json lives). */
	root: string;
	baseBranch: string;
	remote: string;
	fastCheck?: string;
	format?: string;
	formatExtensions?: string[];
	checks: CheckSpec[];
	gateSetup?: string;
	gateWorktree?: string;
	/** The gate block (ticket #286); always present, defaults when the block is absent. */
	gate: GateConfig;
	/** Single dir holding all issue worktrees (default: <stateDir>/worktrees/<repo>; relative resolves against the repo PARENT). */
	worktreeDir?: string;
	/** Operating mode preset: "dark" turns scenarios on unless explicitly off; anything else is "collaborative". */
	factory: FactoryMode;
	/** Scenario store: an object (block present ⇒ store on in any mode); false (explicit off, wins even in dark); absent ⇒ on only in dark. */
	scenarios?: ScenariosConfig | false;
	/** Watchdog: kill a child that emits no output for this many minutes (default 30). */
	childSilenceMinutes: number;
	/** What every child reads around its role brief (ticket #285); always present. */
	children: ChildrenConfig;
	/** May hold `{{name}}` placeholders of project variables (spec 2026-12-10-state-dir-variables). */
	notesDir?: string;
	/** Child reports folder (default <stateDir>/reports); may hold placeholders like `notesDir`. */
	reportsDir?: string;
	logsDir?: string;
	heavy: HeavyConfig;
	/** The implementer capacity (ticket #287); always present, defaults to `heavy.slots`. */
	implementers: ImplementersConfig;
	/** The compaction-deferral knobs (ticket #408); always present, defaults to the #405 behaviour. */
	compaction: CompactionConfig;
	stopGate: StopGateConfig;
	merge: MergeConfig;
	/** Ask-token TTL / repo allowlist / posture (spec §11-P1); always present, defaults when the block is absent. */
	policy: PolicyConfig;
	/** Tool-call bound (spec 2026-11-15 §2); always present, defaults when the block is absent. */
	orchestrator: OrchestratorConfig;
	/** Per-ticket should-fix budget (ticket #105); always present, defaults when the block is absent. */
	review: ReviewConfig;
	deploy?: string;
	/** Per-role model / thinking overrides (`roles.<name>.*`); `{}` when the block is absent. */
	roles: Record<string, RoleOverride>;
	/** Configured stages (`stages[]`), valid entries only; `[]` when the key is absent. */
	stages: StageSpec[];
	/** The plan loop's knobs (`plan.*`); always present. */
	plan: PlanConfig;
	/** The docs keys (`docs.*`, spec ledger §1); always present, fields optional. */
	docs: DocsConfig;
	/** The prose lint block (plain-language spec §2, ticket #204; default flipped OFF by
	 * ticket #417): an absent block parses to `false` — enforcement is opt-in. An explicit
	 * block enables lint with the defaults; `false` is unchanged. The style GUIDANCE ships
	 * in every brief regardless (brief.ts resolveStyleBlock). */
	prose: ProseConfig | false;
	/** Project variables for the path keys that expand `{{name}}` (spec 2026-12-09-config-variables). */
	vars: Record<string, VarDef>;
}

/** The docs keys (spec 2026-12-12-spec-ledger §1, ticket #187): the spec-ledger feature.
 * `prd` names the PRD file(s) — the intent, read-only to the loop; unset leaves the whole
 * feature dormant (spec §1: off by default). `ledger` names the ledger file; the default
 * `docs/PROGRESS.md` applies ONLY when `prd` is set. `decisions` names the decisions
 * journal (ticket #274): its default applies ALWAYS — the journal has no dormancy. All
 * three expand `{{name}}` variables. */
export interface DocsConfig {
	prd?: string[];
	ledger?: string;
	decisions?: string;
}

/** The default ledger path, applied only when `docs.prd` is set (spec ledger §1). */
export const LEDGER_DEFAULT = "docs/PROGRESS.md";

/** The default decisions-journal path (ticket #274): applied ALWAYS — the journal exists
 * in every installation, with or without `docs.prd`, unlike the ledger default. */
export const DECISIONS_DEFAULT = "docs/DECISIONS.md";

/** The prose lint knobs (plain-language spec §2/§7.4, ticket #204): the `prose` block of
 * .devloop.json. An ABSENT block is OFF (#417: enforcement is opt-in); `false` turns
 * every part of the spec off; an explicit block is ON with these defaults. */
export interface ProseConfig {
	/** Rule 1: the sentence word ceiling. */
	maxSentenceWords: number;
	/** Rule 2: the paragraph sentence ceiling. */
	maxParagraphSentences: number;
	/** Rule 5: the banned terms — an explicit list REPLACES the default. */
	banned: string[];
	/** The files the gate check reads (glob[]); expands `{{name}}` placeholders. */
	paths: string[];
	/** Per-role report budgets (spec §5); a role not named has no budget. An explicit map
	 * REPLACES the default map (the banned/paths discipline). */
	reportWords: Record<string, number>;
	/** The longest `decision.sh` entry (spec §7.4). */
	decisionWords: number;
	/** The compaction TRIGGER (ticket #280): the journal is compact when its live
	 * entries pass it — STRICTLY past, never at it. */
	decisionEntries: number;
	/** The compaction FLOOR (ticket #280): an over-trigger compaction moves the oldest
	 * entries until the journal holds this many. The pair (trigger > floor) is the
	 * hysteresis: compaction fires rarely and lands far from the trigger. */
	decisionKeep: number;
}

/** The §2/§7.4 defaults of the prose block (the engine's rule defaults live in prose.ts). */
export const DEFAULT_PROSE_PATHS: readonly string[] = ["*.md", "docs/**/*.md"];
export const DEFAULT_PROSE_REPORT_WORDS: Readonly<Record<string, number>> = { implementer: 400, "code-reviewer": 600, verifier: 600, analyst: 800 };
export const DEFAULT_DECISION_WORDS = 150;
export const DEFAULT_DECISION_ENTRIES = 100;
export const DEFAULT_DECISION_KEEP = 40;

/** A fresh copy of the default prose config: an explicit block is ON with these
 * (#417); an absent block is OFF — this copy never rides an absent block. */
export function defaultProseConfig(): ProseConfig {
	return {
		maxSentenceWords: DEFAULT_MAX_SENTENCE_WORDS,
		maxParagraphSentences: DEFAULT_MAX_PARAGRAPH_SENTENCES,
		banned: [...DEFAULT_BANNED],
		paths: [...DEFAULT_PROSE_PATHS],
		reportWords: { ...DEFAULT_PROSE_REPORT_WORDS },
		decisionWords: DEFAULT_DECISION_WORDS,
		decisionEntries: DEFAULT_DECISION_ENTRIES,
		decisionKeep: DEFAULT_DECISION_KEEP,
	};
}

/** The lint rules of the prose block (ticket #209): the three rule knobs as the engine
 * (`prose.ts` `lintProse`) takes them — the ONE mapping every lint consumer (prose-cli,
 * the dispatch warning) shares. `false` (the off-switch) has no rules: nothing to lint. */
export function proseRules(prose: ProseConfig | false): ProseRules | false {
	if (prose === false) return false;
	return {
		maxSentenceWords: prose.maxSentenceWords,
		maxParagraphSentences: prose.maxParagraphSentences,
		banned: prose.banned,
	};
}

/** Parse the `prose` block. An ABSENT block — or an explicit `null` — is OFF (#417:
 * enforcement is opt-in; the raw shell readers answer empty for both, so the TS parse
 * and the shell reads never split). `false` is the explicit off-switch; an explicit
 * object enables lint. A non-object, non-false value falls back to the defaults WITH a
 * warning (the operator wrote something and it must be heard as rejected). Per key: a present-but-invalid value
 * falls back to its default with a warning (the review-block discipline); an absent key
 * keeps its default silently. `prose.paths` entries expand `{{name}}` with the CURRENT
 * project values; an unresolved placeholder warns and the entry stays literal (an inert
 * glob that matches nothing). */
export function parseProseBlock(raw: unknown, warn: (m: string) => void, varValues: VarValues): ProseConfig | false {
	if (raw === undefined || raw === null) return false; // #417: an absent block OR null leaves the lint off — the raw shell readers (`cfg prose ''`) answer empty for both
	if (raw === false) return false;
	const cfg = defaultProseConfig();
	const o = (typeof raw === "object" && raw !== null && !Array.isArray(raw) ? raw : null) as Record<string, unknown> | null;
	if (o === null) {
		warn(`prose: ${JSON.stringify(raw)} is not an object or false — falling back to the defaults`);
		return cfg;
	}
	const knob = (key: string, v: unknown, d: number): number => {
		if (typeof v === "number" && Number.isInteger(v) && v >= 1) return v;
		warn(`prose.${key}: ${JSON.stringify(v)} is not a positive integer — falling back to ${d}`);
		return d;
	};
	if ("max_sentence_words" in o) cfg.maxSentenceWords = knob("max_sentence_words", o.max_sentence_words, cfg.maxSentenceWords);
	if ("max_paragraph_sentences" in o) cfg.maxParagraphSentences = knob("max_paragraph_sentences", o.max_paragraph_sentences, cfg.maxParagraphSentences);
	if ("decision_words" in o) cfg.decisionWords = knob("decision_words", o.decision_words, cfg.decisionWords);
	if ("decision_entries" in o) cfg.decisionEntries = knob("decision_entries", o.decision_entries, cfg.decisionEntries);
	if ("decision_keep" in o) cfg.decisionKeep = knob("decision_keep", o.decision_keep, cfg.decisionKeep);
	const strListKey = (key: string, v: unknown, d: readonly string[]): string[] => {
		if (!Array.isArray(v)) {
			warn(`prose.${key}: ${JSON.stringify(v)} is not a string array — falling back to the defaults`);
			return [...d];
		}
		const kept: string[] = [];
		for (const e of v) {
			if (typeof e === "string" && e !== "") kept.push(e);
			else warn(`prose.${key}: ${JSON.stringify(e)} is not a non-empty string — dropped`);
		}
		return kept;
	};
	if ("banned" in o) cfg.banned = strListKey("banned", o.banned, DEFAULT_BANNED);
	if ("paths" in o) cfg.paths = strListKey("paths", o.paths, DEFAULT_PROSE_PATHS);
	if ("report_words" in o) {
		const rw = o.report_words;
		if (typeof rw !== "object" || rw === null || Array.isArray(rw)) {
			warn(`prose.report_words: ${JSON.stringify(rw)} is not an object — falling back to the defaults`);
		} else {
			// The given map REPLACES the default map (the banned/paths discipline): a role
			// the operator does not name has no budget (spec §2).
			const kept: Record<string, number> = {};
			for (const [role, v] of Object.entries(rw as Record<string, unknown>)) {
				if (typeof v === "number" && Number.isInteger(v) && v >= 1) kept[role] = v;
				else warn(`prose.report_words.${role}: ${JSON.stringify(v)} is not a positive integer — dropped`);
			}
			cfg.reportWords = kept;
		}
	}
	const expanded = expandAll(cfg.paths, varValues);
	if (expanded.missing.length > 0) {
		const named = expanded.missing.map((m) => `\`{{${m}}}\``).join(", ");
		warn(`prose.paths: cannot resolve ${named} — the variable has no value; the entr${expanded.missing.length > 1 ? "ies stay" : "y stays"} literal and matches nothing`);
	}
	cfg.paths = expanded.texts;
	return cfg;
}

/** Parse the `docs` block. Config-layer discipline: a malformed block coerces to `{}`;
 * `prd` accepts a single path or an array of paths (empty/non-string entries drop);
 * a non-string `ledger` or `decisions` reads as unset. */
export function parseDocsBlock(raw: unknown): DocsConfig {
	const o = (typeof raw === "object" && raw !== null && !Array.isArray(raw) ? raw : {}) as Record<string, unknown>;
	const prdRaw = o.prd;
	const prd =
		typeof prdRaw === "string" && prdRaw !== ""
			? [prdRaw]
			: Array.isArray(prdRaw)
				? prdRaw.filter((x): x is string => typeof x === "string" && x !== "")
			: undefined;
	const out: DocsConfig = {};
	if (prd && prd.length > 0) out.prd = prd;
	const ledger = str(o.ledger);
	if (ledger) out.ledger = ledger;
	const decisions = str(o.decisions);
	if (decisions) out.decisions = decisions;
	return out;
}

/** The resolved docs surface (resolveDocsPaths): dormant (`docs.prd` unset), resolved
 * (entries + ledger path, absolute, repo-root anchored), or a config error naming the key
 * and the variable of the first unresolved placeholder. */
export type DocsResolution =
	| { status: "off" }
	| { status: "ok"; prd: string[]; ledger: string }
	| { status: "error"; error: string };

/** The shared error of an unresolved placeholder in a docs key — the §6 wording
 * (`docs/SPEC.md`: "cannot resolve `{{name}}`"), shared by both resolvers (ticket #187/#274). */
function docsUnresolvedError(key: string, text: string, values: VarValues): string | null {
	const missing = expand(text, values).missing;
	if (missing.length === 0) return null;
	return `${key}: cannot resolve \`{{${missing[0]}}}\` — the variable has no value (a config error: fix .devloop.json or the variable's file)`;
}

/**
 * The ONE resolver of the docs keys (spec ledger §1, ticket #187 — the gate ledger check
 * and the analyst brief cite it by this name). Resolution is stamp-first where a ticket
 * context exists: `stamp` (the ticket's `multipi:vars` values, parsed with parseStamp)
 * wins; the current project values are the unstamped fallback (the ticketValues pattern —
 * the two are never merged). A placeholder with no value is a misconfigured error naming
 * the key and the variable (docs/SPEC.md §6's "cannot resolve `{{name}}`" wording), never
 * an empty string. Relative paths resolve against the repo root; absolute pass through.
 */
export function resolveDocsPaths(cfg: DevloopConfig, stamp?: VarValues | null): DocsResolution {
	const prd = cfg.docs.prd;
	if (!prd || prd.length === 0) return { status: "off" };
	const values = stamp ?? resolveVars(cfg).values;
	for (const p of prd) {
		const e = docsUnresolvedError("docs.prd", p, values);
		if (e) return { status: "error", error: e };
	}
	const ledgerRaw = cfg.docs.ledger ?? LEDGER_DEFAULT;
	const el = docsUnresolvedError("docs.ledger", ledgerRaw, values);
	if (el) return { status: "error", error: el };
	const abs = (p: string): string => (p.startsWith("/") ? p : path.resolve(cfg.root, p));
	return { status: "ok", prd: prd.map((p) => abs(expand(p, values).text)), ledger: abs(expand(ledgerRaw, values).text) };
}

/** The resolved decisions-journal path (ticket #274): `ok` with the ABSOLUTE path, or
 * `error` naming the key and the variable. Unlike the ledger surface there is NO dormant
 * state: `docs.decisions` unset applies DECISIONS_DEFAULT unconditionally — every
 * installation carries the journal. Stamp-first with the same values and the same error
 * wording as resolveDocsPaths (one grammar, TS and shell). */
export type DecisionsResolution =
	| { status: "ok"; path: string }
	| { status: "error"; error: string };

export function resolveDecisionsPath(cfg: DevloopConfig, stamp?: VarValues | null): DecisionsResolution {
	const values = stamp ?? resolveVars(cfg).values;
	const raw = cfg.docs.decisions ?? DECISIONS_DEFAULT;
	const err = docsUnresolvedError("docs.decisions", raw, values);
	if (err) return { status: "error", error: err };
	const p = expand(raw, values).text;
	return { status: "ok", path: p.startsWith("/") ? p : path.resolve(cfg.root, p) };
}

export interface Paths {
	stateDir: string;
	/** `notesDir` and `reportsDir` are TEMPLATES here: a `{{name}}` placeholder is still in the
	 * text. The session value comes from sessionpaths.ts (`sessionPaths`), never from this. */
	notesDir: string;
	reportsDir: string;
	logsDir: string;
	gateDir: string;
	worktreeDir: string;
	/** Scenario store dir (spec §2): default <stateDir>/scenarios, a sibling of the worktrees dir. */
	scenariosDir: string;
}

function str(v: unknown, d = ""): string {
	return typeof v === "string" && v.length > 0 ? v : d;
}
function num(v: unknown, d: number): number {
	return typeof v === "number" && Number.isFinite(v) ? v : d;
}
function bool(v: unknown, d: boolean): boolean {
	return typeof v === "boolean" ? v : d;
}

/** Parse the `policy` block (permission-policy spec §11-P1). Absent ⇒ confirmed defaults.
 * Garbage posture coerces to the default (config-layer discipline, cf. factory); a repos list
 * with ANY untrusted entry (not "self", not an absolute path) invalidates the whole list to
 * ["self"] — widening the allowlist is a fail-closed direction, not a per-entry filter.
 * secondaries keep only absolute paths (dropping an entry can only tighten). */
export function parsePolicyBlock(raw: unknown): PolicyConfig {
	const o = (typeof raw === "object" && raw !== null && !Array.isArray(raw)) ? (raw as Record<string, unknown>) : {};
	const reposRaw = Array.isArray(o.repos) ? o.repos : null;
	let repos: string[];
	if (reposRaw === null || reposRaw.length === 0) {
		repos = ["self"];
	} else if (reposRaw.every((r) => r === "self" || (typeof r === "string" && r.startsWith("/")))) {
		repos = [...new Set(reposRaw as string[])];
	} else {
		repos = ["self"]; // one untrusted entry ⇒ the list is untrusted ⇒ self-only (fail closed)
	}
	const secondaries = Array.isArray(o.secondaries)
		? [...new Set(o.secondaries.filter((s): s is string => typeof s === "string" && s.startsWith("/")))]
		: [];
	const ttl = typeof o.token_ttl_minutes === "number" && Number.isFinite(o.token_ttl_minutes) && o.token_ttl_minutes > 0 ? o.token_ttl_minutes : 10;
	return { posture: o.posture === "ask" ? "ask" : "allow", repos, secondaries, tokenTtlMinutes: ttl };
}

/** Parse the `review` block (ticket #105). Absent block or absent key ⇒ the default, silently
 * (the default is a sane floor, not a complaint). A PRESENT but invalid max_followup_depth
 * (negative, non-integer, non-numeric) falls back to the default WITH a warning — the operator
 * wrote a value and it must be heard as rejected, not silently lost. A malformed block (not an
 * object) coerces to the default silently — the same discipline as the policy block. */
export function parseReviewBlock(raw: unknown): ReviewConfig & { warning: string | null } {
	const o = (typeof raw === "object" && raw !== null && !Array.isArray(raw)) ? (raw as Record<string, unknown>) : null;
	if (o === null || !("max_followup_depth" in o)) return { maxFollowupDepth: DEFAULT_MAX_FOLLOWUP_DEPTH, warning: null };
	const v = o.max_followup_depth;
	if (typeof v === "number" && Number.isInteger(v) && v >= 0) return { maxFollowupDepth: v, warning: null };
	return {
		maxFollowupDepth: DEFAULT_MAX_FOLLOWUP_DEPTH,
		warning: `review.max_followup_depth: ${JSON.stringify(v)} is not a non-negative integer — falling back to ${DEFAULT_MAX_FOLLOWUP_DEPTH}`,
	};
}

/** Root of the main worktree containing cwd (mirrors scripts/lib/common.sh dl_main_root). */
export function mainRoot(cwd: string): string | null {
	try {
		const common = execFileSync("git", ["rev-parse", "--path-format=absolute", "--git-common-dir"], { cwd, stdio: "pipe" }).toString().trim();
		if (path.basename(common) === ".git") return path.dirname(common);
		return execFileSync("git", ["rev-parse", "--show-toplevel"], { cwd, stdio: "pipe" }).toString().trim();
	} catch {
		return null;
	}
}

/** Per-role overrides (spec 2026-12-09 §1.6): `roles.<name>.model` wins over the role
 * file's `model:`, which wins over the parent session's model; `thinking` is passed as
 * `--thinking`. Both apply to bundled roles too. */
export interface RoleOverride {
	model?: string;
	thinking?: string;
}

/** Parse the `roles` block. Config-layer discipline: a malformed block is `{}`, an entry
 * that is not an object is dropped, a non-string value reads as unset. */
export function parseRolesBlock(raw: unknown): Record<string, RoleOverride> {
	const out: Record<string, RoleOverride> = {};
	if (typeof raw !== "object" || raw === null || Array.isArray(raw)) return out;
	for (const [name, v] of Object.entries(raw as Record<string, unknown>)) {
		if (typeof v !== "object" || v === null || Array.isArray(v)) continue;
		const o = v as Record<string, unknown>;
		out[name] = { model: str(o.model) || undefined, thinking: str(o.thinking) || undefined };
	}
	return out;
}

/** Where a stage runs in the pipeline (spec 2026-12-09 §2.1). */
export type StageAt = "ticket" | "plan" | "review";

/** One configured stage: a role placed at a fixed point of the pipeline (spec §2). */
export interface StageSpec {
	name: string;
	role: string;
	at: StageAt;
	/** A required stage blocks (the gate, for `review`). Default true. */
	required: boolean;
	/** `review`: globs — the stage applies only when the branch changes a match. */
	paths?: string[];
	/** `review`: the stage applies only to a ticket carrying one of these labels. */
	labels?: string[];
	/** The items a `score` role must score. */
	rubric?: string[];
	/** The pass mark of each rubric item, 0..1. Default 0.7. */
	threshold: number;
	/** Rubric items only an image can prove — not counted in text mode. */
	needsImage?: string[];
	/** `review`: shell command the TOOL runs before the child. */
	prepare?: string;
	prepareSeconds: number;
	prepareHeavy: boolean;
	/** `review`: globs of files `prepare` takes from the base, never from the branch. */
	trustedPaths?: string[];
	/** CHANGES rounds before the stage gives up. Default 3. */
	maxRounds: number;
}

const strList = (v: unknown): string[] | undefined => {
	if (!Array.isArray(v)) return undefined;
	const xs = v.filter((x): x is string => typeof x === "string" && x !== "");
	return xs.length > 0 ? xs : undefined;
};

/**
 * Parse the `stages` array. An entry that is not an object, has no valid `name`
 * (`[a-z0-9-]+`), no `role`, an invalid `at`, or repeats an earlier name is DROPPED with a
 * warning (a half-understood stage must never run, and never silently). Other values coerce
 * to their defaults (config-layer discipline).
 */
export function parseStagesBlock(raw: unknown, warn: (w: string) => void = () => {}): StageSpec[] {
	if (!Array.isArray(raw)) return [];
	const out: StageSpec[] = [];
	raw.forEach((e, i) => {
		const where = `stages[${i}]`;
		if (typeof e !== "object" || e === null || Array.isArray(e)) return warn(`${where}: not an object — dropped`);
		const o = e as Record<string, unknown>;
		const name = str(o.name);
		if (!/^[a-z0-9-]+$/.test(name)) return warn(`${where}: name ${JSON.stringify(o.name)} is not [a-z0-9-]+ — dropped`);
		if (out.some((s) => s.name === name)) return warn(`${where}: duplicate stage name "${name}" — dropped`);
		const role = str(o.role);
		if (!role) return warn(`${where} (${name}): no role — dropped`);
		if (o.at !== "ticket" && o.at !== "plan" && o.at !== "review") return warn(`${where} (${name}): at ${JSON.stringify(o.at)} is not "ticket", "plan" or "review" — dropped`);
		const threshold = num(o.threshold, 0.7);
		const prepareSeconds = num(o.prepare_seconds, 300);
		const maxRounds = num(o.max_rounds, 3);
		out.push({
			name,
			role,
			at: o.at,
			required: bool(o.required, true),
			paths: strList(o.paths),
			labels: strList(o.labels),
			rubric: strList(o.rubric),
			threshold: threshold >= 0 && threshold <= 1 ? threshold : 0.7,
			needsImage: strList(o.needs_image),
			prepare: str(o.prepare) || undefined,
			prepareSeconds: prepareSeconds > 0 ? prepareSeconds : 300,
			prepareHeavy: bool(o.prepare_heavy, false),
			trustedPaths: strList(o.trusted_paths),
			maxRounds: maxRounds >= 1 ? Math.floor(maxRounds) : 3,
		});
	});
	return out;
}

/** The plan loop (spec 2026-12-09 §4): lint always; the two reviews unless `review` is false. */
export interface PlanConfig {
	/** Run the built-in ticket review and plan review. Default true. */
	review: boolean;
	/** Analyst rounds of one plan before the loop stops and asks. Default 15. A non-positive
	 * integer DISABLES the backstop (parsed to 0, ticket #410): the round stop never fires and
	 * the no-progress stop is the control. A non-integer falls back to the default with a warning. */
	maxRounds: number;
	/** Repo path of the design direction file; unset = no design rules. */
	designDirection?: string;
}

/** The default round backstop of the plan loop and of its two built-in stages (ticket #181):
 * wide on purpose. It caps runaway cost; the no-progress stop (plan.ts) is the main control. */
export const PLAN_MAX_ROUNDS = 15;

export function parsePlanBlock(raw: unknown, warn: (m: string) => void = () => {}): PlanConfig {
	const o = (typeof raw === "object" && raw !== null && !Array.isArray(raw) ? raw : {}) as Record<string, unknown>;
	let maxRounds = PLAN_MAX_ROUNDS;
	if (o.max_rounds !== undefined) {
		const v = o.max_rounds;
		if (typeof v === "number" && Number.isInteger(v)) maxRounds = v > 0 ? v : 0;
		else {
			warn(`plan.max_rounds: ${JSON.stringify(v)} is not an integer — falling back to ${PLAN_MAX_ROUNDS}`);
			maxRounds = PLAN_MAX_ROUNDS;
		}
	}
	return { review: bool(o.review, true), maxRounds, designDirection: str(o.design_direction) || undefined };
}

/** The round counter shared by the plan-next text, the status line and the analyst brief
 * (ticket #410): `N/max`, or `N (no cap)` when the backstop is disabled — never a bare `N/0`. */
export function planRoundCounter(round: number, maxRounds: number): string {
	return maxRounds > 0 ? `${round}/${maxRounds}` : `${round} (no cap)`;
}

/** The bundled role that reviews planned tickets and the plan (spec §4.3). */
export const PLAN_REVIEWER_ROLE = "plan-reviewer";

/** The two built-in plan-loop stages. A project stage of the same name replaces one. */
export const BUILTIN_PLAN_STAGES: readonly StageSpec[] = [
	{ name: "ticket-review", role: PLAN_REVIEWER_ROLE, at: "ticket", required: true, rubric: ["grounded", "falsifiable", "self-contained", "vertical-slice", "right-size"], threshold: 0.7, prepareSeconds: 300, prepareHeavy: false, maxRounds: PLAN_MAX_ROUNDS },
	{ name: "plan-review", role: PLAN_REVIEWER_ROLE, at: "plan", required: true, rubric: ["complete", "consistent", "ordered", "minimal"], threshold: 0.7, prepareSeconds: 300, prepareHeavy: false, maxRounds: PLAN_MAX_ROUNDS },
];

/** Every stage the loop runs: the project's, plus the built-in plan stages it does not
 * replace (none of them with `plan.review: false`). Built-ins come first at their hook point. */
export function allStages(cfg: Pick<DevloopConfig, "stages" | "plan">): StageSpec[] {
	const builtins = cfg.plan.review ? BUILTIN_PLAN_STAGES.filter((b) => !cfg.stages.some((s) => s.name === b.name)) : [];
	return [...builtins, ...cfg.stages];
}

/** Locate and parse .devloop.json for the repo containing cwd. Null when not in a repo, no config, or invalid JSON. */
export function loadConfig(cwd: string, env: NodeJS.ProcessEnv = process.env): DevloopConfig | null {
	const root = mainRoot(cwd);
	if (!root) return null;
	const cfgPath = env.MULTIPI_CONFIG ?? path.join(root, ".devloop.json");
	if (!existsSync(cfgPath)) return null;
	let raw: Record<string, unknown>;
	try {
		raw = JSON.parse(readFileSync(cfgPath, "utf8"));
	} catch {
		return null;
	}
	const h = (raw.heavy ?? {}) as Record<string, unknown>;
	const ch = (raw.children ?? {}) as Record<string, unknown>;
	const im = (raw.implementers ?? {}) as Record<string, unknown>;
	const sg = (raw.stop_gate ?? {}) as Record<string, unknown>;
	const mg = (raw.merge ?? {}) as Record<string, unknown>;
	// gate.train_max (ticket #286): only a finite positive integer arms the bound — the
	// implementers.max discipline. A malformed BLOCK falls back silently; a present-but-invalid
	// VALUE warns (the operator's value is heard and rejected).
	const gt = (typeof raw.gate === "object" && raw.gate !== null && !Array.isArray(raw.gate) ? raw.gate : {}) as Record<string, unknown>;
	let trainMax = DEFAULT_TRAIN_MAX;
	if ("train_max" in gt) {
		const v = gt.train_max;
		if (typeof v === "number" && Number.isInteger(v) && v >= 1) trainMax = v;
		else console.warn(`devloop config: gate.train_max: ${v === undefined ? "(no value)" : JSON.stringify(v)} is not a positive integer — falling back to ${DEFAULT_TRAIN_MAX}`);
	}
	let scenarios: ScenariosConfig | false | undefined;
	if (raw.scenarios === false) {
		scenarios = false; // explicit off — wins even in a dark factory (spec §9)
	} else if (typeof raw.scenarios === "object" && raw.scenarios !== null && !Array.isArray(raw.scenarios)) {
		const so = raw.scenarios as Record<string, unknown>;
		scenarios = {
			dir: str(so.dir) || undefined,
			run: str(so.run) || undefined,
			runSeconds: num(so.run_seconds, 120),
			judge: str(so.judge) || undefined,
			judgeSeconds: num(so.judge_seconds, 600),
			pass: num(so.pass, 0.8),
			minSatisfaction: num(so.min_satisfaction, 0.9),
			sealed: num(so.sealed, 0.2),
		};
	}
	const checksRaw = Array.isArray(raw.checks) ? raw.checks : [];
	// orchestrator.tool_timeout_minutes (spec 2026-11-15 §2): only a finite POSITIVE number is
	// honoured — 0/negative/string would become a bogus bound (an instant or imaginary timeout).
	const oc = (raw.orchestrator ?? {}) as Record<string, unknown>;
	const toolTimeout = num(oc.tool_timeout_minutes, -1);
	// review.max_followup_depth (ticket #105): a bad VALUE warns (the operator's value is heard
	// and rejected); an absent key or malformed block falls back silently (parseReviewBlock).
	const rb = parseReviewBlock(raw.review);
	if (rb.warning) console.warn(`devloop config: ${rb.warning}`);
	// vars first: prose.paths expands `{{name}}` with the CURRENT project values at load time
	// (ticket #204). The variable-resolution warnings stay with the consuming surfaces; here
	// only an unresolved placeholder in prose.paths is warned (parseProseBlock).
	const vars = parseVarsBlock(raw.vars, (w) => console.warn(`devloop config: ${w}`));
	const { values: varValues } = resolveVars({ root, vars });
	const checks: CheckSpec[] = checksRaw.map((c, i) => {
		if (typeof c === "string") return { name: `check-${i + 1}`, command: c, heavy: true, serial: false };
		const o = (c ?? {}) as Record<string, unknown>;
		// stall_minutes: only a finite positive number arms the stall guard (the
		// orchestrator.tool_timeout_minutes discipline): 0, negative or malformed ⇒ absent.
		const stall = num(o.stall_minutes, -1);
		return {
			name: str(o.name, `check-${i + 1}`),
			command: str(o.command),
			heavy: bool(o.heavy, true),
			summary: str(o.summary) || undefined,
			serial: bool(o.serial, false),
			stallMinutes: stall > 0 ? stall : undefined,
		};
	});
	// Duplicate check names (ticket #309): a check's name identifies its report line and
	// its log — two checks sharing one made the parallel gate write one log from two
	// processes at once (interleaved lines, mixed summary extraction: a verdict that could
	// be wrong in either direction). The contract: names are unique; the loader refuses
	// the config, naming every duplicate and the 1-based positions of its checks. The
	// gate mirrors the refusal shell-side (gate-train.sh reads the config itself).
	// Plain-string entries resolve to the default name `check-<n>` first, so a string
	// entry can collide with an explicit name.
	const namePositions = new Map<string, number[]>();
	for (const [i, c] of checks.entries()) {
		const positions = namePositions.get(c.name) ?? [];
		positions.push(i + 1);
		namePositions.set(c.name, positions);
	}
	const dupDescriptions: string[] = [];
	for (const [name, positions] of namePositions) {
		if (positions.length > 1) dupDescriptions.push(`duplicate check name "${name}" at positions ${positions.join(", ")}`);
	}
	if (dupDescriptions.length > 0) {
		throw new Error(`${dupDescriptions.join("; ")} — every check needs a unique name`);
	}
	const heavySlots = num(h.slots, 2);
	// implementers.max (ticket #287): the implementer capacity, defaulting to heavy.slots so an
	// existing config behaves the same. A present-but-invalid value is heard as rejected:
	// the review-block discipline — a warning, then the heavy.slots fallback.
	let implementersMax = heavySlots;
	if ("max" in im) {
		const v = im.max;
		if (typeof v === "number" && Number.isInteger(v) && v >= 1) implementersMax = v;
		else console.warn(`devloop config: implementers.max: ${JSON.stringify(v)} is not a positive integer — falling back to heavy.slots (${heavySlots})`);
	}
	// compaction (ticket #408): the deferral timing the orchestrator's
	// session_before_compact hook lives by. The implementers.max / gate.train_max
	// discipline: a present-but-invalid VALUE warns (the operator's value is heard
	// and rejected); a malformed BLOCK falls back silently.
	const cp = (typeof raw.compaction === "object" && raw.compaction !== null && !Array.isArray(raw.compaction) ? raw.compaction : {}) as Record<string, unknown>;
	let deferMidWave = true;
	if ("defer_mid_wave" in cp) {
		const v = cp.defer_mid_wave;
		if (typeof v === "boolean") deferMidWave = v;
		else console.warn(`devloop config: compaction.defer_mid_wave: ${JSON.stringify(v)} is not a boolean — falling back to true`);
	}
	let hardReserve = COMPACTION_HARD_RESERVE;
	if ("hard_reserve" in cp) {
		const v = cp.hard_reserve;
		if (typeof v === "number" && Number.isInteger(v) && v > 0) hardReserve = v;
		else console.warn(`devloop config: compaction.hard_reserve: ${v === undefined ? "(no value)" : JSON.stringify(v)} is not a positive integer — falling back to ${COMPACTION_HARD_RESERVE}`);
	}
	return {
		root,
		baseBranch: str(raw.base_branch, "main"),
		remote: str(raw.remote, "origin"),
		fastCheck: str(raw.fast_check) || undefined,
		format: str(raw.format) || undefined,
		formatExtensions: Array.isArray(raw.format_extensions) ? (raw.format_extensions as string[]) : undefined,
		checks,
		gate: { trainMax },
		gateSetup: str(raw.gate_setup) || undefined,
		gateWorktree: str(raw.gate_worktree) || undefined,
		worktreeDir: str(raw.worktree_dir) || undefined,
		factory: raw.factory === "dark" ? "dark" : "collaborative",
		scenarios,
		childSilenceMinutes: num(raw.child_silence_minutes, 30),
		children: { preamble: str(ch.preamble) || undefined },
		notesDir: str(raw.notes_dir) || undefined,
		reportsDir: str(raw.reports_dir) || undefined,
		logsDir: str(raw.logs_dir) || undefined,
		heavy: {
			slots: heavySlots,
			memoryMax: str(h.memory_max) || undefined,
			portEnv: str(h.port_env) || undefined,
			portBase: num(h.port_base, 8600),
			portStep: num(h.port_step, 10),
			cleanTemp: Array.isArray(h.clean_temp) ? (h.clean_temp as string[]) : [],
			cleanTempMinutes: num(h.clean_temp_minutes, 120),
			pollSeconds: num(h.poll_seconds, 10),
		},
		implementers: { max: implementersMax },
		compaction: { deferMidWave, hardReserve },
		stopGate: { requireCleanTree: bool(sg.require_clean_tree, true), maxBlocks: num(sg.max_blocks, 5) },
		merge: { method: str(mg.method, "squash"), deleteBranch: bool(mg.delete_branch, true) },
		policy: parsePolicyBlock(raw.policy),
		orchestrator: { toolTimeoutMinutes: toolTimeout > 0 ? toolTimeout : 45 },
		review: { maxFollowupDepth: rb.maxFollowupDepth },
		deploy: str(raw.deploy) || undefined,
		roles: parseRolesBlock(raw.roles),
		stages: parseStagesBlock(raw.stages, (w) => console.warn(`devloop config: ${w}`)),
		plan: parsePlanBlock(raw.plan, (w) => console.warn(`devloop config: ${w}`)),
		docs: parseDocsBlock(raw.docs),
		prose: parseProseBlock(raw.prose, (w) => console.warn(`devloop config: ${w}`), varValues),
		vars,
	};
}

/** The scenario-store switch (spec §1/§9): an explicit false is off even in dark; a present
 * block is on in any mode; absent, the dark preset turns it on and collaborative leaves it off. */
export function scenariosOn(cfg: DevloopConfig): boolean {
	if (cfg.scenarios === false) return false;
	if (cfg.scenarios) return true;
	return cfg.factory === "dark";
}

/** State directory, mirroring scripts/lib/common.sh: $MULTIPI_HOME/<repo> (default ~/.multipi). */
export function resolveState(cwd: string, env: NodeJS.ProcessEnv = process.env): string {
	const root = mainRoot(cwd) ?? cwd;
	const home = env.MULTIPI_HOME ?? path.join(os.homedir(), ".multipi");
	return path.join(home, path.basename(root));
}

export function resolvePaths(cfg: DevloopConfig, env: NodeJS.ProcessEnv = process.env): Paths {
	const state = resolveState(cfg.root, env);
	// Like scripts/lib/common.sh ($HOME), `~/` expands against the HOME the caller gave us,
	// falling back to the OS home so process.env callers behave exactly as before.
	const home = env.HOME || os.homedir();
	const resolveOpt = (p?: string): string => {
		if (!p) return "";
		if (p.startsWith("~/")) return path.join(home, p.slice(2));
		return p.startsWith("/") ? p : path.join(cfg.root, p);
	};
	// All issue worktrees live in ONE dir per project (plus the gate worktree inside it),
	// so the repo's parent directory holds a single entry instead of one folder per ticket.
	const resolveWt = (p: string): string => (p.startsWith("~/") ? path.join(home, p.slice(2)) : p.startsWith("/") ? p : path.join(path.dirname(cfg.root), p));
	const wt = path.resolve(cfg.worktreeDir ? resolveWt(cfg.worktreeDir) : path.join(state, "worktrees", path.basename(cfg.root)));
	// Scenario store (spec §2): scenarios.dir resolves like worktree_dir (absolute, ~/, or
	// relative to the repo's PARENT — the store can never live inside the repo or its
	// worktrees); default <stateDir>/scenarios, a sibling of the worktrees dir.
	const sc = cfg.scenarios && typeof cfg.scenarios === "object" ? cfg.scenarios : undefined;
	const scDir = path.resolve(sc?.dir ? resolveWt(sc.dir) : path.join(state, "scenarios"));
	return {
		stateDir: state,
		notesDir: path.resolve(resolveOpt(cfg.notesDir) || path.join(state, "notes")),
		reportsDir: path.resolve(resolveOpt(cfg.reportsDir) || path.join(state, "reports")),
		logsDir: path.resolve(resolveOpt(cfg.logsDir) || path.join(state, "logs")),
		gateDir: path.resolve(resolveOpt(cfg.gateWorktree) || path.join(wt, "gate")),
		worktreeDir: wt,
		scenariosDir: scDir,
	};
}

/** `owner/name` of the configured remote (https or ssh URL form), or "" when undecipherable.
 * gh defaults to the PARENT tracker inside a fork, so every gh call pins this slug. */
export function repoSlugFromRemote(root: string, remote: string): string {
	try {
		const url = spawnSync("git", ["remote", "get-url", remote], { cwd: root, stdio: ["ignore", "pipe", "pipe"] })
			.stdout.toString().trim();
		const m = url.match(/[:/]([^/:]+)\/([^/]+?)(?:\.git)?$/);
		return m ? `${m[1]}/${m[2]}` : "";
	} catch {
		return "";
	}
}
