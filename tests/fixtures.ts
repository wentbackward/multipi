import { execFileSync, spawn, type ChildProcess, type SpawnOptions } from "node:child_process";
import { closeSync, mkdtempSync, openSync, readSync, readdirSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import type { Stats } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

// --- policy-shim PATH scrub (ticket #369, the #70/#151 posture on the node side) ----------
//
// A dogfood session arms PATH with the policy-shims dir, and an unscrubbed fixture spawn
// died `DENIED oneshot:foreign-repo` (#366's report: 11 docs-decisions deaths). The rule
// is the gate's own (dl_scrub_policy_shims, scripts/lib/common.sh): drop every PATH entry
// whose git or gh is an INTERPRETED script (the 2-byte `#!` magic on the resolved file).
// The shims protect the loop's sessions and must never veto the loop's own verification —
// the posture tests/smoke-lib.sh takes at entry. Compiled binaries, unresolvable entries
// and plain dirs pass through; empty entries drop, as the shell scrub drops them.

function interpretedScript(file: string): boolean {
	// Regular-file first (ticket #375 nit 2): the shell twin's [ -f ] skips FIFOs, devices
	// and dirs, and openSync on a writer-less FIFO blocks forever. statSync mirrors [ -f ].
	let st: Stats;
	try {
		st = statSync(file);
	} catch {
		return false; // absent, dangling or unstatable: never an interpreted shim
	}
	if (!st.isFile()) return false;
	let fd: number | undefined;
	try {
		fd = openSync(file, "r");
		const buf = Buffer.alloc(2);
		const read = readSync(fd, buf, 0, 2, 0);
		return read === 2 && buf.toString("latin1", 0, read) === "#!";
	} catch {
		return false; // absent, unreadable or not a regular file: never an interpreted shim
	} finally {
		if (fd !== undefined) closeSync(fd);
	}
}

/**
 * The PATH scrub: `pathValue` minus every entry whose git or gh resolves to an interpreted
 * script. Pure function; the shell twin is dl_scrub_policy_shims (scripts/lib/common.sh).
 */
export function scrubPolicyShims(pathValue: string): string {
	const kept: string[] = [];
	for (const entry of pathValue.split(":")) {
		if (entry === "") continue;
		let real = "";
		try {
			real = realpathSync(entry);
		} catch {
			real = ""; // unresolvable: the entry passes through untouched
		}
		const drop = real !== "" && ["git", "gh"].some((bin) => interpretedScript(path.join(real, bin)));
		if (!drop) kept.push(entry);
	}
	return kept.join(":");
}

// Armed at import, before the first fixture git can run (#369): every unit file that
// builds fixtures — and every child it spawns — inherits the scrubbed PATH.
if (process.env.PATH !== undefined) {
	process.env.PATH = scrubPolicyShims(process.env.PATH);
}

// --- scratch-root policy (ticket #232, the #224 smoke policy on the node side) -------
//
// Every fixture root is tracked from birth and removed on exit, INT, TERM or HUP.
// A SIGKILL runs nothing, so every import also sweeps multipi-unit-* roots older than
// a day: the backstop for the loop's documented OOM deaths. The sweep spares young
// roots (a live run may own them), foreign prefixes and name-matching files.
// Removal is chmod-then-rm: git's 555 object dirs defeat a plain rm -rf (#224).
// TMPDIR relocates the roots, like it relocates the smoke scratch. No new seam.

const UNIT_PREFIX = "multipi-unit-";
const SWEEP_AGE_MS = 24 * 60 * 60 * 1000; // one day: the #224 sweep age

/** Roots created by THIS process, tracked from the mkdtemp until removal. */
const liveRoots = new Set<string>();

function removeScratchRoot(dir: string): void {
	try {
		execFileSync("chmod", ["-R", "u+w", dir], { stdio: "ignore" });
	} catch { /* already gone, or chmod reached only part; rmSync reports the rest */ }
	try {
		rmSync(dir, { recursive: true, force: true });
	} catch { /* best effort: residue here is the sweep's business, never a crash */ }
}

/**
 * Remove multipi-unit-* roots strictly older than a day under `root` (default: the
 * temp dir). Foreign prefixes and young roots are never touched (#224 discipline).
 */
export function sweepStaleUnitRoots(root: string = tmpdir(), now: number = Date.now()): void {
	let names: string[];
	try {
		names = readdirSync(root);
	} catch {
		return; // no such temp dir: nothing to sweep
	}
	for (const name of names) {
		if (!name.startsWith(UNIT_PREFIX)) continue;
		const full = path.join(root, name);
		let st: Stats;
		try {
			st = statSync(full);
		} catch {
			continue; // vanished between readdir and stat
		}
		if (!st.isDirectory()) continue; // a name-matching FILE is not scratch (#224)
		if (now - st.mtimeMs <= SWEEP_AGE_MS) continue; // young: a live run may own it
		removeScratchRoot(full);
	}
}

function removeLiveRoots(): void {
	for (const dir of liveRoots) removeScratchRoot(dir);
	liveRoots.clear();
}

// The traps and the init sweep, armed once per process at import. The signals keep
// the conventional exits of the smoke traps: 130 INT, 143 TERM, 129 HUP (#224).
sweepStaleUnitRoots();
process.on("exit", removeLiveRoots);
for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143], ["SIGHUP", 129]] as const) {
	process.on(signal, () => {
		removeLiveRoots();
		process.exit(code);
	});
}

export interface Fixture {
	dir: string;       // scratch root
	repo: string;      // main worktree
	origin: string;    // bare origin
	config: string;    // path of .devloop.json
	cleanup: () => void;
}

const sh = (cwd: string, ...args: string[]) =>
	execFileSync("git", args, { cwd, stdio: "pipe" }).toString();

export function makeFixture(configJson: string): Fixture {
	const dir = mkdtempSync(path.join(tmpdir(), UNIT_PREFIX));
	// Tracked BEFORE the first fallible step: a construction failure leaks nothing.
	liveRoots.add(dir);
	const origin = path.join(dir, "origin.git");
	const repo = path.join(dir, "proj");
	execFileSync("git", ["init", "-q", "--bare", origin]);
	execFileSync("git", ["clone", "-q", origin, repo], { stdio: "pipe" });
	sh(repo, "config", "user.email", "t@example.com");
	sh(repo, "config", "user.name", "Test");
	sh(repo, "config", "commit.gpgsign", "false");
	writeFileSync(path.join(repo, "README.md"), "x\n");
	sh(repo, "add", "-A");
	sh(repo, "commit", "-qm", "init");
	sh(repo, "push", "-q", "-u", "origin", "HEAD:main");
	const cfgPath = path.join(repo, ".devloop.json");
	writeFileSync(cfgPath, configJson);
	sh(repo, "add", ".devloop.json");
	sh(repo, "commit", "-qm", "chore: devloop config");
	sh(repo, "push", "-q", "origin", "main");
	return {
		dir,
		repo,
		origin,
		config: cfgPath,
		cleanup: () => {
			removeScratchRoot(dir);
			liveRoots.delete(dir);
		},
	};
}

export const BASE_CONFIG = JSON.stringify({
	base_branch: "main",
	remote: "origin",
	fast_check: "test -f README.md",
	format: "echo formatted {file} >> fmt.log",
	format_extensions: [".txt"],
	checks: [{ name: "unit", command: "true", heavy: false }],
	heavy: { slots: 2, poll_seconds: 1, port_env: "E2E_PORT", port_base: 9100, port_step: 10 },
	stop_gate: { require_clean_tree: true, max_blocks: 5 },
	merge: { method: "squash", delete_branch: true },
});

/**
 * Replace process.kill with a recorder (ticket #171): every signal — liveness probes included —
 * is captured, NONE is delivered, so a test can assert the exact signal traffic of the code under
 * test without any risk of signalling the test runner's own process group (the pid:0 hazard).
 */
export function spyProcessKill(): { calls: Array<{ pid: number; signal: unknown }>; restore: () => void } {
	const real = process.kill;
	const calls: Array<{ pid: number; signal: unknown }> = [];
	(process as unknown as { kill: (...a: unknown[]) => boolean }).kill = ((pid: number, signal?: unknown) => {
		calls.push({ pid, signal: signal ?? 0 });
		return true;
	}) as (...a: unknown[]) => boolean;
	return {
		calls,
		restore: () => {
			(process as unknown as { kill: (...a: unknown[]) => boolean }).kill = ((pid: number, signal?: unknown) =>
				real.call(process, pid, signal as NodeJS.Signals)) as (...a: unknown[]) => boolean;
		},
	};
}

// --- named, bounded spawn/exit guards (ticket #387) -----------------------------------------
//
// A pause leg died opaquely under parallel load: an async spawn 'error' event (ENOENT,
// or EMFILE/EAGAIN when a loaded box refuses the fork) fired while no test was active.
// An 'error' with no listener is an uncaughtException; node --test then reports a
// file-level "test failed" at 1:1 with no named leg. These guards attach the listener,
// bound every verdict with an explicit window, and put the leg's name in the message.

const SPAWN_VERDICT_MS = 10_000; // generous: a loaded box may take seconds to answer a fork

/**
 * Spawn with the 'error' listener attached up front: the promise resolves once the child
 * has spawned, or rejects with a message naming `label`. When the verdict window lapses,
 * the child is SIGKILLed before the rejection, so a late fork cannot orphan (#391). The
 * listener stays for the child's lifetime. A post-verdict 'error' (e.g. from our own kill)
 * is absorbed instead of becoming an uncaughtException that kills the test file.
 */
export function spawnGuarded(
	label: string,
	command: string,
	args: string[],
	opts: SpawnOptions = {},
	verdictMs: number = SPAWN_VERDICT_MS,
	spawnFn: (command: string, args: string[], opts: SpawnOptions) => ChildProcess = spawn,
): Promise<ChildProcess> {
	return new Promise((resolve, reject) => {
		const child = spawnFn(command, args, opts);
		let settled = false;
		const timer = setTimeout(() => {
			if (settled) return;
			settled = true;
			// The fork may still land after the window closes. Kill it now or it
			// orphans — a late `sleep 120` lingering with no promise owning it (#391).
			// Node 24 honours kill() before 'spawn': the pending fork dies with it.
			child.kill("SIGKILL");
			reject(new Error(`${label}: no spawn verdict within ${verdictMs} ms`));
		}, verdictMs);
		child.on("spawn", () => {
			if (settled) return;
			settled = true;
			clearTimeout(timer);
			resolve(child);
		});
		child.on("error", (err: Error) => {
			if (settled) return;
			settled = true;
			clearTimeout(timer);
			reject(new Error(`${label}: spawn failed — ${err.message}`));
		});
	});
}

/**
 * Resolve once `child` exits; reject with a message naming `label` when the child outlives
 * `timeoutMs`. An already-dead child resolves at once — its exit event is spent, so a
 * naive second wait would stall to the timeout instead of resolving.
 */
export function waitForChildExit(label: string, child: ChildProcess, timeoutMs: number): Promise<void> {
	return new Promise((resolve, reject) => {
		if (child.exitCode !== null || child.signalCode !== null) {
			resolve();
			return;
		}
		const onExit = () => {
			clearTimeout(timer);
			resolve();
		};
		const timer = setTimeout(() => {
			child.removeListener("exit", onExit);
			reject(new Error(`${label}: child pid ${String(child.pid)} did not exit within ${timeoutMs} ms`));
		}, timeoutMs);
		child.once("exit", onExit);
	});
}

/**
 * Run `body` against a freshly spawned live child, then guarantee the child is gone:
 * whatever the body does — resolve, reject or throw an assertion — the finally leg
 * SIGKILLs it. Without this, an assertion failing before the exit wait leaves a
 * detached `sleep 120` lingering its full life (#391). Killing an already-exited
 * child returns false and does nothing, so a happy path that already reaped its
 * child pays nothing.
 */
export async function withLiveChild<T>(
	label: string,
	command: string,
	args: string[],
	opts: SpawnOptions,
	body: (child: ChildProcess) => Promise<T>,
): Promise<T> {
	const child = await spawnGuarded(label, command, args, opts);
	try {
		return await body(child);
	} finally {
		child.kill("SIGKILL"); // best effort; an already-dead child makes this a no-op
	}
}
