// `policy.sh explain` emits the structural-prediction section (ticket #454; design
// docs/superpowers/specs/2026-12-23-permissions-experience-design.md §4.2, acceptance
// criterion 1). The section is derived statically from the command string by the ONE
// classifier source (scripts/policy-shims/lib/classify.sh) and is LABELLED as
// predictions — never as verdicts. #468: the classifier is an ADVISOR — the output
// carries no trusted-program language (the exemption is removed with the enforcement
// layers) and states the advisory posture. These tests run the real explain over
// #453's measured command set (imported from tests/measured-command-set.ts) and pin:
//   - the echoed command and the rc-0 contract,
//   - the prediction section carries the expected rule ids with their certainty,
//   - the advisory framing and the not-derivable note render; no trusted or
//     exemption language in any spelling,
//   - a command with nothing predictable says so (never an empty section).
// The string-layer VERDICTS themselves are pinned by policy-verdicts.test.ts.
//
// Offline: the fixture's installer-owned copies, fake-gh never invoked (explain
// evaluates strings; it executes nothing).
import assert from "node:assert/strict";
import test from "node:test";
import { execFileSync, spawnSync } from "node:child_process";
import { copyFileSync, existsSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { makeFixture, type Fixture } from "../fixtures.ts";
import { MEASURED_ROWS } from "../measured-command-set.ts";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(HERE, "..", "..");
const BASH = ["/usr/bin/bash", "/bin/bash"].find((p) => existsSync(p)) ?? "/bin/bash";
const LIVE_PERMISSIONS = path.join(ROOT, "permissions.json");

const ARMED_CONFIG = JSON.stringify({
	base_branch: "main",
	remote: "origin",
	fast_check: "test -f README.md",
	format: null,
	format_extensions: null,
	checks: [{ name: "unit", command: "true", heavy: false }],
	heavy: { slots: 2, poll_seconds: 1 },
	stop_gate: { require_clean_tree: true, max_blocks: 5 },
	merge: { method: "squash", delete_branch: true },
	policy: { posture: "allow" },
});

/** One armed fixture for every row (explain is read-only: it evaluates, never executes). */
let shared: Fixture | null = null;
function armed(): Fixture {
	if (shared) return shared;
	const fx = makeFixture(ARMED_CONFIG);
	copyFileSync(LIVE_PERMISSIONS, path.join(fx.repo, "permissions.json"));
	execFileSync(BASH, [path.join(ROOT, "scripts", "install.sh"), fx.repo], { stdio: "pipe" });
	shared = fx;
	return fx;
}

function explain(fx: Fixture, command: string): { rc: number; out: string } {
	const r = spawnSync(BASH, [path.join(ROOT, "scripts", "policy.sh"), "explain", command], {
		cwd: fx.repo,
		env: { PATH: process.env.PATH, MULTIPI_HOME: path.join(fx.dir, "home") },
		encoding: "utf8",
		timeout: 60_000,
	});
	return { rc: r.status ?? -1, out: r.stdout ?? "" };
}

const esc = (s: string): string => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

// The expected predictions per measured row — the same pairs policypredict.test.ts
// pins at the classifier CLI; here they are pinned through the RENDERED section.
const ROW_PREDICTIONS: Record<string, Array<[verdict: "ask" | "deny", ruleId: string, certainty: "certain" | "may ask"]>> = {
	"tag create (-a)": [["ask", "policy:git-tag", "certain"]],
	"tag delete": [["ask", "policy:git-tag", "certain"]],
	"push of a tag ref (refs/tags/ spelling)": [["ask", "policy:tag-push", "certain"]],
	"push of a tag ref (bare-name spelling)": [["ask", "policy:tag-push", "may ask"]],
	"push of the base branch": [["deny", "policy:base-branch", "certain"]],
	"feature force-push": [["deny", "policy:force-push", "certain"]],
	"pull-request merge verb": [["ask", "gh:pr-merge", "certain"]],
	"repo delete": [["deny", "gh:repo-delete", "certain"]],
};

for (const row of MEASURED_ROWS) {
	test(`explain prediction — ${row.id}: ${row.command}`, () => {
		const fx = armed();
		const { rc, out } = explain(fx, row.command);
		assert.equal(rc, 0, `explain renders any verdict at rc 0 (got ${rc}): ${out}`);
		assert.ok(out.includes(`explain: ${row.command}`), "the echoed command");
		// The prediction section: labelled predictions + the honesty notes.
		assert.ok(out.includes("structural prediction"), "the section is present and labelled");
		assert.ok(out.includes("PREDICTIONS, not"), "the section labels itself predictions, not verdicts");
		// #468: the classifier is an advisor — the trusted-program exemption is gone,
		// and the output says the verdict is advisory (nothing blocks). The pin catches
		// EVERY spelling of exemption wording: "trusted" alone missed the runtime-
		// visible "trust-exempt" note (review of #468, SHOULD FIX 2).
		assert.ok(out.includes("advisory"), "the output states the advisory posture");
		assert.ok(!out.includes("trusted"), "no trusted-program language survives (#468 removal)");
		assert.ok(!out.includes("exempt"), "no exemption wording survives, any spelling — the runtime-visible phrases are caught too (#468 removal)");
		assert.ok(out.includes("not derivable from a string"), "the not-derivable note renders");
		const expect = ROW_PREDICTIONS[row.id] ?? [];
		for (const [verdict, ruleId, certainty] of expect) {
			const re = new RegExp(`^\\s+${verdict}\\s+${esc(ruleId)}\\s+${esc(certainty)}\\s+\\S`, "m");
			assert.ok(re.test(out), `the section predicts ${verdict} ${ruleId} (${certainty}) — got:\n${out}`);
		}
		if (expect.length === 0) {
			assert.ok(out.includes("(nothing statically predictable in this command string)"), `an unpredictable command says so — got:\n${out}`);
		}
	});
}

test("explain prediction — a non-git command renders the empty section, rc 0", () => {
	const fx = armed();
	const { rc, out } = explain(fx, "ls -la");
	assert.equal(rc, 0);
	assert.ok(out.includes("structural prediction"), "the section is present even when empty");
	assert.ok(out.includes("(nothing statically predictable in this command string)"));
});
