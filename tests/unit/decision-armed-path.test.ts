// Armed-PATH immunity pin for tests/unit/decision.test.ts (ticket #373).
//
// The residue this pins: #369 scrubbed tests/fixtures.ts's PATH, but
// decision.test.ts still builds its own repos with bare `git init` spawns.
// Those spawns inherit the ambient PATH. Under a dogfood PATH armed with the
// policy-shims dir, the shims deny the inits (exit 126, #322). The fixture dirs
// never become repos. 9 tests then die "not inside a git repository" — a suite
// reddened for a reason unrelated to the branch under test.
//
// The cure is the codified scrub the file already applies to its own helper
// spawns. It is the node twin of dl_scrub_policy_shims (scripts/lib/common.sh).
// Every git spawn rides the scrubbed PATH, so an armed dir stays invisible to
// the file's fixtures.
//
// Regressions prevented: a git spawn inheriting the ambient PATH again, which
// would redden the suite only on armed hosts, far from the cause. And a vacuous
// green: the child's runner skips the files and exits 0 without running them
// (see the NODE_TEST_CONTEXT strip below).
//
// The stub is the shape the scrub looks for: 2-byte `#!` magic on git. It is
// the same fake #369's fixtures pin uses. The real shim dir is the manual
// verification.

import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const TARGET = path.join(ROOT, "tests", "unit", "decision.test.ts");

// The multipi-unit- prefix joins the fixtures.ts sweep backstop (#224 discipline).
// A root orphaned by a killed runner is swept after a day like any other.
function sandbox(): string {
	return mkdtempSync(path.join(tmpdir(), "multipi-unit-373-armed-"));
}

test("decision.test.ts is fully green under an armed policy-shim PATH", () => {
	const sb = sandbox();
	try {
		// A fake policy-shim dir: an interpreted git denying every call, LEADING the
		// child's PATH — the dogfood arming shape. Every unscrubbed spawn dies DENIED;
		// every scrubbed spawn never sees it.
		const armed = path.join(sb, "shims");
		mkdirSync(armed);
		writeFileSync(path.join(armed, "git"), "#!/bin/sh\nprintf 'DENIED foreign-repo\\n' >&2\nexit 126\n", { mode: 0o755 });

		// The test runner marks its own children with NODE_TEST_CONTEXT /
		// NODE_TEST_WORKER_ID. Spread into the grandchild, `node --test` reads them
		// as recursion, SKIPS the files and exits 0 — a vacuous green. Drop both:
		// the grandchild runs the acceptance command on a clean slate. The child's
		// TMPDIR is the sandbox: its repo roots land inside it and leave with it.
		const { NODE_TEST_CONTEXT: _runnerCtx, NODE_TEST_WORKER_ID: _workerId, ...baseEnv } = process.env;
		const res = spawnSync(process.execPath, ["--test", TARGET], {
			env: { ...baseEnv, PATH: `${armed}:${process.env.PATH}`, TMPDIR: sb },
			encoding: "utf8",
			timeout: 120_000,
		});
		assert.doesNotMatch(res.stderr ?? "", /skipping running files/,
			"the child must RUN the files: a skipped run exits 0 without a verdict");
		assert.equal(res.status, 0, `decision.test.ts must be fully green under an armed PATH:\n${res.stdout}\n${res.stderr}`);
	} finally {
		rmSync(sb, { recursive: true, force: true });
	}
});
