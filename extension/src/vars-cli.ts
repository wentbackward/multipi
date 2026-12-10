/**
 * The shell's entry to the ONE resolver of the session folders (spec
 * 2026-12-10-state-dir-variables §4): `node vars-cli.ts paths [notes|reports]`, run inside
 * the repository. Prints the live session's recorded path, else the path resolved from the
 * current project values. With no argument: three tab-separated lines (`notes`, `reports`,
 * `vars`) and `source\trecorded|resolved`. rc 0 · 2 unresolved (the error names the key and
 * the variable) or no config · 4 usage. Pure node.
 */
import { loadConfig, resolveState } from "./config.ts";
import { sessionPaths } from "./sessionpaths.ts";
import { formatPairs } from "./vars.ts";

const [cmd, which] = process.argv.slice(2);
if (cmd !== "paths" || (which !== undefined && which !== "notes" && which !== "reports")) {
	console.error("usage: vars-cli.ts paths [notes|reports]");
	process.exit(4);
}
const cwd = process.cwd();
const cfg = loadConfig(cwd);
if (!cfg) {
	console.error(`multipi: no .devloop.json found at or above ${cwd}`);
	process.exit(2);
}
try {
	const { paths, recorded } = sessionPaths(cfg, resolveState(cwd));
	if (which) console.log(paths[which]);
	else console.log([`notes\t${paths.notes}`, `reports\t${paths.reports}`, `vars\t${formatPairs(paths.vars)}`, `source\t${recorded ? "recorded" : "resolved"}`].join("\n"));
} catch (e) {
	console.error(`multipi: ${(e as Error).message}`);
	process.exit(2);
}
