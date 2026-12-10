/**
 * A stage's `prepare` step (spec 2026-12-09 §2.2): the shell command the TOOL runs before
 * the stage child, in its own process group, bounded, with the trusted files taken from
 * the base. Pure node.
 */
import { execFileSync, spawn } from "node:child_process";
import { closeSync, mkdirSync, openSync, readFileSync, readdirSync, rmSync } from "node:fs";
import path from "node:path";
import { killGroup } from "./child.ts";
import { matchesAny } from "./stages.ts";

/** A fresh, empty directory (an earlier run's content is removed). */
export function freshDir(dir: string): string {
	rmSync(dir, { recursive: true, force: true });
	mkdirSync(dir, { recursive: true });
	return dir;
}

/** Every file under `dir`, relative, sorted (the stage inputs the brief lists). */
export function listFiles(dir: string): string[] {
	const out: string[] = [];
	const walk = (rel: string): void => {
		let entries;
		try {
			entries = readdirSync(path.join(dir, rel), { withFileTypes: true });
		} catch {
			return;
		}
		for (const e of entries) {
			const p = rel ? `${rel}/${e.name}` : e.name;
			if (e.isDirectory()) walk(p);
			else out.push(p);
		}
	};
	walk("");
	return out.sort();
}

/**
 * The trust rule: write the `trusted_paths` files AS THEY ARE ON THE BASE into a fresh
 * `dir` (file modes kept, via `git archive`). The branch under review can change its own
 * copy of a capture script; it cannot change this one. Returns the files written (none
 * when no base file matches a glob). Throws when git or tar fails — the caller treats
 * that as a failed prepare.
 */
export function materializeTrusted(root: string, base: string, globs: readonly string[], dir: string): string[] {
	freshDir(dir);
	const all = execFileSync("git", ["-C", root, "ls-tree", "-r", "-z", "--name-only", base], { stdio: ["ignore", "pipe", "ignore"], maxBuffer: 64 * 1024 * 1024 })
		.toString()
		.split("\0")
		.filter(Boolean);
	const files = all.filter((f) => matchesAny(f, globs)).sort();
	if (files.length === 0) return [];
	const tarball = execFileSync("git", ["-C", root, "archive", "--format=tar", base, "--", ...files], { stdio: ["ignore", "pipe", "ignore"], maxBuffer: 256 * 1024 * 1024 });
	execFileSync("tar", ["-x", "-C", dir], { input: tarball, stdio: ["pipe", "ignore", "ignore"] });
	return files;
}

export interface PrepareResult {
	ok: boolean;
	timedOut: boolean;
	aborted: boolean;
	exitCode: number;
	/** The last lines of the prepare log (the must-fix finding of a failed round). */
	tail: string;
}

export interface PrepareOpts {
	command: string;
	cwd: string;
	env: NodeJS.ProcessEnv;
	/** Combined stdout+stderr of the command. */
	logPath: string;
	/** The cap (`prepare_seconds`). */
	seconds: number;
	/** Path of heavy.sh when the command is routed through the heavy queue (`prepare_heavy`). */
	heavy?: string;
	signal?: AbortSignal;
	onSpawn?: (pid: number | undefined) => void;
	/** Grace between SIGTERM and SIGKILL of the group (default 5 s). */
	killGraceMs?: number;
}

const tailOf = (logPath: string, n = 40): string => {
	try {
		return readFileSync(logPath, "utf8").split("\n").filter((l) => l.trim()).slice(-n).join("\n");
	} catch {
		return "";
	}
};

/**
 * Run the prepare command in its OWN process group. A timeout or an abort kills the whole
 * group (SIGTERM, then SIGKILL after the grace); on every exit the group is swept, so a
 * prepare leaves no process behind. Never rejects.
 */
export function runPrepare(o: PrepareOpts): Promise<PrepareResult> {
	return new Promise((resolve) => {
		mkdirSync(path.dirname(o.logPath), { recursive: true });
		const fd = openSync(o.logPath, "w");
		const argv = o.heavy ? [o.heavy, "bash", "-c", o.command] : ["bash", "-c", o.command];
		let timedOut = false;
		let aborted = false;
		let settled = false;
		const proc = spawn(argv[0], argv.slice(1), { cwd: o.cwd, env: o.env, detached: true, stdio: ["ignore", fd, fd] });
		closeSync(fd);
		const pid = proc.pid;
		o.onSpawn?.(pid);
		const grace = o.killGraceMs ?? 5_000;
		let killTimer: NodeJS.Timeout | undefined;
		const kill = (): void => {
			if (pid === undefined) return;
			killGroup(pid, "SIGTERM");
			killTimer = setTimeout(() => killGroup(pid, "SIGKILL"), grace);
		};
		const cap = setTimeout(() => {
			timedOut = true;
			kill();
		}, o.seconds * 1000);
		const onAbort = (): void => {
			aborted = true;
			kill();
		};
		if (o.signal?.aborted) onAbort();
		else o.signal?.addEventListener("abort", onAbort, { once: true });
		const finish = (exitCode: number): void => {
			if (settled) return;
			settled = true;
			clearTimeout(cap);
			if (killTimer) clearTimeout(killTimer);
			o.signal?.removeEventListener("abort", onAbort);
			if (pid !== undefined) killGroup(pid, "SIGKILL"); // sweep survivors of the group
			resolve({ ok: exitCode === 0 && !timedOut && !aborted, timedOut, aborted, exitCode, tail: tailOf(o.logPath) });
		};
		proc.on("error", () => finish(127));
		proc.on("exit", (code, sig) => finish(code ?? (sig ? 128 : 1)));
	});
}
