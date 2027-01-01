import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import {
	mkdirSync, mkdtempSync, readFileSync, existsSync,
	rmSync, symlinkSync, writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { scrubPolicyShims } from "../fixtures.ts";

/**
 * doctor.sh behaviour pins (tickets #274, #282, #294), driven through the shipped
 * script in throwaway repositories — the same launch-a-script-in-a-temp-repo shape
 * decision.test.ts uses for decision-cli. Regressions prevented:
 *   - the compact line coming back to the ROOT literal journal (the #274 resolution
 *     removed the pin; an invalid config must stay SILENT, a resolved custom journal
 *     must print) — acceptance "the change is made explicit and tested";
 *   - a doubly-broken config naming the config-parser fallback WARNING instead of the
 *     resolver error (review-292: the gate named the warning, hid `cannot resolve`);
 *   - the --fix pass removing a dispatch entry a concurrent writer added between the
 *     plan read and the lock WITHOUT reporting it (review-282 nit 1);
 *   - a killed fix pass leaving a .fixtmp.<pid> file in the notes dir (review-282 nit 2):
 *     the dead-pid sweep must take the stale file and leave a LIVE process's file alone;
 *   - the compact line advertising a non-canonical keep floor, e.g. "(009)", that
 *     docs-archive refuses outright (review-280 nit, ticket #366);
 *   - the compact line advertising a non-canonical trigger, e.g. "(0100)", that the
 *     gate suspends on and docs-archive refuses (ticket #370).
 * The gate-train legs (archive-skip under DECISIONS_MODE=error, ledger error naming)
 * live in tests/smoke.sh — the artifact the gate invokes.
 */
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const DOCTOR = path.join(ROOT, "scripts", "doctor.sh");
const FAKE_GH = path.join(ROOT, "tests", "fake-gh");

/** PATH minus every entry whose git or gh is an interpreted script — the EXPORTED scrub (#375):
 * one copy, tests/fixtures.ts's twin of dl_scrub_policy_shims. The inline copy this replaces
 * skipped the entry realpathSync the shell twin performs; the dedup is the whole fix. */
const SCRUBBED_PATH = scrubPolicyShims(process.env.PATH ?? "");

/** A throwaway repo: git root + config + MULTIPI_HOME-isolated state. Removed after. */
function makeFx(withFakeGh: boolean): string {
	const dir = mkdtempSync(path.join(os.tmpdir(), "doctor-test-"));
	const repo = path.join(dir, "repo");
	mkdirSync(repo, { recursive: true });
	// The scrubbed PATH, never the ambient one (#369): an armed dogfood PATH carries the
	// policy-shims dir, and this init would die DENIED before the first doctor pin ran.
	spawnSync("git", ["init", "-q"], { cwd: repo, encoding: "utf8", env: { ...process.env, PATH: SCRUBBED_PATH } });
	mkdirSync(path.join(dir, "home"), { recursive: true });
	mkdirSync(path.join(dir, "locks"), { recursive: true });
	mkdirSync(path.join(dir, "gh"), { recursive: true });
	if (withFakeGh) {
		mkdirSync(path.join(dir, "bin"), { recursive: true });
		symlinkSync(FAKE_GH, path.join(dir, "bin", "gh"));
	}
	return dir;
}

/**
 * The env keys the doctor fixture needs, and nothing else. The ambient spread
 * let a stray export leak in: MULTIPI_CONFIG alone redirects every script's
 * config resolution (tickets #320, #331). Pinning the keys keeps the fixture
 * hermetic in both directions.
 */
function fxEnv(fx: string): NodeJS.ProcessEnv {
	const bin = path.join(fx, "bin");
	return {
		PATH: (existsSync(bin) ? `${bin}:` : "") + SCRUBBED_PATH,
		MULTIPI_HOME: path.join(fx, "home"),
		MULTIPI_LOCK_DIR: path.join(fx, "locks"),
		FAKE_GH_DIR: path.join(fx, "gh"),
		GIT_CONFIG_GLOBAL: path.join(fx, "gitconfig"),
		GH_REPO: "",
		MULTIPI_CHILD: "",
		MULTIPI_DECISION_NOW: "",
	};
}

function runDoctor(fx: string, args: string[]) {
	return spawnSync("bash", [DOCTOR, ...args], {
		cwd: path.join(fx, "repo"), encoding: "utf8", env: fxEnv(fx), timeout: 120_000,
	});
}

// --- fixture env hygiene (ticket #331) -------------------------------------------------

/**
 * Regression prevented: a stray MULTIPI_CONFIG in the ambient environment
 * redirects config resolution. doctor.sh reads MULTIPI_CONFIG before the
 * repo's .devloop.json. The fxEnv spread carries the poison into the child.
 * Pinning the keys keeps the run hermetic (#320's pattern, extended here).
 * The test restores the prior value, so the fixture leaks nothing out.
 */
test("a stray MULTIPI_CONFIG in the ambient environment cannot hijack the doctor run", () => {
	const fx = makeFx(false);
	const prior = process.env.MULTIPI_CONFIG;
	// review-331 nit 1: every mutation rides the try, so a throwing write leaves
	// nothing behind — the finally restores the env key and removes the fixture.
	try {
		const poison = path.join(fx, "hijacked.devloop.json");
		writeFileSync(poison, "{ not json at all\n");
		process.env.MULTIPI_CONFIG = poison;
		writeFileSync(path.join(fx, "repo", ".devloop.json"), "{}");
		const r = runDoctor(fx, []);
		const out = r.stdout + r.stderr;
		// The hijack signature: the resolved config points at the poisoned file.
		assert.ok(!out.includes(poison), `the stray env key hijacked the run: ${out}`);
		// Contract pin (review-331 nit 2): this assertion leans on doctor's diagnostic
		// line `ok "config $DL_CONFIG"` (scripts/doctor.sh, DL_CONFIG resolved by
		// dl_load_config in scripts/lib/common.sh). Printing the resolved config path
		// is that line's contract. If the line's wording changes, update this assert
		// with it — the coupling is deliberate, not accidental.
		assert.ok(out.includes(path.join(fx, "repo", ".devloop.json")), `the repo config was not the one read: ${out}`);
	} finally {
		if (prior === undefined) delete process.env.MULTIPI_CONFIG;
		else process.env.MULTIPI_CONFIG = prior;
		rmSync(fx, { recursive: true, force: true });
	}
});

// --- the fixture build survives an armed PATH (ticket #369) -------------------------------

/**
 * Regression prevented: makeFx's `git init` inherited the AMBIENT PATH. A dogfood run
 * armed with the policy-shims dir died `DENIED oneshot:foreign-repo`, the repo never
 * formed, and every pin below reported "not inside a git repository" (#366's report).
 * The fixture build rides SCRUBBED_PATH — the exported scrub of tests/fixtures.ts, the
 * twin of dl_scrub_policy_shims: the shims never veto the loop's own verification.
 */
test("the doctor fixture builds a git repo under an armed policy-shim PATH", () => {
	const sb = mkdtempSync(path.join(os.tmpdir(), "doctor-test-armed-"));
	try {
		// The fake shim dir: an interpreted `git` denying every call (exit 126).
		const armed = path.join(sb, "bin");
		mkdirSync(armed, { recursive: true });
		writeFileSync(path.join(armed, "git"), "#!/bin/sh\nprintf 'DENIED armed doctor fixture\\n' >&2\nexit 126\n", { mode: 0o755 });
		// Arm the ambient PATH BEFORE the fixture build: the build must never ride it.
		const prior = process.env.PATH;
		process.env.PATH = `${armed}:${prior ?? ""}`;
		let fx: string | undefined;
		try {
			fx = makeFx(false);
			const probe = spawnSync("git", ["rev-parse", "--is-inside-work-tree"], {
				cwd: path.join(fx, "repo"), encoding: "utf8", env: { ...process.env, PATH: SCRUBBED_PATH },
			});
			assert.equal(probe.status, 0, `the fixture repo must exist under an armed PATH: ${probe.stderr}`);
			assert.equal(probe.stdout.trim(), "true");
		} finally {
			if (prior === undefined) delete process.env.PATH;
			else process.env.PATH = prior;
			if (fx !== undefined) rmSync(fx, { recursive: true, force: true });
		}
	} finally {
		rmSync(sb, { recursive: true, force: true });
	}
});

/** n dated journal entries in the dl_journal_index grammar (oldest first). */
function journal(n: number): string {
	const out: string[] = ["# Decisions"];
	for (let i = 1; i <= n; i++) {
		out.push(`- ${new Date(Date.UTC(2026, 0, 1 + i)).toISOString().slice(0, 10)} — #${i} an entry riding the budget.`);
	}
	return out.join("\n") + "\n";
}

const OVER_BUDGET = journal(101); // the default prose.decision_entries TRIGGER is 100 (#280)

// --- the compact line's config dependence (ticket #294, review-274 item 2) -------------

test("the compact line stays silent on an invalid config over a rich root journal", () => {
	const fx = makeFx(false);
	try {
		writeFileSync(path.join(fx, "repo", ".devloop.json"), "{ not json at all");
		mkdirSync(path.join(fx, "repo", "docs"), { recursive: true });
		writeFileSync(path.join(fx, "repo", "docs", "DECISIONS.md"), OVER_BUDGET);
		const r = runDoctor(fx, []);
		const out = r.stdout + r.stderr;
		assert.ok(!out.includes("info decisions"), `the invalid config printed the compact line: ${out}`);
		assert.ok(out.includes("valid JSON"), `the run never named the invalid config: ${out}`);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

test("the compact line follows the resolved journal, not the root literal", () => {
	const fx = makeFx(false);
	try {
		writeFileSync(path.join(fx, "repo", ".devloop.json"), JSON.stringify({ prose: {}, docs: { decisions: "docs/journal/NOTES.md" } }));
		mkdirSync(path.join(fx, "repo", "docs", "journal"), { recursive: true });
		writeFileSync(path.join(fx, "repo", "docs", "journal", "NOTES.md"), OVER_BUDGET);
		const r = runDoctor(fx, []);
		const out = r.stdout + r.stderr;
		assert.ok(out.includes("info decisions: compact"), `the resolved over-budget journal printed no compact line: ${out}`);
		assert.ok(!existsSync(path.join(fx, "repo", "docs", "DECISIONS.md")), "the fixture must carry NO root journal — the line can only come from the resolved path");
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

test("the compact line trips strictly past the default trigger: at 100 silent, at 101 the line", () => {
	// The regression: the doctor's default trigger drifting from the config default
	// (config.ts) — the surfaces would disagree on WHICH journals are over budget.
	// At the trigger: silent (strictly past, never at). One past: the line.
	const fx = makeFx(false);
	try {
		writeFileSync(path.join(fx, "repo", ".devloop.json"), '{"prose": {}}');
		mkdirSync(path.join(fx, "repo", "docs"), { recursive: true });
		writeFileSync(path.join(fx, "repo", "docs", "DECISIONS.md"), journal(100));
		const at = runDoctor(fx, []);
		assert.ok(!((at.stdout + at.stderr).includes("info decisions")), `the journal AT the trigger printed the compact line: ${(at.stdout + at.stderr).slice(0, 400)}`);
		writeFileSync(path.join(fx, "repo", "docs", "DECISIONS.md"), journal(101));
		const over = runDoctor(fx, []);
		assert.ok((over.stdout + over.stderr).includes("info decisions: compact"), `the journal one past the trigger printed no compact line: ${(over.stdout + over.stderr).slice(0, 400)}`);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

// --- the new default: prose OFF is visible, and it suppresses the compact line (#417) ---

test("the doctor reports the prose off state with the default visible and suppresses the compact line without a block (#417)", () => {
	// Regression prevented: the directive's visibility gap — a project with no prose block
	// silently loses the lint, and nothing on any surface says so. The doctor must print
	// the off state, and the compact line must stay quiet: compaction rides the prose block.
	const fx = makeFx(false);
	try {
		writeFileSync(path.join(fx, "repo", ".devloop.json"), "{}");
		mkdirSync(path.join(fx, "repo", "docs"), { recursive: true });
		writeFileSync(path.join(fx, "repo", "docs", "DECISIONS.md"), OVER_BUDGET);
		const r = runDoctor(fx, []);
		const out = r.stdout + r.stderr;
		assert.ok(out.includes("info prose: off (default; opt in with a prose block)"), `the off state is invisible: ${out.slice(0, 600)}`);
		assert.ok(!out.includes("info decisions"), `the compact line rode an absent prose block: ${out.slice(0, 600)}`);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

// --- the keep annotation mirrors docs-archive's canonical form (review-280 nit, #366) ----

test("the compact line shows no keep floor for a non-canonical decision_keep", () => {
	// Regression prevented: doctor printing "compacts to prose.decision_keep (009)"
	// while docs-archive refuses the value outright. The line would promise a move
	// the gate can never make. The canonical-form check now mirrors docs-archive.
	const fx = makeFx(false);
	try {
		mkdirSync(path.join(fx, "repo", "docs"), { recursive: true });
		writeFileSync(path.join(fx, "repo", "docs", "DECISIONS.md"), OVER_BUDGET);
		const compactLine = (out: string): string =>
			out.split("\n").find((l) => l.includes("info decisions: compact")) ?? "";
		writeFileSync(path.join(fx, "repo", ".devloop.json"), JSON.stringify({ prose: { decision_keep: "009" } }));
		const lead = runDoctor(fx, []);
		const leadLine = compactLine(lead.stdout + lead.stderr);
		assert.notEqual(leadLine, "", `the over-trigger journal printed no compact line: ${(lead.stdout + lead.stderr).slice(0, 400)}`);
		assert.ok(!leadLine.includes("(009)"), `the non-canonical keep rode the line as the floor: ${leadLine}`);
		// The other arm: a canonical keep still rides the line, so the mirror cannot
		// regress into dropping the annotation for every value.
		writeFileSync(path.join(fx, "repo", ".devloop.json"), JSON.stringify({ prose: { decision_keep: "40" } }));
		const canon = runDoctor(fx, []);
		const canonLine = compactLine(canon.stdout + canon.stderr);
		assert.ok(canonLine.includes("(40)"), `the canonical keep lost its annotation: ${canonLine}`);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

// --- the trigger guard mirrors the keep guard (ticket #370, as #366 did for the keep) ---

test("the decisions count skips with the canonical refusal for a non-canonical decision_entries", () => {
	// Regression prevented: doctor printing "(0100)" as the trigger while the gate
	// SUSPENDS on the same value and docs-archive refuses it. Three surfaces must
	// name one reading: the count skips, and the note carries the canonical
	// refusal wording docs-archive uses — never the value as "(0100)".
	const fx = makeFx(false);
	try {
		mkdirSync(path.join(fx, "repo", "docs"), { recursive: true });
		writeFileSync(path.join(fx, "repo", "docs", "DECISIONS.md"), OVER_BUDGET);
		writeFileSync(path.join(fx, "repo", ".devloop.json"), JSON.stringify({ prose: { decision_entries: "0100" } }));
		const lead = runDoctor(fx, []);
		const leadOut = lead.stdout + lead.stderr;
		assert.ok(!leadOut.includes("(0100)"), `the non-canonical trigger rode the line: ${leadOut.slice(0, 400)}`);
		assert.ok(!leadOut.includes("info decisions: compact"), `the non-canonical trigger printed the compact line: ${leadOut.slice(0, 400)}`);
		assert.ok(
			leadOut.includes("not a canonical number: drop the leading zeros"),
			`the skip never carried the canonical refusal wording: ${leadOut.slice(0, 400)}`,
		);
		// The other arm: a canonical trigger still rides the line, so the guard cannot
		// regress into skipping the count for every value.
		writeFileSync(path.join(fx, "repo", ".devloop.json"), JSON.stringify({ prose: { decision_entries: "100" } }));
		const canon = runDoctor(fx, []);
		const canonLine = (canon.stdout + canon.stderr).split("\n").find((l) => l.includes("info decisions: compact")) ?? "";
		assert.ok(canonLine.includes("(100)"), `the canonical trigger lost its annotation: ${canonLine}`);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

// --- the doubly-broken config names the resolver cause (review-292, ticket #294) --------

test("a doubly-broken config names the resolver error, not the fallback warning", () => {
	const fx = makeFx(false);
	try {
		// The review-292 repro: the prose knob warns at load (console.warn) AND the
		// docs.prd placeholder fails resolution (console.error). head -n 1 named the
		// warning; the PROBLEM must name the resolver cause instead.
		writeFileSync(path.join(fx, "repo", ".devloop.json"), JSON.stringify({
			prose: { decision_entries: "009" },
			docs: { prd: "docs/{{nope}}.md" },
		}));
		const r = runDoctor(fx, []);
		const out = r.stdout + r.stderr;
		assert.ok(out.includes("cannot resolve"), `the PROBLEM never named the resolver cause: ${out}`);
		assert.ok(!out.includes("falling back to 100"), `the fallback warning masqueraded as the named error: ${out}`);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

// --- the --fix pass (ticket #282 repairs; review-282 nits) ------------------------------

/** The tracker feed: two CLOSED issues (55 planned, 999 the concurrent addition). */
function seedTracker(fx: string): void {
	const gh = path.join(fx, "gh");
	mkdirSync(path.join(gh, "issues-closed"), { recursive: true });
	for (const n of ["55", "999"]) {
		writeFileSync(path.join(gh, "issues-closed", n), `closed ticket ${n}\nthe body rides here\n`);
	}
}

/** The loop state: one interrupted entry for closed #55 + a HANDOFF.md with its rows. */
function seedLoopState(fx: string): string {
	const state = path.join(fx, "home", "repo");
	mkdirSync(state, { recursive: true });
	writeFileSync(path.join(state, "dispatch.json"), JSON.stringify({
		"55": { pid: 4242, role: "implementer", worktree: "/tmp/wt-55", startedAt: 1, status: "interrupted" },
	}));
	const notes = path.join(state, "notes");
	mkdirSync(notes, { recursive: true });
	writeFileSync(path.join(notes, "HANDOFF.md"), [
		"# Devloop handoff",
		"",
		"| ticket | note |",
		"| --- | --- |",
		"| 55 | the closed ticket's child row |",
		"| 7 | the open ticket's row stays |",
		"",
	].join("\n"));
	return state;
}

test("the fix pass reports a dispatch entry added between the plan and the lock", () => {
	const fx = makeFx(true);
	try {
		writeFileSync(path.join(fx, "repo", ".devloop.json"), "{}");
		seedTracker(fx);
		const state = seedLoopState(fx);
		// The stand-in for the timing window: the wrapper state module rides the FIRST
		// candidate dir dl_ext_src-family readers check, and its removeEntries injects
		// the concurrent writer's entry (closed #999, crashed) right before the real
		// removeEntries takes the lock — the exact interleaving doctor's plan-read →
		// lock window admits. The real state module does the removal.
		const src = path.join(fx, "repo", ".pi", "extensions", "multipi-devloop", "src");
		mkdirSync(src, { recursive: true });
		const realState = path.join(ROOT, "extension", "src", "state.ts");
		writeFileSync(path.join(src, "state.ts"), `
import { readFileSync, writeFileSync } from "node:fs";
const real = await import(${JSON.stringify(realState)});
export const readState = real.readState;
export const writeState = real.writeState;
export const removeEntries = (dir, pred) => {
	const p = dir + "/dispatch.json";
	const s = JSON.parse(readFileSync(p, "utf8"));
	s["999"] = { pid: 4343, role: "implementer", worktree: "/tmp/wt-999", startedAt: 2, status: "crashed" };
	writeFileSync(p, JSON.stringify(s));
	return real.removeEntries(dir, pred);
};
`);
		const r = runDoctor(fx, ["--fix", "--apply"]);
		const out = r.stdout + r.stderr;
		assert.equal(r.status, 0, `the apply failed: ${out}`);
		assert.ok(out.includes("FIXED  remove dispatch entry 55 (interrupted) for closed #55"), `the planned entry was not reported fixed: ${out}`);
		assert.ok(out.includes("FIXED  remove dispatch entry 999 (crashed) for closed #999"), `the concurrently added entry was removed but NEVER REPORTED: ${out}`);
		const left = JSON.parse(readFileSync(path.join(state, "dispatch.json"), "utf8")) as Record<string, unknown>;
		assert.deepEqual(Object.keys(left), [], `the state still holds entries: ${JSON.stringify(left)}`);
		// The handoff rows rode the same run (repair 3 shares the closed set).
		const handoff = readFileSync(path.join(state, "notes", "HANDOFF.md"), "utf8");
		assert.ok(!handoff.includes("| 55 |"), `the closed row survived: ${handoff}`);
		assert.ok(handoff.includes("| 7 |"), `the open row was damaged: ${handoff}`);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

test("the fix pass sweeps a dead fixtmp file and leaves a live process's alone", () => {
	const fx = makeFx(true);
	try {
		writeFileSync(path.join(fx, "repo", ".devloop.json"), "{}");
		seedTracker(fx);
		const state = seedLoopState(fx);
		const notes = path.join(state, "notes");
		// The kill-between-awk-and-mv leftovers (review-282 nit 2): a DEAD pid's temp
		// files (the killed run's) and a LIVE pid's (a concurrent doctor's — never swept).
		const dead = path.join(notes, "HANDOFF.md.fixtmp.999999999");
		const deadLines = `${dead}.lines`;
		const live = path.join(notes, `HANDOFF.md.fixtmp.${process.pid}.lines`);
		writeFileSync(dead, "leftover byproduct\n");
		writeFileSync(deadLines, "55\n");
		writeFileSync(live, "leftover of a live run\n");
		const r = runDoctor(fx, ["--fix", "--apply"]);
		const out = r.stdout + r.stderr;
		assert.equal(r.status, 0, `the apply failed: ${out}`);
		assert.ok(out.includes("FIXED  remove dispatch entry 55 (interrupted) for closed #55"), `the dispatch repair did not run: ${out}`);
		assert.ok(!existsSync(dead), `the dead pid's fixtmp file survived the run: ${out}`);
		assert.ok(!existsSync(deadLines), `the dead pid's fixtmp .lines file survived the run: ${out}`);
		assert.ok(existsSync(live), `the sweep ate a LIVE process's fixtmp file: ${out}`);
		const handoff = readFileSync(path.join(notes, "HANDOFF.md"), "utf8");
		assert.ok(!handoff.includes("| 55 |"), `the closed row survived: ${handoff}`);
		assert.ok(handoff.includes("| 7 |"), `the open row was damaged: ${handoff}`);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

// --- the stage role's contract lint (ticket #478) -----------------------------------

test("doctor: a stage role whose template never states the VERDICT line is a problem; stating it, ok (#478)", () => {
	// The #478 dead end, caught at setup: the role declares `contract: verdict` but its
	// template never shows the model the line the stage state machine parses.
	const cases: Array<{ body: string; want: RegExp; problem: boolean }> = [
		{ body: "Review the design against the rubric and score every item.\n", want: /stage design[\s\S]*never states the VERDICT line/, problem: true },
		{ body: "Review the design.\n\nEnd with VERDICT: APPROVE or VERDICT: CHANGES REQUIRED.\n", want: /ok\s+stage design \(review/, problem: false },
	];
	for (const c of cases) {
		const fx = makeFx(false);
		try {
			writeFileSync(path.join(fx, "repo", ".devloop.json"), JSON.stringify({ stages: [{ name: "design", role: "design-reviewer", at: "review" }] }));
			mkdirSync(path.join(fx, "repo", ".pi", "agents"), { recursive: true });
			writeFileSync(path.join(fx, "repo", ".pi", "agents", "design-reviewer.md"), `---\nname: design-reviewer\ndescription: reviews designs\ncontract: verdict\n---\n${c.body}`);
			const out = runDoctor(fx, []);
			const text = out.stdout + out.stderr;
			assert.match(text, c.want, `the doctor output lacks the pinned line: ${text}`);
			assert.equal(/PROBLEM stage design/.test(text), c.problem, `unexpected problem line state: ${text}`);
		} finally {
			rmSync(fx, { recursive: true, force: true });
		}
	}
});
