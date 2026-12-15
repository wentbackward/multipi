import { execFileSync } from "node:child_process";
import { mkdtempSync, readdirSync, rmSync, statSync, writeFileSync } from "node:fs";
import type { Stats } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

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
