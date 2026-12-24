// Aggregating block messages at the SHIM layer (ticket #454; design
// docs/superpowers/specs/2026-12-23-permissions-experience-design.md §4.4).
// When the shim's verdict asks, the BLOCK line lists the blocking structural rule
// id FIRST, then the hook layer's statically predictable verdict on the SAME command
// string — computed with the hook layer's OWN algorithm (the pure evaluator over the
// command, no ground-truth facts: exactly what the P2 hook would decide). No second
// classifier is involved on this side: the hook layer IS the string evaluator.
// Pinned here:
//   - a structural ask block appends the hook layer's predicted ask/deny with its
//     exact mint command (asks) or the not-grantable note (denies),
//   - when the hook view decides the SAME rule the shim blocks on, nothing is
//     appended (no duplicate: the blocking rule IS the prediction),
//   - an allow-posture hook view appends nothing.
//
// Offline: the driver is spawned as a plain node process (its documented CLI; the
// shims drive it the same way). The fixture carries NO scripts/ dir — the shim-side
// aggregation must not need the bash classifier.
import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { BASE_CONFIG, makeFixture, type Fixture } from "../fixtures.ts";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const DRIVER = path.join(ROOT, "extension", "src", "policydriver.ts");

function runDriver(fx: Fixture, command: string, driverArgs: string[] = []): string {
	const env: NodeJS.ProcessEnv = { ...process.env, MULTIPI_HOME: path.join(fx.dir, "home") };
	delete env.POLICY_SIGNING_SECRET; // hermetic: asks block at their first layer
	const r = spawnSync(process.execPath, [DRIVER, "--root", fx.repo, "--command", command, ...driverArgs], {
		encoding: "utf8", env, cwd: fx.repo, timeout: 30_000,
	});
	assert.equal(r.status ?? -1, 0, `the driver exits 0 when it decides: ${r.stderr}`);
	return r.stdout ?? "";
}

const seeded = (perms: object): Fixture => {
	const fx = makeFixture(BASE_CONFIG);
	writeFileSync(path.join(fx.repo, "permissions.json"), JSON.stringify(perms));
	return fx;
};

const PERMS = (o: { deny?: string[]; ask?: string[]; allow?: string[] }): object =>
	({ permissions: { deny: o.deny ?? [], ask: o.ask ?? [], allow: o.allow ?? [] } });

test("a structural ask block aggregates the hook layer's predicted ask with its mint command", () => {
	const fx = seeded(PERMS({ ask: ["Bash(git tag *)"] }));
	try {
		assert.equal(
			runDriver(fx, "git tag -a v454-x -m rel", ["--tag-mutation"]),
			"BLOCK\tASK policy:git-tag: git tag -a v454-x -m rel. Operator approval required: run 'multipi-approve policy:git-tag' in your own shell, then retry." +
				" Static prediction: the hook layer also asks Bash(git tag *). Mint it too: run 'multipi-approve Bash(git tag *)' in your own shell.\n",
			"the structural directive stays byte-stable; the hook-layer prediction appends",
		);
	} finally { fx.cleanup(); }
});

test("the hook view deciding the SAME rule appends nothing (no duplicate)", () => {
	const fx = seeded(PERMS({ ask: ["Bash(gh pr merge:*)"] }));
	try {
		// No structural facts: the driver's verdict IS the string-layer verdict — the
		// hook view would name the same rule, and a duplicate mint directive is noise.
		assert.equal(
			runDriver(fx, "gh pr merge 12"),
			"BLOCK\tASK Bash(gh pr merge:*): gh pr merge 12. Operator approval required: run 'multipi-approve Bash(gh pr merge:*)' in your own shell, then retry.\n",
		);
	} finally { fx.cleanup(); }
});

test("an allow-posture hook view appends nothing", () => {
	const fx = seeded(PERMS({}));
	try {
		assert.equal(
			runDriver(fx, "git tag -a v454-x -m rel", ["--tag-mutation"]),
			"BLOCK\tASK policy:git-tag: git tag -a v454-x -m rel. Operator approval required: run 'multipi-approve policy:git-tag' in your own shell, then retry.\n",
			"the hook layer would pass the string — nothing to mint there",
		);
	} finally { fx.cleanup(); }
});

test("a predicted hook-layer DENY is named as not grantable — no mint command", () => {
	const fx = seeded(PERMS({ deny: ["Bash(git tag *)"] }));
	try {
		const out = runDriver(fx, "git tag -a v454-x -m rel", ["--tag-mutation"]);
		assert.ok(out.startsWith("BLOCK\tASK policy:git-tag:"), `the structural ask still blocks: ${out}`);
		assert.ok(out.includes("Static prediction: the hook layer denies Bash(git tag *) — a structural deny; no token lifts it. This call still fails after the mint."),
			`the deny prediction is named (the sentence stands alone — review-454 fold-in): ${out}`);
		assert.ok(!out.includes("multipi-approve Bash(git tag *)"), "a predicted deny gets no mint command");
	} finally { fx.cleanup(); }
});
