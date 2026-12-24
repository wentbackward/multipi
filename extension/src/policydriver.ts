// The P3 shim's policy brain (permission-policy spec 2026-11-09-multipi-permission-policy.md
// §4-L2, §5, §8): the git/gh shims (scripts/policy-shims/) gather GROUND TRUTH — the acting
// repository from rev-parse, refspec/force/tag facts from the real argv, the ancestor
// script list from /proc — and hand it here as argv. This driver loads the SAME policy and
// runs the SAME pure evaluator (policy.ts) the P2 hook uses, appends the audit line
// (layer=shim, the hook's seven fields plus the layer key — eight total), and prints the verdict:
//
//   ALLOW                      → the shim execs the real binary with argv untouched
//   BLOCK<TAB>LINE             → the shim prints LINE verbatim to stderr and exits 126
//   INACTIVE\n<why>            → no effective policy here: the shim passes through silently
//
// Ticket #225 (spec §6 consumption): an ask verdict consults the approval store through the
// SHIPPED approvals module before blocking — a live token for the asking rule prints ALLOW
// (the shim execs the real binary, the token spent singleshot), every deny reason prints the
// same §6 directive plus the kind:deny audit line. No second implementation lives in the
// shims: they relay this driver's verdict, whatever it decided.
//
// Any internal failure exits non-zero and prints nothing usable on stdout — the shims fail
// CLOSED (deny policy:shim-error) on that. Dependency rule: node builtins + the pure
// modules only — no @earendil-works/* imports, so plain `node policydriver.ts` runs it
// (Node 24 type stripping; no build step).
import { appendFileSync, existsSync, mkdirSync } from "node:fs";
import path from "node:path";
import { loadConfig, resolvePaths, scenariosOn, type DevloopConfig } from "./config.ts";
import { consumeApproval } from "./approvals.ts";
import {
	evaluate, loadPolicy, hasTrustedAncestor, formatPolicyDeny, formatPolicyAsk, formatAskAggregate, redactActionSummary, RULE_POSTURE_ASK, DEVLOAD_ERROR_MARKER,
	type PolicyContext, type PredictedRule,
} from "./policy.ts";

const USAGE =
	"policydriver --root <checkout> --command <line> [--target <root>]... [--unresolvable-target] " +
	"[--push-force] [--push-base] [--push-tags] [--tag-mutation] [--gh-action repo-delete|pr-merge] " +
	"[--candidate <script>]... [--session <id>]";

function fail(msg: string): never {
	process.stderr.write(`policydriver: ${msg}\n`);
	process.exit(1);
}

function parseArgs(argv: string[]): {
	root: string; command: string; targets: (string | null)[];
	pushForce: boolean; pushBase: boolean; pushTags: boolean;
	tagMutation: boolean; ghAction: "repo-delete" | "pr-merge" | undefined;
	candidates: string[]; session: string;
} {
	let root = "", command = "", ghAction: "repo-delete" | "pr-merge" | undefined;
	let pushForce = false, pushBase = false, pushTags = false, tagMutation = false;
	const targets: (string | null)[] = [];
	const candidates: string[] = [];
	let session = "-";
	for (let i = 0; i < argv.length; i++) {
		const a = argv[i];
		const next = (): string => {
			i++;
			return i < argv.length ? argv[i] : fail(`${a} needs a value`);
		};
		switch (a) {
			case "--root": root = next(); break;
			case "--command": command = next(); break;
			case "--target": targets.push(next()); break;
			case "--unresolvable-target": targets.push(null); break;
			case "--push-force": pushForce = true; break;
			case "--push-base": pushBase = true; break;
			case "--push-tags": pushTags = true; break;
			case "--tag-mutation": tagMutation = true; break;
			case "--gh-action": {
				const v = next();
				if (v !== "repo-delete" && v !== "pr-merge") fail("--gh-action must be repo-delete|pr-merge");
				ghAction = v;
				break;
			}
			case "--candidate": candidates.push(next()); break;
			case "--session": session = next(); break;
			default: fail(`unknown argument ${a}\n${USAGE}`);
		}
	}
	if (!root) fail(`missing --root\n${USAGE}`);
	return { root, command, targets, pushForce, pushBase, pushTags, tagMutation, ghAction, candidates, session };
}

function main(): void {
	const a = parseArgs(process.argv.slice(2));
	// The config is loaded EXACTLY ONCE per invocation (ticket #55 review): both the audit
	// log path and the scenario-store dir derive from this single load — the config cannot
	// change under a running process, so a second read was wasted IO on the audit path. A
	// null (missing or unparseable .devloop.json) means no derived paths: the null case
	// routes through the audit-degraded warning instead of dropping lines silently.
	let cfg: DevloopConfig | null = null;
	try {
		cfg = loadConfig(a.root);
	} catch {
		cfg = null;
	}
	let logPath: string | null = null;
	let storeDir: string | null = null;
	let stateDir: string | null = null;
	if (cfg) {
		try {
			const p = resolvePaths(cfg);
			logPath = path.join(p.logsDir, "policy-audit.jsonl");
			storeDir = scenariosOn(cfg) ? p.scenariosDir : null;
			stateDir = p.stateDir;
		} catch {
			logPath = null;
			storeDir = null;
			stateDir = null;
		}
	}
	const warnedAudit = { once: false };
	const append = (line: object): void => {
		if (!logPath) {
			// No resolvable logs dir: the verdict is unaffected, but the operator must hear
			// that the audit is blind (ticket #55: the null case used to vanish silently).
			if (!warnedAudit.once) {
				warnedAudit.once = true;
				process.stderr.write("policydriver: audit path unresolvable (no usable .devloop.json) — verdicts unaffected, audit DEGRADED\n");
			}
			return;
		}
		try {
			mkdirSync(path.dirname(logPath), { recursive: true });
			appendFileSync(logPath, `${JSON.stringify(line)}\n`);
		} catch (e) {
			if (!warnedAudit.once) {
				warnedAudit.once = true;
				process.stderr.write(`policydriver: audit log write failed (${(e as Error).message}) — verdicts unaffected, audit DEGRADED\n`);
			}
		}
	};

	// Load semantics mirror the P2 hook — the three-way armed/broken/inactive table:
	//   .devloop.json MISSING                ⇒ INACTIVE (the loop itself is not installed here)
	//   permissions.json missing, config OK  ⇒ INACTIVE (policy deliberately not armed)
	//   ANY policy file present-but-broken   ⇒ DENY policy:unusable (fail closed: a corrupt
	//   config is agent-writable self-disarm and must not pass everything through).
	// loadConfig returns null for missing AND unparseable, so the first row is told apart
	// with an existsSync on the version-controlled config at the acting root.
	const policy = loadPolicy(a.root);
	if (!policy.ok && policy.error?.startsWith(DEVLOAD_ERROR_MARKER)) {
		let present = false;
		try { present = existsSync(path.join(a.root, ".devloop.json")); } catch { present = false; }
		if (!present) {
			console.log(`INACTIVE\n${policy.error}`);
			return;
		}
		// present-but-unparseable: fall through to the unusable deny below.
	}
	if (policy.ok && !policy.hasPermissionsFile) {
		console.log("INACTIVE\nno permissions.json next to .devloop.json — policy not armed");
		return;
	}

	const trusted = hasTrustedAncestor(a.candidates, a.root);
	const ctx: PolicyContext = { actor: "shim", tool: "bash", command: a.command };
	if (a.targets.length > 0) ctx.gitTargets = a.targets;
	if (a.pushForce || a.pushBase || a.pushTags) ctx.gitPush = { force: a.pushForce, baseRef: a.pushBase, tags: a.pushTags };
	if (a.tagMutation) ctx.gitTagMutation = true;
	if (a.ghAction) ctx.ghAction = a.ghAction;
	if (trusted) ctx.trusted = true;

	// Log hygiene (spec §8): no store paths in action summaries — the shared
	// redactActionSummary substitutes the store dir with <store>; the shim's audit + ask lines owe it equally.
	// Same resolution as the hook (the store switch is the config's, not the policy's) —
	// from the single load above.
	const summary = redactActionSummary(a.command, storeDir);

	const d = evaluate(policy, ctx);
	// Audit exactly like the hook: every non-default verdict + every allow BY CURATED RULE
	// (the baseline / near-miss record; the posture default stays out of the log).
	if (d.verdict !== "allow" || d.ruleId) {
		append({
			ts: new Date().toISOString(),
			event: "verdict",
			session: a.session,
			actor: "shim",
			ruleId: d.ruleId ?? "",
			verdict: d.verdict,
			actionSummary: summary,
			layer: "shim",
		});
	}
	// Ticket #225 (spec §6 consumption): an ask consults the approval store BEFORE blocking —
	// the shipped module does the verify (no second implementation in the shims). A live token
	// prints ALLOW (the shim execs the real binary, the token spent singleshot); every deny
	// reason prints the same §6 directive plus the kind:deny audit line. No resolvable secret
	// ⇒ no attempt: the bootstrap block stands, the directive guides the operator's first mint.
	if (d.verdict === "ask" && stateDir !== null) {
		const approval = consumeApproval({
			stateDir,
			ruleId: d.ruleId ?? RULE_POSTURE_ASK,
			layer: "shim",
			session: a.session,
			actionSummary: summary,
		});
		if (approval !== null) {
			append(approval.audit);
			if (approval.verdict === "pass") {
				console.log("ALLOW");
				return;
			}
		}
	}
	if (d.verdict === "allow") {
		console.log("ALLOW");
		return;
	}
	let line = d.verdict === "deny"
		? formatPolicyDeny(d)
		: formatPolicyAsk(d, summary);
	// Aggregating block message (design §4.4, ticket #454): an ask that blocks names every
	// rule id the call will ask for — the blocking structural rule FIRST (the directive
	// above), then the hook layer's statically predictable verdict on the SAME command
	// string. The hook layer IS the string evaluator: the prediction reuses the evaluator's
	// own algorithm over the command, with no ground-truth facts — exactly what the P2 hook
	// would decide. No bash classifier lives on this side (the fixture carries no scripts/
	// dir: the shim-side aggregation must not need one). A view that allows, or that names
	// the SAME rule the shim blocks on, adds nothing.
	if (d.verdict === "ask") {
		const hookView = evaluate(policy, { actor: "shim", tool: "bash", command: a.command });
		const preds: PredictedRule[] = [];
		if (hookView.verdict !== "allow" && hookView.ruleId !== d.ruleId) {
			preds.push({
				verdict: hookView.verdict === "deny" ? "deny" : "ask",
				ruleId: hookView.ruleId ?? RULE_POSTURE_ASK,
			});
		}
		line += formatAskAggregate("hook layer", preds);
	}
	console.log(`BLOCK\t${line}`);
}

try {
	main();
} catch (e) {
	fail((e as Error).message);
}
