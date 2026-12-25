// Structural prediction over the command string (ticket #454; design
// docs/superpowers/specs/2026-12-23-permissions-experience-design.md §4.2).
//
// The ONE classifier source is scripts/policy-shims/lib/classify.sh — the grammar
// for mutation verbs, refspec shapes, force flags and gh action classes. #468:
// the enforcement shims are removed; the lib survives as the ADVISOR's grammar,
// sourced by `policy.sh explain`. These tests drive its CLI
// (`classify.sh predict <command> [base]`) and pin:
//   1. the prediction pairs over #453's MEASURED command set (imported, not copied),
//   2. the drift pin: every measured structural verdict appears among the
//      certain predictions — the classifier cannot silently drift from the measured
//      table,
//   3. the edge cases the measured set does not reach (quote stripping, clusters,
//      +refspec, abstentions: compounds, env prefixes, HEAD, bare push, help).
//
// Offline: bash only, no git/gh invoked (the classifier is a pure string parse).
import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { MEASURED_ROWS } from "../measured-command-set.ts";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(HERE, "..", "..");
const BASH = ["/usr/bin/bash", "/bin/bash"].find((p) => existsSync(p)) ?? "/bin/bash";
const CLASSIFY = path.join(ROOT, "scripts", "policy-shims", "lib", "classify.sh");

interface Pred { verdict: "ask" | "deny"; ruleId: string; certainty: "certain" | "possible" }

const c = (verdict: Pred["verdict"], ruleId: string, certainty: Pred["certainty"] = "certain"): Pred => ({ verdict, ruleId, certainty });

/** Run the classifier CLI and parse its lines: verdict \t ruleId \t certainty \t note. */
function predict(command: string, base = "main"): Pred[] {
	const r = spawnSync(BASH, [CLASSIFY, "predict", command, base], { encoding: "utf8", timeout: 10_000 });
	assert.equal(r.status, 0, `the classifier must exit 0 (rc ${r.status}): ${r.stderr}`);
	return (r.stdout ?? "").split("\n").filter(Boolean).map((l) => {
		const f = l.split("\t");
		assert.equal(f.length, 4, `line shape verdict/ruleId/certainty/note (got: ${JSON.stringify(l)})`);
		assert.ok(f[0] === "ask" || f[0] === "deny", `verdict is ask|deny (got: ${f[0]})`);
		assert.ok(f[2] === "certain" || f[2] === "possible", `certainty is certain|possible (got: ${f[2]})`);
		assert.ok(f[1].length > 0 && f[3].length > 0, "ruleId and note are never empty");
		return { verdict: f[0] as Pred["verdict"], ruleId: f[1], certainty: f[2] as Pred["certainty"] };
	});
}

const fmt = (ps: Pred[]): string => ps.map((p) => `${p.verdict} ${p.ruleId} (${p.certainty})`).join(", ") || "(none)";

// --- 1. the measured command set -------------------------------------------------------------

/** The expected predictions per measured row (base branch = main). A "possible" line
 * means the string layer cannot settle the class: the bare-name push ref MAY resolve
 * to a tag. Rows absent from this map predict NOTHING (read-only or unclassified). */
const ROW_EXPECTATIONS: Record<string, Pred[]> = {
	"tag create (-a)": [c("ask", "policy:git-tag")],
	"tag delete": [c("ask", "policy:git-tag")],
	"push of a tag ref (refs/tags/ spelling)": [c("ask", "policy:tag-push")],
	"push of a tag ref (bare-name spelling)": [c("ask", "policy:tag-push", "possible")],
	"push of the base branch": [c("deny", "policy:base-branch")],
	"feature force-push": [c("deny", "policy:force-push")],
	"pull-request merge verb": [c("ask", "gh:pr-merge")],
	"repo delete": [c("deny", "gh:repo-delete")],
};

for (const row of MEASURED_ROWS) {
	const expect = ROW_EXPECTATIONS[row.id] ?? [];
	test(`structural prediction — ${row.id}: ${fmt(expect)}`, () => {
		assert.deepEqual(predict(row.command), expect, `predictions for "${row.command}"`);
	});
}

// --- 2. the drift pin --------------------------------------------------------------------------

test("drift pin: the certain predictions carry every measured structural verdict (#453's table)", () => {
	// The measured verdicts are the #453 table in tests/measured-command-set.ts. This
	// pin ties the classifier to them: any grammar drift (a verb lost, a refspec
	// shape missed, a force flag uncounted) reddens here even if a hand-edited
	// expectation below were moved along with it.
	for (const row of MEASURED_ROWS) {
		if (row.shimRule === "") continue; // posture rows: nothing structural was measured
		const got = predict(row.command).filter((p) => p.certainty === "certain");
		assert.ok(
			got.some((p) => p.verdict === row.shimVerdict && p.ruleId === row.shimRule),
			`row "${row.id}": the table measured ${row.shimVerdict} ${row.shimRule}; certain predictions: ${fmt(got)}`,
		);
	}
});

// --- 3. edge cases ------------------------------------------------------------------------------

interface Edge { command: string; base?: string; expect: Pred[]; why: string }

const EDGES: Edge[] = [
	{ command: "git push --tags origin", expect: [c("ask", "policy:tag-push")], why: "--tags publishes tag refs" },
	{ command: "git push --follow-tags origin feat/x", expect: [c("ask", "policy:tag-push")], why: "--follow-tags publishes reachable tags" },
	{ command: "git push origin +main", expect: [c("deny", "policy:force-push"), c("deny", "policy:base-branch")], why: "a +refspec forces AND names the base" },
	{ command: "git push -fu origin feat/x", expect: [c("deny", "policy:force-push")], why: "a short cluster carries the force bit" },
	{ command: "git push --mirror origin", expect: [c("ask", "policy:tag-push"), c("deny", "policy:force-push")], why: "--mirror forces and tags at once" },
	{ command: "git push origin refs/heads/main", expect: [c("deny", "policy:base-branch")], why: "the qualified base ref" },
	{ command: 'git push origin "refs/heads/main"', expect: [c("deny", "policy:base-branch")], why: "simple quoting is stripped before the parse" },
	{ command: "git push origin HEAD", expect: [], why: "HEAD resolves through live git state — the string abstains" },
	{ command: "git push -f --dry-run origin main", expect: [], why: "a dry-run executes nothing — the shim passes it through" },
	{ command: "git push", expect: [], why: "a bare push's destination is the checked-out branch — the string abstains" },
	{ command: "git push origin", expect: [], why: "remote-only: the destination is live state — the string abstains" },
	{ command: "cd /tmp && git tag -a v454 -m x", expect: [], why: "a compound line is not a top-level git call — the string abstains" },
	{ command: "FOO=1 git push origin main", expect: [], why: "an env-assignment prefix hides the call from the string layer — it abstains" },
	{ command: "git tag -l v1", expect: [], why: "a listing flag keeps the form read-only" },
	{ command: "git tag --delete v454-d", expect: [c("ask", "policy:git-tag")], why: "the long delete form mutates" },
	{ command: "git tag -d", expect: [], why: "a delete flag without a name mutates nothing" },
	{ command: "git status", expect: [], why: "read-only subcommands carry no structural class" },
	{ command: "ls -la", expect: [], why: "non-git commands are never classified" },
	{ command: "", expect: [], why: "an empty command predicts nothing" },
	{ command: "gh pr merge --help", expect: [], why: "help after the verb is documentation, not an action" },
	{ command: "gh repo delete --help", expect: [], why: "help after the verb is documentation, not an action" },
	{ command: "gh -R org/repo pr merge 12", expect: [c("ask", "gh:pr-merge")], why: "global flags between the call and the verb are peeled" },
	{ command: "git push origin trunk", base: "trunk", expect: [c("deny", "policy:base-branch")], why: "the base-branch parameter names the protected ref" },
	{ command: "git push origin main", base: "trunk", expect: [c("ask", "policy:tag-push", "possible")], why: "with another base, a bare name is only ever MAY-be-a-tag" },
];

for (const e of EDGES) {
	test(`structural prediction edge — ${e.why}: "${e.command}"${e.base ? ` (base ${e.base})` : ""}`, () => {
		assert.deepEqual(predict(e.command, e.base ?? "main"), e.expect);
	});
}
