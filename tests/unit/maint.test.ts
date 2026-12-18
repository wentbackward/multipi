import assert from "node:assert/strict";
import test from "node:test";
import path from "node:path";
import { execFileSync, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { tmpdir } from "node:os";
import { runGateTrain } from "../../extension/src/gate.ts";
import { runMergeTrain } from "../../extension/src/merge.ts";
import { makeFixture } from "../fixtures.ts";

/**
 * The maintenance lane (ticket #283): `scripts/maint-branch.sh` writes a
 * `dl/maint-<name>-<n>` branch for a job a script does alone — no ticket, no review.
 * The legs here pin the writer (branch, notes, trailer, rounds, no-change exit,
 * failing-command passthrough, name refusal) and the gate's provenance rule (a
 * `dl/maint-*` branch whose single commit lacks the writer's trailer refuses the
 * train before any check; a maint branch joins a ticket branch in one green train
 * that merges).
 */

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(HERE, "..", "..");
const SCRIPTS = path.join(ROOT, "scripts");

const CFG = JSON.stringify({ base_branch: "main", remote: "origin", checks: [{ name: "unit", command: "true", heavy: false }] });

function env(fx: ReturnType<typeof makeFixture>) {
	const fakeBin = path.join(fx.dir, "bin");
	mkdirSync(fakeBin, { recursive: true });
	execFileSync("ln", ["-sf", path.join(ROOT, "tests", "fake-gh"), path.join(fakeBin, "gh")]);
	const tmp = path.join(fx.dir, "tmp");
	mkdirSync(tmp, { recursive: true });
	return {
		MULTIPI_HOME: path.join(fx.dir, "home"),
		MULTIPI_LOCK_DIR: path.join(fx.dir, "locks"),
		FAKE_GH_DIR: path.join(fx.dir, "gh"),
		MULTIPI_GH_SETTLE_SECONDS: "0",
		TMPDIR: tmp,
		PATH: `${fakeBin}:${process.env.PATH}`,
	} as NodeJS.ProcessEnv;
}

const sh = (cwd: string, ...args: string[]) => execFileSync("git", args, { cwd, stdio: "pipe" }).toString();

/** Run maint-branch.sh in the fixture repo; returns the spawn result (rc, stdout, stderr). */
function maint(fx: ReturnType<typeof makeFixture>, name: string, cmd: string[]) {
	return spawnSync("bash", [path.join(SCRIPTS, "maint-branch.sh"), name, "--", ...cmd], {
		cwd: fx.repo,
		env: env(fx),
		encoding: "utf8",
	});
}

/** The refs matching a pattern (short names), in git's own order. */
function refs(fx: ReturnType<typeof makeFixture>, pattern: string): string[] {
	return sh(fx.repo, "for-each-ref", "--format=%(refname:short)", pattern)
		.split("\n")
		.map((s) => s.trim())
		.filter(Boolean);
}

const notePath = (fx: ReturnType<typeof makeFixture>, branch: string) =>
	path.join(fx.dir, "home", "proj", "notes", `pr-${branch.replaceAll("/", "_")}.md`);

/** Push a hand-made branch (the forged-writer shape): one file, one commit message per commit. */
function pushHandmade(fx: ReturnType<typeof makeFixture>, name: string, file: string, content: string, messages: string[]) {
	sh(fx.repo, "checkout", "-qb", name, "origin/main");
	for (let i = 0; i < messages.length; i++) {
		writeFileSync(path.join(fx.repo, file), i === 0 ? content : `${content} more\n`);
		sh(fx.repo, "add", "-A");
		execFileSync("git", ["commit", "-qm", messages[i]], { cwd: fx.repo, stdio: "pipe" });
	}
	sh(fx.repo, "push", "-q", "-u", "origin", name);
	sh(fx.repo, "checkout", "-q", "main");
}

test("maint-branch.sh writes ONE commit with the writer trailer, pushes the branch and writes the PR notes", () => {
	const fx = makeFixture(CFG);
	try {
		const r = maint(fx, "archive", ["sh", "-c", "echo hello > out.txt"]);
		assert.equal(r.status, 0, `stderr: ${r.stderr}`);
		// The branch: exactly one commit on the base, carrying the writer trailer.
		assert.deepEqual(refs(fx, "refs/remotes/origin/dl/maint-*"), ["origin/dl/maint-archive-1"]);
		assert.equal(sh(fx.repo, "rev-list", "--count", "origin/main..origin/dl/maint-archive-1").trim(), "1");
		const msg = sh(fx.repo, "log", "-1", "--format=%B", "origin/dl/maint-archive-1");
		assert.match(msg, /^chore\(maint\): archive\b/m);
		assert.ok(msg.includes("Maintenance-Branch: dl/maint-archive-1"), `the commit carries no writer trailer:\n${msg}`);
		// The command's change rode the commit.
		assert.equal(sh(fx.repo, "show", "origin/dl/maint-archive-1:out.txt"), "hello\n");
		// The PR notes file merge-train.sh reads: a title line first.
		const note = notePath(fx, "dl/maint-archive-1");
		assert.ok(existsSync(note), `the notes file ${note} is missing`);
		assert.ok(readFileSync(note, "utf8").startsWith("chore(maint): archive"), "the notes file must open with the PR title");
		// The temporary worktree is gone — a writer that leaks one wedges the repo's worktree list.
		assert.deepEqual(readdirSync(path.join(fx.dir, "tmp")).filter((d) => d.startsWith("multipi-maint.")), []);
	} finally { fx.cleanup(); }
});

test("maint-branch.sh exits 1 and writes no branch, no notes when the command changes nothing", () => {
	const fx = makeFixture(CFG);
	try {
		const r = maint(fx, "noop", ["true"]);
		assert.equal(r.status, 1, `a no-change run must exit 1 (got ${r.status}); stderr: ${r.stderr}`);
		assert.deepEqual(refs(fx, "refs/heads/dl/maint-*"), [], "a no-change run leaves no local branch");
		assert.deepEqual(refs(fx, "refs/remotes/origin/dl/maint-*"), [], "a no-change run leaves no remote branch");
		assert.ok(!existsSync(notePath(fx, "dl/maint-noop-1")), "a no-change run writes no notes file");
		assert.deepEqual(readdirSync(path.join(fx.dir, "tmp")).filter((d) => d.startsWith("multipi-maint.")), []);
	} finally { fx.cleanup(); }
});

test("maint-branch.sh passes a failing command's exit code through and writes nothing", () => {
	const fx = makeFixture(CFG);
	try {
		const r = maint(fx, "broken", ["sh", "-c", "echo partial > out.txt; exit 7"]);
		assert.equal(r.status, 7, `the command's rc must ride through (got ${r.status ?? "spawn error"})`);
		assert.deepEqual(refs(fx, "refs/heads/dl/maint-*"), [], "a failed command leaves no local branch");
		assert.deepEqual(refs(fx, "refs/remotes/origin/dl/maint-*"), [], "a failed command leaves no remote branch");
		assert.ok(!existsSync(notePath(fx, "dl/maint-broken-1")), "a failed command writes no notes file");
	} finally { fx.cleanup(); }
});

test("maint-branch.sh: the second write under the same name takes the next round number", () => {
	const fx = makeFixture(CFG);
	try {
		const a = maint(fx, "job", ["sh", "-c", "echo a > a.txt"]);
		assert.equal(a.status, 0, a.stderr);
		const b = maint(fx, "job", ["sh", "-c", "echo b > b.txt"]);
		assert.equal(b.status, 0, b.stderr);
		assert.deepEqual(
			refs(fx, "refs/remotes/origin/dl/maint-job-*").sort(),
			["origin/dl/maint-job-1", "origin/dl/maint-job-2"],
			"each write takes a fresh round; a reused name collides",
		);
	} finally { fx.cleanup(); }
});

test("maint-branch.sh refuses a name that is not a plain slug", () => {
	const fx = makeFixture(CFG);
	try {
		const r = maint(fx, "bad/name", ["true"]);
		assert.equal(r.status, 2, `a malformed name is a usage refusal (got ${r.status ?? "spawn error"})`);
		assert.deepEqual(refs(fx, "refs/remotes/origin/dl/maint-*"), []);
	} finally { fx.cleanup(); }
});

test("gate: a maintenance branch joins a ticket branch in ONE green train, and the train merges", async () => {
	const fx = makeFixture(CFG);
	try {
		const e = env(fx);
		sh(fx.repo, "checkout", "-qb", "feat/1-a", "origin/main");
		writeFileSync(path.join(fx.repo, "a.txt"), "a\n");
		sh(fx.repo, "add", "-A");
		sh(fx.repo, "commit", "-qm", "feat: a (Refs #1)");
		sh(fx.repo, "push", "-q", "-u", "origin", "feat/1-a");
		sh(fx.repo, "checkout", "-q", "main");
		const noteDir = path.join(fx.dir, "home", "proj", "notes");
		mkdirSync(noteDir, { recursive: true });
		writeFileSync(notePath(fx, "feat/1-a"), "feat: a (#1)\n\n## Summary\nx\n\nCloses #1\n");
		const w = maint(fx, "journal", ["sh", "-c", "echo j > j.txt"]);
		assert.equal(w.status, 0, w.stderr);
		// The gate accepts the lane branch with no ticket: the train is green...
		const gate = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a", "dl/maint-journal-1"], env: e });
		assert.equal(gate.status, "green", gate.tail);
		// ...and the merge carries both, the maint commit with no ticket to book.
		const out = await runMergeTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a", "dl/maint-journal-1"], env: e });
		assert.equal(out.status, "merged", out.tail);
		assert.deepEqual(out.merged, ["feat/1-a", "dl/maint-journal-1"]);
		assert.equal(sh(fx.repo, "show", "origin/main:j.txt"), "j\n");
		assert.equal(sh(fx.repo, "show", "origin/main:a.txt"), "a\n");
	} finally { fx.cleanup(); }
});

test("gate: a dl/maint-* branch whose commit lacks the writer trailer refuses the train before any check runs", async () => {
	const marker = path.join(tmpdir(), `multipi-maint-marker-${process.pid}-1-${Date.now()}`);
	const fx = makeFixture(JSON.stringify({ base_branch: "main", remote: "origin", checks: [{ name: "unit", command: `touch ${marker}`, heavy: false }] }));
	try {
		pushHandmade(fx, "dl/maint-forged-1", "f.txt", "x\n", ["chore: hand-made"]);
		const out = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["dl/maint-forged-1"], env: env(fx) });
		assert.equal(out.exitCode, 2, `the forged branch must refuse (rc 2), got ${out.exitCode}: ${out.tail}`);
		assert.ok(out.tail.includes("dl/maint-forged-1"), `the refusal must name the branch: ${out.tail}`);
		assert.ok(out.tail.includes("maint-branch.sh"), `the refusal must name the writer: ${out.tail}`);
		assert.ok(!existsSync(marker), "the refusal precedes every check — no check ran");
	} finally { fx.cleanup(); }
});

test("gate: a dl/maint-* branch with the trailer but more than one commit on the base refuses", async () => {
	const marker = path.join(tmpdir(), `multipi-maint-marker-${process.pid}-2-${Date.now()}`);
	const fx = makeFixture(JSON.stringify({ base_branch: "main", remote: "origin", checks: [{ name: "unit", command: `touch ${marker}`, heavy: false }] }));
	try {
		// The trailer alone is not enough: the writer's branch carries ONE commit.
		pushHandmade(fx, "dl/maint-many-1", "f.txt", "x\n", ["chore: one", "chore(maint): two\n\nMaintenance-Branch: dl/maint-many-1"]);
		const out = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["dl/maint-many-1"], env: env(fx) });
		assert.equal(out.exitCode, 2, `a multi-commit lane branch must refuse (rc 2), got ${out.exitCode}: ${out.tail}`);
		assert.ok(out.tail.includes("dl/maint-many-1"), `the refusal must name the branch: ${out.tail}`);
		assert.ok(!existsSync(marker), "the refusal precedes every check — no check ran");
	} finally { fx.cleanup(); }
});