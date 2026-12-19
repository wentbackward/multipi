import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import os from "node:os";
import { fileURLToPath } from "node:url";
import { scrubPolicyShims } from "../fixtures.ts";

/**
 * The gate's prose-check selector CLI (ticket #206): the usage-error leg of the
 * protocol. The module header pins stdout as the ONLY channel and promises the
 * protocol line prints for a usage error too — review-206 finding 1 held the code
 * to that claim (usage() wrote only to stderr). Regression prevented: a usage
 * error answering stderr-only — a stdout parser gets nothing and the gate's
 * fail-closed reason line stays empty.
 */
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const SCRIPT = path.join(ROOT, "extension", "src", "prose-gate.ts");

/** The bad-argument shapes: none, two, an empty string, a dash-prefixed token. */
const BAD_SHAPES: readonly (readonly string[])[] = [[], ["a", "b"], [""], ["-x"]];

test("a usage error still prints the err protocol line on stdout", () => {
	// cwd holds no .devloop.json: if argument validation ever regressed, the module
	// would answer the no-config err instead — the "usage" reason tells the two apart.
	for (const args of BAD_SHAPES) {
		const r = spawnSync(process.execPath, [SCRIPT, ...args], { cwd: os.tmpdir(), encoding: "utf8" });
		const tag = JSON.stringify(args);
		assert.equal(r.status, 2, `rc 2 for ${tag}`);
		const lines = r.stdout.split("\n");
		assert.equal(lines[0], "err", `line 1 is the protocol line for ${tag}`);
		assert.match(lines[1] ?? "", /usage/, `the reason names the usage for ${tag}`);
	}
});

test("the selector answers off for an absent prose block and on for an explicit block (#417)", () => {
	// Regression prevented: the lint default silently flipping back ON — the gate would
	// re-acquire a prose check the operator never opted into. The absent block (the new
	// default OFF) and the explicit false must answer the SAME `off`; an explicit block
	// keeps the check. The diff base is HEAD against HEAD: an empty change set, so the
	// `on` leg needs no fixture files beyond the config.
	const dir = mkdtempSync(path.join(os.tmpdir(), "prose-gate-sel-"));
	try {
		// The scrubbed PATH, never the ambient one (#369/#151): an armed dogfood PATH
		// carries the policy-shims dir, and its oneshot rule denies a git target outside
		// the repo allowlist — the tmpdir fixture would die before the first leg.
		const env = { ...process.env, PATH: scrubPolicyShims(process.env.PATH ?? "") };
		const git = (args: string[]): void => {
			const r = spawnSync("git", ["-c", "user.name=tester", "-c", "user.email=tester@example.invalid", ...args], { cwd: dir, encoding: "utf8", env });
			assert.equal(r.status, 0, `git ${args.join(" ")} failed: ${r.stderr}`);
		};
		git(["init", "-q", "-b", "main"]);
		git(["commit", "-q", "--allow-empty", "-m", "chore: empty base (Refs #417)"]);
		const run = (config: string): string[] => {
			writeFileSync(path.join(dir, ".devloop.json"), config);
			const r = spawnSync(process.execPath, [SCRIPT, "HEAD"], { cwd: dir, encoding: "utf8", env });
			assert.equal(r.status, 0, `rc 0 for config ${config}: ${r.stderr}`);
			return r.stdout.split("\n");
		};
		assert.equal(run("{}")[0], "off", "an absent prose block parses to off (#417)");
		assert.equal(run('{"prose": false}')[0], "off", "the explicit off-switch stays off");
		const on = run('{"prose": {}}');
		assert.equal(on[0], "on", "an explicit block keeps the gate's prose check");
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});
