// Unit tests for the permission CLASSIFIER (extension/src/policy.ts) and the policy-block
// schema in config.ts (#468). The classifier is an ADVISOR: a deterministic matcher of a
// command against permissions.json that reports allow/deny/ask + the deciding rule id.
// Nothing more — the token/approval machinery and the structural enforcement rules
// (git-target scope, trusted-program exemption, layer-2 refspec facts) are REMOVED with
// the hook/shim enforcement layers; these tests pin what remains.
//
// Runs under plain node (type stripping) — no pi imports, no network; everything is a
// temp fixture or a plain string.
import assert from "node:assert/strict";
import test from "node:test";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { makeFixture } from "../fixtures.ts";
import { loadPolicy, evaluate, RULE_POLICY_UNUSABLE } from "../../extension/src/policy.ts";

/** Scratch fixture; `cfg`/`file` rewrite .devloop.json / add files on disk before loadPolicy. */
function policyFx(fn: (root: string, cfg: (json: string) => void, file: (rel: string, content: string) => void) => void): void {
	const fx = makeFixture("{}");
	try {
		fn(
			fx.repo,
			(json) => writeFileSync(path.join(fx.repo, ".devloop.json"), json),
			(rel, content) => { mkdirSync(path.dirname(path.join(fx.repo, rel)), { recursive: true }); writeFileSync(path.join(fx.repo, rel), content); },
		);
	} finally { fx.cleanup(); }
}

const perms = (deny: string[] = [], allow: string[] = [], ask: string[] = []) =>
	JSON.stringify({ permissions: { deny, allow, ask } });

const ORCH = { actor: "orchestrator", tool: "bash" };

// --- loader: present vs absent vs unusable -----------------------------------

test("loadPolicy: missing permissions.json is ABSENT policy — ok, zero rules, posture governs", () => {
	policyFx((root, cfg) => {
		cfg("{}");
		const p = loadPolicy(root);
		assert.equal(p.ok, true);
		assert.equal(p.hasPermissionsFile, false);
		assert.deepEqual(p.rules, []);
		assert.deepEqual(p.config, { posture: "allow" });
		assert.equal(evaluate(p, { ...ORCH, command: "git push -u origin main" }).verdict, "allow");
	});
});

test("loadPolicy: corrupt permissions.json makes the policy UNUSABLE — every call denies", () => {
	policyFx((root, cfg, file) => {
		cfg('{"policy": {"posture": "ask"}}');
		file("permissions.json", "{not json");
		const p = loadPolicy(root);
		assert.equal(p.ok, false);
		assert.ok(p.error);
		const d = evaluate(p, { ...ORCH, command: "git status" });
		assert.equal(d.verdict, "deny");
		assert.equal(d.ruleId, RULE_POLICY_UNUSABLE);
		assert.ok(d.reason);
	});
});

test("unusable policy != absent policy: absent follows the posture, unusable denies everything (fail closed)", () => {
	let absentVerdict = "";
	policyFx((root, cfg) => {
		cfg('{"policy": {"posture": "ask"}}');
		const absent = loadPolicy(root);
		assert.equal(absent.ok, true);
		absentVerdict = evaluate(absent, ORCH).verdict; // posture ask, no rules
	});
	assert.equal(absentVerdict, "ask"); // absent ⇒ posture governs (would have asked, not denied)
	policyFx((root, cfg, file) => {
		cfg('{"policy": {"posture": "ask"}}');
		for (const bad of ['{"permissions": "nope"}', '{"permissions": {"deny": "Bash(x)"}}', '[]']) {
			file("permissions.json", bad);
			const broken = loadPolicy(root);
			assert.equal(broken.ok, false, `shape ${bad} must not load`);
		}
	});
});

test("loadPolicy: accepts the operator's wrapped shape AND bare {deny,allow,ask}", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", JSON.stringify({ permissions: { deny: ["Bash(sudo:*)"], allow: ["Bash(git status *)"], ask: [] } }));
		assert.equal(loadPolicy(root).rules.length, 2);
		file("permissions.json", JSON.stringify({ deny: ["Bash(sudo:*)"], allow: [], ask: [] }));
		assert.equal(loadPolicy(root).rules.length, 1);
	});
});

test("loadPolicy: a non-string rule entry makes the policy unusable", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", JSON.stringify({ permissions: { deny: ["Bash(x:*)", 42], allow: [], ask: [] } }));
		const p = loadPolicy(root);
		assert.equal(p.ok, false);
		assert.equal(evaluate(p, ORCH).ruleId, RULE_POLICY_UNUSABLE);
	});
});

test("loadPolicy: a malformed rule (no Tool(pattern) form, or empty pattern) makes the policy unusable", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		for (const bad of ["git status", "Bash()", "Bash(a)b)"]) {
			file("permissions.json", JSON.stringify({ permissions: { deny: [bad], allow: [], ask: [] } }));
			const p = loadPolicy(root);
			assert.equal(p.ok, false, `rule ${JSON.stringify(bad)} must be rejected`);
			assert.match(p.error ?? "", new RegExp(bad.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")), `error must name the bad rule`);
		}
	});
});

test("loadPolicy: missing or unparseable .devloop.json ⇒ unusable (the policy cannot be classified)", () => {
	const plain = mkdtempSync(path.join(tmpdir(), "np-pol-"));
	assert.equal(loadPolicy(plain).ok, false);
});

test("loadPolicy: the only knob is the posture — legacy policy keys parse as ignored", () => {
	policyFx((root, cfg) => {
		cfg(JSON.stringify({ policy: { posture: "ask", repos: ["self", "/srv/alt"], secondaries: ["/srv/sec"], token_ttl_minutes: 5 } }));
		const p = loadPolicy(root);
		assert.equal(p.ok, true);
		assert.deepEqual(p.config, { posture: "ask" }, "the removed knobs (repos, secondaries, token_ttl_minutes) are inert data, not policy");
	});
});

// --- Bash rule semantics (pinned: leading-prefix + `*` wildcards) ------------

test("Bash rules: `prefix:*` is prefix shorthand (bare prefix and continuations match, longer stem does not)", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", perms(["Bash(git log:*)"]));
		const p = loadPolicy(root);
		const ev = (cmd: string) => evaluate(p, { ...ORCH, command: cmd }).verdict;
		assert.equal(ev("git log"), "deny");
		assert.equal(ev("git log -5 --stat"), "deny");
		assert.equal(ev("git lo"), "allow", "a shorter/different stem is not a continuation of the prefix");
		assert.equal(ev("git logspam"), "allow", "prefix is anchored at a token start — `git log:*` must not admit `git logspam`");
	});
});

test("Bash rules: `*` spans ANY run of characters (spaces, slashes); exact rules are anchored", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", perms(
			["Bash(*git*push*--force*)"],
			["Bash(git remote -v)"],
		));
		const p = loadPolicy(root);
		const ev = (cmd: string) => evaluate(p, { ...ORCH, command: cmd }).verdict;
		assert.equal(ev("git push --force origin main"), "deny");
		assert.equal(ev("cd /srv/x && git push --force"), "deny", "mid-command match across spaces/slashes");
		assert.equal(ev("git remote -v"), "allow");
		assert.equal(ev("git remote -vv"), "allow", "anchored: no partial match");
	});
});

test("Bash rules: `cmd *` requires content after the space; matching is case-sensitive", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", perms([], ["Bash(git status *)"], ["Bash(sudo:*)"]));
		const p = loadPolicy(root);
		const v = (cmd: string) => evaluate(p, { ...ORCH, command: cmd }).verdict;
		assert.equal(v("git status --short"), "allow");
		assert.equal(v("git status"), "allow", "posture default, not the rule (no ruleId below)");
		assert.equal(evaluate(p, { ...ORCH, command: "git status" }).ruleId, undefined);
		assert.equal(v("sudo rm -rf /tmp/x"), "ask");
		assert.equal(v("SUDO rm -rf /tmp/x"), "allow", "case-sensitive: uppercase does not trip the rule");
	});
});

// --- Read/Edit path glob semantics -------------------------------------------

test("Read/Edit rules: `*` is ONE path component, `**` is any depth, `~` is a literal segment", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", perms([
			"Read(~/.config/private-keys/**)",
			"Edit(src/*.ts)",
		]));
		const p = loadPolicy(root);
		const ev = (tool: string, pth: string) => evaluate(p, { actor: "orchestrator", tool, paths: [pth] }).verdict;
		assert.equal(ev("read", "~/.config/private-keys/a.pem"), "deny");
		assert.equal(ev("read", "~/.config/private/deeper/a.pem"), "allow", "`*` must not cross a component — the pattern's `**` starts after `private-keys/`");
		assert.equal(ev("edit", "src/x.ts"), "deny");
		assert.equal(ev("edit", "src/deep/x.ts"), "allow", "`*` is one component for Edit globs");
	});
});

test("Bash rules keep `./` LITERAL (path normalization is a Read/Edit concept): a `./`-spelled deny trips the runnable spelling only", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", perms(
			["Bash(./evil-script.sh *)"],
			["Bash(./scripts/ok.sh *)"],
		));
		const p = loadPolicy(root);
		const ev = (cmd: string) => evaluate(p, { ...ORCH, command: cmd });
		assert.equal(ev("./evil-script.sh --now").verdict, "deny", "the runnable spelling is the one the deny rule exists to trip");
		assert.equal(ev("./evil-script.sh --now").ruleId, "Bash(./evil-script.sh *)");
		assert.equal(ev("evil-script.sh --now").verdict, "allow", "the non-`./` spelling is a different command prefix — not this rule");
		const ok = ev("./scripts/ok.sh --x");
		assert.equal(ok.verdict, "allow");
		assert.equal(ok.ruleId, "Bash(./scripts/ok.sh *)", "seeded ./scripts allow rules must match real invocations (carry a ruleId)");
	});
});

test("Read/Edit rules: leading `./` is normalized away (`.env` matches `Read(./.env)`; `.env.local` matches `./.env.*`; `.envrc` does not)", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", perms(["Read(./.env)", "Read(./.env.*)"]));
		const p = loadPolicy(root);
		const ev = (pth: string) => evaluate(p, { actor: "orchestrator", tool: "read", paths: [pth] }).verdict;
		assert.equal(ev(".env"), "deny");
		assert.equal(ev("./.env"), "deny");
		assert.equal(ev(".env.production"), "deny");
		assert.equal(ev(".envrc"), "allow", "the literal dot of `./.env.*` must not elide");
		assert.equal(ev(".//.env"), "deny", "dot-dot-slash spells the SAME file: it must not reclassify to absolute `/.env`");
	});
});

test("Edit rules bind to both edit and write tools; Read rules do not bind to edit", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", perms(["Read(./.env)"], [], ["Edit(./.env)"]));
		const p = loadPolicy(root);
		assert.equal(evaluate(p, { actor: "orchestrator", tool: "write", paths: [".env"] }).verdict, "ask");
		assert.equal(evaluate(p, { actor: "orchestrator", tool: "read", paths: [".env"] }).verdict, "deny");
		assert.equal(evaluate(p, { actor: "orchestrator", tool: "edit", paths: [".env"] }).verdict, "ask");
		assert.equal(evaluate(p, { actor: "orchestrator", tool: "bash", paths: [".env"] }).verdict, "allow", "path rules never bind to bash");
	});
});

test("path rules: one denied path wins the call even when the others are clean", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", perms(["Read(./.env)"]));
		const p = loadPolicy(root);
		const d = evaluate(p, { actor: "orchestrator", tool: "read", paths: ["src/ok.ts", ".env"] });
		assert.equal(d.verdict, "deny");
		assert.equal(d.ruleId, "Read(./.env)");
	});
});

// --- verdict classes, precedence, posture ------------------------------------

test("precedence: deny beats ask+allow on one command; ask beats allow", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", perms(["Bash(git log:*)"], ["Bash(git log:*)"], ["Bash(git log:*)"]));
		const p = loadPolicy(root);
		const d = evaluate(p, { ...ORCH, command: "git log -1" });
		assert.equal(d.verdict, "deny");
		assert.equal(d.ruleId, "Bash(git log:*)");

		file("permissions.json", perms([], ["Bash(git log:*)"], ["Bash(git log:*)"]));
		const d2 = evaluate(loadPolicy(root), { ...ORCH, command: "git log -1" });
		assert.equal(d2.verdict, "ask");

		file("permissions.json", perms([], ["Bash(git log:*)"], []));
		assert.equal(evaluate(loadPolicy(root), { ...ORCH, command: "git log -1" }).verdict, "allow");
	});
});

test("an unmatched call follows the posture default (allow), with no ruleId", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", perms(["Bash(other:*)"]));
		const d = evaluate(loadPolicy(root), { ...ORCH, command: "ls -la" });
		assert.equal(d.verdict, "allow");
		assert.equal(d.ruleId, undefined);
		assert.match(d.reason ?? "", /posture/);
	});
});

test("posture flip: posture ask makes every unmatched call ask", () => {
	policyFx((root, cfg) => {
		cfg('{"policy": {"posture": "ask"}}');
		const d = evaluate(loadPolicy(root), ORCH);
		assert.equal(d.verdict, "ask");
		assert.match(d.reason ?? "", /posture/);
	});
});

// --- the removal pin: no structural enforcement remains ------------------------
//
// The old evaluator carried structural rules fed by the (now removed) shim/hook
// enforcement layers: base-branch/force-push denials, gh repo-delete, the foreign-repo
// target scope, the trusted-program exemption. None of them may fire from a command
// string alone anymore — the classifier reports string rules and posture, nothing more.

test("no structural denials remain: an empty rule set lets every command fall to the posture", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", perms());
		const p = loadPolicy(root);
		for (const command of [
			"git push origin main",            // was: policy:base-branch deny (layer-2)
			"git push --force origin feat",    // was: policy:force-push deny (layer-2)
			"gh repo delete org/repo",         // was: gh:repo-delete deny (dangerous class)
			"git tag -a v1 -m x",              // was: policy:git-tag ask (layer-2)
		]) {
			const d = evaluate(p, { ...ORCH, command });
			assert.equal(d.verdict, "allow", `${command}: no structural rule may remain — string rules and posture only`);
			assert.equal(d.ruleId, undefined, `${command}: a posture default carries no rule id`);
		}
	});
});

test("the trusted-program exemption is gone: the same command decides the same way with or without an exempt caller", () => {
	policyFx((root, cfg, file) => {
		cfg("{}");
		file("permissions.json", perms(["Bash(*git*push*--force*)"]));
		const p = loadPolicy(root);
		const plain = evaluate(p, { ...ORCH, command: "git push --force origin feat" });
		assert.equal(plain.verdict, "deny", "the ordinary string deny still fires");
		assert.equal(plain.ruleId, "Bash(*git*push*--force*)");
		// The old exemption let a proven trusted program skip string rules. The context
		// no longer carries a `trusted` field; there is no caller identity that changes
		// the verdict — actor is carried for reporting only.
		const asActor = evaluate(p, { actor: "scripts/push-rebased.sh", tool: "bash", command: "git push --force origin feat" });
		assert.deepEqual(asActor, plain, "the acting actor never changes the reported verdict");
	});
});