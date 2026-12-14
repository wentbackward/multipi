import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import path from "node:path";
import os from "node:os";
import { fileURLToPath } from "node:url";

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