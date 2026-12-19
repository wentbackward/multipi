// Net-delta stacking pins for gate-train (ticket #425).
//
// What each test prevents:
//   1. the ticket's structural bug: a branch that merged origin/main (the v2 escape
//      pattern) refused the train with "TRAIN rebase conflict" even though main had
//      not moved — the commit replay met contradictory hunks. The stack must fold
//      the branch's NET delta instead, so the merge commit is no obstacle;
//   2. a plain stale-base branch (never merged the base) must keep stacking — the
//      net-delta shape must not regress the ordinary case;
//   3. the decisions-journal chronological union must keep auto-resolving an
//      interleaved journal on top of the new stacking shape;
//   4. the net-delta commit failing (a pre-commit hook that exits 1, a missing
//      identity) must REFUSE the train — never a green record naming a gated head
//      that lacks the branch, never the train ref forced back onto the previous head.

import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const GATE_TRAIN = path.join(REPO, "scripts", "gate-train.sh");

function drop(dir: string): void {
	rmSync(dir, { recursive: true, force: true });
}

function run(cmd: string[], cwd: string, env: NodeJS.ProcessEnv): void {
	const res = spawnSync(cmd[0], cmd.slice(1), { cwd, env, encoding: "utf8" });
	assert.equal(res.status, 0, `${cmd.join(" ")} failed: ${res.stderr ?? ""}`);
}

/**
 * The gate environment, standalone (the gate-train-temp-hygiene fixture's shape): a
 * scratch repo with a bare origin, one trivially-green check, fake-gh on PATH,
 * scrubbed policy shims, isolated MULTIPI_HOME.
 */
function gateEnv(root: string): { project: string; env: NodeJS.ProcessEnv } {
	const w = path.join(root, "w");
	for (const d of [path.join(w, "bin"), path.join(w, "home"), path.join(w, "locks")]) {
		mkdirSync(d, { recursive: true });
	}
	const scrub = spawnSync(
		"/bin/bash",
		["-c", `. ${REPO}/scripts/lib/common.sh && dl_scrub_policy_shims "$PATH"`],
		{ encoding: "utf8" },
	);
	assert.equal(scrub.status, 0, "the policy-shim scrub must run");
	const env: NodeJS.ProcessEnv = {
		...process.env,
		MULTIPI_HOME: path.join(w, "home"),
		MULTIPI_LOCK_DIR: path.join(w, "locks"),
		MULTIPI_GH_SETTLE_SECONDS: "0",
		FAKE_GH_DIR: path.join(w, "gh"),
		GIT_CONFIG_GLOBAL: path.join(w, "gitconfig"),
		PATH: `${path.join(w, "bin")}:${scrub.stdout.trim()}`,
	};
	run(["git", "config", "--global", "user.name", "tester"], w, env);
	run(["git", "config", "--global", "user.email", "tester@example.invalid"], w, env);
	run(["git", "config", "--global", "init.defaultBranch", "main"], w, env);
	run(["ln", "-s", path.join(REPO, "tests", "fake-gh"), path.join(w, "bin", "gh")], w, env);
	const project = path.join(w, "project");
	run(["git", "init", "-q", "--bare", path.join(w, "origin.git")], w, env);
	spawnSync("git", ["clone", "-q", path.join(w, "origin.git"), project], { cwd: w, env });
	writeFileSync(path.join(project, "src.txt"), "line one\n");
	run(["git", "add", "."], project, env);
	run(["git", "commit", "-q", "-m", "chore: start"], project, env);
	run(["git", "push", "-q", "origin", "main"], project, env);
	writeFileSync(
		path.join(project, ".devloop.json"),
		JSON.stringify({
			base_branch: "main",
			checks: [{ name: "ok", command: "true", heavy: false }],
			heavy: { slots: 2, poll_seconds: 1 },
		}),
	);
	run(["git", "add", "-A"], project, env);
	run(["git", "commit", "-q", "-m", "test: fixture"], project, env);
	run(["git", "push", "-q", "origin", "main"], project, env);
	return { project, env };
}

interface GateResult {
	rc: number;
	out: string;
}

function gate(project: string, env: NodeJS.ProcessEnv, ...branches: string[]): GateResult {
	const res = spawnSync("/bin/bash", [GATE_TRAIN, ...branches], { cwd: project, env, encoding: "utf8" });
	return { rc: res.status ?? -1, out: (res.stdout ?? "") + (res.stderr ?? "") };
}

/** The content of PATH at the stacked ref train-<branch>, read through the project repo. */
function stackedFile(project: string, env: NodeJS.ProcessEnv, branch: string, file: string): string {
	const res = spawnSync("git", ["show", `train-${branch}:${file}`], { cwd: project, env, encoding: "utf8" });
	assert.equal(res.status, 0, `git show train-${branch}:${file} failed: ${res.stderr ?? ""}`);
	return res.stdout ?? "";
}

test("a branch carrying a merge commit of the base stacks green", (t) => {
	const root = mkdtempSync(path.join(tmpdir(), "r425-merge-"));
	try {
		const { project, env } = gateEnv(root);
		// The fixture the ticket burned two rebuild rounds on: the branch edits a line,
		// main moves on the SAME line, the branch merges main to escape (resolving both
		// sides by hand), and main does NOT move again.
		writeFileSync(path.join(project, "target.txt"), "alpha\nbeta\ngamma\n");
		run(["git", "add", "target.txt"], project, env);
		run(["git", "commit", "-q", "-m", "chore: target fixture"], project, env);
		run(["git", "push", "-q", "origin", "main"], project, env);
		run(["git", "checkout", "-q", "-b", "feat/425-merge", "origin/main"], project, env);
		writeFileSync(path.join(project, "target.txt"), "alpha\nbeta-b\ngamma\n");
		run(["git", "commit", "-q", "-am", "feat: beta-b (Refs #425)"], project, env);
		run(["git", "checkout", "-q", "main"], project, env);
		writeFileSync(path.join(project, "target.txt"), "alpha\nbeta-m\ngamma\n");
		run(["git", "commit", "-q", "-am", "feat: beta-m on main"], project, env);
		run(["git", "push", "-q", "origin", "main"], project, env);
		run(["git", "checkout", "-q", "feat/425-merge"], project, env);
		const merge = spawnSync("git", ["merge", "origin/main"], { cwd: project, env, encoding: "utf8" });
		assert.equal(merge.status, 1, "the fixture merge must conflict — the fixture is not the shape it claims");
		writeFileSync(path.join(project, "target.txt"), "alpha\nbeta-bm\ngamma\n");
		run(["git", "add", "target.txt"], project, env);
		run(["git", "commit", "-q", "-m", "merge: resolve both sides"], project, env);
		run(["git", "push", "-q", "-u", "origin", "feat/425-merge"], project, env);

		const res = gate(project, env, "feat/425-merge");
		assert.equal(
			res.rc,
			0,
			`a branch carrying a merge commit of the base must stack GREEN — got rc ${res.rc}:\n${res.out}`,
		);
		assert.match(res.out, /TRAIN GREEN/);
		assert.equal(
			stackedFile(project, env, "feat/425-merge", "target.txt"),
			"alpha\nbeta-bm\ngamma\n",
			"the stacked tree must carry the branch's merged resolution",
		);
		t.diagnostic("merge-commit branch stacked green");
	} finally {
		drop(root);
	}
});

test("a plain stale-base branch still stacks", (t) => {
	const root = mkdtempSync(path.join(tmpdir(), "r425-stale-"));
	try {
		const { project, env } = gateEnv(root);
		// The branch leaves an old main and NEVER merges it; main moves on in the
		// meantime. The net delta (old base .. branch) must land on the latest base.
		run(["git", "checkout", "-q", "-b", "feat/425-stale", "HEAD~1"], project, env);
		writeFileSync(path.join(project, "fresh.txt"), "from the stale base\n");
		run(["git", "add", "fresh.txt"], project, env);
		run(["git", "commit", "-q", "-m", "feat: stale-base work (Refs #425)"], project, env);
		run(["git", "push", "-q", "-u", "origin", "feat/425-stale"], project, env);
		run(["git", "checkout", "-q", "main"], project, env);
		writeFileSync(path.join(project, "other.txt"), "main moved\n");
		run(["git", "add", "other.txt"], project, env);
		run(["git", "commit", "-q", "-m", "chore: main moves"], project, env);
		run(["git", "push", "-q", "origin", "main"], project, env);

		const res = gate(project, env, "feat/425-stale");
		assert.equal(res.rc, 0, `a plain stale-base branch must stack GREEN — got rc ${res.rc}:\n${res.out}`);
		assert.match(res.out, /TRAIN GREEN/);
		assert.equal(stackedFile(project, env, "feat/425-stale", "fresh.txt"), "from the stale base\n");
		t.diagnostic("stale-base branch stacked green");
	} finally {
		drop(root);
	}
});

test("the journal union auto-resolve still resolves an interleaved journal", (t) => {
	const root = mkdtempSync(path.join(tmpdir(), "r425-union-"));
	try {
		const { project, env } = gateEnv(root);
		mkdirSync(path.join(project, "docs"), { recursive: true });
		writeFileSync(path.join(project, "docs", "DECISIONS.md"), "# Decisions\n- 2026-01-01 — base entry\n");
		run(["git", "add", "-A"], project, env);
		run(["git", "commit", "-q", "-m", "docs: journal fixture"], project, env);
		run(["git", "push", "-q", "origin", "main"], project, env);
		// Two branches append interleaved dates to the same tail (the #134 fixture
		// shape): the upper branch collides with the lower one's stacked append.
		run(["git", "checkout", "-q", "-b", "feat/425-union-a", "origin/main"], project, env);
		writeFileSync(
			path.join(project, "docs", "DECISIONS.md"),
			"# Decisions\n- 2026-01-01 — base entry\n- 2026-01-05 — branch A entry\n",
		);
		run(["git", "commit", "-q", "-am", "docs: A entry (Refs #425)"], project, env);
		run(["git", "push", "-q", "-u", "origin", "feat/425-union-a"], project, env);
		run(["git", "checkout", "-q", "-b", "feat/425-union-b", "origin/main"], project, env);
		writeFileSync(
			path.join(project, "docs", "DECISIONS.md"),
			"# Decisions\n- 2026-01-01 — base entry\n- 2026-01-03 — branch B early entry\n- 2026-01-07 — branch B late entry\n",
		);
		run(["git", "commit", "-q", "-am", "docs: B entries (Refs #425)"], project, env);
		run(["git", "push", "-q", "-u", "origin", "feat/425-union-b"], project, env);

		const res = gate(project, env, "feat/425-union-a", "feat/425-union-b");
		assert.equal(res.rc, 0, `an interleaved journal must auto-resolve — got rc ${res.rc}:\n${res.out}`);
		assert.match(
			res.out,
			/auto-resolved: decisions-chronological-union on docs\/DECISIONS\.md/,
			`the union resolution must be logged:\n${res.out}`,
		);
		assert.equal(
			stackedFile(project, env, "feat/425-union-b", "docs/DECISIONS.md"),
			"# Decisions\n- 2026-01-01 — base entry\n- 2026-01-03 — branch B early entry\n- 2026-01-05 — branch A entry\n- 2026-01-07 — branch B late entry\n",
			"the resolved journal must be the chronological union",
		);
		t.diagnostic("journal union resolved on the net-delta stack");
	} finally {
		drop(root);
	}
});

test("a failing net-delta commit refuses the train — never a false green", (t) => {
	const root = mkdtempSync(path.join(tmpdir(), "r425-hook-"));
	try {
		const { project, env } = gateEnv(root);
		writeFileSync(path.join(project, "hooked.txt"), "before\n");
		run(["git", "add", "hooked.txt"], project, env);
		run(["git", "commit", "-q", "-m", "chore: hook fixture"], project, env);
		run(["git", "push", "-q", "origin", "main"], project, env);
		run(["git", "checkout", "-q", "-b", "feat/425-hook", "origin/main"], project, env);
		writeFileSync(path.join(project, "hooked.txt"), "after\n");
		run(["git", "commit", "-q", "-am", "feat: hooked work (Refs #425)"], project, env);
		run(["git", "push", "-q", "-u", "origin", "feat/425-hook"], project, env);
		run(["git", "checkout", "-q", "main"], project, env);

		// A pre-commit hook that exits 1: the gate's net-delta commit MUST fail. Installed
		// after every fixture commit, so only the gate's own commit trips it.
		const hook = path.join(project, ".git", "hooks", "pre-commit");
		mkdirSync(path.dirname(hook), { recursive: true });
		writeFileSync(hook, "#!/bin/sh\nexit 1\n");
		chmodSync(hook, 0o755);

		const baseHead = spawnSync("git", ["rev-parse", "origin/main"], { cwd: project, env, encoding: "utf8" }).stdout?.trim();
		const res = gate(project, env, "feat/425-hook");

		// The refuse contract: rc 3, the pinned token, and NO green record anywhere.
		assert.equal(
			res.rc,
			3,
			`a failing net-delta commit must refuse the train with rc 3 — got rc ${res.rc}:\n${res.out}`,
		);
		assert.match(res.out, /TRAIN rebase conflict at feat\/425-hook/);
		assert.doesNotMatch(res.out, /TRAIN GREEN/);
		const home = env.MULTIPI_HOME as string;
		const last = readFileSync(path.join(home, path.basename(project), "gate-last.txt"), "utf8");
		assert.match(last, /^result=red \S* detail=rebase-conflict-at-feat\/425-hook/m, `the record must be red:\n${last}`);
		// The train ref must never be forced onto the previous head (the base): either it
		// was not written, or it is not the base oid. On a commit failure the old fall-through
		// forced it to the base and ran checks on the dirty staged tree.
		const trainRef = spawnSync("git", ["rev-parse", "-q", "--verify", "train-feat/425-hook"], {
			cwd: project,
			env,
			encoding: "utf8",
		});
		assert.ok(
			trainRef.status !== 0 || trainRef.stdout.trim() !== baseHead,
			`the train ref must never sit on the previous head (${baseHead}):\n${res.out}`,
		);
		t.diagnostic("failing net-delta commit refused the train");
	} finally {
		drop(root);
	}
});
