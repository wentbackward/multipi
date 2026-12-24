// P2 hook layer (permission-policy spec 2026-11-09-multipi-permission-policy.md §4-L1, §6, §8, §11):
// wires the PURE evaluator (policy.ts) into a block-capable tool_call seat, the audit log, and the
// session-start policy hash. Dependency rule: node builtins + the pure modules only — no
// @earendil-works/* imports — so unit tests and (P4) doctor/policy.sh can drive it without pi.
//
// Pinned load behaviours (ticket #40, DECISIONS 2026-11-09):
// - `.devloop.json` missing/unparseable      ⇒ policy INACTIVE + loud one-time warning (the loop
//   itself is non-functional there; bridling every call would protect nothing);
// - `permissions.json` absent                ⇒ policy INACTIVE + loud one-time warning (a fresh
//   install without policy must not bridle every command);
// - `permissions.json` present-but-broken    ⇒ hook ACTIVE, denying everything (fail closed).
//
// Session-start: the effective policy (rules + knobs) is hashed and recorded in the audit log on
// `session_start` (§8 governance). At every NON-DEFAULT verdict the on-disk policy is re-hashed;
// a difference is surfaced as a POLICY DRIFT warning in the block reason AND in the audit line
// (self-loosening becomes audit noise, not a silent change). The hook keeps enforcing the
// SESSION-LOADED policy (no hot reload, §8).
//
// Audit log: <logsDir>/policy-audit.jsonl (logsDir = the devloop-resolved logs dir, default the
// state dir's `logs/` — the same resolution every other devloop log uses). One line per
// non-default verdict (deny/ask) + one per allow BY CURATED RULE (the §3 "allow list is the
// audit baseline" record, including dangerous-class near-misses) + one session-start line per
// session + one approval line per ask verdict (ticket #225, spec §6 consumption: kind
// consumed/deny — the token-store consultation's outcome). `actionSummary` is bounded and
// redacted (token-dir paths and the scenario store path never land in the log — spec §8 log
// hygiene). A failing append never breaks a verdict.
//
// PATH CONVENTION (ticket #40 addendum, spec §9): read/edit/write paths are passed to the
// evaluator in the LITERAL form the model wrote in the tool call — `~` is NOT pre-expanded.
// The seeded token-dir denies are written in the literal-`~` glob convention
// (`Read(~/.multipi/*/dev-loop-tokens/**)`); an expanded path would silently skip them. That
// skip is the documented tripwire-only limit (the secret-minting design does not rely on the
// Read denies, §9) and is test-pinned in both directions.
import { createHash } from "node:crypto";
import { spawnSync, type SpawnSyncReturns } from "node:child_process";
import { appendFileSync, existsSync, mkdirSync } from "node:fs";
import path from "node:path";
import { loadConfig, resolvePaths, scenariosOn, DEFAULT_POLICY, type DevloopConfig } from "./config.ts";
import { consumeApproval } from "./approvals.ts";
import { evaluate, loadPolicy, formatPolicyDeny, formatPolicyAsk, formatAskAggregate, redactActionSummary, RULE_POSTURE_ASK, type Policy, type PolicyContext, type PolicyDecision, type PredictedRule } from "./policy.ts";

export const AUDIT_LOG_NAME = "policy-audit.jsonl";
// The redaction contract — the bound, the token-dir regex, the posture-ask id, the deny/ask
// line formatters and the redactor itself — lives ONCE in policy.ts (ticket #55). The hook
// reuses it directly and re-exports the shared bindings, so every layer (hook, driver, shim
// fallback) redacts with the same code and a one-line drift is impossible.
export { ACTION_SUMMARY_MAX, RULE_POSTURE_ASK, TOKEN_DIR_RE } from "./policy.ts";
export { formatPolicyDeny, formatPolicyAsk, formatAskAggregate, redactActionSummary } from "./policy.ts";

/** The static structural prediction of the SHIM layer for one command string (design
 * §4.4 block-time aggregation, ticket #454): the ONE classifier source —
 * scripts/policy-shims/lib/classify.sh, the shims' own grammar — spawned through its
 * CLI. Only the CERTAIN lines come back: a "may ask" (possible) prediction is not a
 * rule the call WILL ask for, and the mint directive needs the will (explain carries
 * the may-asks). An ABSENT classifier returns [] silently — no shims installed, no
 * second layer to predict (graceful: the directive stands alone, never a crash). An
 * installed-but-FAILING classifier reports the cause through onDegrade (the enforcer
 * turns it into ONE diagnostic warning — silent corruption is indistinguishable from
 * absence; review-454 fold-in). */
export function predictShimLayer(root: string, baseBranch: string, command: string, onDegrade?: (why: string) => void): PredictedRule[] {
	const lib = path.join(root, "scripts", "policy-shims", "lib", "classify.sh");
	if (!existsSync(lib)) return [];
	let r: SpawnSyncReturns<string>;
	try {
		r = spawnSync("bash", [lib, "predict", command, baseBranch], { encoding: "utf8", timeout: 5_000 });
	} catch (e) {
		onDegrade?.(`spawn failed (${(e as Error).message})`);
		return [];
	}
	if (r.error) {
		onDegrade?.(`spawn failed (${r.error.message})`);
		return [];
	}
	if (r.status !== 0) {
		onDegrade?.(`exited with rc ${r.status}`);
		return [];
	}
	const out: PredictedRule[] = [];
	for (const line of (r.stdout ?? "").split("\n")) {
		if (line === "") continue;
		const f = line.split("\t");
		if (f.length !== 4) continue;
		if (f[2] !== "certain") continue;
		if (f[0] !== "ask" && f[0] !== "deny") continue;
		out.push({ verdict: f[0] as PredictedRule["verdict"], ruleId: f[1] });
	}
	return out;
}

/**
 * The session-start hash of the EFFECTIVE policy (spec §8): sha256 over the canonical
 * (posture, repos, secondaries, tokenTtlMinutes) knobs plus every rule as [raw id, class].
 * Rule class is part of the digest — moving a raw rule between deny/ask/allow is a change.
 */
export function policyHash(policy: Policy): string {
	const payload = {
		posture: policy.config.posture,
		repos: policy.config.repos,
		secondaries: policy.config.secondaries,
		tokenTtlMinutes: policy.config.tokenTtlMinutes,
		rules: policy.rules.map((r) => [r.id, r.cls]),
	};
	return createHash("sha256").update(JSON.stringify(payload)).digest("hex");
}

/**
 * The declared action as a PolicyContext (the Layer-1 extraction of §4): command for bash; the
 * SINGLE path target for read/edit/write, in the LITERAL form the model wrote (no `~`
 * expansion, no cwd resolution — the evaluator owns `./` normalization, the hook owns honesty).
 * `gitTargets`/`trusted` are deliberately ABSENT at the hook layer: they need the P3 shim's
 * rev-parse ground truth and PPID-ancestry proof respectively — never derived here.
 */
export function buildPolicyContext(toolName: string, input: Record<string, unknown>, actor: string): PolicyContext {
	const tool = toolName.toLowerCase(); // pi names tools lowercase; the evaluator keys off the same value
	const ctx: PolicyContext = { actor, tool };
	if (tool === "bash") {
		if (typeof input.command === "string") ctx.command = input.command;
		return ctx;
	}
	const p = typeof input.path === "string" ? input.path : typeof input.file_path === "string" ? input.file_path : null;
	if (p !== null) ctx.paths = [p];
	return ctx;
}

/** `bash: <command>`, `<tool>: <path[, path]>`, or the bare tool name. */
export function summarizeCall(toolName: string, input: Record<string, unknown>): string {
	const tool = toolName.toLowerCase();
	if (tool === "bash" && typeof input.command === "string") return `bash: ${input.command}`;
	const p = typeof input.path === "string" ? input.path : typeof input.file_path === "string" ? input.file_path : null;
	return p !== null ? `${tool}: ${p}` : tool;
}

export interface PolicyEnforcer {
	/** false ⇒ every call passes (absent policy; the loud warning already went out at load). */
	active: boolean;
	/** The session-loaded policy (ok:false = broken ⇒ the evaluator denies everything). */
	policy: Policy;
	/** The session-start hash, or null when there is no effective policy to hash. */
	hash: string | null;
	/** The audit log path, or null when no state dir can be resolved. */
	logPath: string | null;
	/** Decide one tool call. Returns the block decision, or undefined (pass). */
	onToolCall(args: { toolName: string; input: Record<string, unknown>; sessionId: string | null }): { block: boolean; reason: string } | undefined;
	/** Write the session-start line (hash of the effective policy) to the audit log. */
	noteSession(sessionId: string | null): void;
}

export interface EnforcerOpts {
	/** The session's working dir at extension load (main root or a linked worktree). */
	root: string;
	env?: NodeJS.ProcessEnv;
	/** Who is acting (carried into every audit line); rules do not scope on it (v1). */
	actor?: string;
	/** Warning sink (default console.warn) — one loud line per load, never per call. */
	warn?: (msg: string) => void;
	/** Line sink (seam for tests); defaults to appending into the state-dir logs. */
	append?: (logPath: string, line: string) => void;
	/** Clock (seam for tests). */
	now?: () => string;
}

export function createPolicyEnforcer(opts: EnforcerOpts): PolicyEnforcer {
	const env = opts.env ?? process.env;
	const warn = opts.warn ?? ((m: string) => console.warn(m));
	const now = opts.now ?? (() => new Date().toISOString());
	const actor = opts.actor ?? "orchestrator";
	// A refused config (duplicate check names, #309) degrades like a missing one: the
	// audit path warns instead of the enforcer crashing the hook's construction.
	let cfg: DevloopConfig | null = null;
	try {
		cfg = loadConfig(opts.root, env);
	} catch {
		cfg = null;
	}
	const storeDir = cfg && scenariosOn(cfg) ? resolvePaths(cfg, env).scenariosDir : null;
	let logPath: string | null = null;
	let stateDir: string | null = null;
	if (cfg) {
		try {
			const p = resolvePaths(cfg, env);
			logPath = path.join(p.logsDir, AUDIT_LOG_NAME);
			stateDir = p.stateDir;
		} catch {
			logPath = null; // unresolvable logs dir ⇒ audit is degraded, verdicts are not
			stateDir = null; // …and so is the token store's location: an ask blocks as before
		}
	}
	const warnedAppend = { once: false };
	// The classifier-degradation warn fires ONCE per enforcer session: like every other
	// load warning, one loud line — never per blocked call (review-454 fold-in).
	const warnedClassifier = { once: false };
	const append = (line: object): void => {
		if (!logPath) return;
		try {
			(opts.append ?? ((p, l) => { mkdirSync(path.dirname(p), { recursive: true }); appendFileSync(p, `${l}\n`); }))(logPath, JSON.stringify(line));
		} catch (e) {
			if (!warnedAppend.once) {
				warnedAppend.once = true;
				warn(`multipi policy: audit log write failed (${(e as Error).message}) — verdicts unaffected, audit DEGRADED until it works`);
			}
		}
	};

	// --- load once (spec §8: no hot reload — governance rides the ordinary pipeline) ---
	if (!cfg) {
		// loadConfig returns null for MISSING and for PRESENT-BUT-CORRUPT .devloop.json alike.
		// Missing ⇒ the loop is non-functional here ⇒ INACTIVE. Corrupt ⇒ the config is
		// agent-writable self-disarm of the policy layer: ACTIVE and denying, exactly like a
		// broken permissions.json (P3 review round 2; version-controlled ⇒ existsSync at the
		// acting root is the distinction).
		let corrupt = false;
		try { corrupt = existsSync(path.join(opts.root, ".devloop.json")); } catch { corrupt = false; }
		if (corrupt) {
			warn("multipi policy: .devloop.json is present but unparseable — hook ACTIVE and denying every tool call until it is repaired (a corrupt config must not self-disarm the policy layer)");
			const deadBroken: Policy = { ok: false, error: ".devloop.json present but unparseable", root: opts.root, scopeRoot: opts.root, config: DEFAULT_POLICY, rules: [], hasPermissionsFile: false };
			const state: PolicyEnforcer = {
				active: true, policy: deadBroken, hash: null, logPath,
				onToolCall: (args) => denyEvery(args, ".devloop.json present but unparseable — failing closed; repair the file or the call is denied"),
				noteSession: (sid) => append(sessionLine(sid, "broken", null)),
			};
			return state;
		}
		warn("multipi policy: no usable .devloop.json in this session's working dir — policy hook INACTIVE (every tool call passes); the devloop itself is non-functional here");
		const dead: Policy = { ok: false, error: "no usable .devloop.json", root: opts.root, scopeRoot: opts.root, config: DEFAULT_POLICY, rules: [], hasPermissionsFile: false };
		return {
			active: false, policy: dead, hash: null, logPath,
			onToolCall: () => undefined,
			noteSession: (sid) => append(sessionLine(sid, "inactive", null)),
		};
	}
	const policy = loadPolicy(opts.root, env);
	if (!policy.ok) {
		// BROKEN-present: the hook is ACTIVE and denies everything non-trusted — the loudness is
		// the refusal itself; the load-time warning tells the operator WHY.
		warn(`multipi policy: ${policy.error} — hook ACTIVE and denying every tool call until the policy is repaired`);
		const state: PolicyEnforcer = {
			active: true, policy, hash: null, logPath,
			onToolCall: (args) => denyEvery(args, "policy unusable — failing closed; repair the policy file or the call is denied"),
			noteSession: (sid) => append(sessionLine(sid, "broken", null)),
		};
		return state;
	}
	if (!policy.hasPermissionsFile) {
		warn("multipi policy: no permissions.json next to .devloop.json — policy hook INACTIVE (every tool call passes); seed permissions.json to arm the tripwire");
		return {
			active: false, policy, hash: null, logPath,
			onToolCall: () => undefined,
			noteSession: (sid) => append(sessionLine(sid, "inactive", null)),
		};
	}

	const hash = policyHash(policy);

	function sessionLine(sid: string | null, verdict: string, policyHash: string | null): object {
		return { ts: now(), event: "policy_session_start", session: sid ?? "-", actor, ruleId: "", verdict, actionSummary: "", layer: "hook", policyHash };
	}

	function denyEvery(args: { toolName: string; input: Record<string, unknown>; sessionId: string | null }, reason: string): { block: boolean; reason: string } {
		const decision: PolicyDecision = { verdict: "deny", ruleId: "policy:unusable", reason };
		const summary = redactActionSummary(summarizeCall(args.toolName, args.input), storeDir);
		append(verdictLine(args, decision, summary, null, null));
		return { block: true, reason: formatPolicyDeny(decision) };
	}

	// The on-disk policy re-hashed at each non-default verdict (drift, §8). Cheap and rare:
	// non-default verdicts are exactly the interesting moments.
	function diskHash(): string {
		try {
			const fresh = loadPolicy(opts.root, env);
			return fresh.ok ? policyHash(fresh) : "unusable";
		} catch {
			return "unreadable";
		}
	}

	function verdictLine(
		args: { toolName: string; input: Record<string, unknown>; sessionId: string | null },
		d: PolicyDecision,
		actionSummary: string,
		drift: boolean | null,
		dh: string | null,
	): object {
		const line: Record<string, unknown> = {
			ts: now(),
			event: "verdict",
			session: args.sessionId ?? "-",
			actor,
			ruleId: d.ruleId ?? "",
			verdict: d.verdict,
			actionSummary,
			layer: "hook",
		};
		if (drift) {
			line.policyDrift = true;
			line.diskPolicyHash = dh;
			line.sessionPolicyHash = hash;
		}
		return line;
	}

	const state: PolicyEnforcer = {
		active: true, policy, hash, logPath,
		onToolCall: (args) => {
			const ctx = buildPolicyContext(args.toolName, args.input, actor);
			const d = evaluate(policy, ctx);
			const summary = redactActionSummary(summarizeCall(args.toolName, args.input), storeDir);
			if (d.verdict === "allow") {
				// Curated-allow match (ruleId set) = the audit baseline / near-miss record; a
				// posture default (no ruleId) is the steady state and stays out of the log.
				if (d.ruleId) append(verdictLine(args, d, summary, null, null));
				return undefined;
			}
			// Non-default verdict: drift check FIRST (§8 warns at every non-default verdict).
			const dh = diskHash();
			// "unreadable" = a transient disk failure on the RE-READ, not a policy change: it must
			// not masquerade as drift (spurious warnings are noise the operator stops trusting).
			const drifted = dh !== "unreadable" && dh !== hash;
			append(verdictLine(args, d, summary, drifted ? true : null, drifted ? dh : null));
			// Ticket #225 (spec §6 consumption): an ask consults the approval machinery BEFORE
			// blocking. A live token for the asking rule spends itself (singleshot) and passes the
			// call (kind:consumed); every deny reason blocks with the SAME §6 directive plus the
			// kind:deny audit line. No resolvable secret ⇒ no attempt (the bootstrap block stands,
			// the directive still guides the operator's first mint).
			if (d.verdict === "ask" && stateDir !== null) {
				const approval = consumeApproval({
					stateDir,
					ruleId: d.ruleId ?? RULE_POSTURE_ASK,
					env,
					layer: "hook",
					session: args.sessionId ?? "-",
					actionSummary: summary,
				});
				if (approval !== null) {
					append(approval.audit);
					if (approval.verdict === "pass") return undefined;
				}
			}
			// The block reason: the §6 line, unchanged in shape. An ASK that actually blocks
			// ALSO carries the aggregating prediction (design §4.4, ticket #454): the blocking
			// rule first (the directive), then every statically predictable rule of the other
			// layer. Computed ONLY when the block lands — a consumed token pays no prediction.
			let reason = d.verdict === "deny"
				? formatPolicyDeny(d)
				: formatPolicyAsk(d, summary);
			if (d.verdict === "ask" && typeof ctx.command === "string") {
				const agg = formatAskAggregate("shim layer", predictShimLayer(opts.root, cfg?.baseBranch ?? "main", ctx.command, (why) => {
					if (!warnedClassifier.once) {
						warnedClassifier.once = true;
						warn(`multipi policy: the shim-layer classifier (scripts/policy-shims/lib/classify.sh) ${why} — the aggregated block message degrades to the plain directive; the hook still enforces`);
					}
				}));
				if (agg) reason += agg;
			}
			const text = drifted
				? `POLICY DRIFT: on-disk policy hash ${dh} != session-loaded hash ${hash} — enforcing the session-loaded policy (no hot reload). ${reason}`
				: reason;
			return { block: true, reason: text };
		},
		noteSession: (sid) => append(sessionLine(sid, "loaded", hash)),
	};
	return state;
}
