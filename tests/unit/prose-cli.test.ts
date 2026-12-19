import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, writeFileSync, rmSync } from "node:fs";
import path from "node:path";
import os from "node:os";
import { fileURLToPath } from "node:url";
import { scrubPolicyShims } from "../fixtures.ts";

/**
 * The gate-form lint on trailing-whitespace prose (ticket #421): the CLI the gate
 * drives (`scripts/prose-lint.sh` → prose-cli → the ONE engine) answers rc 0 on a
 * 7-sentence paragraph whose tail is a trailing space — no finding, no output.
 * Regression prevented: the phantom tail sentence (whitespace-only material after
 * the last terminator) fired long-paragraph on clean prose and reddened the gate's
 * prose leg — a false finding with no authoring fault.
 */
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const LINT = path.join(ROOT, "scripts", "prose-lint.sh");
/** PATH minus the policy-shim dir's git (the #375 scrub, tests/fixtures.ts): an armed
 * dogfood PATH denies `git init` outside the repo allowlist — the fixture repo is
 * disposable, and the init must reach the real git. */
const SCRUBBED_PATH = scrubPolicyShims(process.env.PATH ?? "");

test("the gate-form lint returns rc 0 on prose with a trailing-whitespace tail (#421)", () => {
	// The multipi-unit- prefix is the tracked scratch root (#232, tests/fixtures.ts):
	// the exit traps own it, and the stale sweep backstops a SIGKILL leak.
	const dir = mkdtempSync(path.join(os.tmpdir(), "multipi-unit-"));
	try {
		// mainRoot() resolves the config through git: a bare repo is enough. The
		// empty config keeps the defaults: prose ON, the 25/6 caps with the #414 buffer.
		const init = spawnSync("git", ["init", "-q"], { cwd: dir, encoding: "utf8", env: { ...process.env, PATH: SCRUBBED_PATH } });
		assert.equal(init.status, 0, `git init failed: ${init.stderr}`);
		writeFileSync(path.join(dir, ".devloop.json"), "{}\n");
		const para7 = Array.from({ length: 7 }, (_, i) => `Sent ${i} here now.`).join("\n");
		writeFileSync(path.join(dir, "fixture.md"), `${para7} \n`);
		const r = spawnSync("bash", [LINT, "fixture.md"], { cwd: dir, encoding: "utf8", env: { ...process.env, PATH: SCRUBBED_PATH } });
		assert.equal(r.status, 0, `rc 0 expected, got ${r.status}: stdout=${r.stdout} stderr=${r.stderr}`);
		assert.equal(r.stdout.trim(), "", "a clean fixture prints no finding");
	} finally {
		rmSync(dir, { recursive: true, force: true }); // the temp repo this test created
	}
});
