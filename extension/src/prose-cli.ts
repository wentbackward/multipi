/**
 * The shell's entry to the prose lint (spec 2026-12-13-plain-language §3, ticket #204):
 * `node prose-cli.ts [--diff <base>] <file>...` lints the given files with the
 * configured `prose` rules (config.ts) through the ONE engine (prose.ts lintProse) and
 * prints one `<file>:<line>: <rule>: <quote>` line per finding. This module is glue
 * only — argument parsing, the config read, the diff filter, the output.
 *
 * `--diff <base>` reports only the findings whose unit span [line, endLine] touches a
 * line the working tree ADDS OR CHANGES against <base> — a sentence counts as changed
 * when any of its lines changed (spec §3). Untracked files count as wholly new (every
 * line added); a file the working tree deleted is skipped (nothing to lint); a path
 * that exists neither in the working tree nor on <base> is a usage error.
 *
 * rc 0 clean (or prose off — `prose: false`, or an absent block that parses to it,
 * #417: the check runs nothing) ·
 * 1 findings · 2 usage or config. Pure node.
 */
import { readFileSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { loadConfig, proseRules, type DevloopConfig } from "./config.ts";
import { lintProse } from "./prose.ts";

const usage = (): never => {
	console.error("usage: prose-lint.sh [--diff <base>] <file>...");
	process.exit(2);
};

const argv = process.argv.slice(2);
let base: string | null = null;
const files: string[] = [];
for (let i = 0; i < argv.length; i++) {
	const a = argv[i];
	if (a === "--diff") {
		const v = argv[i + 1];
		if (v === undefined || v === "" || v.startsWith("-")) usage();
		base = v;
		i++;
	} else if (a === "" || a.startsWith("-")) usage();
	else files.push(a);
}
if (files.length === 0) usage();

const cwd = process.cwd();
let cfg: DevloopConfig | null = null;
try {
	cfg = loadConfig(cwd);
} catch (e) {
	// A refused config (duplicate check names, #309): the pinned rc-2 config error.
	console.error(`multipi: ${e instanceof Error ? e.message : String(e)}`);
	process.exit(2);
}
if (!cfg) {
	console.error(`multipi: no .devloop.json found at or above ${cwd}`);
	process.exit(2);
}
const rules = proseRules(cfg.prose);
if (rules === false) process.exit(0); // the off-switch: nothing to check, nothing printed

/** What a file's diff against the base contributes: every line (untracked — wholly
 * new), an explicit set of new-side line numbers, or a skip (deleted in the working
 * tree — there is no text to lint). */
type Changed = { all: true } | { lines: Set<number> } | { skipped: true };

/** Run git in the repo; throws with git's stderr on a non-zero exit. */
function git(args: string[]): string {
	const r = spawnSync("git", args, { cwd, encoding: "utf8" });
	if (r.status !== 0) throw new Error((r.stderr || "").trim() || `git ${args.join(" ")} failed`);
	return r.stdout;
}

/** The changed lines of one file against the base (new side, 1-based), or the
 * all/skip classification above. */
function changed(file: string, baseRef: string): Changed {
	let exists = true;
	try { readFileSync(file); } catch { exists = false; }
	if (!exists) {
		// On the base? Then the working tree deleted it — nothing to lint. Else the
		// path is a typo (or a bad base): a usage error either way.
		const probe = spawnSync("git", ["cat-file", "-e", `${baseRef}:${file}`], { cwd });
		if (probe.status === 0) return { skipped: true };
		throw new Error(`file not found: ${file}`);
	}
	if (spawnSync("git", ["ls-files", "--error-unmatch", "--", file], { cwd }).status !== 0) {
		return { all: true }; // untracked: every line the working tree holds is new
	}
	// -U0: hunk headers only, no context. --no-renames keeps a rename an add at this
	// path (every line new) instead of a paired old/new shape git would filter oddly.
	// The new-side number in `@@ -a,b +c,d @@` carries its `+` sign.
	const out = git(["-c", "color.ui=false", "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames", "-U0", baseRef, "--", file]);
	const lines = new Set<number>();
	for (const m of out.matchAll(/^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/gm)) {
		const start = Number(m[1]);
		const count = m[2] === undefined ? 1 : Number(m[2]);
		for (let i = 0; i < count; i++) lines.add(start + i);
	}
	return { lines };
}

let found = 0;
try {
	for (const file of files) {
		const ch = base === null ? ({ all: true } as const) : changed(file, base);
		if ("skipped" in ch) continue;
		const text = readFileSync(file, "utf8");
		for (const f of lintProse(text, rules)) {
			let touched: boolean;
			if ("all" in ch) touched = true;
			else {
				touched = false;
				for (let n = f.line; n <= f.endLine; n++) {
					if (ch.lines.has(n)) { touched = true; break; }
				}
			}
			if (touched) {
				console.log(`${file}:${f.line}: ${f.rule}: ${f.quote}`);
				found++;
			}
		}
	}
} catch (e) {
	console.error(`multipi: ${(e as Error).message}`);
	process.exit(2);
}
// Findings present ⇒ 1; clean ⇒ 0. exitCode (not exit) so a large report flushes.
if (found > 0) process.exitCode = 1;