import assert from "node:assert/strict";
import test from "node:test";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { baseRef, branchRef, labelsApply, matchesAny, putStageRecord, readStageRecords, stageFingerprint, stageSatisfied, stageState, stagesAt, type StageRecord } from "../../extension/src/stages.ts";
import { parseStagesBlock } from "../../extension/src/config.ts";
import { makeFixture, BASE_CONFIG } from "../fixtures.ts";

type Fx = ReturnType<typeof makeFixture>;
const git = (fx: Fx, ...a: string[]) => execFileSync("git", ["-C", fx.repo, ...a], { stdio: "pipe" }).toString();

/** Write files (relative path → content) and commit them on the current branch. */
function commit(fx: Fx, files: Record<string, string | null>, msg = "change"): void {
	for (const [rel, content] of Object.entries(files)) {
		const p = path.join(fx.repo, rel);
		if (content === null) rmSync(p);
		else {
			mkdirSync(path.dirname(p), { recursive: true });
			writeFileSync(p, content);
		}
	}
	git(fx, "add", "-A");
	git(fx, "commit", "-qm", msg);
}

test("matchesAny: plain globs and ** across directories", () => {
	assert.equal(matchesAny("src/ui/app.css", ["src/**/*.css"]), true);
	assert.equal(matchesAny("src/app.css", ["src/**/*.css"]), true);
	assert.equal(matchesAny("src/app.js", ["src/**/*.css", "*.md"]), false);
	assert.equal(matchesAny("README.md", ["*.md"]), true);
	assert.equal(matchesAny("docs/README.md", ["*.md"]), false);
});

test("fingerprint: only the files the branch changes, restricted to paths; no file left is empty", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		commit(fx, { "ui/a.css": "a\n", "lib/x.js": "x\n" }, "base files");
		git(fx, "checkout", "-qb", "feat/1-x");
		commit(fx, { "lib/x.js": "x2\n" });
		const none = stageFingerprint(fx.repo, "main", "feat/1-x", ["ui/**/*.css"]);
		assert.equal(none.fingerprint, "", "the branch changes no css file");
		assert.deepEqual(none.files, []);
		const whole = stageFingerprint(fx.repo, "main", "feat/1-x");
		assert.deepEqual(whole.files, ["lib/x.js"], "paths unset = every changed file");
		assert.match(whole.fingerprint, /^[0-9a-f]{64}$/);
		commit(fx, { "ui/a.css": "a2\n" });
		const css = stageFingerprint(fx.repo, "main", "feat/1-x", ["ui/**/*.css"]);
		assert.deepEqual(css.files, ["ui/a.css"]);
		assert.equal(css.sha, git(fx, "rev-parse", "feat/1-x").trim());
	} finally { fx.cleanup(); }
});

test("fingerprint: a commit that changes a matching file changes it; one that does not, keeps it", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		git(fx, "checkout", "-qb", "feat/1-x");
		commit(fx, { "ui/a.css": "a\n" });
		const one = stageFingerprint(fx.repo, "main", "feat/1-x", ["ui/*.css"]);
		commit(fx, { "lib/x.js": "x\n" });
		const two = stageFingerprint(fx.repo, "main", "feat/1-x", ["ui/*.css"]);
		assert.equal(two.fingerprint, one.fingerprint, "an unrelated commit keeps the fingerprint");
		assert.notEqual(two.sha, one.sha);
		commit(fx, { "ui/a.css": "a changed\n" });
		assert.notEqual(stageFingerprint(fx.repo, "main", "feat/1-x", ["ui/*.css"]).fingerprint, one.fingerprint);
	} finally { fx.cleanup(); }
});

test("fingerprint: a rebase onto a base that did not touch the judged files keeps it; a base change of the same file does not", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		commit(fx, { "ui/a.css": "line1\nline2\nline3\n" }, "base css");
		git(fx, "checkout", "-qb", "feat/1-x");
		commit(fx, { "ui/a.css": "line1\nline2\nline3 mine\n" });
		const before = stageFingerprint(fx.repo, "main", "feat/1-x", ["ui/*.css"]);
		// The base moves on in ANOTHER file; the branch is rebased onto it.
		git(fx, "checkout", "-q", "main");
		commit(fx, { "lib/other.js": "o\n" }, "base moves");
		git(fx, "checkout", "-q", "feat/1-x");
		git(fx, "rebase", "-q", "main");
		const after = stageFingerprint(fx.repo, "main", "feat/1-x", ["ui/*.css"]);
		assert.notEqual(after.sha, before.sha, "the rebase changed the commit");
		assert.equal(after.fingerprint, before.fingerprint, "the judged content is the same");
		// The base now changes the SAME file (another line); the rebased result differs.
		git(fx, "checkout", "-q", "main");
		commit(fx, { "ui/a.css": "line1 base\nline2\nline3\n" }, "base touches the css");
		git(fx, "checkout", "-q", "feat/1-x");
		git(fx, "rebase", "-q", "main");
		assert.notEqual(stageFingerprint(fx.repo, "main", "feat/1-x", ["ui/*.css"]).fingerprint, before.fingerprint);
	} finally { fx.cleanup(); }
});

test("fingerprint: a deleted file is part of it; an unknown ref throws", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		commit(fx, { "ui/a.css": "a\n" }, "base css");
		git(fx, "checkout", "-qb", "feat/1-x");
		commit(fx, { "ui/a.css": null });
		const fp = stageFingerprint(fx.repo, "main", "feat/1-x", ["ui/*.css"]);
		assert.deepEqual(fp.files, ["ui/a.css"]);
		assert.notEqual(fp.fingerprint, "");
		assert.throws(() => stageFingerprint(fx.repo, "main", "feat/nope"));
	} finally { fx.cleanup(); }
});

test("baseRef prefers the remote-tracking base; branchRef finds local, then remote, else null", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		assert.equal(baseRef(fx.repo, "origin", "main"), "origin/main");
		assert.equal(baseRef(fx.repo, "nowhere", "main"), "main");
		git(fx, "branch", "feat/1-x");
		assert.equal(branchRef(fx.repo, "origin", "feat/1-x"), "refs/heads/feat/1-x");
		assert.equal(branchRef(fx.repo, "origin", "feat/none"), null);
	} finally { fx.cleanup(); }
});

const rec = (over: Partial<StageRecord>): StageRecord => ({ stage: "design", ticket: 1, branch: "feat/1-x", result: "APPROVE", round: 0, sha: "abc", fingerprint: "F1", at: 1, ...over });

test("stageState: skipped / running / approve / changes / pending", () => {
	assert.equal(stageState({ applies: false, fingerprint: "F1" }), "skipped", "a labels miss");
	assert.equal(stageState({ applies: true, fingerprint: "" }), "skipped", "no matching file");
	assert.equal(stageState({ applies: true, fingerprint: "F1", running: true, record: rec({}) }), "running");
	assert.equal(stageState({ applies: true, fingerprint: "F1", record: rec({}) }), "approve");
	assert.equal(stageState({ applies: true, fingerprint: "F2", record: rec({}) }), "pending", "an APPROVE for other content does not count");
	assert.equal(stageState({ applies: true, fingerprint: "F1", record: rec({ result: "CHANGES" }) }), "changes");
	assert.equal(stageState({ applies: true, fingerprint: "F2", record: rec({ result: "CHANGES" }) }), "pending", "the fix changed the content: the stage must run again");
	assert.equal(stageState({ applies: true, fingerprint: "F1" }), "pending");
	assert.equal(stageState({ applies: true, fingerprint: "F1", record: rec({ result: "skipped", fingerprint: "" }) }), "pending");
	assert.deepEqual(["approve", "skipped", "pending", "changes", "running"].map((s) => stageSatisfied(s as never)), [true, true, false, false, false]);
});

test("stageState: a WAIVED record satisfies for its content; new content re-opens the stage (#478)", () => {
	assert.equal(stageState({ applies: true, fingerprint: "F1", record: rec({ result: "WAIVED", round: 2, reason: "the role emits no verdict line" }) }), "waived");
	assert.equal(stageState({ applies: true, fingerprint: "F2", record: rec({ result: "WAIVED" }) }), "pending", "new content is not covered by the waiver");
	assert.equal(stageState({ applies: true, fingerprint: "", record: rec({ result: "WAIVED" }) }), "skipped", "a skipped stage stays skipped whatever the record");
	assert.equal(stageState({ applies: true, fingerprint: "F1", running: true, record: rec({ result: "WAIVED" }) }), "running", "a child in flight outranks the record");
	assert.equal(stageSatisfied("waived"), true, "a waived stage is satisfied like an overruled one");
});

test("labelsApply: unset = every ticket; set = at least one label", () => {
	assert.equal(labelsApply({}, []), true);
	assert.equal(labelsApply({ labels: ["ui"] }, ["dl/in-review", "ui"]), true);
	assert.equal(labelsApply({ labels: ["ui"] }, ["dl/in-review"]), false);
});

test("stage records: put and read; a missing or corrupt file reads as none", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "stage-rec-"));
	assert.deepEqual(readStageRecords(dir), {});
	putStageRecord(dir, rec({}));
	putStageRecord(dir, rec({ stage: "a11y", result: "CHANGES", round: 2 }));
	putStageRecord(dir, rec({ result: "CHANGES", round: 1 }));
	const all = readStageRecords(dir);
	assert.deepEqual(Object.keys(all).sort(), ["a11y-1", "design-1"]);
	assert.equal(all["design-1"].result, "CHANGES", "a later record replaces the earlier one");
	writeFileSync(path.join(dir, "stages.json"), "{ nope");
	assert.deepEqual(readStageRecords(dir), {});
});

test("parseStagesBlock: defaults, and an invalid or duplicate entry is dropped with a warning", () => {
	const warns: string[] = [];
	const got = parseStagesBlock(
		[
			{ name: "design", role: "design-reviewer", at: "review" },
			{ name: "Bad Name", role: "r", at: "review" },
			{ name: "design", role: "other", at: "review" },
			{ name: "norole", at: "review" },
			{ name: "badat", role: "r", at: "post-merge" },
			"nope",
			{ name: "full", role: "r", at: "plan", required: false, paths: ["a/*"], labels: ["ui"], rubric: ["x"], threshold: 0.9, needs_image: ["x"], prepare: "true", prepare_seconds: 5, prepare_heavy: true, trusted_paths: ["s/*"], max_rounds: 1 },
			{ name: "coerced", role: "r", at: "ticket", threshold: 7, prepare_seconds: -1, max_rounds: 0, paths: [] },
		],
		(w) => warns.push(w),
	);
	assert.deepEqual(got.map((s) => s.name), ["design", "full", "coerced"]);
	assert.deepEqual(got[0], { name: "design", role: "design-reviewer", at: "review", required: true, paths: undefined, labels: undefined, rubric: undefined, threshold: 0.7, needsImage: undefined, prepare: undefined, prepareSeconds: 300, prepareHeavy: false, trustedPaths: undefined, maxRounds: 3 });
	assert.deepEqual(got[1], { name: "full", role: "r", at: "plan", required: false, paths: ["a/*"], labels: ["ui"], rubric: ["x"], threshold: 0.9, needsImage: ["x"], prepare: "true", prepareSeconds: 5, prepareHeavy: true, trustedPaths: ["s/*"], maxRounds: 1 });
	assert.deepEqual([got[2].threshold, got[2].prepareSeconds, got[2].maxRounds, got[2].paths], [0.7, 300, 3, undefined]);
	assert.equal(warns.length, 5, warns.join("\n"));
	assert.match(warns.join("\n"), /duplicate stage name "design"/);
	assert.deepEqual(parseStagesBlock(undefined), []);
	assert.deepEqual(parseStagesBlock({}), []);
	assert.deepEqual(stagesAt(got, "review").map((s) => s.name), ["design"]);
});

test("stageFingerprint: the variable values a stage used are part of the fingerprint (config-variables spec §4.5)", () => {
	const fx = makeFixture(BASE_CONFIG);
	try {
		git(fx, "checkout", "-qb", "feat/1-x");
		commit(fx, { "a.css": "a\n" });
		const plain = stageFingerprint(fx.repo, "main", "feat/1-x", ["*.css"]).fingerprint;
		assert.equal(stageFingerprint(fx.repo, "main", "feat/1-x", ["*.css"], "").fingerprint, plain, "no value: the fingerprint of a loop without variables");
		const a = stageFingerprint(fx.repo, "main", "feat/1-x", ["*.css"], "sandbox=alpha").fingerprint;
		const b = stageFingerprint(fx.repo, "main", "feat/1-x", ["*.css"], "sandbox=beta").fingerprint;
		assert.notEqual(a, plain);
		assert.notEqual(a, b, "a changed stamp value changes the fingerprint");
		assert.equal(stageFingerprint(fx.repo, "main", "feat/1-x", ["*.md"], "sandbox=alpha").fingerprint, "", "no matching file is still skipped");
	} finally { fx.cleanup(); }
});
