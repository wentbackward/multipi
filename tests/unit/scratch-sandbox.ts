// Scratch-root policy for the fixtures-scratch test file (ticket #232, fix round).
//
// The test's own sandboxes use a dedicated i232-scratch- prefix. A runner SIGKILLed
// mid-file (this ticket's own failure class) leaves them behind — the defect class the
// ticket closes, at the test file's scale. This module sweeps aged i232-scratch-* roots
// at import: the fixtures-library geometry (#224 age rule, directory-only, chmod-then-rm)
// applied to this prefix. It lives in its own file because a test file's import runs its
// whole test body — the liveness-worker.ts reasoning, applied here.
import { execFileSync } from "node:child_process";
import { readdirSync, rmSync, statSync } from "node:fs";
import type { Stats } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

/** The sandbox roots of tests/unit/fixtures-scratch.test.ts. */
export const SANDBOX_PREFIX = "i232-scratch-";

const SWEEP_AGE_MS = 24 * 60 * 60 * 1000; // one day: the #224 sweep age

function removeScratchRoot(dir: string): void {
	try {
		execFileSync("chmod", ["-R", "u+w", dir], { stdio: "ignore" });
	} catch { /* already gone, or chmod reached only part; rmSync reports the rest */ }
	try {
		rmSync(dir, { recursive: true, force: true });
	} catch { /* best effort: residue here is the next sweep's business, never a crash */ }
}

/**
 * Remove i232-scratch-* roots strictly older than a day under `root` (default: the
 * temp dir). Young roots and name-matching files are never touched (#224 discipline).
 */
function sweepStaleSandboxRoots(root: string = tmpdir(), now: number = Date.now()): void {
	let names: string[];
	try {
		names = readdirSync(root);
	} catch {
		return; // no such temp dir: nothing to sweep
	}
	for (const name of names) {
		if (!name.startsWith(SANDBOX_PREFIX)) continue;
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

// Armed once per process at import: the backstop for a runner killed mid-file.
sweepStaleSandboxRoots();