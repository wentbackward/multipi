/**
 * The shell's entry to the ONE resolver of the session folders (spec
 * 2026-12-10-state-dir-variables §4): `node vars-cli.ts paths [notes|reports]`, run inside
 * the repository. Prints the live session's recorded path, else the path resolved from the
 * current project values. With no argument: three tab-separated lines (`notes`, `reports`,
 * `vars`) and `source\trecorded|resolved`.
 *
 * `node vars-cli.ts path docs.prd|docs.ledger` (spec 2026-12-12 §1, ticket #187) resolves
 * the docs keys through the SAME resolver the extension runs (resolveDocsPaths, config.ts),
 * from the CURRENT project values — no session-record semantics: the notes/reports folder
 * precedence does not apply to the docs keys. Prints one resolved path per line (array
 * order for a multi-entry `docs.prd`); prints nothing when `docs.prd` is unset (the ledger
 * feature is dormant, and the docs.ledger default applies only with it set).
 *
 * `node vars-cli.ts path docs.decisions` (ticket #274) resolves the decisions journal
 * through resolveDecisionsPath (config.ts) — the SAME stamp-first grammar, but NEVER
 * dormant: the default docs/DECISIONS.md applies when the key is unset, with or without
 * docs.prd. Prints the one resolved absolute path.
 *
 * rc 0 · 2 unresolved (the error names the key and the variable) or no config · 4 usage.
 * Pure node.
 */
import { loadConfig, resolveDecisionsPath, resolveDocsPaths, resolveState, type DevloopConfig } from "./config.ts";
import { sessionPaths } from "./sessionpaths.ts";
import { formatPairs } from "./vars.ts";

const [cmd, arg] = process.argv.slice(2);

if (cmd === "path") {
	if (arg !== "docs.prd" && arg !== "docs.ledger" && arg !== "docs.decisions") {
		console.error("usage: vars-cli.ts path docs.prd|docs.ledger|docs.decisions");
		process.exit(4);
	}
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
	if (arg === "docs.decisions") {
		const res = resolveDecisionsPath(cfg);
		if (res.status === "error") {
			console.error(`multipi: ${res.error}`);
			process.exit(2);
		}
		console.log(res.path);
	} else {
		const res = resolveDocsPaths(cfg);
		if (res.status === "error") {
			console.error(`multipi: ${res.error}`);
			process.exit(2);
		}
		if (res.status === "ok") {
			const lines = arg === "docs.prd" ? res.prd : [res.ledger];
			if (lines.length > 0) console.log(lines.join("\n"));
		}
	}
} else if (cmd !== "paths" || (arg !== undefined && arg !== "notes" && arg !== "reports")) {
	console.error("usage: vars-cli.ts paths [notes|reports] | path docs.prd|docs.ledger|docs.decisions");
	process.exit(4);
} else {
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
	try {
		const { paths, recorded } = sessionPaths(cfg, resolveState(cwd));
		if (arg) console.log(paths[arg]);
		else console.log([`notes\t${paths.notes}`, `reports\t${paths.reports}`, `vars\t${formatPairs(paths.vars)}`, `source\t${recorded ? "recorded" : "resolved"}`].join("\n"));
	} catch (e) {
		console.error(`multipi: ${(e as Error).message}`);
		process.exit(2);
	}
}