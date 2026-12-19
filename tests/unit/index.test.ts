import assert from "node:assert/strict";
import test from "node:test";
import path from "node:path";
import { existsSync, readFileSync, writeFileSync, mkdtempSync, rmSync, mkdirSync, symlinkSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import devloopExtension, { testSeams, resolveWatchScript } from "../../extension/index.ts";
import { GUARD_REFUSAL } from "../../extension/src/guard.ts";
import * as childreg from "../../extension/src/childreg.ts";
import { loadSessions, loadState, sidecarPath, writeState } from "../../extension/src/liveness.ts";
import { BASE_CONFIG, makeFixture } from "../fixtures.ts";

interface HookRec { name: string; fn: (event: unknown, ctx: unknown) => unknown; }

function fakePi(sender?: (content: string, options?: { deliverAs?: "steer" | "followUp" }) => void) {
	const tools: string[] = [];
	const hooks: HookRec[] = [];
	const commands: string[] = [];
	// Minimal ExtensionAPI surface as used by the factory. `sendUserMessage` is only
	// present when the test supplies one — the production seat feature-checks it.
	const pi = {
		registerTool: (t: { name?: string }) => {
			if (t?.name) tools.push(t.name);
		},
		registerCommand: (name: string) => {
			commands.push(name);
		},
		on: (name: string, fn: HookRec["fn"]) => {
			hooks.push({ name, fn });
		},
		...(sender ? { sendUserMessage: sender } : {}),
	};
	return { pi: pi as unknown as Parameters<typeof devloopExtension>[0], tools, hooks, commands };
}

const hookNames = (hooks: HookRec[]): string[] => hooks.map((h) => h.name);

/** Save/restore the child env pair (hermetic: the test runner is an "orchestrator"). */
function withChildEnv(role: string | undefined, fn: () => void): void {
	const sChild = process.env.MULTIPI_CHILD;
	const sRole = process.env.MULTIPI_CHILD_ROLE;
	process.env.MULTIPI_CHILD = "1";
	if (role === undefined) delete process.env.MULTIPI_CHILD_ROLE;
	else process.env.MULTIPI_CHILD_ROLE = role;
	try {
		fn();
	} finally {
		if (sChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = sChild;
		if (sRole === undefined) delete process.env.MULTIPI_CHILD_ROLE;
		else process.env.MULTIPI_CHILD_ROLE = sRole;
	}
}

/** Extension load resolves config from the CHILD'S cwd: chdir for the duration of fn (sync or promise). */
function withCwd<T>(dir: string, fn: () => T | Promise<T>): T | Promise<T> {
	const old = process.cwd();
	process.chdir(dir);
	const r = fn();
	if (r instanceof Promise) return r.finally(() => process.chdir(old));
	process.chdir(old);
	return r;
}

function loadChild(role: string | undefined, repo: string) {
	const { pi, tools, hooks, commands } = fakePi();
	withCwd(repo, () => withChildEnv(role, () => devloopExtension(pi)));
	return { tools, hooks, commands };
}

/** A unique, real directory standing in for the scenario store. */
const storePath = (): string => mkdtempSync(path.join(tmpdir(), "multipi-guard-store-"));

test("extension registers 7 tools, the full orchestrator hook set and the /devloop-agents command", () => {
	const savedChild = process.env.MULTIPI_CHILD;
	const savedRole = process.env.MULTIPI_CHILD_ROLE;
	const savedHome = process.env.MULTIPI_HOME;
	delete process.env.MULTIPI_CHILD; // hermetic: a loop child's env carries MULTIPI_CHILD=1
	delete process.env.MULTIPI_CHILD_ROLE;
	// The policy enforcer resolves its state dir from env at load: steer it into a scratch dir.
	const home = mkdtempSync(path.join(tmpdir(), "multipi-idx-home-"));
	process.env.MULTIPI_HOME = home;
	try {
		const { pi, tools, hooks, commands } = fakePi();
		devloopExtension(pi);
		assert.equal(tools.length, 7);
		assert.ok(tools.includes("devloop_pause"));
		assert.ok(tools.includes("devloop_overrule"));
		assert.ok(tools.includes("devloop_dispatch"));
		// P2: the orchestrator gains the policy tool_call hook and a policy session_start seat
		// on top of the pre-existing four (the UI session_start remains); P3's shim-PATH arm
		// is a third session_start seat (the hook set otherwise stays put); #107's
		// provider tool-name grammar probe adds the fourth session_start seat; #405 adds
		// the compaction-deferral seat on session_before_compact.
		assert.deepEqual(hookNames(hooks).sort(), ["agent_before_settle", "message_update", "session_before_compact", "session_shutdown", "session_start", "session_start", "session_start", "session_start", "session_start", "session_tree", "tool_call", "tool_execution_end", "tool_execution_start", "tool_result"]);
		assert.deepEqual(commands, ["devloop-agents"]);
	} finally {
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		if (savedRole === undefined) delete process.env.MULTIPI_CHILD_ROLE;
		else process.env.MULTIPI_CHILD_ROLE = savedRole;
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		rmSync(home, { recursive: true, force: true });
	}
});

// --- compaction deferral registration pin (#405) --------------------------------
// The hook must exist AND behave: a mid-wave threshold compaction below the hard
// ceiling is cancelled; at the wake boundary (no running children) it allows.
// The regression this prevents: the extension silently losing the seat, or the
// wiring reading the wrong payload fields, so mid-wave compaction never defers.

test("session_before_compact is wired: cancels mid-wave below the hard ceiling, allows at the boundary", async () => {
	const savedChild = process.env.MULTIPI_CHILD;
	const savedRole = process.env.MULTIPI_CHILD_ROLE;
	const savedHome = process.env.MULTIPI_HOME;
	delete process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD_ROLE;
	const home = mkdtempSync(path.join(tmpdir(), "multipi-idx-compact-"));
	process.env.MULTIPI_HOME = home;
	const fx = makeFixture(BASE_CONFIG); // no compaction block: the #405 defaults stay pinned
	try {
		const { pi, hooks } = fakePi();
		devloopExtension(pi);
		const hook = hooks.find((h) => h.name === "session_before_compact");
		assert.ok(hook, "the extension must register the session_before_compact hook");
		// A 200k-window session; the hard ceiling is 200000 − 32768 = 167232.
		const event = {
			type: "session_before_compact",
			reason: "threshold",
			willRetry: false,
			branchEntries: [],
			signal: new AbortController().signal,
			preparation: { tokensBefore: 167_231 },
		};
		// The hook loads the repo config from ctx.cwd (lazily, per event): point it
		// at the fixture repo — the assertions below keep pinning the DEFAULT behaviour.
		const ctx = { cwd: fx.repo, getContextUsage: () => ({ tokens: 167_231, contextWindow: 200_000, percent: 83.6 }) };
		const call = (h: HookRec) => (h as { fn: (e: unknown, c: unknown) => unknown }).fn(event, ctx);
		childreg.resetChildren();
		childreg.addChild({
			key: "t1-implementer",
			role: "implementer",
			status: "running",
			startedAt: Date.now(),
			worktree: "/tmp/multipi-405-wt",
			turns: 0,
			usage: { input: 0, output: 0, cost: 0, totalTokens: 0 },
			activity: "starting",
			events: [],
		});
		try {
			// Wave active, one token below the ceiling: cancel.
			assert.deepEqual(await call(hook), { cancel: true });
			// Wake boundary: the child finishes, nothing runs — the hook allows.
			childreg.updateChild("t1-implementer", { status: "done", endedAt: Date.now() });
			assert.equal(await call(hook), undefined);
		} finally {
			childreg.resetChildren();
		}
	} finally {
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		if (savedRole === undefined) delete process.env.MULTIPI_CHILD_ROLE;
		else process.env.MULTIPI_CHILD_ROLE = savedRole;
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		rmSync(home, { recursive: true, force: true });
		fx.cleanup();
	}
});

/**
 * Fire the session_before_compact hook once in a hermetic orchestrator env (scratch
 * MULTIPI_HOME, no child flags) against the repo config at `repo`. When `waveActive`,
 * one running child stands in for the dispatch wave. Returns whatever the hook
 * returned (undefined = the compaction proceeds). 200k-window session throughout.
 */
async function fireCompactHook(repo: string, tokensBefore: number, waveActive: boolean): Promise<unknown> {
	const savedChild = process.env.MULTIPI_CHILD;
	const savedRole = process.env.MULTIPI_CHILD_ROLE;
	const savedHome = process.env.MULTIPI_HOME;
	delete process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD_ROLE;
	const home = mkdtempSync(path.join(tmpdir(), "multipi-idx-compact-"));
	process.env.MULTIPI_HOME = home;
	try {
		const { pi, hooks } = fakePi();
		devloopExtension(pi);
		const hook = hooks.find((h) => h.name === "session_before_compact");
		assert.ok(hook, "the extension must register the session_before_compact hook");
		const event = {
			type: "session_before_compact",
			reason: "threshold",
			willRetry: false,
			branchEntries: [],
			signal: new AbortController().signal,
			preparation: { tokensBefore },
		};
		const ctx = { cwd: repo, getContextUsage: () => ({ tokens: tokensBefore, contextWindow: 200_000, percent: 0 }) };
		childreg.resetChildren();
		if (waveActive) {
			childreg.addChild({
				key: "t1-implementer",
				role: "implementer",
				status: "running",
				startedAt: Date.now(),
				worktree: "/tmp/multipi-408-wt",
				turns: 0,
				usage: { input: 0, output: 0, cost: 0, totalTokens: 0 },
				activity: "starting",
				events: [],
			});
		}
		try {
			return await (hook as { fn: (e: unknown, c: unknown) => unknown }).fn(event, ctx);
		} finally {
			childreg.resetChildren();
		}
	} finally {
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		if (savedRole === undefined) delete process.env.MULTIPI_CHILD_ROLE;
		else process.env.MULTIPI_CHILD_ROLE = savedRole;
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		rmSync(home, { recursive: true, force: true });
	}
}

test("session_before_compact passes the compaction config through: defer_mid_wave false lets a mid-wave compaction proceed (#408)", async () => {
	const fx = makeFixture('{"compaction": {"defer_mid_wave": false}}');
	try {
		// Wave active, one token below the DEFAULT ceiling (167232): the default
		// config cancels here (pinned above); the defer-off config proceeds.
		assert.equal(await fireCompactHook(fx.repo, 167_231, true), undefined);
	} finally { fx.cleanup(); }
});

test("session_before_compact passes the compaction config through: a custom hard_reserve moves the boundary (#408)", async () => {
	const fx = makeFixture('{"compaction": {"hard_reserve": 1000}}');
	try {
		// Reserve 1000 lifts the ceiling to 199000: 198000 tokens — ABOVE the default
		// ceiling (167232), so the default proceeds — now cancel mid-wave.
		assert.deepEqual(await fireCompactHook(fx.repo, 198_000, true), { cancel: true });
		// The wake boundary proceeds regardless of the reserve.
		assert.equal(await fireCompactHook(fx.repo, 198_000, false), undefined);
	} finally { fx.cleanup(); }
});

// --- watchdog script anchor (round-2 review item 1; candidate 3 deleted round-3) -----
// The auto-start must find the repo's vendored scripts/ (installed loops version their
// scripts with the target); when it is missing (a session not rooted in an installed loop,
// e.g. the source tree) the module-relative fallback serves it (../scripts). The repo
// PARENT (a bare ../../ from the source tree) must never win.

test("resolveWatchScript: the repo's vendored copy wins, wherever the module was loaded from", () => {
	const root = mkdtempSync(path.join(tmpdir(), "multipi-watch-root-"));
	try {
		mkdirSync(path.join(root, "scripts"));
		writeFileSync(path.join(root, "scripts", "multipi-watch.sh"), "#!/usr/bin/env bash\n");
		assert.equal(resolveWatchScript(root), path.join(root, "scripts", "multipi-watch.sh"));
	} finally { rmSync(root, { recursive: true, force: true }); }
});

test("resolveWatchScript: the module-relative fallback lands in the REPO's scripts dir, never the repo parent's", () => {
	const empty = mkdtempSync(path.join(tmpdir(), "multipi-watch-empty-"));
	const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
	try {
		const resolved = resolveWatchScript(empty);
		assert.ok(resolved, "the fallback found a packaged multipi-watch.sh");
		assert.ok(existsSync(resolved!), "the fallback resolves to a real file");
		assert.equal(path.resolve(path.dirname(path.dirname(resolved!))), ROOT,
			"the fallback script sits in this repo's scripts/ — not the repo parent's");
	} finally { rmSync(empty, { recursive: true, force: true }); }
});

// --- P2: the policy hook, wired end to end for the orchestrator --------------

test("orchestrator tool_call hook: seeded deny blocks with the exact tripwire text and lands an audit line; session_start records the policy hash", async () => {
	const fx = makeFixture(JSON.stringify({ ...JSON.parse(BASE_CONFIG) }));
	const home = path.join(fx.dir, "home");
	writeFileSync(path.join(fx.repo, "permissions.json"), JSON.stringify({ permissions: { deny: ["Bash(sudo:*)"], ask: [], allow: [] } }));
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	process.env.MULTIPI_HOME = home;
	delete process.env.MULTIPI_CHILD;
	try {
		await withCwd(fx.repo, async () => {
			const { hooks } = fakePiLoadOrchestrator();
			const call = hooks.find((h) => h.name === "tool_call");
			assert.ok(call, "the orchestrator registers the policy tool_call hook");
			// Real lifecycle: the session-start seats fire before the first tool call.
			for (const h of hooks.filter((x) => x.name === "session_start")) {
				await (h as { fn: (e: unknown, c: unknown) => unknown }).fn({}, { cwd: fx.repo, hasUI: false, mode: "rpc", sessionManager: { getSessionId: () => "sess-idx" } });
			}
			const res = (await (call as { fn: (e: unknown, c: unknown) => unknown }).fn(
				{ toolName: "bash", input: { command: "sudo reboot" } },
				{ cwd: fx.repo, sessionManager: { getSessionId: () => "sess-idx" } },
			)) as { block?: boolean; reason?: string } | undefined;
			assert.equal(res?.block, true);
			assert.equal(res?.reason, "DENIED Bash(sudo:*): denied by rule: Bash(sudo:*)");
			// A pass stays a pass.
			const pass = (await (call as { fn: (e: unknown, c: unknown) => unknown }).fn(
				{ toolName: "read", input: { path: "src/plain.txt" } },
				{ cwd: fx.repo, sessionManager: { getSessionId: () => "sess-idx" } },
			));
			assert.ok(pass == null || (pass as { block?: boolean }).block !== true, "default posture passes");
			const log = path.join(home, "proj", "logs", "policy-audit.jsonl");
			assert.ok(existsSync(log), "the audit log exists under the state dir's logs");
			const lines = readFileSync(log, "utf8").trim().split("\n").map((l) => JSON.parse(l) as Record<string, unknown>);
			assert.equal(lines.length, 2, "session-start line + one verdict line");
			assert.equal(lines[0].event, "policy_session_start");
			assert.equal(typeof lines[0].policyHash, "string");
			assert.equal(lines[1].verdict, "deny");
			assert.equal(lines[1].layer, "hook");
		});
	} finally {
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		fx.cleanup();
	}
});

function fakePiLoadOrchestrator() {
	const { pi, tools, hooks, commands } = fakePi();
	devloopExtension(pi);
	return { tools, hooks, commands };
}

// --- the guard matrix (spec §3): what a child may register ------------------

test("child without a role registers NOTHING — no tools, hooks, or commands", () => {
	const store = storePath();
	const fx = makeFixture(JSON.stringify({ factory: "dark", scenarios: { dir: store } }));
	try {
		const { tools, hooks, commands } = loadChild(undefined, fx.repo);
		assert.equal(tools.length, 0, "no tools in a child");
		assert.equal(hooks.length, 0, "no hooks in a child");
		assert.equal(commands.length, 0, "no commands in a child");
	} finally { fx.cleanup(); rmSync(store, { recursive: true }); }
});

for (const role of ["implementer", "code-reviewer", "verifier"]) {
	test(`child of guarded role '${role}' with the store on registers exactly ONE tool_call hook and nothing else`, () => {
		const store = storePath();
		const fx = makeFixture(JSON.stringify({ factory: "dark", scenarios: { dir: store } }));
		try {
			const { tools, hooks, commands } = loadChild(role, fx.repo);
			assert.deepEqual(hookNames(hooks), ["tool_call"], "exactly one hook, and it is the block-capable tool_call");
			assert.equal(tools.length, 0, "no tools: a guarded child still cannot drive the loop");
			assert.equal(commands.length, 0, "no UI: no /devloop-agents");
		} finally { fx.cleanup(); rmSync(store, { recursive: true }); }
	});
}

for (const role of ["analyst", "scenario-writer", "scenario-judge"]) {
	test(`child of UNGUARDED role '${role}' with the store on registers nothing (it must reach the store freely)`, () => {
		const store = storePath();
		const fx = makeFixture(JSON.stringify({ factory: "dark", scenarios: { dir: store } }));
		try {
			const { tools, hooks, commands } = loadChild(role, fx.repo);
			assert.equal(tools.length, 0);
			assert.equal(hooks.length, 0);
			assert.equal(commands.length, 0);
		} finally { fx.cleanup(); rmSync(store, { recursive: true }); }
	});
}

test("child of a guarded role with the store OFF registers nothing, ever (collaborative, no block)", () => {
	const fx = makeFixture("{}");
	try {
		const { tools, hooks, commands } = loadChild("implementer", fx.repo);
		assert.equal(tools.length, 0);
		assert.equal(hooks.length, 0);
		assert.equal(commands.length, 0);
	} finally { fx.cleanup(); }
});

test("child of a guarded role: explicit scenarios:false wins over the dark preset — nothing registered", () => {
	const fx = makeFixture(JSON.stringify({ factory: "dark", scenarios: false }));
	try {
		const { tools, hooks, commands } = loadChild("verifier", fx.repo);
		assert.equal(tools.length, 0);
		assert.equal(hooks.length, 0);
		assert.equal(commands.length, 0);
	} finally { fx.cleanup(); }
});

// --- the one hook, wired: fail closed and active refusal --------------------

async function callGuardHook(hooks: HookRec[], repo: string, toolName: string, input: Record<string, unknown>): Promise<unknown> {
	const rec = hooks.find((h) => h.name === "tool_call");
	assert.ok(rec, "the tool_call hook is registered");
	return (rec as { fn: (e: unknown, c: unknown) => unknown }).fn({ toolName, input }, { cwd: repo });
}

test("FAIL CLOSED: unparseable .devloop.json — hook present, EVERY guarded call refused with the generic text", async () => {
	const store = storePath();
	const fx = makeFixture(JSON.stringify({ factory: "dark", scenarios: { dir: store } }));
	try {
		writeFileSync(fx.config, "{ this is not json");
		const { tools, hooks, commands } = loadChild("implementer", fx.repo);
		assert.deepEqual(hookNames(hooks), ["tool_call"]);
		assert.equal(tools.length, 0);
		assert.equal(commands.length, 0);
		// Even a call that names no path at all is refused when the store is unknowable.
		const cases: [string, Record<string, unknown>][] = [
			["bash", { command: "git status" }],
			["read", { path: "/etc/hosts" }],
			["write", { path: "/etc/hosts", content: "x" }],
		];
		for (const [name, input] of cases) {
			const res = (await callGuardHook(hooks, fx.repo, name, input)) as { block?: boolean; reason?: string } | undefined;
			assert.equal(res?.block, true, `fail-closed refuses ${name}`);
			assert.equal(res?.reason, GUARD_REFUSAL, "refusal names the guard, nothing else");
		}
	} finally { fx.cleanup(); rmSync(store, { recursive: true }); }
});

test("ACTIVE GUARD: store known — in-store calls blocked, everything else allowed", async () => {
	const store = storePath();
	const fx = makeFixture(JSON.stringify({ factory: "dark", scenarios: { dir: store } }));
	try {
		const { tools, hooks } = loadChild("code-reviewer", fx.repo);
		assert.deepEqual(hookNames(hooks), ["tool_call"]);
		assert.equal(tools.length, 0);
		const blocked: [string, Record<string, unknown>][] = [
			["read", { path: `${store}/s/one.md` }],
			["bash", { command: `cd ${store} && cat one.md` }],
			["bash", { command: `ls ${store}*` }],
		];
		for (const [name, input] of blocked) {
			const res = (await callGuardHook(hooks, fx.repo, name, input)) as { block?: boolean; reason?: string } | undefined;
			assert.equal(res?.block, true, `active guard blocks ${name}`);
			assert.equal(res?.reason, GUARD_REFUSAL);
		}
		const allowed: [string, Record<string, unknown>][] = [
			["read", { path: "/etc/hosts" }],
			["bash", { command: "git status && npm test" }],
		];
		for (const [name, input] of allowed) {
			const res = (await callGuardHook(hooks, fx.repo, name, input)) as { block?: boolean } | null | undefined;
			assert.ok(res == null || res.block !== true, `allowed: ${name}`);
		}
	} finally { fx.cleanup(); rmSync(store, { recursive: true }); }
});

test("GUARD RULE (spec 2026-12-09 §1.5): a PROJECT role child is guarded; the three store roles are not", async () => {
	const store = storePath();
	const fx = makeFixture(JSON.stringify({ factory: "dark", scenarios: { dir: store } }));
	try {
		const { tools, hooks } = loadChild("design-reviewer", fx.repo);
		assert.deepEqual(hookNames(hooks), ["tool_call"], "a role the loop has never heard of loads the guard");
		assert.equal(tools.length, 0);
		const res = (await callGuardHook(hooks, fx.repo, "read", { path: `${store}/s/one.md` })) as { block?: boolean; reason?: string } | undefined;
		assert.equal(res?.block, true);
		assert.equal(res?.reason, GUARD_REFUSAL);
		for (const role of ["analyst", "scenario-writer", "scenario-judge"]) {
			assert.equal(loadChild(role, fx.repo).hooks.length, 0, `${role} reads the store: no guard`);
		}
	} finally { fx.cleanup(); rmSync(store, { recursive: true }); }
});

// --- Layer-2 policy shims: the session_start PATH prepend (ticket #41, spec §4-L2) ----------

test("orchestrator session_start prepends the installed policy shims to PATH (idempotent; absent dir ⇒ no-op)", () => {
	const fx = makeFixture("{}");
	const saved = process.env.PATH;
	const savedChild = process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD;
	const savedHome = process.env.MULTIPI_HOME; // liveness must not write a sidecar into the real home
	process.env.MULTIPI_HOME = path.join(fx.dir, "home");
	const shims = path.join(fx.repo, "scripts", "policy-shims");
	mkdirSync(shims, { recursive: true });
	try {
		const { pi, hooks } = fakePi();
		withCwd(fx.repo, () => devloopExtension(pi));
		const starts = hooks.filter((h) => h.name === "session_start");
		const ctx = { cwd: fx.repo, hasUI: false, mode: "rpc" };
		for (const h of starts) h.fn({}, ctx as never);
		assert.ok((process.env.PATH ?? "").startsWith(shims + path.delimiter), `PATH must lead with the shims dir, got: ${process.env.PATH}`);
		const count = () => (process.env.PATH ?? "").split(path.delimiter).filter((e) => e === shims).length;
		const n = count();
		assert.equal(n, 1, "prepended exactly once");
		for (const h of starts) h.fn({}, ctx as never);
		assert.equal(count(), 1, "a restarted session never prepends twice");
	} finally {
		process.env.PATH = saved;
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		fx.cleanup();
	}
});

test("session_start shim PATH idempotency is CANONICAL (round-13 should-fix): an aliased or relative spelling of the shims dir on PATH is not double-prepended", () => {
	const fx = makeFixture("{}");
	const saved = process.env.PATH;
	const savedChild = process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD;
	const savedHome = process.env.MULTIPI_HOME;
	process.env.MULTIPI_HOME = path.join(fx.dir, "home");
	const shims = path.join(fx.repo, "scripts", "policy-shims");
	mkdirSync(shims, { recursive: true });
	const real = realpathSync(shims);
	// A symlink ALIAS of the shims dir: the surface spelling a session of the
	// symlinked main worktree builds differs from the physical entry an earlier
	// session already prepended — exact-string compare misses it.
	const alias = path.join(fx.dir, "shims-alias");
	symlinkSync(shims, alias);
	const canon = (p: string): string => { try { return realpathSync(path.resolve(p)); } catch { return path.resolve(p); } };
	// Count shims-dir entries resolving AGAINST fx.repo: that is the root the hook's
	// own resolution uses while the session cwd is fx.repo (see fire below).
	const countRepoCanon = (): number => (process.env.PATH ?? "").split(path.delimiter).filter(
		(e) => e && canon(path.isAbsolute(e) ? e : path.join(fx.repo, e)) === real,
	).length;
	const fire = (): void => {
		const { pi, hooks } = fakePi();
		// Round-14 test-validity fix: fire the session_start hooks INSIDE withCwd — the
		// production shape. The hook resolves PATH entries against process.cwd(), so
		// firing after withCwd restored the runner's cwd made the relative entry
		// unrecognisable while the same wrong cwd kept the count from seeing the
		// double-prepend: the old case 2 pinned nothing.
		withCwd(fx.repo, () => {
			devloopExtension(pi);
			const ctx = { cwd: fx.repo, hasUI: false, mode: "rpc" } as never;
			for (const h of hooks.filter((x) => x.name === "session_start")) h.fn({}, ctx);
		});
	};
	try {
		// Case 1: a symlink alias of the shims dir already leads PATH (surface A armed it;
		// this session of surface B must recognise it, not prepend a second entry).
		process.env.PATH = `${alias}:${saved}`;
		fire();
		assert.equal(countRepoCanon(), 1, `the aliased entry must count as the shims dir, got: ${process.env.PATH}`);
		assert.equal(process.env.PATH, `${alias}:${saved}`, "the alias was recognised — PATH untouched, nothing prepended");
		// Case 2: a cwd-relative spelling of the shims dir is the same dir too.
		process.env.PATH = `scripts/policy-shims:${saved}`;
		fire();
		assert.equal(countRepoCanon(), 1, `the relative entry must count as the shims dir, got: ${process.env.PATH}`);
		assert.equal(process.env.PATH, `scripts/policy-shims:${saved}`, "the relative entry was recognised — PATH untouched, nothing prepended");
	} finally {
		process.env.PATH = saved;
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		fx.cleanup();
		rmSync(alias, { force: true });
	}
});

test("session_start with no installed shims leaves PATH untouched (the loop is not armed there)", () => {
	const fx = makeFixture("{}");
	const saved = process.env.PATH;
	const savedChild = process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD;
	const savedHome = process.env.MULTIPI_HOME;
	process.env.MULTIPI_HOME = path.join(fx.dir, "home");
	try {
		const { pi, hooks } = fakePi();
		withCwd(fx.repo, () => devloopExtension(pi));
		for (const h of hooks.filter((x) => x.name === "session_start")) h.fn({}, { cwd: fx.repo, hasUI: false, mode: "rpc" } as never);
		assert.equal(process.env.PATH, saved, "no shims dir ⇒ PATH unchanged");
	} finally {
		process.env.PATH = saved;
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		fx.cleanup();
	}
});

test("a child session never registers the shim PATH (inheritance comes from spawnPi's env spread)", () => {
	const fx = makeFixture("{}");
	const saved = process.env.PATH;
	const shims = path.join(fx.repo, "scripts", "policy-shims");
	mkdirSync(shims, { recursive: true });
	try {
		const { hooks } = loadChild("implementer", fx.repo);
		assert.equal(hooks.filter((h) => h.name === "session_start").length, 0, "a child registers no session_start at all");
		assert.equal(process.env.PATH, saved);
	} finally {
		process.env.PATH = saved;
		fx.cleanup();
	}
});

// --- provider tool-name grammar probe: the session_start seat (ticket #107) -------
// The seat warns ONCE, at session_start, when the ACTIVE provider is grammar-strict
// (OpenAI-completions shape) and a registered control-plane tool name would be
// rejected — the 400-coming-at-dispatch seen BEFORE dispatch. Permissive and UNKNOWN
// providers stay silent (there the failure is hypothetical; doctor carries the static,
// provider-agnostic half). The deliberately-broken names ride the documented
// MULTIPI_PROBE_TOOL_NAMES seam (empty = unset) — no real rename is ever shipped to
// test this.

function withProviderProbeEnv(provider: string | undefined, names: string | undefined, fn: () => void): void {
	const savedProvider = process.env.MULTIPI_PROVIDER;
	const savedNames = process.env.MULTIPI_PROBE_TOOL_NAMES;
	// pi's shell-tool session env is not under test control; an inherited PI_PROVIDER
	// would mask the "unknown provider" cases, so park it for the duration.
	const savedPiProvider = process.env.PI_PROVIDER;
	if (provider === undefined) delete process.env.MULTIPI_PROVIDER;
	else process.env.MULTIPI_PROVIDER = provider;
	if (names === undefined) delete process.env.MULTIPI_PROBE_TOOL_NAMES;
	else process.env.MULTIPI_PROBE_TOOL_NAMES = names;
	delete process.env.PI_PROVIDER;
	try {
		fn();
	} finally {
		if (savedProvider === undefined) delete process.env.MULTIPI_PROVIDER;
		else process.env.MULTIPI_PROVIDER = savedProvider;
		if (savedNames === undefined) delete process.env.MULTIPI_PROBE_TOOL_NAMES;
		else process.env.MULTIPI_PROBE_TOOL_NAMES = savedNames;
		if (savedPiProvider === undefined) delete process.env.PI_PROVIDER;
		else process.env.PI_PROVIDER = savedPiProvider;
	}
}

/** Fire every session_start seat in the fixture repo (production shape) and return the
 * console.error lines that look like a probe warning (other seats' noise, should any
 * appear, is filtered out — the pin is on the probe's own line, not on silence of all).
 * `ctx` carries EXTRA fields for the session context (e.g. the session's configured
 * `model`) merged over the production-shape defaults.
 */
function probeWarnings(fx: ReturnType<typeof makeFixture>, ctx?: Record<string, unknown>): string[] {
	const { pi, hooks } = fakePi();
	const lines: string[] = [];
	const orig = console.error;
	console.error = (...args: unknown[]) => {
		lines.push(args.join(" "));
	};
	try {
		withCwd(fx.repo, () => {
			devloopExtension(pi);
			for (const h of hooks.filter((x) => x.name === "session_start")) h.fn({}, { cwd: fx.repo, hasUI: false, mode: "rpc", ...ctx } as never);
		});
	} finally {
		console.error = orig;
	}
	return lines.filter((l) => l.startsWith("devloop: provider"));
}

test("session_start probe: a strict provider plus a grammar-breaking name warns exactly one line naming provider, name and grammar", () => {
	const fx = makeFixture("{}");
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD;
	process.env.MULTIPI_HOME = path.join(fx.dir, "home");
	try {
		withProviderProbeEnv("openai", "devloop_dispatch:devloop.bad", () => {
			const lines = probeWarnings(fx);
			assert.equal(lines.length, 1, `exactly one probe warning, got: ${JSON.stringify(lines)}`);
			assert.match(lines[0], /openai/, "the warning names the active provider");
			assert.match(lines[0], /devloop\.bad/, "the warning names the offending tool name");
			assert.match(lines[0], /^devloop: provider "openai" /, "one-line warning on the console.error surface (provider JSON-encoded so a hostile seam value cannot smuggle a newline in)");
			assert.ok(lines[0].includes("grammar"), "the warning cites the grammar");
			assert.ok(lines[0].includes("devloop_dispatch") === false, "a passing name is not accused");
		});
	} finally {
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		fx.cleanup();
	}
});

test("session_start probe: a strict provider with ALL names passing stays silent", () => {
	const fx = makeFixture("{}");
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD;
	process.env.MULTIPI_HOME = path.join(fx.dir, "home");
	try {
		withProviderProbeEnv("kimi", undefined, () => {
			assert.deepEqual(probeWarnings(fx), [], "no warning: the registered names pass");
		});
	} finally {
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		fx.cleanup();
	}
});

test("session_start probe: a PERMISSIVE provider stays silent even with a bad name (and so does the unknown provider)", () => {
	const fx = makeFixture("{}");
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD;
	process.env.MULTIPI_HOME = path.join(fx.dir, "home");
	try {
		withProviderProbeEnv("anthropic", "devloop.bad", () => {
			assert.deepEqual(probeWarnings(fx), [], "permissive provider: the seat is silent by design");
		});
		withProviderProbeEnv(undefined, "devloop.bad", () => {
			assert.deepEqual(probeWarnings(fx), [], "unknown provider: silence (doctor carries the provider-agnostic check)");
		});
	} finally {
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		fx.cleanup();
	}
});

test("session_start probe: a strict CTX.MODEL provider plus a grammar-breaking name warns with NO env seams set (review round 1: the extension's own env never carries PI_PROVIDER — the session's configured model is the primary ambient source)", () => {
	const fx = makeFixture("{}");
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD;
	process.env.MULTIPI_HOME = path.join(fx.dir, "home");
	try {
		withProviderProbeEnv(undefined, "devloop.bad", () => {
			const lines = probeWarnings(fx, { model: { provider: "openai" } });
			assert.equal(lines.length, 1, `exactly one probe warning, got: ${JSON.stringify(lines)}`);
			assert.match(lines[0], /openai/, "the warning names the session's configured provider");
			assert.match(lines[0], /devloop\.bad/, "the warning names the offending tool name");
		});
	} finally {
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		fx.cleanup();
	}
});

test("session_start probe: a PERMISSIVE ctx.model provider stays silent even with a bad name (ctx.model resolution, no env seams set)", () => {
	const fx = makeFixture("{}");
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD;
	process.env.MULTIPI_HOME = path.join(fx.dir, "home");
	try {
		withProviderProbeEnv(undefined, "devloop.bad", () => {
			assert.deepEqual(probeWarnings(fx, { model: { provider: "anthropic" } }), [], "permissive ctx.model provider: the seat is silent by design");
		});
	} finally {
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		fx.cleanup();
	}
});

test("a child session never registers the grammar-probe seat (the probe is the orchestrator's, like the other seats)", () => {
	const fx = makeFixture("{}");
	try {
		const { hooks } = loadChild("implementer", fx.repo);
		assert.equal(hooks.filter((h) => h.name === "session_start").length, 0, "a child registers no session_start at all");
	} finally {
		fx.cleanup();
	}
});

// --- Orchestrator liveness (spec 2026-11-15 §1): the sidecar is kept from events ---

test("orchestrator liveness: session_start seeds the sidecar, tool_execution_* drives tool/seq/state, shutdown writes ended", async () => {
	const fx = makeFixture(BASE_CONFIG);
	const home = path.join(fx.dir, "home");
	const stDir = path.join(home, "proj"); // resolveState: MULTIPI_HOME/<repo basename>
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	const savedRole = process.env.MULTIPI_CHILD_ROLE;
	process.env.MULTIPI_HOME = home;
	delete process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD_ROLE;
	try {
		await withCwd(fx.repo, async () => {
			const { hooks } = fakePiLoadOrchestrator();
			const ctx = { cwd: fx.repo, hasUI: false, mode: "rpc", sessionManager: { getSessionId: () => "sess-live" } } as never;
			const fire = (name: string, event: unknown) =>
				Promise.all(hooks.filter((h) => h.name === name).map((h) => h.fn(event, ctx)));

			await fire("session_start", { reason: "startup" });
			let s = loadState(stDir);
			assert.ok(s, "the sidecar exists after session_start");
			assert.equal(s!.state, "active");
			assert.equal(s!.pid, process.pid, "the in-process pid is the sidecar's pid");
			assert.equal(s!.sessionId, "sess-live");
			assert.equal(s!.tool, null);

			await fire("tool_execution_start", { toolCallId: "c1", toolName: "devloop_gate", args: {} });
			s = loadState(stDir);
			assert.equal(s!.tool?.name, "devloop_gate");
			assert.equal(s!.tool?.seq, 1, "the first tool call starts the sequence at 1");
			assert.equal(s!.state, "active");

			await fire("tool_execution_start", { toolCallId: "c2", toolName: "devloop_status", args: {} });
			assert.equal(loadState(stDir)!.tool?.seq, 2, "seq increments on every start");

			const evBefore = loadState(stDir)!.lastEventAt;
			await fire("message_update", {});
			const evAfter = loadState(stDir)!.lastEventAt;
			assert.ok(evAfter >= evBefore, "high-frequency events tick lastEventAt");

			await fire("tool_execution_end", { toolCallId: "c2", toolName: "devloop_status" });
			s = loadState(stDir);
			assert.equal(s!.tool, null, "the tool is cleared on end");
			assert.equal(s!.state, "idle", "back to idle with no tool in flight");

			await fire("session_shutdown", { reason: "quit" });
			assert.equal(loadState(stDir)!.state, "ended", "shutdown writes state:ended");
		});
	} finally {
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		if (savedRole === undefined) delete process.env.MULTIPI_CHILD_ROLE;
		else process.env.MULTIPI_CHILD_ROLE = savedRole;
		fx.cleanup();
	}
});

test("orchestrator liveness (#153): the sessions registry is kept in sync — start registers, a newer session supersedes, shutdown removes", async () => {
	const fx = makeFixture(BASE_CONFIG);
	const home = path.join(fx.dir, "home");
	const stDir = path.join(home, "proj");
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	const savedRole = process.env.MULTIPI_CHILD_ROLE;
	process.env.MULTIPI_HOME = home;
	delete process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD_ROLE;
	try {
		await withCwd(fx.repo, async () => {
			const { hooks } = fakePiLoadOrchestrator();
			const ctxOf = (id: string) =>
				({ cwd: fx.repo, hasUI: false, mode: "rpc", sessionManager: { getSessionId: () => id } }) as never;
			const fire = (name: string, event: unknown, ctx: never) =>
				Promise.all(hooks.filter((h) => h.name === name).map((h) => h.fn(event, ctx)));

			const ctxA = ctxOf("sess-reg-a");
			await fire("session_start", { reason: "startup" }, ctxA);
			let reg = loadSessions(stDir);
			assert.ok(reg, "session_start writes the sessions registry");
			assert.deepEqual(Object.keys(reg!), ["sess-reg-a"], "exactly the new session is registered");
			assert.equal(reg!["sess-reg-a"].pid, process.pid, "the registry carries the in-process pid (the watchdog's target)");
			assert.equal(typeof reg!["sess-reg-a"].startedAt, "number");
			assert.ok(reg!["sess-reg-a"].startedAt > 0, "startedAt is an epoch-ms timestamp");
			assert.equal(loadState(stDir)!.state, "active", "the sidecar seeding is untouched by the registry work");

			// A LATER session in the same repo: the watchdog must target it, not the
			// launcher — so the superseded entry is dropped at the new start.
			const ctxB = ctxOf("sess-reg-b");
			await fire("session_start", { reason: "startup" }, ctxB);
			reg = loadSessions(stDir);
			assert.deepEqual(Object.keys(reg!).sort(), ["sess-reg-b"], "a new session_start drops the superseded session's entry");
			assert.equal(reg!["sess-reg-b"].pid, process.pid);

			await fire("session_shutdown", { reason: "quit" }, ctxB);
			assert.deepEqual(loadSessions(stDir)!, {}, "shutdown removes its entry (an empty registry stays valid)");
			assert.equal(loadState(stDir)!.state, "ended", "the sidecar tombstone is untouched by the registry work");
		});
	} finally {
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		if (savedRole === undefined) delete process.env.MULTIPI_CHILD_ROLE;
		else process.env.MULTIPI_CHILD_ROLE = savedRole;
		fx.cleanup();
	}
});

test("orchestrator liveness: shutdown makes the sidecar TERMINAL — the trailing tool event (pi's shutdown-mid-tool) never rewrites the ended tombstone", async () => {
	const fx = makeFixture(BASE_CONFIG);
	const home = path.join(fx.dir, "home");
	const stDir = path.join(home, "proj");
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	const savedRole = process.env.MULTIPI_CHILD_ROLE;
	process.env.MULTIPI_HOME = home;
	delete process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD_ROLE;
	try {
		await withCwd(fx.repo, async () => {
			const { hooks } = fakePiLoadOrchestrator();
			const ctx = { cwd: fx.repo, hasUI: false, mode: "rpc", sessionManager: { getSessionId: () => "sess-term" } } as never;
			const fire = (name: string, event: unknown) =>
				Promise.all(hooks.filter((h) => h.name === name).map((h) => h.fn(event, ctx)));

			// The exact incident this ticket exists for: shutdown WHILE a tool is in flight.
			await fire("session_start", { reason: "startup" });
			await fire("tool_execution_start", { toolCallId: "c1", toolName: "devloop_gate", args: {} });
			assert.equal(loadState(stDir)!.state, "active");
			await fire("session_shutdown", { reason: "quit" });
			assert.equal(loadState(stDir)!.state, "ended", "shutdown writes the tombstone");
			// pi's docs guarantee the trailing tool_execution_end is delivered AFTER the shutdown.
			// The tombstone (in-flight tool snapshot included) must not be TOUCHED by any
			// later event — byte-identical is the sharpest pin.
			const tombstone = readFileSync(sidecarPath(stDir), "utf8");
			await fire("tool_execution_end", { toolCallId: "c1", toolName: "devloop_gate" });
			assert.equal(loadState(stDir)!.state, "ended", "the trailing end does NOT rewrite the tombstone to idle");
			// A late start and a late message tick are dead too.
			await fire("tool_execution_start", { toolCallId: "c2", toolName: "devloop_status", args: {} });
			await fire("message_update", {});
			assert.equal(readFileSync(sidecarPath(stDir), "utf8"), tombstone, "late events never rewrite a shut-down doc");
			assert.equal(loadState(stDir)!.state, "ended");
		});
	} finally {
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		if (savedRole === undefined) delete process.env.MULTIPI_CHILD_ROLE;
		else process.env.MULTIPI_CHILD_ROLE = savedRole;
		fx.cleanup();
	}
});

test("orchestrator liveness: two same-millisecond message_update ticks cause at most ONE sidecar write (throttle pinned on count/content, not mtime)", async () => {
	const fx = makeFixture(BASE_CONFIG);
	const home = path.join(fx.dir, "home");
	const stDir = path.join(home, "proj");
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	const savedRole = process.env.MULTIPI_CHILD_ROLE;
	process.env.MULTIPI_HOME = home;
	delete process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD_ROLE;
	const realNow = Date.now;
	try {
		await withCwd(fx.repo, async () => {
			const { hooks } = fakePiLoadOrchestrator();
			const ctx = { cwd: fx.repo, hasUI: false, mode: "rpc", sessionManager: { getSessionId: () => "sess-thr" } } as never;
			const fire = (name: string, event: unknown) =>
				Promise.all(hooks.filter((h) => h.name === name).map((h) => h.fn(event, ctx)));

			// Frozen clock, two windows: session_start lands 2 s before the tick pair (the
			// throttle window is already elapsed by the first tick), and both ticks then
			// land in the SAME millisecond — the worst case for mtime-based assertions,
			// which is exactly why we pin on the write COUNT and the resulting content.
			const frozen = realNow() + 60_000;
			Date.now = () => frozen - 2_000;
			await fire("session_start", { reason: "startup" });
			testSeams.livenessWriteAttempts = 0;

			Date.now = () => frozen;
			await fire("message_update", {});
			await fire("message_update", {});
			assert.ok(testSeams.livenessWriteAttempts <= 1, `at most one sidecar write in the window, got ${testSeams.livenessWriteAttempts}`);
			assert.equal(testSeams.livenessWriteAttempts, 1, "the first tick wrote, the same-millisecond twin was dropped");
			assert.equal(loadState(stDir)!.lastEventAt, frozen, "the surviving write carried the tick (in-memory update persisted once)");

			// Once the window has elapsed, the next tick writes again — the throttle
			// drops duplicates, not events.
			Date.now = () => frozen + 2_000;
			await fire("message_update", {});
			assert.equal(testSeams.livenessWriteAttempts, 2, "the next window's tick writes");
			assert.equal(loadState(stDir)!.lastEventAt, frozen + 2_000, "and its content carries the newer tick");
			Date.now = realNow;
			// Housekeeping: end this session so its 15 s tick cannot outlive the test.
			await fire("session_shutdown", { reason: "quit" });
		});
	} finally {
		Date.now = realNow;
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		if (savedRole === undefined) delete process.env.MULTIPI_CHILD_ROLE;
		else process.env.MULTIPI_CHILD_ROLE = savedRole;
		fx.cleanup();
	}
});

test("orchestrator liveness: an externally raised lastWakeSeq is never regressed by a persist (the watchdog's watermark)", async () => {
	const fx = makeFixture(BASE_CONFIG);
	const home = path.join(fx.dir, "home");
	const stDir = path.join(home, "proj");
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	const savedRole = process.env.MULTIPI_CHILD_ROLE;
	process.env.MULTIPI_HOME = home;
	delete process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD_ROLE;
	try {
		await withCwd(fx.repo, async () => {
			const { hooks } = fakePiLoadOrchestrator();
			const ctx = { cwd: fx.repo, hasUI: false, mode: "rpc", sessionManager: { getSessionId: () => "sess-wm" } } as never;
			const fire = (name: string, event: unknown) =>
				Promise.all(hooks.filter((h) => h.name === name).map((h) => h.fn(event, ctx)));

			await fire("session_start", { reason: "startup" });
			// The watchdog raised the watermark between two tool calls (it writes the sidecar too).
			writeState(stDir, { ...loadState(stDir)!, lastWakeSeq: 3 });
			await fire("tool_execution_start", { toolCallId: "c9", toolName: "devloop_gate", args: {} });
			assert.equal(loadState(stDir)!.lastWakeSeq, 3, "the persist adopted the higher watermark instead of regressing it");
		});
	} finally {
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		if (savedRole === undefined) delete process.env.MULTIPI_CHILD_ROLE;
		else process.env.MULTIPI_CHILD_ROLE = savedRole;
		fx.cleanup();
	}
});

// --- the wake-inbox consumption seat (ticket #163 review round 1): the seat wiring itself ----
// The module pins (tests/unit/wakeinbox.test.ts) test the core with injected senders; these
// pins drive the REAL seat in index.ts — planted intent, session_start, fake pi — because
// the seat is where the mid-turn send contract lives: pi REJECTS sendUserMessage while the
// agent is streaming unless a delivery mode is declared, and the runtime binding swallows
// that rejection (emitError) — consumed-marking an undelivered intent would recreate the
// exact false-positive delivery class this ticket exists to kill.

/** One pending stall intent planted in the fixture's wake inbox (writer's on-disk shape). */
const SEAT_INTENT_SEQ = "1";
const SEAT_INTENT_NAME = `${SEAT_INTENT_SEQ}.stall.json`;
const SEAT_INTENT_MESSAGE = "ZERO-PROGRESS STALL — the loop is spinning";

function plantSeatIntent(stDir: string): void {
	const inbox = path.join(stDir, "wake-inbox");
	mkdirSync(inbox, { recursive: true });
	writeFileSync(
		path.join(inbox, SEAT_INTENT_NAME),
		JSON.stringify({ seq: SEAT_INTENT_SEQ, kind: "stall", message: SEAT_INTENT_MESSAGE, createAt: 1_000, daemonStamp: "feedface" }),
	);
}

/**
 * Load the orchestrator extension in a fixture repo, plant one intent, fire a real
 * session_start (rpc — no daemon spawn) and let the detached drain settle. Hands the
 * caller the state dir and a hook-firing closure; closes the session afterwards.
 */
async function withWakeSeat(
	sender: ((content: string, options?: { deliverAs?: "steer" | "followUp" }) => void) | undefined,
	fn: (stDir: string) => Promise<void>,
): Promise<void> {
	const fx = makeFixture(BASE_CONFIG);
	const home = path.join(fx.dir, "home");
	const stDir = path.join(home, "proj"); // resolveState: MULTIPI_HOME/<repo basename>
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	const savedRole = process.env.MULTIPI_CHILD_ROLE;
	process.env.MULTIPI_HOME = home;
	delete process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD_ROLE;
	try {
		await withCwd(fx.repo, async () => {
			const { pi, hooks } = fakePi(sender);
			devloopExtension(pi);
			plantSeatIntent(stDir);
			const ctx = { cwd: fx.repo, hasUI: false, mode: "rpc", sessionManager: { getSessionId: () => "sess-wake-seat" } } as never;
			const fire = (name: string, event: unknown) =>
				Promise.all(hooks.filter((h) => h.name === name).map((h) => h.fn(event, ctx)));
			await fire("session_start", { reason: "startup" });
			// The drain is detached (`void drainWakeInbox(...)`): give it a macrotask to settle.
			await new Promise((resolve) => setTimeout(resolve, 10));
			await fn(stDir);
			await fire("session_shutdown", { reason: "quit" });
		});
	} finally {
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		if (savedRole === undefined) delete process.env.MULTIPI_CHILD_ROLE;
		else process.env.MULTIPI_CHILD_ROLE = savedRole;
		fx.cleanup();
	}
}

test("wake-inbox seat: session_start delivers a planted intent through sendUserMessage with deliverAs:'steer' and moves it to consumed/ (MUST FIX 1: a mid-stream send without a delivery mode is REJECTED and the rejection swallowed — the intent would be consumed but never delivered)", async () => {
	const sent: Array<{ content: string; options?: { deliverAs?: string } }> = [];
	await withWakeSeat((content, options) => {
		sent.push({ content, options });
	}, async (stDir) => {
		assert.deepEqual(sent.map((s) => s.content), [SEAT_INTENT_MESSAGE], "the intent's message reaches pi.sendUserMessage");
		assert.equal(
			sent[0]?.options?.deliverAs,
			"steer",
			"the send must declare deliverAs:'steer': pi rejects a streaming send with no delivery mode, and the binding folds that rejection into an extension error the seat cannot see",
		);
		assert.ok(!existsSync(path.join(stDir, "wake-inbox", SEAT_INTENT_NAME)), "the delivered intent left the pending dir");
		assert.ok(
			existsSync(path.join(stDir, "wake-inbox", "consumed", SEAT_INTENT_NAME)),
			"consumed = delivered: the artifact stays inspectable under consumed/",
		);
	});
});

test("wake-inbox seat: a rejected sendUserMessage leaves the intent PENDING (never consumed-as-lost; the next tick retries)", async () => {
	let attempts = 0;
	await withWakeSeat(() => {
		attempts += 1;
		throw new Error("session busy");
	}, async (stDir) => {
		assert.equal(attempts, 1, "the seat attempted the send exactly once for the one intent");
		assert.ok(
			existsSync(path.join(stDir, "wake-inbox", SEAT_INTENT_NAME)),
			"a rejected send leaves the intent pending — consumed-marking on a swallowed rejection is the lost-wake bug",
		);
		assert.ok(
			!existsSync(path.join(stDir, "wake-inbox", "consumed", SEAT_INTENT_NAME)),
			"nothing lands in consumed/ on a rejection",
		);
	});
});

// --- watchdog auto-start: the TUI-only gate (#65 round-4 review item 4) ------------
// The gate has no observable effect short of a real daemon, so the pin records the
// resolved script on every spawn attempt (the explicit testSeams in index.ts) and
// asserts the BRANCH: a tui session spawns, an rpc session never does (headless
// sessions have no TTY to wake — spec 2026-11-15 §4).

test("watchdog auto-start is TUI-only: a tui session_start spawns, an rpc session_start never does", async () => {
	const fx = makeFixture(BASE_CONFIG);
	const home = path.join(fx.dir, "home");
	const savedHome = process.env.MULTIPI_HOME;
	const savedChild = process.env.MULTIPI_CHILD;
	const savedRole = process.env.MULTIPI_CHILD_ROLE;
	process.env.MULTIPI_HOME = home;
	delete process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD_ROLE;
	// The vendored copy wins resolution (resolveWatchScript): make it a no-op stub so the
	// tui spawn is harmless — and the recorded target proves the vendored copy was picked.
	const stub = path.join(fx.repo, "scripts", "multipi-watch.sh");
	mkdirSync(path.dirname(stub), { recursive: true });
	writeFileSync(stub, "#!/usr/bin/env bash\nexit 0\n");
	try {
		await withCwd(fx.repo, async () => {
			testSeams.watchSpawns.length = 0;
			// One registration for the whole session — the liveness handler's closure state
			// (and hence the shutdown's ended-tombstone persist) belongs to the instance
			// that saw the session_start.
			const { hooks } = fakePiLoadOrchestrator();
			const fireHook = (name: string, mode: string, event: unknown = {}): Promise<unknown> => {
				const ctx = { cwd: fx.repo, hasUI: mode === "tui", mode, sessionManager: { getSessionId: () => "sess-watchgate" } } as never;
				return Promise.all(hooks.filter((h) => h.name === name).map((h) => h.fn(event, ctx)));
			};
			await fireHook("session_start", "tui");
			assert.deepEqual(testSeams.watchSpawns, [stub], "the tui session spawned exactly the vendored watch script");
			await fireHook("session_start", "rpc");
			assert.deepEqual(testSeams.watchSpawns, [stub], "the rpc session added NO spawn (headless: no TTY to wake)");
			// Housekeeping parity with the adjacent liveness tests: CLOSE the session — the
			// started sidecar becomes the terminal ended tombstone, and the shutdown's
			// persist lands BEFORE the fixture cleanup (a late persist into a cleaned
			// fixture was this test's only leak, #76 item 5).
			await fireHook("session_shutdown", "rpc", { reason: "quit" });
			assert.equal(loadState(path.join(home, "proj"))!.state, "ended", "the closing shutdown ends the sidecar");
		});
	} finally {
		if (savedHome === undefined) delete process.env.MULTIPI_HOME;
		else process.env.MULTIPI_HOME = savedHome;
		if (savedChild === undefined) delete process.env.MULTIPI_CHILD;
		else process.env.MULTIPI_CHILD = savedChild;
		if (savedRole === undefined) delete process.env.MULTIPI_CHILD_ROLE;
		else process.env.MULTIPI_CHILD_ROLE = savedRole;
		fx.cleanup();
	}
});

test("session folders (spec 2026-12-10): session_start records the resolved notes and reports folders in the sidecar; an unresolved variable records none", async () => {
	const fx = makeFixture(BASE_CONFIG);
	const home = path.join(fx.dir, "home");
	const stDir = path.join(home, "proj");
	const saved = { home: process.env.MULTIPI_HOME, child: process.env.MULTIPI_CHILD, role: process.env.MULTIPI_CHILD_ROLE };
	process.env.MULTIPI_HOME = home;
	delete process.env.MULTIPI_CHILD;
	delete process.env.MULTIPI_CHILD_ROLE;
	const errors: string[] = [];
	const savedError = console.error;
	console.error = (...a: unknown[]) => { errors.push(a.join(" ")); };
	try {
		writeFileSync(fx.config, JSON.stringify({ ...JSON.parse(BASE_CONFIG), vars: { sandbox: { file: "ACTIVE_MODEL" } }, notes_dir: `${fx.dir}/out/notes/{{sandbox}}`, reports_dir: `${fx.dir}/out/reports/{{sandbox}}` }));
		writeFileSync(path.join(fx.repo, "ACTIVE_MODEL"), "alpha\n");
		await withCwd(fx.repo, async () => {
			const { hooks } = fakePiLoadOrchestrator();
			const ctx = { cwd: fx.repo, hasUI: false, mode: "rpc", sessionManager: { getSessionId: () => "sess-a" } } as never;
			const fire = (name: string, event: unknown) => Promise.all(hooks.filter((h) => h.name === name).map((h) => h.fn(event, ctx)));
			await fire("session_start", { reason: "startup" });
			assert.deepEqual(loadState(stDir)!.paths, { notes: path.join(fx.dir, "out", "notes", "alpha"), reports: path.join(fx.dir, "out", "reports", "alpha"), vars: { sandbox: "alpha" } });
			// the value changes: the record keeps the session value (tool events rewrite the sidecar)
			writeFileSync(path.join(fx.repo, "ACTIVE_MODEL"), "beta\n");
			await fire("tool_execution_start", { toolName: "bash" });
			assert.equal(loadState(stDir)!.paths!.notes, path.join(fx.dir, "out", "notes", "alpha"));
			await fire("session_shutdown", {});
			// a NEW session takes the new value
			await fire("session_start", { reason: "startup" });
			assert.deepEqual(loadState(stDir)!.paths!.vars, { sandbox: "beta" });
			await fire("session_shutdown", {});
			// an unset variable: no record, and the error names the key and the variable
			writeFileSync(path.join(fx.repo, "ACTIVE_MODEL"), "not a segment/x\n");
			await fire("session_start", { reason: "startup" });
			assert.equal(loadState(stDir)!.paths, undefined);
			assert.ok(errors.some((e) => /the session cannot start — notes_dir: the variable \{\{sandbox\}\} has no value/.test(e)), errors.join("\n"));
			await fire("session_shutdown", {});
		});
	} finally {
		console.error = savedError;
		if (saved.home === undefined) delete process.env.MULTIPI_HOME; else process.env.MULTIPI_HOME = saved.home;
		if (saved.child !== undefined) process.env.MULTIPI_CHILD = saved.child;
		if (saved.role !== undefined) process.env.MULTIPI_CHILD_ROLE = saved.role;
		fx.cleanup();
	}
});
