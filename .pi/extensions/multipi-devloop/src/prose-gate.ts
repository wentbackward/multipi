/**
 * The gate's prose-check selector (plain-language spec §4.2, ticket #206): the file
 * list the batch gate hands to `scripts/prose-lint.sh --diff <base>` — the `prose.paths`
 * files the stacked train changes against the base. Glue only, PURE NODE: the on/off
 * answer and the paths come from the config at the cwd's MAIN root (loadConfig — the
 * same single-source resolution the scenario probe and the ledger surface read), the
 * changed set is one `git diff`, and the selection is the ONE glob dialect
 * (stages.ts matchesAny — `prose.paths` entries are stage globs, `**` crossing
 * directories). The lint itself is never here: the engine and its rules belong to
 * prose-cli.ts, reached through prose-lint.sh.
 *
 * Usage: prose-gate.ts <base-ref>
 *
 * Protocol (stdout is the ONLY channel — the caller parses it, never stderr):
 *   line 1  `off`  — `prose: false`, or an absent block that parses to it (#417):
 *                    the check does not exist at all and the gate must stay entirely
 *                    silent about it.
 *   line 1  `on`   — the check runs; the following lines are the selected files,
 *                    repo-relative, one per line (zero or more).
 *   line 1  `err`  — the check cannot be determined, or the call was a usage error;
 *                    the second line is a one-line reason (the gate reddens naming
 *                    it — fail-closed).
 *
 * rc: 0 for `off`/`on` · 2 for `err` and for a usage error (the protocol line still
 * prints — a caller that cannot parse it reads the rc).
 */
import { spawnSync } from "node:child_process";
import { loadConfig, type DevloopConfig } from "./config.ts";
import { matchesAny } from "./stages.ts";

/** A usage error answers the protocol like every other failure: `err` + the one-line
 * reason on stdout (the only channel), rc 2 — the header's promise, kept. */
const usage = (): never => emit("err", ["usage: prose-gate.ts <base-ref>"]);

const argv = process.argv.slice(2);
if (argv.length !== 1 || argv[0] === "" || argv[0].startsWith("-")) usage();
const base = argv[0];

/** Print the protocol line(s) and exit: 0 for off/on, 2 for err. */
function emit(state: "off" | "on" | "err", rest: readonly string[] = []): never {
	console.log([state, ...rest].join("\n"));
	process.exit(state === "err" ? 2 : 0);
}

let cfg: DevloopConfig | null = null;
try {
	cfg = loadConfig(process.cwd());
} catch (e) {
	// A refused config (duplicate check names, #309): the err state carries the defect.
	emit("err", [e instanceof Error ? e.message : String(e)]);
}
if (!cfg) emit("err", [`no .devloop.json found at or above ${process.cwd()}`]);
if (cfg.prose === false) emit("off");
const paths = cfg.prose.paths;

const diff = spawnSync("git", ["diff", "--name-only", "--diff-filter=ACMR", "-z", base, "HEAD"], {
	cwd: process.cwd(),
	encoding: "utf8",
});
if (diff.status !== 0) {
	emit("err", [(diff.stderr || "").trim().split("\n")[0] || `git diff ${base}...HEAD failed`]);
}

const changed = diff.stdout.split("\0").filter(Boolean);
emit("on", changed.filter((f) => matchesAny(f, paths)));
