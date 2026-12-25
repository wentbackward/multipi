// The deterministic permission CLASSIFIER (#468; operator design of 2026-12-24).
//
// The classifier matches a command against `permissions.json` and REPORTS the verdict —
// allow/deny/ask plus the deciding rule id. Nothing more. It is an ADVISOR: the agent
// (or `policy.sh explain`) runs it on a command, reads the verdict, and acts. There is
// NO mechanical hard-block: the agent is a trusted partner inside the sandbox, and the
// sandbox plus the operator's trust are the bound. The token/approval machinery and the
// structural enforcement rules (git-target scope, trusted-program exemption, layer-2
// refspec facts) were removed WITH the hook/shim enforcement layers — the facts they
// consumed came only from those layers, and a classifier that nothing enforces never
// receives them.
//
// Dependency rule: node builtins only — no @earendil-works/* imports — so policy.sh,
// the doctor and the tests all share ONE evaluator.
//
// Rule dialect (the operator's, verbatim): `Bash(<pattern>)`, `Read(<glob>)`, `Edit(<glob>)`.
// Glob semantics, PINNED by tests (tests/unit/policy.test.ts):
//   Bash — `prefix:*` is prefix shorthand; any other `*` spans ANY run of characters (spaces,
//          slashes); the match is anchored and case-sensitive.
//   Read/Edit — `*` is one path component, `**` is any depth; a leading `./` is normalized away
//          from both pattern and path; `~` is a LITERAL first segment — callers pass the
//          path AS WRITTEN and must NOT pre-expand home: the seeded secret-file denials
//          (Read(~/.ssh/…)) only fire on the literal form. The evaluator itself stays env-free.
//
// Verdict order (fixed): unusable policy ⇒ deny (fail closed) → string rules for the tool
// (deny > ask > allow, first rule per class wins) → path rules (read→Read, edit/write→Edit;
// the worst verdict across paths wins) → posture default.
//
// Honesty limit (documented, not a hole): this is string-layer matching. Quoting, wrapping
// (`sh -c`, heredocs), substitution and scripts the caller writes around it bypass it; only
// TOP-LEVEL command tokens are inspected (no env-assignment prefixes, no cwd). The classifier
// REPORTS; the agent honors the reported posture by judgment.
import { existsSync, readFileSync } from "node:fs";
import path from "node:path";
import { DEFAULT_POLICY, loadConfig, type DevloopConfig, type PolicyConfig } from "./config.ts";

/** One compiled rule. `id` is the raw rule string (audit-friendly); `re`/`cls` are internal. */
export interface PolicyRule {
	/** Normalized tool family: "bash" | "read" | "edit" | anything else is inert (bookkeeping). */
	tool: string;
	/** Which array the rule came from — its verdict class. */
	cls: "deny" | "ask" | "allow";
	/** The compiled matcher's pattern — the RAW rule pattern for bash, the `./`-normalized
	 *  form for Read/Edit (compileRule); `id` holds the raw string either way. */
	pattern: string;
	id: string;
	re: RegExp;
}

/** Loaded policy. `ok:false` (UNUSABLE) is distinct from zero rules (ABSENT): unusable denies
 * everything, absent defers to the posture. */
export interface Policy {
	ok: boolean;
	/** Why the policy is unusable (bad .devloop.json, bad permissions.json, bad rule). */
	error?: string;
	config: PolicyConfig;
	rules: PolicyRule[];
	/** Whether a permissions.json existed next to the config. */
	hasPermissionsFile: boolean;
}

/** The fail-closed verdict id: the policy files are broken, so the classifier denies
 * everything until they are repaired. */
export const RULE_POLICY_UNUSABLE = "policy:unusable";

/** Marker prefix of the .devloop.json load error — the stable wording the consumers that
 * discriminate missing-vs-corrupt config key off (a bare string-prefix check would silently
 * flip a corrupt config to INACTIVE = self-disarm). */
const DEVLOAD_ERROR_MARKER = ".devloop.json";

/** What one call declares to be doing (the advisor's input: a tool name and its arguments). */
export interface PolicyContext {
	/** Who is asking (e.g. "orchestrator"); carried for the report — rules do not scope on it. */
	actor: string;
	/** Tool name ("bash", "read", "edit", "write", …). */
	tool: string;
	/** The command line, for bash. */
	command?: string;
	/** File targets, for read/edit/write (canonical or as-given; see normalization above). */
	paths?: string[];
}

export type PolicyVerdict = "allow" | "ask" | "deny";

export interface PolicyDecision {
	verdict: PolicyVerdict;
	/** The deciding rule (raw rule string for string rules; the fail-closed id otherwise). */
	ruleId?: string;
	/** One-line reason — the classifier's report to whoever asked. */
	reason?: string;
}

const RULE_RE = /^([A-Z][A-Za-z0-9_]*)\(([^()]*)\)$/;
const TOOL_FAMILY: Record<string, string> = { bash: "bash", read: "read", edit: "edit", write: "edit" };

function escapeRe(s: string): string {
	return s.replace(/[\\^$.*+?()[\]{}|]/g, "\\$&");
}

/** Bash pattern → anchored regex: `prefix:*` is prefix shorthand (stem anchored to a token
 * start; a `*` INSIDE the stem is an escaped literal — `a*b:*` ≙ literal prefix `a*b`);
 * otherwise `*` → `.*` (spans anything). */
function bashRe(pattern: string): RegExp {
	// `prefix:*` prefix shorthand anchored to a TOKEN START: the stem must end at whitespace
	// or end-of-line, so `Bash(sudo:*)` does not admit `sudoku`, and an ALLOW prefix cannot
	// over-admit (`Bash(git log:*)` does not admit `git logspam`).
	if (pattern.endsWith(":*")) {
		const stem = escapeRe(pattern.slice(0, -2));
		return new RegExp(`^${stem}(?=\\s|$).*`, "s");
	}
	return new RegExp(`^${pattern.split("*").map(escapeRe).join(".*")}$`, "s");
}

/** Path glob → anchored regex: `**` → `.*` (any depth), `*` → `[^/]*` (one component). */
function globRe(pattern: string): RegExp {
	let out = "";
	for (let i = 0; i < pattern.length; i++) {
		const c = pattern[i];
		if (c === "*" && pattern[i + 1] === "*") { out += ".*"; i++; }
		else if (c === "*") out += "[^/]*";
		else out += escapeRe(c);
	}
	return new RegExp(`^${out}$`);
}

/** A leading `./` is noise: `./.env` and `.env` are the same file in the session cwd. */
function stripDotSlash(p: string): string {
	let s = p;
	while (s.startsWith("./")) s = s.slice(2);
	// `.//.env` → `/.env` would be a silent RELATIVE→ABSOLUTE reclassification: the first
	// `./` strip consumed the original dot, so drop the leftover leading slash (⇒ `.env`).
	if (s.startsWith("/") && p.startsWith(".")) s = s.slice(1);
	return s;
}

function compileRule(raw: string, cls: "deny" | "ask" | "allow"): PolicyRule {
	const m = RULE_RE.exec(raw);
	if (!m) throw new Error(`rule ${JSON.stringify(raw)} is not Tool(pattern)`);
	const [, tool, pattern] = m;
	if (!pattern) throw new Error(`rule ${JSON.stringify(raw)} has an empty pattern`);
	const t = tool.toLowerCase(); // bash/read/edit bind to tools; any other family is inert bookkeeping
	// `./` normalization is a PATH concept (pinned contract: Read/Edit only). Bash patterns
	// are command prefixes where `./` is a LITERAL the shell executes: normalizing it would
	// make a `Bash(./evil.sh *)` deny miss the runnable spelling and hit a dead one (fail-open),
	// and silently disable every seeded `Bash(./scripts/…)` allow rule.
	const pat = t === "bash" ? pattern : stripDotSlash(pattern);
	return { tool: t, cls, pattern: pat, id: raw, re: t === "bash" ? bashRe(pat) : globRe(pat) };
}

/**
 * Load the policy from a repo root — MAIN or LINKED WORKTREE (both accepted):
 * the `.devloop.json` policy block follows loadConfig's own main-root resolution; the
 * sibling `permissions.json` (operator's wrapped shape {"permissions":{"deny","allow","ask"}}
 * or bare {deny,allow,ask}) loads from the GIVEN checkout.
 * Any JSON/shape/rule error makes the policy UNUSABLE (ok:false) — fail closed; a
 * MISSING file is not an error.
 */
export function loadPolicy(root: string, env: NodeJS.ProcessEnv = process.env): Policy {
	let cfg: DevloopConfig | null = null;
	let cfgError = `${DEVLOAD_ERROR_MARKER} missing or unparseable`;
	try {
		cfg = loadConfig(root, env);
	} catch (e) {
		// A refused config (duplicate check names, #309) is unusable too — fail closed
		// carrying the loader's own words, so the operator sees the defect, not "missing".
		cfgError = `${DEVLOAD_ERROR_MARKER} ${e instanceof Error ? e.message : String(e)}`;
	}
	const base: Policy = { ok: false, config: DEFAULT_POLICY, rules: [], hasPermissionsFile: false };
	if (!cfg) return { ...base, error: cfgError };
	const permPath = path.join(root, "permissions.json");
	if (!existsSync(permPath)) return { ok: true, config: cfg.policy, rules: [], hasPermissionsFile: false };
	let parsed: unknown;
	try {
		parsed = JSON.parse(readFileSync(permPath, "utf8"));
	} catch (e) {
		return { ...base, config: cfg.policy, hasPermissionsFile: true, error: `permissions.json is not valid JSON: ${(e as Error).message}` };
	}
	if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
		return { ...base, config: cfg.policy, hasPermissionsFile: true, error: "permissions.json must be a JSON object" };
	}
	const o = parsed as Record<string, unknown>;
	const wrapped = typeof o.permissions === "object" && o.permissions !== null && !Array.isArray(o.permissions);
	if ("permissions" in o && !wrapped) {
		return { ...base, config: cfg.policy, hasPermissionsFile: true, error: "permissions.json permissions key must be an object with deny/allow/ask arrays" };
	}
	const src = wrapped ? (o.permissions as Record<string, unknown>) : o;
	const rules: PolicyRule[] = [];
	for (const key of ["deny", "ask", "allow"] as const) {
		const arr = src[key];
		if (arr === undefined) continue;
		if (!Array.isArray(arr) || !arr.every((r) => typeof r === "string")) {
			return { ...base, config: cfg.policy, hasPermissionsFile: true, error: `permissions.json ${key} must be an array of rule strings` };
		}
		for (const raw of arr as string[]) {
			try {
				rules.push(compileRule(raw, key));
			} catch (e) {
				return { ...base, config: cfg.policy, hasPermissionsFile: true, error: (e as Error).message };
			}
		}
	}
	return { ok: true, config: cfg.policy, rules, hasPermissionsFile: true };
}

const RANK: Record<PolicyVerdict, number> = { deny: 2, ask: 1, allow: 0 };

/** The decision a matched string rule produces (its class IS the verdict). */
function ruleDecision(rule: PolicyRule): PolicyDecision {
	switch (rule.cls) {
		case "deny": return { verdict: "deny", ruleId: rule.id, reason: `denied by rule: ${rule.id}` };
		case "ask": return { verdict: "ask", ruleId: rule.id, reason: `operator consent required by rule: ${rule.id}` };
		case "allow": return { verdict: "allow", ruleId: rule.id, reason: `matched allow rule: ${rule.id}` };
	}
}

/** The policy decision for one declared action. Pure over the loaded policy (see module
 * header for the fixed verdict order and the honesty limits). */
export function evaluate(policy: Policy, ctx: PolicyContext): PolicyDecision {
	// 0. Unusable ⇒ fail closed. Nothing else may decide while the policy is broken.
	if (!policy.ok) return { verdict: "deny", ruleId: RULE_POLICY_UNUSABLE, reason: `policy unusable (${policy.error}) — failing closed` };

	const tool = ctx.tool.toLowerCase(); // pi names tools lowercase; both rule layers key off the same value

	// 1. String rules (the command layer); deny > ask > allow, first rule per class wins.
	if (tool === "bash" && typeof ctx.command === "string") {
		const hits = matchRules(policy, "bash", ctx.command);
		const winner = hits.deny ?? hits.ask ?? hits.allow;
		if (winner) return ruleDecision(winner);
	}

	// 2. Path rules bind read→Read, edit/write→Edit; the worst verdict across paths wins.
	const family = TOOL_FAMILY[tool];
	if ((family === "read" || family === "edit") && ctx.paths) {
		let best: PolicyDecision | null = null;
		for (const p of ctx.paths) {
			const hits = matchRules(policy, family, stripDotSlash(p));
			const winner = hits.deny ?? hits.ask ?? hits.allow;
			if (!winner) continue;
			const d = ruleDecision(winner);
			if (!best || RANK[d.verdict] > RANK[best.verdict]) best = d;
		}
		if (best) return best;
	}

	// 3. Posture default: unmatched ⇒ the configured default.
	if (policy.config.posture === "ask") return { verdict: "ask", reason: "no rule matched — default posture ask" };
	return { verdict: "allow", reason: "no rule matched — default posture allow" };
}

interface Hits { deny: PolicyRule | null; ask: PolicyRule | null; allow: PolicyRule | null; }

/** First matching rule per class, in rule order. */
function matchRules(policy: Policy, family: string, value: string): Hits {
	const hits: Hits = { deny: null, ask: null, allow: null };
	for (const rule of policy.rules) {
		if (rule.tool !== family || hits[rule.cls]) continue;
		if (rule.re.test(value)) hits[rule.cls] = rule;
	}
	return hits;
}