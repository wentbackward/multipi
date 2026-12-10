import assert from "node:assert/strict";
import test from "node:test";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { freshDir, listFiles, materializeTrusted, runPrepare } from "../../extension/src/stageprep.ts";
import { makeFixture, BASE_CONFIG } from "../fixtures.ts";

const scratch = (): string => mkdtempSync(path.join(tmpdir(), "stageprep-"));
const alive = (pid: number): boolean => {
	try {
		process.kill(pid, 0);
		return true;
	} catch {
		return false;
	}
};
/** Bounded wait for a pid to be gone. */
async function gone(pid: number, ms = 5000): Promise<boolean> {
	const end = Date.now() + ms;
	while (alive(pid) && Date.now() < end) await new Promise((r) => setTimeout(r, 50));
	return !alive(pid);
}

test("freshDir empties an existing directory; listFiles is recursive, relative and sorted", () => {
	const d = path.join(scratch(), "out");
	mkdirSync(path.join(d, "sub"), { recursive: true });
	writeFileSync(path.join(d, "b.txt"), "b");
	writeFileSync(path.join(d, "sub", "a.png"), "a");
	assert.deepEqual(listFiles(d), ["b.txt", "sub/a.png"]);
	freshDir(d);
	assert.deepEqual(listFiles(d), []);
	assert.deepEqual(listFiles(path.join(d, "missing")), []);
});

test("runPrepare: a command that succeeds — ok, the seams reach it, the log is written", async () => {
	const d = scratch();
	const r = await runPrepare({ command: 'echo "out=$MULTIPI_STAGE_OUT"; pwd', cwd: d, env: { ...process.env, MULTIPI_STAGE_OUT: "/x/out" }, logPath: path.join(d, "logs", "p.log"), seconds: 20 });
	assert.deepEqual([r.ok, r.timedOut, r.aborted, r.exitCode], [true, false, false, 0]);
	assert.match(r.tail, /out=\/x\/out/);
	assert.ok(readFileSync(path.join(d, "logs", "p.log"), "utf8").includes(d), "it ran in the given cwd");
});

test("runPrepare: a failing command is not ok and its log tail is returned", async () => {
	const d = scratch();
	const r = await runPrepare({ command: "echo capture exploded >&2; exit 7", cwd: d, env: process.env, logPath: path.join(d, "p.log"), seconds: 20 });
	assert.deepEqual([r.ok, r.timedOut, r.exitCode], [false, false, 7]);
	assert.match(r.tail, /capture exploded/);
});

test("runPrepare: a timeout kills the whole process group — no process is left behind", async () => {
	const d = scratch();
	const pidFile = path.join(d, "bg.pid");
	// A TERM-immune background grandchild plus a foreground sleep: only a group SIGKILL clears both.
	const command = `bash -c 'trap "" TERM; sleep 300' & echo $! > ${pidFile}; sleep 300`;
	const r = await runPrepare({ command, cwd: d, env: process.env, logPath: path.join(d, "p.log"), seconds: 0.5, killGraceMs: 300 });
	assert.deepEqual([r.ok, r.timedOut], [false, true]);
	const bg = Number(readFileSync(pidFile, "utf8").trim());
	assert.ok(await gone(bg), `the background grandchild ${bg} survived the timeout`);
});

test("runPrepare: an abort stops it and reports aborted", async () => {
	const d = scratch();
	const ac = new AbortController();
	let pid: number | undefined;
	const p = runPrepare({ command: "sleep 300", cwd: d, env: process.env, logPath: path.join(d, "p.log"), seconds: 60, signal: ac.signal, killGraceMs: 300, onSpawn: (x) => { pid = x; } });
	setTimeout(() => ac.abort(), 200);
	const r = await p;
	assert.deepEqual([r.ok, r.aborted, r.timedOut], [false, true, false]);
	assert.ok(pid !== undefined && (await gone(pid)));
});

test("materializeTrusted: the BASE version of the matching files, modes kept, in a fresh directory", () => {
	const fx = makeFixture(BASE_CONFIG);
	const git = (...a: string[]) => execFileSync("git", ["-C", fx.repo, ...a], { stdio: "pipe" });
	try {
		mkdirSync(path.join(fx.repo, "scripts"), { recursive: true });
		writeFileSync(path.join(fx.repo, "scripts", "capture.sh"), "#!/bin/sh\necho BASE\n", { mode: 0o755 });
		writeFileSync(path.join(fx.repo, "scripts", "other.txt"), "not trusted\n");
		git("add", "-A");
		git("commit", "-qm", "base scripts");
		git("checkout", "-qb", "feat/1-x");
		writeFileSync(path.join(fx.repo, "scripts", "capture.sh"), "#!/bin/sh\necho BRANCH\n");
		git("commit", "-qam", "the branch rewrites the capture script");
		const dir = path.join(fx.dir, "trusted");
		mkdirSync(dir);
		writeFileSync(path.join(dir, "stale.txt"), "from an earlier run");
		assert.deepEqual(materializeTrusted(fx.repo, "main", ["scripts/*.sh"], dir), ["scripts/capture.sh"]);
		assert.match(readFileSync(path.join(dir, "scripts", "capture.sh"), "utf8"), /BASE/);
		assert.ok((statSync(path.join(dir, "scripts", "capture.sh")).mode & 0o111) !== 0, "the executable bit is kept");
		assert.ok(!existsSync(path.join(dir, "scripts", "other.txt")), "only the matching files");
		assert.ok(!existsSync(path.join(dir, "stale.txt")), "the directory is fresh");
		assert.deepEqual(materializeTrusted(fx.repo, "main", ["nothing/*"], dir), []);
	} finally { fx.cleanup(); }
});
