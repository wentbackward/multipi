// Armed-PATH immunity pin for tests/hygiene.sh (ticket #415, the #70/#151/#369 posture
// on the suite side).
//
// The residue this pins: a dogfood session arms PATH with the policy-shims dir, and the
// session's git shim denies the script-mode fixture's raw `git init` — DENIED
// oneshot:foreign-repo (rc 126). Two legs died from an armed local run. The gate scrubs
// PATH itself (MULTIPI_GATE_SCRUB_POLICY_SHIMS), so CI never saw the gap; the suite must
// carry its own scrub before the first git call — the same rule smoke-lib (#151) and the
// unit harness (#369) apply, via dl_scrub_policy_shims (scripts/lib/common.sh).
//
// Regressions prevented: the scrub line removed, or moved after the first git call — the
// fixture legs die DENIED again on the next armed local run.
//
// Test economy: the shellcheck leg is stubbed with a fake make. The real leg re-runs the
// whole shellcheck corpus per run, and the gate runs it separately. Every OTHER leg runs
// for real — the git fixture legs that broke, the fake-gh contract, the gate wiring —
// against the real git through the real scrub. The stub mirrors the Makefile target's two
// shapes (quiet success; the pinned absence warning) so both branches stay honest.

import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const HYGIENE = path.join(REPO, "tests", "hygiene.sh");
const BASH = ["/usr/bin/bash", "/bin/bash"].find((p) => existsSync(p)) ?? "/bin/bash";

/** One throwaway sandbox per run; the fake bins and the isolated HOME live here. */
function sandbox(): string {
	return mkdtempSync(path.join(tmpdir(), "multipi-unit-hyg415-"));
}

/** A PATH dir carrying one executable script under the given name. */
function writeBin(dir: string, name: string, body: string): void {
	mkdirSync(dir, { recursive: true });
	const file = path.join(dir, name);
	writeFileSync(file, body);
	chmodSync(file, 0o755); // the umask can strip the mode writeFileSync asked for
}

test("hygiene.sh self-scrubs the policy-shim PATH: every leg passes from an armed session", (t) => {
	const sb = sandbox();
	t.after(() => rmSync(sb, { recursive: true, force: true }));

	// The armed dir: git AND gh as interpreted `#!` scripts denying every call — the
	// shape the dogfood policy shims present on an armed session's PATH.
	const armed = path.join(sb, "policy-shims");
	const deny = "#!/bin/sh\nprintf 'DENIED oneshot:foreign-repo\\n' >&2\nexit 126\n";
	writeBin(armed, "git", deny);
	writeBin(armed, "gh", deny);

	// The stubbed shellcheck leg (see the header): the Makefile target's two shapes.
	const fakemake = path.join(sb, "bin");
	writeBin(fakemake, "make", [
		"#!/bin/sh",
		"if command -v shellcheck >/dev/null 2>&1; then exit 0; fi",
		"echo 'WARNING: shellcheck not installed — skipping. Install it; the loop must not silently skip.'",
		"exit 0",
		"",
	].join("\n"));

	// PATH order matters: the armed dir leads, so an unscrubbed suite resolves git and
	// gh through the deniers. /usr/bin:/bin carry the compiled git and the coreutils.
	// shellcheck stays OFF the PATH on purpose: the degraded branch then runs on every
	// machine, and the stub answers it with the pinned warning (deterministic).
	const r = spawnSync(BASH, [HYGIENE], {
		encoding: "utf8",
		timeout: 120_000,
		env: { PATH: `${armed}:${fakemake}:/usr/bin:/bin`, HOME: sb },
	});
	const combined = `${r.stdout ?? ""}${r.stderr ?? ""}`;
	assert.equal(r.status, 0, `the suite must exit 0 from an armed PATH:\n${combined}`);
	assert.match(combined, /hygiene: \d+ passed, 0 failed/, `the suite must report zero failures:\n${combined}`);
	assert.ok(
		!combined.includes("DENIED oneshot:foreign-repo"),
		`no shim denial may reach the suite:\n${combined}`,
	);
});