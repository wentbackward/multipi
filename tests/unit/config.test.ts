import assert from "node:assert/strict";
import test from "node:test";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { mkdtempSync, readFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { tmpdir } from "node:os";
import { loadConfig, parseRolesBlock, resolveState, scenariosOn, resolvePaths, repoSlugFromRemote, DEFAULT_NUDGE_INTERVAL_MS } from "../../extension/src/config.ts";
import { COMPACTION_HARD_RESERVE } from "../../extension/src/compaction.ts";
import { makeFixture, BASE_CONFIG } from "../fixtures.ts";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");

test("loadConfig reads the repo config with defaults filled", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		const cfg = loadConfig(fx.repo);
		assert.ok(cfg);
		assert.equal(cfg.baseBranch, "main");
		assert.equal(cfg.remote, "origin");
		assert.equal(cfg.fastCheck, "test -f README.md");
		assert.equal(cfg.checks.length, 1);
		assert.equal(cfg.heavy.slots, 2);
		assert.equal(cfg.stopGate.maxBlocks, 5);
		assert.equal(cfg.merge.method, "squash");
	} finally { fx.cleanup(); }
});

test("loadConfig returns null outside a git repo", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "np-"));
	assert.equal(loadConfig(dir), null);
});

test("loadConfig returns null for invalid JSON", () => {
	const fx = makeFixture("{nope");
	try {
		assert.equal(loadConfig(fx.repo), null);
	} finally { fx.cleanup(); }
});

test("loadConfig applies defaults for an empty config", () => {
	const fx = makeFixture("{}");
	try {
		const cfg = loadConfig(fx.repo);
		assert.ok(cfg);
		assert.equal(cfg.baseBranch, "main");
		assert.equal(cfg.remote, "origin");
		assert.equal(cfg.heavy.slots, 2);
		assert.equal(cfg.heavy.portBase, 8600);
		assert.equal(cfg.heavy.portStep, 10);
		assert.equal(cfg.stopGate.maxBlocks, 5);
		assert.equal(cfg.checks.length, 0);
		assert.equal(cfg.childSilenceMinutes, 30, "watchdog default");
	} finally { fx.cleanup(); }
});

test("implementers.max sets the implementer capacity independently of heavy.slots", () => {
	// Regression guard (#287): the implementer capacity must not stay welded to heavy.slots.
	const fx = makeFixture('{"heavy": {"slots": 2}, "implementers": {"max": 3}}');
	try {
		const cfg = loadConfig(fx.repo);
		assert.ok(cfg);
		assert.equal(cfg.implementers.max, 3);
		assert.equal(cfg.heavy.slots, 2, "heavy.slots stays the machine-wide heavy-job limit");
	} finally { fx.cleanup(); }
});

test("implementers.max falls back to heavy.slots when unset or invalid", () => {
	// Regression guard (#287): an existing config (the key unset) behaves identically;
	// a present-but-invalid value is heard as rejected (a warning) and falls back too.
	const unset = makeFixture('{"heavy": {"slots": 4}}');
	const empty = makeFixture("{}");
	const bad = makeFixture('{"heavy": {"slots": 4}, "implementers": {"max": "three"}}');
	const zero = makeFixture('{"heavy": {"slots": 4}, "implementers": {"max": 0}}');
	const warns: string[] = [];
	const origWarn = console.warn;
	console.warn = (m: unknown) => { warns.push(String(m)); };
	try {
		assert.equal(loadConfig(unset.repo)?.implementers.max, 4, "unset follows heavy.slots");
		assert.equal(loadConfig(empty.repo)?.implementers.max, 2, "an empty config follows the heavy.slots default");
		assert.equal(loadConfig(bad.repo)?.implementers.max, 4, "a non-integer falls back to heavy.slots");
		assert.equal(loadConfig(zero.repo)?.implementers.max, 4, "zero falls back to heavy.slots");
		assert.ok(warns.some((w) => w.includes("implementers.max")), "the rejected values warn");
	} finally {
		console.warn = origWarn;
		unset.cleanup(); empty.cleanup(); bad.cleanup(); zero.cleanup();
	}
});

test("gate.train_max sets the train bound: default 3, an explicit positive integer wins, an invalid value warns and falls back", () => {
	// Regression guard (#286): the fill rule reads gate.train_max; the default is 3 and a
	// malformed value must never become a bogus bound (0 would hold nothing, negative worse).
	const def = makeFixture("{}");
	const explicit = makeFixture('{"gate": {"train_max": 5}}');
	const zero = makeFixture('{"gate": {"train_max": 0}}');
	const str = makeFixture('{"gate": {"train_max": "two"}}');
	const malformed = makeFixture('{"gate": "x"}');
	const warns: string[] = [];
	const origWarn = console.warn;
	console.warn = (m: unknown) => { warns.push(String(m)); };
	try {
		assert.equal(loadConfig(def.repo)?.gate.trainMax, 3, "an absent block defaults to 3");
		assert.equal(loadConfig(explicit.repo)?.gate.trainMax, 5, "an explicit positive integer wins");
		assert.equal(loadConfig(zero.repo)?.gate.trainMax, 3, "zero falls back to the default");
		assert.equal(loadConfig(str.repo)?.gate.trainMax, 3, "a non-integer falls back to the default");
		assert.equal(loadConfig(malformed.repo)?.gate.trainMax, 3, "a malformed block falls back silently");
		assert.ok(warns.some((w) => w.includes("gate.train_max")), "the rejected values warn");
	} finally {
		console.warn = origWarn;
		def.cleanup(); explicit.cleanup(); zero.cleanup(); str.cleanup(); malformed.cleanup();
	}
});

test("stop_gate block: a scalar, string or array stop_gate falls back silently to the defaults — loadConfig never crashes (#472)", () => {
	// Regression guard (#472 review): `"nudge_interval_ms" in sg` threw a TypeError on a
	// non-object stop_gate (an unchecked cast) — loadConfig died for every consumer, the
	// unguarded session_start path included. The malformed-BLOCK discipline (gate.train_max):
	// a non-object block falls back to the defaults, SILENTLY.
	const scalar = makeFixture('{"stop_gate": 5}');
	const str = makeFixture('{"stop_gate": "wide"}');
	const arr = makeFixture('{"stop_gate": ["nudge_interval_ms"]}');
	const warns: string[] = [];
	const origWarn = console.warn;
	console.warn = (m: unknown) => { warns.push(String(m)); };
	try {
		for (const fx of [scalar, str, arr]) {
			const cfg = loadConfig(fx.repo);
			assert.ok(cfg, "a malformed stop_gate block falls back — the config still loads");
			assert.deepEqual(cfg!.stopGate, { requireCleanTree: true, maxBlocks: 5, nudgeIntervalMs: DEFAULT_NUDGE_INTERVAL_MS }, "the stop_gate defaults hold");
		}
		assert.ok(!warns.some((w) => w.includes("stop_gate")), `a malformed BLOCK falls back silently: ${warns.join("; ")}`);
	} finally {
		console.warn = origWarn;
		scalar.cleanup(); str.cleanup(); arr.cleanup();
	}
});

test("block derivation: a scalar heavy, children, implementers, merge or orchestrator block falls back silently to the defaults — loadConfig never crashes (#474)", () => {
	// Regression guard (#474): the in-on-scalar crash class. The `raw.X ?? {}` derivations
	// only caught null/undefined, so a SCALAR implementers block survived as 5 and
	// `"max" in im` threw a TypeError — loadConfig died for every consumer (the #472
	// stop_gate twin). Every top-level block now derives through one object guard; a
	// malformed block falls back to its defaults, SILENTLY. Mirrors the #472 stop_gate leg.
	const im = makeFixture('{"heavy": {"slots": 4}, "implementers": 5}');
	const imArr = makeFixture('{"heavy": {"slots": 4}, "implementers": [3]}');
	const h = makeFixture('{"heavy": 5}');
	const ch = makeFixture('{"children": 5}');
	const mg = makeFixture('{"merge": 5}');
	const oc = makeFixture('{"orchestrator": 5}');
	const warns: string[] = [];
	const origWarn = console.warn;
	console.warn = (m: unknown) => { warns.push(String(m)); };
	try {
		const imCfg = loadConfig(im.repo);
		assert.ok(imCfg, "a scalar implementers block falls back — the config still loads");
		assert.equal(imCfg!.implementers.max, 4, "the scalar block falls back to heavy.slots");
		assert.ok(loadConfig(imArr.repo), "an array implementers block also falls back");
		const hCfg = loadConfig(h.repo);
		assert.ok(hCfg, "a scalar heavy block falls back — the config still loads");
		assert.deepEqual(
			{ slots: hCfg!.heavy.slots, portBase: hCfg!.heavy.portBase, portStep: hCfg!.heavy.portStep, pollSeconds: hCfg!.heavy.pollSeconds },
			{ slots: 2, portBase: 8600, portStep: 10, pollSeconds: 10 },
			"the heavy defaults hold",
		);
		const chCfg = loadConfig(ch.repo);
		assert.ok(chCfg, "a scalar children block falls back — the config still loads");
		assert.equal(chCfg!.children.preamble, undefined, "the children default holds");
		const mgCfg = loadConfig(mg.repo);
		assert.ok(mgCfg, "a scalar merge block falls back — the config still loads");
		assert.deepEqual(mgCfg!.merge, { method: "squash", deleteBranch: true }, "the merge defaults hold");
		const ocCfg = loadConfig(oc.repo);
		assert.ok(ocCfg, "a scalar orchestrator block falls back — the config still loads");
		assert.equal(ocCfg!.orchestrator.toolTimeoutMinutes, 45, "the orchestrator default holds");
		assert.ok(
			!warns.some((w) => /implementers|heavy|children|merge|orchestrator/.test(w)),
			`a malformed BLOCK falls back silently: ${warns.join("; ")}`,
		);
	} finally {
		console.warn = origWarn;
		im.cleanup(); imArr.cleanup(); h.cleanup(); ch.cleanup(); mg.cleanup(); oc.cleanup();
	}
});

test("compaction block: defaults are defer-on and the 32768 reserve; explicit values win (#408)", () => {
	// Regression guard (#408): the #405 timing becomes an operator choice; an
	// absent block must behave EXACTLY like the hardcoded #405 behaviour.
	const def = makeFixture("{}");
	const explicit = makeFixture('{"compaction": {"defer_mid_wave": false, "hard_reserve": 8192}}');
	try {
		assert.deepEqual(loadConfig(def.repo)?.compaction, { deferMidWave: true, hardReserve: COMPACTION_HARD_RESERVE });
		assert.deepEqual(loadConfig(explicit.repo)?.compaction, { deferMidWave: false, hardReserve: 8192 });
	} finally { def.cleanup(); explicit.cleanup(); }
});

test("compaction values: an invalid hard_reserve or defer_mid_wave warns and falls back; a malformed block is silent (#408)", () => {
	// The implementers.max / gate.train_max discipline: a present-but-invalid VALUE
	// is heard as rejected (warning + default); a malformed BLOCK falls back silently.
	const zeroReserve = makeFixture('{"compaction": {"hard_reserve": 0}}');
	const negReserve = makeFixture('{"compaction": {"hard_reserve": -5}}');
	const fracReserve = makeFixture('{"compaction": {"hard_reserve": 1.5}}');
	const strReserve = makeFixture('{"compaction": {"hard_reserve": "big"}}');
	const badDefer = makeFixture('{"compaction": {"defer_mid_wave": "yes"}}');
	const malformed = makeFixture('{"compaction": "x"}');
	const warns: string[] = [];
	const origWarn = console.warn;
	console.warn = (m: unknown) => { warns.push(String(m)); };
	try {
		assert.equal(loadConfig(zeroReserve.repo)?.compaction.hardReserve, COMPACTION_HARD_RESERVE, "zero falls back");
		assert.equal(loadConfig(negReserve.repo)?.compaction.hardReserve, COMPACTION_HARD_RESERVE, "negative falls back");
		assert.equal(loadConfig(fracReserve.repo)?.compaction.hardReserve, COMPACTION_HARD_RESERVE, "a non-integer falls back");
		assert.equal(loadConfig(strReserve.repo)?.compaction.hardReserve, COMPACTION_HARD_RESERVE, "a non-number falls back");
		assert.equal(loadConfig(badDefer.repo)?.compaction.deferMidWave, true, "a non-boolean falls back");
		assert.deepEqual(loadConfig(malformed.repo)?.compaction, { deferMidWave: true, hardReserve: COMPACTION_HARD_RESERVE }, "a malformed block falls back silently");
		assert.ok(warns.some((w) => w.includes("compaction.hard_reserve")), "the rejected reserves warn");
		assert.ok(warns.some((w) => w.includes("compaction.defer_mid_wave")), "the rejected defer flag warns");
		assert.equal(warns.filter((w) => w.includes("compaction")).length, 5, "the malformed block does NOT warn");
	} finally {
		console.warn = origWarn;
		zeroReserve.cleanup(); negReserve.cleanup(); fracReserve.cleanup(); strReserve.cleanup(); badDefer.cleanup(); malformed.cleanup();
	}
});

test("loadConfig parses child_silence_minutes (watchdog)", () => {
	const fx = makeFixture('{"child_silence_minutes": 45}');
	try {
		const cfg = loadConfig(fx.repo);
		assert.equal(cfg?.childSilenceMinutes, 45);
	} finally { fx.cleanup(); }
});

test("resolveState is $MULTIPI_HOME/<repo>", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		const home = path.join(fx.dir, "home");
		const st = resolveState(fx.repo, { MULTIPI_HOME: home });
		assert.equal(st, path.join(home, "proj"));
	} finally { fx.cleanup(); }
});

test("loadConfig parses object and plain-string checks uniformly", () => {
	const fx = makeFixture(JSON.stringify({ checks: ["false", { name: "e", command: "true", heavy: false }] }));
	try {
		const cfg = loadConfig(fx.repo);
		assert.ok(cfg);
		assert.deepEqual(cfg.checks.map((c) => c.command), ["false", "true"]);
		assert.equal(cfg.checks[0].heavy, true);
		assert.equal(cfg.checks[0].name, "check-1");
		assert.equal(cfg.checks[1].name, "e");
	} finally { fx.cleanup(); }
});

test("loadConfig parses checks[].serial and checks[].stall_minutes with safe coercions", () => {
	// Regression this guards: the two new per-check keys are parsed with the right
	// defaults, so the gate never runs a marked-serial check in the parallel set and
	// never arms a stall guard on a missing, zero, negative or malformed value.
	const fx = makeFixture(JSON.stringify({ checks: [
		"true",
		{ name: "a", command: "true", serial: true, stall_minutes: 0.05 },
		{ name: "b", command: "true" },
		{ name: "c", command: "true", stall_minutes: 0 },
		{ name: "d", command: "true", stall_minutes: -2 },
		{ name: "e", command: "true", stall_minutes: "fast" },
	] }));
	try {
		const cfg = loadConfig(fx.repo);
		assert.ok(cfg);
		// serial: an opt-out flag for the parallel set; a plain string entry defaults false.
		assert.equal(cfg.checks[0].serial, false);
		assert.equal(cfg.checks[1].serial, true);
		assert.equal(cfg.checks[2].serial, false);
		// stall_minutes: only a finite positive number arms the stall guard.
		assert.equal(cfg.checks[1].stallMinutes, 0.05);
		assert.equal(cfg.checks[2].stallMinutes, undefined);
		assert.equal(cfg.checks[3].stallMinutes, undefined);
		assert.equal(cfg.checks[4].stallMinutes, undefined);
		assert.equal(cfg.checks[5].stallMinutes, undefined);
	} finally { fx.cleanup(); }
});

test("loadConfig refuses duplicate check names, naming each duplicate and the positions of its checks", () => {
	// Regression guard (#309): two checks sharing a name wrote ONE log at the same time
	// (the parallel runner made the collision observable) — interleaved lines, mixed
	// summary extraction, a gate verdict that could be wrong. The contract: the loader
	// refuses the config at load, naming every duplicate and the 1-based positions of
	// its checks. Plain-string entries take the default name `check-<n>`, so a string
	// entry can collide with an explicit name — names resolve before the comparison.
	const pair = makeFixture(JSON.stringify({ checks: [
		{ name: "lint", command: "true" },
		{ name: "unit", command: "true" },
		{ name: "lint", command: "false" },
	] }));
	const twoNames = makeFixture(JSON.stringify({ checks: [
		{ name: "a", command: "true" },
		{ name: "a", command: "true" },
		{ name: "b", command: "true" },
		{ name: "b", command: "true" },
	] }));
	const defaultCollision = makeFixture(JSON.stringify({ checks: ["true", { name: "check-1", command: "true" }] }));
	try {
		assert.throws(() => loadConfig(pair.repo),
			/duplicate check name "lint" at positions 1, 3/);
		assert.throws(() => loadConfig(twoNames.repo),
			/duplicate check name "a" at positions 1, 2; duplicate check name "b" at positions 3, 4/);
		assert.throws(() => loadConfig(defaultCollision.repo),
			/duplicate check name "check-1" at positions 1, 2/);
	} finally {
		pair.cleanup(); twoNames.cleanup(); defaultCollision.cleanup();
	}
});

test("loadConfig defaults factory to collaborative and scenarios to absent", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		const cfg = loadConfig(fx.repo);
		assert.ok(cfg);
		assert.equal(cfg.factory, "collaborative");
		assert.equal(cfg.scenarios, undefined);
	} finally { fx.cleanup(); }
});

test("loadConfig parses factory: dark", () => {
	const fx = makeFixture('{"factory": "dark"}');
	try {
		assert.equal(loadConfig(fx.repo)?.factory, "dark");
	} finally { fx.cleanup(); }
});

test("loadConfig treats an unknown factory value as collaborative", () => {
	const fx = makeFixture('{"factory": "night-shift"}');
	try {
		assert.equal(loadConfig(fx.repo)?.factory, "collaborative");
	} finally { fx.cleanup(); }
});

test("loadConfig parses a scenarios block with spec defaults for unset keys", () => {
	const fx = makeFixture('{"scenarios": {"dir": "/srv/store"}}');
	try {
		const sc = loadConfig(fx.repo)?.scenarios;
		assert.ok(sc, "block must parse to an object");
		assert.equal(sc!.dir, "/srv/store");
		assert.equal(sc!.run, undefined);
		assert.equal(sc!.runSeconds, 120);
		assert.equal(sc!.judge, undefined);
		assert.equal(sc!.judgeSeconds, 600);
		assert.equal(sc!.pass, 0.8);
		assert.equal(sc!.minSatisfaction, 0.9);
		assert.equal(sc!.sealed, 0.2);
	} finally { fx.cleanup(); }
});

test("loadConfig parses a fully specified scenarios block", () => {
	const fx = makeFixture('{"scenarios": {"dir": "d", "run": "r", "run_seconds": 5, "judge": "j", "judge_seconds": 7, "pass": 0.5, "min_satisfaction": 0.7, "sealed": 0.1}}');
	try {
		const sc = loadConfig(fx.repo)?.scenarios;
		assert.ok(sc);
		assert.equal(sc!.dir, "d");
		assert.equal(sc!.run, "r");
		assert.equal(sc!.runSeconds, 5);
		assert.equal(sc!.judge, "j");
		assert.equal(sc!.judgeSeconds, 7);
		assert.equal(sc!.pass, 0.5);
		assert.equal(sc!.minSatisfaction, 0.7);
		assert.equal(sc!.sealed, 0.1);
	} finally { fx.cleanup(); }
});

test("loadConfig parses an explicit scenarios: false", () => {
	const fx = makeFixture('{"factory": "dark", "scenarios": false}');
	try {
		const cfg = loadConfig(fx.repo);
		assert.ok(cfg);
		assert.equal(cfg.scenarios, false);
	} finally { fx.cleanup(); }
});

test("scenariosOn: block present on in any mode; explicit false off even in dark; absent on only in dark", () => {
	const table: [json: string, on: boolean, why: string][] = [
		['{"scenarios": {}}', true, "an empty block counts as present: on in collaborative"],
		['{"scenarios": {"dir": "/srv/store"}}', true, "block present: on in collaborative"],
		['{"factory": "dark", "scenarios": {"dir": "/srv/store"}}', true, "block present: on in dark"],
		['{"factory": "dark", "scenarios": false}', false, "explicit false wins even in dark"],
		["{}", false, "absent is off in collaborative"],
		['{"factory": "dark"}', true, "absent is on by the dark preset"],
	];
	for (const [json, on, why] of table) {
		const fx = makeFixture(json);
		try {
			const cfg = loadConfig(fx.repo);
			assert.ok(cfg, why);
			assert.equal(scenariosOn(cfg), on, why);
		} finally { fx.cleanup(); }
	}
});

test("resolvePaths: scenariosDir defaults to <stateDir>/scenarios, sibling of the worktrees dir", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		const home = path.join(fx.dir, "home");
		const p = resolvePaths(loadConfig(fx.repo)!, { MULTIPI_HOME: home });
		assert.equal(p.stateDir, path.join(home, "proj"));
		assert.equal(p.worktreeDir, path.join(home, "proj", "worktrees", "proj"));
		assert.equal(p.scenariosDir, path.join(home, "proj", "scenarios"));
	} finally { fx.cleanup(); }
});

test("resolvePaths: scenarios.dir ~/ expands against $HOME", () => {
	const fx = makeFixture('{"scenarios": {"dir": "~/store"}}');
	try {
		const home = path.join(fx.dir, "home");
		const p = resolvePaths(loadConfig(fx.repo)!, { MULTIPI_HOME: home, HOME: home });
		assert.equal(p.scenariosDir, path.join(home, "store"));
	} finally { fx.cleanup(); }
});

test("resolvePaths: scenarios.dir relative resolves against the repo PARENT (worktree_dir rule)", () => {
	const fx = makeFixture('{"scenarios": {"dir": "store"}}');
	try {
		const p = resolvePaths(loadConfig(fx.repo)!, { MULTIPI_HOME: path.join(fx.dir, "home") });
		assert.equal(p.scenariosDir, path.join(path.dirname(fx.repo), "store"));
	} finally { fx.cleanup(); }
});

test("resolvePaths: scenarios.dir absolute passes through", () => {
	const fx = makeFixture('{"scenarios": {"dir": "/abs/store"}}');
	try {
		const p = resolvePaths(loadConfig(fx.repo)!, { MULTIPI_HOME: path.join(fx.dir, "home") });
		assert.equal(p.scenariosDir, "/abs/store");
	} finally { fx.cleanup(); }
});

test("resolvePaths: gate_worktree relative resolves against the repo ROOT (not the parent)", () => {
	const fx = makeFixture('{"gate_worktree": "gate-wt"}');
	try {
		const p = resolvePaths(loadConfig(fx.repo)!, { MULTIPI_HOME: path.join(fx.dir, "home") });
		assert.equal(p.gateDir, path.join(fx.repo, "gate-wt"));
	} finally { fx.cleanup(); }
});

test("resolvePaths: gate_worktree absolute passes through", () => {
	const fx = makeFixture('{"gate_worktree": "/abs/gate"}');
	try {
		const p = resolvePaths(loadConfig(fx.repo)!, { MULTIPI_HOME: path.join(fx.dir, "home") });
		assert.equal(p.gateDir, "/abs/gate");
	} finally { fx.cleanup(); }
});

test("setup templates ship no factory and no scenarios keys (fresh = collaborative, scenarios off)", () => {
	const here = path.dirname(fileURLToPath(import.meta.url));
	for (const rel of ["templates/devloop.json", ".pi/templates/devloop.json"]) {
		const raw = JSON.parse(readFileSync(path.join(here, "..", "..", rel), "utf8")) as Record<string, unknown>;
		assert.equal("factory" in raw, false, `${rel} must not set factory`);
		assert.equal("scenarios" in raw, false, `${rel} must not set scenarios`);
	}
});

test("repoSlugFromRemote parses https and ssh remote urls", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "slug-"));
	execFileSync("git", ["init", "-q", "-b", "main", dir]);
	execFileSync("git", ["-C", dir, "remote", "add", "origin", "https://github.com/acme/widget.git"]);
	assert.equal(repoSlugFromRemote(dir, "origin"), "acme/widget");
	execFileSync("git", ["-C", dir, "remote", "set-url", "origin", "git@github.com:acme/widget"]);
	assert.equal(repoSlugFromRemote(dir, "origin"), "acme/widget");
	assert.equal(repoSlugFromRemote(dir, "nope"), "");
});

// --- policy block (#468: the posture is the only knob) ---

test("loadConfig: no policy block gives the default posture (allow)", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		const cfg = loadConfig(fx.repo);
		assert.deepEqual(cfg?.policy, { posture: "allow" });
	} finally { fx.cleanup(); }
});

test("loadConfig: an explicit policy block parses the posture; the removed legacy keys parse as ignored", () => {
	// The token machinery and the structural repo-scope rules are removed (#468): the
	// former knobs (repos, secondaries, token_ttl_minutes) are inert data in an existing
	// config — they parse, never bind. The pin keeps old .devloop.json files loadable.
	const fx = makeFixture('{"policy": {"posture": "ask", "repos": ["self", "/srv/other"], "secondaries": ["/srv/other"], "token_ttl_minutes": 30}}');
	try {
		assert.deepEqual(loadConfig(fx.repo)?.policy, { posture: "ask" });
	} finally { fx.cleanup(); }
});

test("loadConfig: an empty policy block fills the default posture", () => {
	const fx = makeFixture('{"policy": {}}');
	try {
		assert.deepEqual(loadConfig(fx.repo)?.policy, { posture: "allow" });
	} finally { fx.cleanup(); }
});

test("loadConfig: garbage posture coerces to the allow default (config-layer coercion discipline)", () => {
	const fx = makeFixture('{"policy": {"posture": "nope"}}');
	try {
		assert.equal(loadConfig(fx.repo)?.policy?.posture, "allow");
	} finally { fx.cleanup(); }
});

// --- orchestrator block (spec 2026-11-15 §2): the tool-call bound ------------

test("loadConfig: orchestrator.tool_timeout_minutes absent ⇒ 45 (always present after parsing)", () => {
	const fx = makeFixture('{}');
	try {
		assert.equal(loadConfig(fx.repo)?.orchestrator?.toolTimeoutMinutes, 45);
	} finally { fx.cleanup(); }
});

test("loadConfig: orchestrator.tool_timeout_minutes honours an explicit positive value", () => {
	const fx = makeFixture('{"orchestrator": {"tool_timeout_minutes": 12}}');
	try {
		assert.equal(loadConfig(fx.repo)?.orchestrator?.toolTimeoutMinutes, 12);
	} finally { fx.cleanup(); }
});

test("loadConfig: a non-positive or non-numeric tool_timeout_minutes falls back to 45 (never a bogus bound)", () => {
	for (const bad of ['{"orchestrator": {}}', '{"orchestrator": {"tool_timeout_minutes": 0}}', '{"orchestrator": {"tool_timeout_minutes": -3}}', '{"orchestrator": {"tool_timeout_minutes": "45"}}', '{"orchestrator": "weird"}']) {
		const fx = makeFixture(bad);
		try {
			assert.equal(loadConfig(fx.repo)?.orchestrator?.toolTimeoutMinutes, 45, bad);
		} finally { fx.cleanup(); }
	}
});

// --- roles block (spec 2026-12-09 §1.6) ----------------------------------------

test("loadConfig: roles.<name>.model / .thinking parse; an absent block is {}", () => {
	const fx = makeFixture(JSON.stringify({ roles: { "design-reviewer": { model: "local/vision", thinking: "high" }, implementer: { model: "local/coder" } } }));
	try {
		assert.deepEqual(loadConfig(fx.repo)?.roles, {
			"design-reviewer": { model: "local/vision", thinking: "high" },
			implementer: { model: "local/coder", thinking: undefined },
		});
	} finally { fx.cleanup(); }
	const fx2 = makeFixture("{}");
	try {
		assert.deepEqual(loadConfig(fx2.repo)?.roles, {});
	} finally { fx2.cleanup(); }
});

test("parseRolesBlock: a malformed block is {}, a non-object entry is dropped, a non-string value is unset", () => {
	assert.deepEqual(parseRolesBlock(undefined), {});
	assert.deepEqual(parseRolesBlock([]), {});
	assert.deepEqual(parseRolesBlock("x"), {});
	assert.deepEqual(parseRolesBlock({ a: "model", b: null, c: { model: 7, thinking: "" }, d: { model: "m" } }), {
		c: { model: undefined, thinking: undefined },
		d: { model: "m", thinking: undefined },
	});
});

// --- prose block (plain-language spec §2/§7.4, ticket #204) ----------------------

/** Run fn with console.warn captured; returns the warnings it printed. */
function withCapturedWarn(fn: () => void): string[] {
	const warns: string[] = [];
	const orig = console.warn;
	console.warn = (msg?: unknown) => { warns.push(String(msg)); };
	try { fn(); } finally { console.warn = orig; }
	return warns;
}

test("loadConfig: an absent prose block parses to OFF — lint is opt-in (#417)", () => {
	const fx = makeFixture("{}");
	try {
		assert.equal(loadConfig(fx.repo)?.prose, false, "the directive: an absent block leaves the prose lint off");
	} finally { fx.cleanup(); }
});

test("loadConfig: a null prose block parses to OFF — the TS parse and the raw shell readers agree (#417)", () => {
	const fx = makeFixture('{"prose": null}');
	try {
		assert.equal(loadConfig(fx.repo)?.prose, false, "the TS parse: null reads as the off-switch, never as the defaults");
		// The raw shell readers (the gate's compact step, the doctor compact line,
		// docs-archive) ask `cfg prose ''`: an empty answer is OFF. Both reading
		// classes must answer the same on every config value — the null split is
		// the regression this pins (review-417).
		const raw = execFileSync(
			"bash",
			["-c", '. "$1" && DL_CONFIG="$2" cfg prose ""', "bash", path.join(ROOT, "scripts", "lib", "common.sh"), fx.config],
			{ encoding: "utf8" },
		);
		assert.equal(raw.trim(), "", "the raw shell read: cfg prose '' answers empty — the same OFF");
	} finally { fx.cleanup(); }
});

test("loadConfig: an explicit empty prose block opts in with the §2/§7.4 defaults (#417)", () => {
	const fx = makeFixture('{"prose": {}}');
	try {
		assert.deepEqual(loadConfig(fx.repo)?.prose, {
			maxSentenceWords: 25,
			maxParagraphSentences: 6,
			paths: ["*.md", "docs/**/*.md"],
			reportWords: { implementer: 400, "code-reviewer": 600, verifier: 600, analyst: 800 },
			decisionWords: 150,
			decisionEntries: 100,
			decisionKeep: 40,
		});
	} finally { fx.cleanup(); }
});

test("loadConfig: an explicit prose false keeps the lint off", () => {
	const fx = makeFixture('{"prose": false}');
	try {
		assert.equal(loadConfig(fx.repo)?.prose, false);
	} finally { fx.cleanup(); }
});

test("loadConfig: a full prose block parses every key (partial keys keep their default)", () => {
	const fx = makeFixture(JSON.stringify({
		prose: {
			max_sentence_words: 12,
			paths: ["specs/**/*.md"],
			report_words: { implementer: 100, analyst: 200 },
			decision_words: 80,
			decision_entries: 20,
			decision_keep: 10,
		},
	}));
	try {
		assert.deepEqual(loadConfig(fx.repo)?.prose, {
			maxSentenceWords: 12,
			maxParagraphSentences: 6,
			paths: ["specs/**/*.md"],
			reportWords: { implementer: 100, analyst: 200 },
			decisionWords: 80,
			decisionEntries: 20,
			decisionKeep: 10,
		});
	} finally { fx.cleanup(); }
});

test("loadConfig: an invalid prose value falls back to its default WITH a console warning", () => {
	const fx = makeFixture(JSON.stringify({ prose: { max_sentence_words: "twenty", max_paragraph_sentences: 0, decision_words: -1, decision_entries: 1.5, decision_keep: -3 } }));
	try {
		const warns = withCapturedWarn(() => {
			assert.deepEqual(loadConfig(fx.repo)?.prose, {
				maxSentenceWords: 25,
				maxParagraphSentences: 6,
				paths: ["*.md", "docs/**/*.md"],
				reportWords: { implementer: 400, "code-reviewer": 600, verifier: 600, analyst: 800 },
				decisionWords: 150,
				decisionEntries: 100,
				decisionKeep: 40,
			});
		});
		for (const key of ["max_sentence_words", "max_paragraph_sentences", "decision_words", "decision_entries", "decision_keep"]) {
			assert.ok(warns.some((w) => w.includes(key)), `the rejection of prose.${key} must be warned: ${warns.join(" | ")}`);
		}
	} finally { fx.cleanup(); }
});

test("loadConfig: a leftover prose.banned key is ignored — the rule left the contract (#414)", () => {
	const fx = makeFixture('{"prose": {"banned": ["foo"], "max_sentence_words": 30}}');
	try {
		const p = loadConfig(fx.repo)?.prose;
		assert.ok(p !== false && p !== undefined);
		assert.ok(!("banned" in p), "the key no longer shapes the config");
		assert.equal(p.maxSentenceWords, 30, "the other keys still parse");
	} finally { fx.cleanup(); }
});

test("loadConfig: prose.paths expands {{variable}} placeholders; an unresolved one warns and stays literal", () => {
	const ok = makeFixture(JSON.stringify({ vars: { folder: "alpha" }, prose: { paths: ["{{folder}}/notes/*.md"] } }));
	try {
		const p = loadConfig(ok.repo)?.prose;
		assert.ok(p !== false && p !== undefined);
		assert.deepEqual(p.paths, ["alpha/notes/*.md"]);
	} finally { ok.cleanup(); }
	const missing = makeFixture(JSON.stringify({ prose: { paths: ["{{nope}}/*.md"] } }));
	try {
		const warns = withCapturedWarn(() => {
			const p = loadConfig(missing.repo)?.prose;
			assert.ok(p !== false && p !== undefined);
			assert.deepEqual(p.paths, ["{{nope}}/*.md"], "an unresolved entry stays literal (an inert glob)");
		});
		assert.ok(warns.some((w) => w.includes("prose.paths") && w.includes("nope")));
	} finally { missing.cleanup(); }
});

test("loadConfig: a malformed report_words entry is dropped with a warning; a malformed block defaults", () => {
	const partial = makeFixture(JSON.stringify({ prose: { report_words: { implementer: 100, verifier: "lots", analyst: 0 } } }));
	try {
		const warns = withCapturedWarn(() => {
			const p = loadConfig(partial.repo)?.prose;
			assert.ok(p !== false && p !== undefined);
			assert.deepEqual(p.reportWords, { implementer: 100 }, "only the valid entry survives");
		});
		assert.equal(warns.filter((w) => w.includes("report_words")).length, 2, "each bad entry is named");
	} finally { partial.cleanup(); }
	const block = makeFixture('{"prose": "no"}');
	try {
		const warns = withCapturedWarn(() => {
			assert.deepEqual(loadConfig(block.repo)?.prose, {
				maxSentenceWords: 25,
				maxParagraphSentences: 6,
				paths: ["*.md", "docs/**/*.md"],
				reportWords: { implementer: 400, "code-reviewer": 600, verifier: 600, analyst: 800 },
				decisionWords: 150,
				decisionEntries: 100,
				decisionKeep: 40,
			}, "a non-object, non-false block falls back to the defaults");
		});
		assert.ok(warns.some((w) => w.includes("prose")));
	} finally { block.cleanup(); }
});

// ---- children.preamble (ticket #285): the operator preamble key --------------
//
// The regressions these tests guard: the key parses to the configured path (the brief
// would silently lose the operator's preamble) and an absent block yields no preamble
// (the default must stay "no preamble", never a guessed file).

test("children.preamble parses to the configured path; an absent block yields no preamble", () => {
	const fx = makeFixture(JSON.stringify({ ...JSON.parse(BASE_CONFIG), children: { preamble: "/opt/operator/preamble.md" } }));
	try {
		assert.equal(loadConfig(fx.repo)?.children.preamble, "/opt/operator/preamble.md");
	} finally { fx.cleanup(); }
	const fx2 = makeFixture(BASE_CONFIG);
	try {
		assert.equal(loadConfig(fx2.repo)?.children.preamble, undefined, "absent block: no preamble");
	} finally { fx2.cleanup(); }
});
