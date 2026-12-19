import assert from "node:assert/strict";
import test from "node:test";
import path from "node:path";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { runGateTrain } from "../../extension/src/gate.ts";
import { runMergeTrain } from "../../extension/src/merge.ts";
import { makeFixture } from "../fixtures.ts";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(HERE, "..", "..");
const SCRIPTS = path.join(ROOT, "scripts");

function env(fx: ReturnType<typeof makeFixture>) {
	const fakeBin = path.join(fx.dir, "bin");
	mkdirSync(fakeBin, { recursive: true });
	execFileSync("ln", ["-sf", path.join(ROOT, "tests", "fake-gh"), path.join(fakeBin, "gh")]);
	return {
		MULTIPI_HOME: path.join(fx.dir, "home"),
		MULTIPI_LOCK_DIR: path.join(fx.dir, "locks"),
		FAKE_GH_DIR: path.join(fx.dir, "gh"),
		MULTIPI_GH_SETTLE_SECONDS: "0",
		PATH: `${fakeBin}:${process.env.PATH}`,
	} as NodeJS.ProcessEnv;
}

const sh = (cwd: string, ...args: string[]) => execFileSync("git", args, { cwd, stdio: "pipe" });
function branch(fx: ReturnType<typeof makeFixture>, name: string, file: string, content: string) {
	sh(fx.repo, "checkout", "-qb", name, "origin/main");
	writeFileSync(path.join(fx.repo, file), content);
	sh(fx.repo, "add", "-A");
	sh(fx.repo, "commit", "-qm", name);
	sh(fx.repo, "push", "-q", "-u", "origin", name);
	sh(fx.repo, "checkout", "-q", "main");
}
function notes(fx: ReturnType<typeof makeFixture>, name: string, title: string) {
	const dir = path.join(fx.dir, "home", "proj", "notes");
	mkdirSync(dir, { recursive: true });
	writeFileSync(path.join(dir, `pr-${name.replaceAll("/", "_")}.md`), `${title}\n\n## Summary\nx\n\nCloses #n\n`);
}

test("gate: green train is classified green with the banner in tail", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		branch(fx, "feat/1-a", "a.txt", "a\n");
		branch(fx, "feat/2-b", "b.txt", "b\n");
		const out = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a", "feat/2-b"], env: env(fx) });
		assert.equal(out.status, "green");
		assert.equal(out.exitCode, 0);
		assert.ok(out.tail.includes("TRAIN GREEN"));
	} finally { fx.cleanup(); }
});

test("gate: failing check is red and keeps no green record", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: ["false"] }));
	try {
		branch(fx, "feat/1-a", "a.txt", "a\n");
		const out = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: env(fx) });
		assert.equal(out.status, "red");
		assert.equal(out.exitCode, 1);
		assert.ok(out.tail.includes("TRAIN RED"));
		assert.ok(!existsRecord(fx), "no green record after red");
	} finally { fx.cleanup(); }
});

test("gate: rebase conflict names the offending branch", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		branch(fx, "feat/1-x", "same.txt", "alpha\n");
		branch(fx, "feat/2-x", "same.txt", "beta\n");
		const out = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-x", "feat/2-x"], env: env(fx) });
		assert.equal(out.status, "conflict");
		assert.equal(out.branch, "feat/2-x");
		assert.equal(out.exitCode, 3);
	} finally { fx.cleanup(); }
});

test("merge: green train merges in order and reports both branches", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		const e = env(fx);
		branch(fx, "feat/1-a", "a.txt", "a\n");
		branch(fx, "feat/2-b", "b.txt", "b\n");
		notes(fx, "feat/1-a", "feat: a (#1)");
		notes(fx, "feat/2-b", "feat: b (#2)");
		const gate = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a", "feat/2-b"], env: e });
		assert.equal(gate.status, "green");
		const out = await runMergeTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a", "feat/2-b"], env: e });
		assert.equal(out.status, "merged");
		assert.deepEqual(out.merged, ["feat/1-a", "feat/2-b"]);
		const log = sh(fx.repo, "log", "--format=%s", "-2", "origin/main").toString().trim().split("\n");
		assert.deepEqual(log, ["feat: b (#2) (#101)", "feat: a (#1) (#100)"]);
	} finally { fx.cleanup(); }
});

// Ticket #430: the gate synthesizes ONE net-delta commit per branch with the
// "stack: … (gate step)" subject, and merge-train pushes that head before merging.
// A squash whose message source is the squashed commit (the service default on a
// one-commit PR — merge 5e3fc19 proved it) lands the plumbing subject on main and
// the branch's Conventional subject + ticket trailer disappear from the history.
// The pin: the squash subject is chosen by merge-train from the branch's OWN side
// of the merge, never from the synthesis.
//
// The sentinel is BOUND here (review #430): the producer (gate-train.sh), the two
// matchers (merge-train.sh) and this test used to carry four unbound copies of the
// subject literal — the producer could drift and the #429 regression return under a
// green test. The PR title is therefore READ from the gate's own synthesized head,
// never hand-copied: a producer change moves this fixture's title with it, the
// matchers miss it, and the assertion below reddens.
test("merge: the squash subject carries the branch's own Conventional subject, never the synthesized stack subject (#430)", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		const e = env(fx);
		// The branch carries its Conventional subject itself (the child protocol).
		sh(fx.repo, "checkout", "-qb", "feat/1-a", "origin/main");
		writeFileSync(path.join(fx.repo, "a.txt"), "a\n");
		sh(fx.repo, "add", "-A");
		sh(fx.repo, "commit", "-qm", "feat(train): the subject carrier (Refs #430)");
		sh(fx.repo, "push", "-q", "-u", "origin", "feat/1-a");
		sh(fx.repo, "checkout", "-q", "main");
		notes(fx, "feat/1-a", "feat(train): the subject carrier (Refs #430)");
		const gate = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(gate.status, "green");
		// The #429 geometry: the PR exists and its title WEARS the gate's synthesized
		// stack subject — read from the gate's OWN train ref, not a copied literal.
		const synthesized = sh(fx.repo, "log", "-1", "--format=%s", "train-feat/1-a").toString().trim();
		assert.ok(synthesized.length > 0, "the gate must synthesize a stack subject to wear");
		const body = path.join(fx.dir, "pr-body.txt");
		writeFileSync(body, "body\n");
		execFileSync("gh", [
			"pr", "create", "--head", "feat/1-a", "--base", "main",
			"--title", synthesized,
			"--body-file", body,
		], { cwd: fx.repo, env: e });
		const out = await runMergeTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(out.status, "merged", `the train must merge — ${out.tail}`);
		const subject = sh(fx.repo, "log", "--format=%s", "-1", "origin/main").toString().trim();
		assert.equal(subject, "feat(train): the subject carrier (Refs #430) (#100)");
	} finally { fx.cleanup(); }
});

// Ticket #430, review round — SHOULD FIX 2: the resume geometry. A crashed first
// run already pushed the synthesized head over <remote>/<branch>, and the PR title
// wears the synthesis. The branch's own history no longer carries its subject (the
// replay push replaced it), and the PR title is no help either: the subject must
// fall back to the notes file's first line — the PR title's own source, which
// open-pr.sh feeds and which survives the push. Without it the subject is empty,
// the merge takes the service default, and #429's regression lands on main.
test("merge: a resumed run whose remote head is already the synthesis squashes the notes file's subject (#430)", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		const e = env(fx);
		sh(fx.repo, "checkout", "-qb", "feat/1-a", "origin/main");
		writeFileSync(path.join(fx.repo, "a.txt"), "a\n");
		sh(fx.repo, "add", "-A");
		sh(fx.repo, "commit", "-qm", "feat(train): the subject carrier (Refs #430)");
		sh(fx.repo, "push", "-q", "-u", "origin", "feat/1-a");
		sh(fx.repo, "checkout", "-q", "main");
		notes(fx, "feat/1-a", "feat(train): the subject carrier (Refs #430)");
		const gate = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(gate.status, "green");
		const synthesized = sh(fx.repo, "log", "-1", "--format=%s", "train-feat/1-a").toString().trim();
		assert.ok(synthesized.length > 0);
		const body = path.join(fx.dir, "pr-body.txt");
		writeFileSync(body, "body\n");
		execFileSync("gh", [
			"pr", "create", "--head", "feat/1-a", "--base", "main",
			"--title", synthesized, "--body-file", body,
		], { cwd: fx.repo, env: e });
		// The crash: fake-gh holds the merge, so the FIRST run pushes the replayed
		// synthesis over the branch, then refuses to merge (exit 7, PR stays OPEN).
		const ghDir = path.join(fx.dir, "gh");
		mkdirSync(ghDir, { recursive: true });
		const hold = path.join(ghDir, "feat_1-a.merge-hold");
		writeFileSync(hold, "");
		const first = await runMergeTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(first.status, "pr-not-merged");
		// The resume condition is real, not assumed: the remote head IS the synthesis.
		assert.equal(
			sh(fx.repo, "rev-parse", "origin/feat/1-a").toString().trim(),
			sh(fx.repo, "rev-parse", "train-feat/1-a").toString().trim(),
			"the crashed run must have pushed the synthesized head over the branch",
		);
		rmSync(hold);
		const out = await runMergeTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(out.status, "merged", `the resumed train must merge — ${out.tail}`);
		const subject = sh(fx.repo, "log", "--format=%s", "-1", "origin/main").toString().trim();
		assert.equal(subject, "feat(train): the subject carrier (Refs #430) (#100)");
	} finally { fx.cleanup(); }
});

test("merge: no green record -> refused (8)", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		const e = env(fx);
		branch(fx, "feat/0-other", "other.txt", "o\n");
		branch(fx, "feat/1-a", "a.txt", "a\n");
		notes(fx, "feat/1-a", "feat: a (#1)");
		// Gate a DIFFERENT branch: creates the gate worktree and a green record.
		const gate = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/0-other"], env: e });
		assert.equal(gate.status, "green");
		execFileSync("rm", ["-f", path.join(fx.dir, "home", "proj", "train-green.txt")]);
		const out = await runMergeTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(out.status, "refused");
		assert.equal(out.exitCode, 8);
	} finally { fx.cleanup(); }
});

test("merge: missing notes -> notes-missing (5)", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		const e = env(fx);
		branch(fx, "feat/1-a", "a.txt", "a\n");
		const gate = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(gate.status, "green");
		const out = await runMergeTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(out.status, "notes-missing");
		assert.equal(out.exitCode, 5);
	} finally { fx.cleanup(); }
});

test("merge: base moved after the gate -> tree-differs (4)", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		const e = env(fx);
		branch(fx, "feat/1-a", "a.txt", "a\n");
		notes(fx, "feat/1-a", "feat: a (#1)");
		const gate = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(gate.status, "green");
		writeFileSync(path.join(fx.repo, "moved.txt"), "moved\n");
		sh(fx.repo, "add", "-A");
		sh(fx.repo, "commit", "-qm", "main moved");
		sh(fx.repo, "push", "-q", "origin", "main");
		const out = await runMergeTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(out.status, "tree-differs");
		assert.equal(out.exitCode, 4);
	} finally { fx.cleanup(); }
});

test("merge: branch changed after the gate -> branch-changed (6)", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		const e = env(fx);
		branch(fx, "feat/1-a", "a.txt", "a\n");
		notes(fx, "feat/1-a", "feat: a (#1)");
		const gate = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(gate.status, "green");
		sh(fx.repo, "checkout", "-q", "feat/1-a");
		writeFileSync(path.join(fx.repo, "a.txt"), "a2\n");
		sh(fx.repo, "commit", "-qam", "more");
		sh(fx.repo, "push", "-q", "origin", "feat/1-a");
		sh(fx.repo, "checkout", "-q", "main");
		const out = await runMergeTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(out.status, "branch-changed");
		assert.equal(out.exitCode, 6);
	} finally { fx.cleanup(); }
});

function existsRecord(fx: ReturnType<typeof makeFixture>): boolean {
	try {
		execFileSync("test", ["-f", path.join(fx.dir, "home", "proj", "train-green.txt")], { stdio: "pipe" });
		return true;
	} catch {
		return false;
	}
}

// --- ticket #251: the per-train green ledger ------------------------------------
//
// The regression these pins prevent: the green record used to be a SINGLE SLOT
// (<state>/train-green.txt, last gate run wins). ANY train's gate run between a green
// gate and its merge destroyed that train's mergeability — #193 gated green, #243's red
// run overwrote the slot, the merge refused "no green train recorded", and the recovery
// was a full re-gate. The ledger keeps one entry per green train; these pins guard the
// interleave fix, the fail-closed refusal, and the untouched display slot.

/** Rewrite the fixture's config (the gate reads the working-tree file at run start). */
function setChecks(fx: ReturnType<typeof makeFixture>, checks: unknown[]) {
	writeFileSync(path.join(fx.repo, ".devloop.json"), JSON.stringify({ base_branch: "main", checks }));
}

/** Run the operator board; its rc varies with fixture state — only the render matters. */
function boardOut(fx: ReturnType<typeof makeFixture>, e: NodeJS.ProcessEnv): string {
	try {
		return execFileSync("bash", [path.join(ROOT, "scripts", "multipi-board.sh")], {
			cwd: fx.repo, env: e, stdio: ["ignore", "pipe", "pipe"], encoding: "utf8",
		});
	} catch (err) {
		const ex = err as { stdout?: string | Buffer; stderr?: string | Buffer };
		return `${ex.stdout ?? ""}${ex.stderr ?? ""}`;
	}
}

test("merge: an interleaved red gate run does not destroy the earlier green train (#251)", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		const e = env(fx);
		branch(fx, "feat/1-a", "a.txt", "a\n");
		notes(fx, "feat/1-a", "feat: a (#1)");
		branch(fx, "feat/2-b", "b.txt", "b\n");
		const ga = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(ga.status, "green");
		// Train B's gate runs RED in between — the witnessed incident shape (#243 over #193).
		setChecks(fx, ["false"]);
		const gb = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/2-b"], env: e });
		assert.equal(gb.status, "red");
		// The single-slot record is gone; the per-train ledger entry for A must survive it.
		const out = await runMergeTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(out.exitCode, 0, `interleaved gate run destroyed the green train: ${out.tail}`);
		assert.equal(out.status, "merged");
		assert.deepEqual(out.merged, ["feat/1-a"]);
	} finally { fx.cleanup(); }
});

test("merge: a train that never went green cannot ride an earlier green record (#251)", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		const e = env(fx);
		branch(fx, "feat/1-a", "a.txt", "a\n");
		notes(fx, "feat/1-a", "feat: a (#1)");
		branch(fx, "feat/2-b", "b.txt", "b\n");
		const ga = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(ga.status, "green");
		setChecks(fx, ["false"]);
		const gb = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/2-b"], env: e });
		assert.equal(gb.status, "red");
		// B never went green: A's surviving entry must NOT enable B (fail-closed, rc 8).
		const out = await runMergeTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/2-b"], env: e });
		assert.equal(out.status, "refused");
		assert.equal(out.exitCode, 8);
		assert.ok(out.tail.includes("no green train recorded"), out.tail);
	} finally { fx.cleanup(); }
});

test("gate: the display slot keeps the last run — gate-last format and the board line (#251)", async () => {
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		const e = env(fx);
		branch(fx, "feat/1-a", "a.txt", "a\n");
		const lastPath = path.join(fx.dir, "home", "proj", "gate-last.txt");
		const ga = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(ga.status, "green");
		// The display slot's format is the board's contract: one key=value line, untouched by #251.
		const green1 = readFileSync(lastPath, "utf8");
		assert.match(green1, /^result=green ts=\d+ detail=- logdir=\S+ branches=feat\/1-a\n$/);
		assert.ok(boardOut(fx, e).includes("gate: GREEN"), "board renders the green run");
		// Order 1 — green then red: the board shows RED (the LAST run, whatever the result).
		setChecks(fx, ["false"]);
		const gr = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(gr.status, "red");
		assert.match(readFileSync(lastPath, "utf8"), /^result=red ts=\d+ detail=\S+ logdir=\S+ branches=feat\/1-a\n$/);
		assert.ok(boardOut(fx, e).includes("gate: RED"), "board renders the red run");
		// Order 2 — red then green: the board shows GREEN.
		setChecks(fx, [{ name: "unit", command: "true", heavy: false }]);
		const gg = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e });
		assert.equal(gg.status, "green");
		assert.match(readFileSync(lastPath, "utf8"), /^result=green ts=\d+ detail=- logdir=\S+ branches=feat\/1-a\n$/);
		assert.ok(boardOut(fx, e).includes("gate: GREEN"), "board renders the green run again");
	} finally { fx.cleanup(); }
});

test("gate: the ledger entry carries the BASE oid in field 5 and the base-derived key (#251)", async () => {
	// Regression pinned: the stacking loop reassigns base_ref to each train branch, so
	// reading it after the loop yielded the LAST TRAIN'S TIP — field 5 and the key held
	// wrong data on every green entry. The contract: field 5 is the base oid, and the
	// name's key is sha256("<base oid>\n<ordered csv>") truncated to 16 hex.
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		const e = env(fx);
		branch(fx, "feat/1-a", "a.txt", "a\n");
		branch(fx, "feat/2-b", "b.txt", "b\n");
		const baseOid = sh(fx.repo, "rev-parse", "origin/main").toString().trim();
		const tip = sh(fx.repo, "rev-parse", "origin/feat/2-b").toString().trim();
		const gate = await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a", "feat/2-b"], env: e });
		assert.equal(gate.status, "green");
		const trainsDir = path.join(fx.dir, "home", "proj", "trains");
		const entries = readdirSync(trainsDir);
		assert.equal(entries.length, 1, `expected one ledger entry, got: ${entries.join(", ")}`);
		const rows = readFileSync(path.join(trainsDir, entries[0]), "utf8").trim().split("\n");
		assert.equal(rows.length, 2);
		for (const row of rows) {
			const field5 = row.split(" ")[4];
			assert.equal(field5, baseOid, `field 5 must be the base oid ${baseOid}, not the train tip ${tip} — got ${field5}`);
		}
		const key = createHash("sha256").update(`${baseOid}\nfeat/1-a,feat/2-b`).digest("hex").slice(0, 16);
		assert.match(entries[0], new RegExp(`^\\d+-${key}\\.txt$`), `entry name must carry the base-derived key ${key}`);
	} finally { fx.cleanup(); }
});

test("cleanup: an abandoned ledger entry past stale_days is swept, a young one stays (#251)", async () => {
	// Regression pinned: a green train that is ABANDONED leaves its <state>/trains/ entry
	// forever (an entry is consumed only on a FULL merge), and the dispatch check rescans
	// every entry. cleanup-worktrees.sh reclaims entries past cleanup.stale_days under its
	// own consent: DRYRUN without --apply, removal with.
	const fx = makeFixture(JSON.stringify({ base_branch: "main", checks: [{ name: "unit", command: "true", heavy: false }] }));
	try {
		const e = env(fx);
		branch(fx, "feat/1-a", "a.txt", "a\n");
		branch(fx, "feat/2-b", "b.txt", "b\n");
		assert.equal((await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/1-a"], env: e })).status, "green");
		assert.equal((await runGateTrain({ scriptsDir: SCRIPTS, repoRoot: fx.repo, branches: ["feat/2-b"], env: e })).status, "green");
		const trainsDir = path.join(fx.dir, "home", "proj", "trains");
		const entries = readdirSync(trainsDir);
		assert.equal(entries.length, 2, "two green trains, two entries");
		const oldEntry = entries.find((n) => readFileSync(path.join(trainsDir, n), "utf8").startsWith("feat/1-a "))!;
		const youngEntry = entries.find((n) => n !== oldEntry)!;
		// Backdate the feat/1-a entry 20 days — past the default 14-day stale window.
		const suffix = oldEntry.slice(oldEntry.indexOf("-") + 1);
		const staleName = `${Date.now() - 20 * 86400 * 1000}-${suffix}`;
		renameSync(path.join(trainsDir, oldEntry), path.join(trainsDir, staleName));
		const cleanup = (...args: string[]) =>
			execFileSync("bash", [path.join(ROOT, "scripts", "cleanup-worktrees.sh"), ...args, fx.repo], {
				cwd: fx.repo, env: e, stdio: ["ignore", "pipe", "pipe"], encoding: "utf8",
			});
		assert.ok(cleanup().includes(`DRYRUN ${staleName}`), "dry-run names the stale entry");
		assert.ok(existsSync(path.join(trainsDir, staleName)), "dry-run removes nothing");
		cleanup("--apply");
		assert.ok(!existsSync(path.join(trainsDir, staleName)), "the abandoned entry past stale_days is swept");
		assert.ok(existsSync(path.join(trainsDir, youngEntry)), "a young entry is kept");
	} finally { fx.cleanup(); }
});
