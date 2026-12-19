import assert from "node:assert/strict";
import test from "node:test";
import { spawnSync } from "node:child_process";
import {
	mkdirSync, mkdtempSync, readFileSync, existsSync,
	rmSync, writeFileSync,
} from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { scrubPolicyShims } from "../fixtures.ts";

/**
 * The provenance stamp pins (ticket #428), driven through the SHIPPED install.sh
 * and doctor.sh in throwaway repositories — the same launch-a-script-in-a-temp-repo
 * shape doctor.test.ts uses. Regressions prevented:
 *   - install.sh stopping without a stamp, or stamping the wrong oid (the source
 *     HEAD, not the target's): a stale installed loop then reads as fresh;
 *   - a re-run leaving the OLD stamp behind: the overwrite is the idempotency pin;
 *   - the doctor note riding as MISSING/PROBLEM or moving the rc: staleness is a
 *     NOTE, never a breakage (the acceptance criterion);
 *   - the note appearing for a tree with NO stamp (an uninstalled-by-stamp tree
 *     is not a problem), even when an upstream resolves;
 *   - the upstream gap going unreported when MULTIPI_SOURCE or a sibling multipi
 *     clone resolves: both oids and the gap must be named;
 *   - an oid the upstream does not know crashing or silently claiming a count;
 *   - MULTIPI_SOURCE set to something UNUSABLE skipping the sibling fallback the
 *     spec pins (SPEC §13: "unset or unusable falls back to a sibling clone");
 *   - a source tree carrying no git metadata stamping anything but `oid=unknown`.
 */
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const INSTALL = path.join(ROOT, "scripts", "install.sh");
const DOCTOR = path.join(ROOT, "scripts", "doctor.sh");

/** PATH minus every entry whose git or gh is an interpreted script (tests/fixtures.ts). */
const SCRUBBED_PATH = scrubPolicyShims(process.env.PATH ?? "");

/** The installer version the stamp must carry: this repo's package.json version. */
const PKG_VERSION = (JSON.parse(readFileSync(path.join(ROOT, "package.json"), "utf8")) as { version: string }).version;

const escapeRe = (s: string): string => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

interface Fx {
	dir: string;
	repo: string;
	env: NodeJS.ProcessEnv;
	gitconfig: string;
}

/** A scratch root + an empty target repo + a hermetic env (git identity, scrubbed PATH). */
function makeFx(): Fx {
	const dir = mkdtempSync(path.join(os.tmpdir(), "stamp-test-"));
	const repo = path.join(dir, "repo");
	mkdirSync(repo, { recursive: true });
	mkdirSync(path.join(dir, "home"), { recursive: true });
	const gitconfig = path.join(dir, "gitconfig");
	writeFileSync(gitconfig, "[user]\n\tname = Dev Loop Test\n\temail = devloop-test@example.invalid\n");
	const env: NodeJS.ProcessEnv = {
		PATH: SCRUBBED_PATH,
		GIT_CONFIG_GLOBAL: gitconfig,
		GIT_CONFIG_SYSTEM: "/dev/null",
		HOME: path.join(dir, "home"),
	};
	return { dir, repo, env, gitconfig };
}

function git(args: string[], cwd: string, env: NodeJS.ProcessEnv): string {
	const r = spawnSync("git", args, { cwd, encoding: "utf8", env, timeout: 60_000 });
	assert.equal(r.status, 0, `git ${args.join(" ")} in ${cwd} failed: ${r.stderr}`);
	return r.stdout.trim();
}

/** A git repo with ONE commit; returns the HEAD oid. */
function gitInitRepo(dir: string, env: NodeJS.ProcessEnv, file: string): string {
	mkdirSync(dir, { recursive: true });
	git(["init", "-q", "-b", "main"], dir, env);
	writeFileSync(path.join(dir, file), "seed\n");
	git(["add", file], dir, env);
	git(["commit", "-qm", `chore: seed ${file}`], dir, env);
	return git(["rev-parse", "HEAD"], dir, env);
}

/** A SECOND commit in the repo; returns the new HEAD oid. */
function gitSecondCommit(dir: string, env: NodeJS.ProcessEnv, file: string): string {
	writeFileSync(path.join(dir, file), "second\n");
	git(["add", file], dir, env);
	git(["commit", "-qm", `chore: second ${file}`], dir, env);
	return git(["rev-parse", "HEAD"], dir, env);
}

/** A hand-written stamp at the repo's .pi/MULTIPI-STAMP. */
function writeStamp(repo: string, oid: string | null): void {
	mkdirSync(path.join(repo, ".pi"), { recursive: true });
	const body = oid === null
		? "# a stamp with no oid line\ninstalled=2026-12-19T00:00:00Z\ninstaller=0.0.0-test\n"
		: `# a test stamp\noid=${oid}\ninstalled=2026-12-19T00:00:00Z\ninstaller=0.0.0-test\n`;
	writeFileSync(path.join(repo, ".pi", "MULTIPI-STAMP"), body);
}

/** The doctor env: hermetic keys only (the doctor.test.ts discipline). */
function doctorEnv(fx: Fx, extra: NodeJS.ProcessEnv = {}): NodeJS.ProcessEnv {
	return {
		PATH: SCRUBBED_PATH,
		MULTIPI_HOME: path.join(fx.dir, "home", "multipi"),
		MULTIPI_LOCK_DIR: path.join(fx.dir, "locks"),
		GIT_CONFIG_GLOBAL: fx.gitconfig,
		GIT_CONFIG_SYSTEM: "/dev/null",
		GH_REPO: "",
		MULTIPI_CHILD: "",
		MULTIPI_DECISION_NOW: "",
		...extra,
	};
}

/** Run the shipped doctor.sh in a target repo (a minimal valid config in place). */
function runDoctor(fx: Fx, extra: NodeJS.ProcessEnv = {}, repoDir: string = fx.repo) {
	writeFileSync(path.join(repoDir, ".devloop.json"), "{}");
	return spawnSync("bash", [DOCTOR], {
		cwd: repoDir, encoding: "utf8", env: doctorEnv(fx, extra), timeout: 120_000,
	});
}

/** The pinned final summary line (`doctor: ready` / `doctor: N problem(s)`). */
function summary(r: { stdout: string; stderr: string }): string {
	return (r.stdout + r.stderr).match(/^doctor: .*$/m)?.[0] ?? "<no summary line>";
}

/** The provenance note line, or "" when the run printed none. */
function provenanceLine(r: { stdout: string; stderr: string }): string {
	return (r.stdout + r.stderr).split("\n").find((l) => l.includes("provenance:")) ?? "";
}

// --- the stamp itself (install.sh) ---------------------------------------------------------

test("install.sh stamps the target with the source oid, the install time and the installer version", () => {
	const fx = makeFx();
	try {
		// The SOURCE is the tree that hosts install.sh — this repository. The stamp
		// records ITS head: the commit the copied files came from.
		const srcOid = git(["rev-parse", "HEAD"], ROOT, fx.env);
		git(["init", "-q", "-b", "main"], fx.repo, fx.env);
		const r = spawnSync("bash", [INSTALL, fx.repo], { encoding: "utf8", env: fx.env, timeout: 120_000 });
		assert.equal(r.status, 0, `install.sh failed: ${r.stderr}`);
		const stampPath = path.join(fx.repo, ".pi", "MULTIPI-STAMP");
		assert.ok(existsSync(stampPath), "install.sh must write .pi/MULTIPI-STAMP into the target (#428)");
		const stamp = readFileSync(stampPath, "utf8");
		assert.match(stamp, new RegExp(`^oid=${srcOid}$`, "m"), `the stamp must carry the SOURCE HEAD oid:\n${stamp}`);
		assert.match(stamp, /^installed=\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/m, `the stamp must carry a UTC install time:\n${stamp}`);
		assert.match(stamp, new RegExp(`^installer=${escapeRe(PKG_VERSION)}$`, "m"), `the stamp must carry the installer version (${PKG_VERSION}):\n${stamp}`);
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});

test("a re-run overwrites a stale stamp instead of leaving it behind", () => {
	const fx = makeFx();
	try {
		git(["init", "-q", "-b", "main"], fx.repo, fx.env);
		// A stale stamp from an older install: an old oid and an old timestamp.
		const staleOid = "cafe".repeat(10);
		writeStamp(fx.repo, staleOid);
		const stampPath = path.join(fx.repo, ".pi", "MULTIPI-STAMP");
		const before = readFileSync(stampPath, "utf8");
		assert.ok(before.includes("installed=2026-12-19T00:00:00Z"), "fixture error: the stale stamp is malformed");
		const r = spawnSync("bash", [INSTALL, fx.repo], { encoding: "utf8", env: fx.env, timeout: 120_000 });
		assert.equal(r.status, 0, `the re-run failed: ${r.stderr}`);
		const stamp = readFileSync(stampPath, "utf8");
		assert.ok(stamp.includes(`oid=${git(["rev-parse", "HEAD"], ROOT, fx.env)}\n`), `the re-run must overwrite the stamp with the current source head:\n${stamp}`);
		assert.ok(!stamp.includes(staleOid), `the stale oid survived the overwrite:\n${stamp}`);
		assert.ok(!stamp.includes("installed=2026-12-19T00:00:00Z"), `the stale timestamp survived the overwrite:\n${stamp}`);
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});

// --- the doctor note (purely additive) -----------------------------------------------------

test("the provenance note is a NOTE with the stamp, silent after deletion, and the rc is untouched", () => {
	const fx = makeFx();
	try {
		git(["init", "-q", "-b", "main"], fx.repo, fx.env);
		const stampOid = "0123456789abcdef".repeat(2) + "01234567";
		writeStamp(fx.repo, stampOid);
		const withStamp = runDoctor(fx);
		const out1 = withStamp.stdout + withStamp.stderr;
		const line = provenanceLine(withStamp);
		assert.notEqual(line, "", `the stamp printed no provenance note: ${out1.slice(-800)}`);
		assert.ok(line.startsWith("note"), `the note must ride as a NOTE, never MISSING/PROBLEM: ${line}`);
		assert.ok(line.includes(stampOid), `the note must name the installed oid: ${line}`);
		// No upstream in this fixture (no MULTIPI_SOURCE, no sibling multipi): the
		// stamp alone is the record.
		assert.ok(line.includes("no upstream source resolved"), `the no-upstream state must be named: ${line}`);
		rmSync(path.join(fx.repo, ".pi", "MULTIPI-STAMP"));
		const without = runDoctor(fx);
		const out2 = without.stdout + without.stderr;
		assert.ok(!out2.includes("provenance"), `the deleted stamp still printed a provenance note: ${out2.slice(-800)}`);
		assert.equal(without.status, withStamp.status, "deleting the stamp must not move the rc");
		assert.equal(summary(without), summary(withStamp), "deleting the stamp must not move the problem count");
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});

test("a tree with no stamp stays silent even when an upstream source resolves", () => {
	const fx = makeFx();
	try {
		git(["init", "-q", "-b", "main"], fx.repo, fx.env);
		gitInitRepo(path.join(fx.dir, "upstream"), fx.env, "up.txt");
		const r = runDoctor(fx, { MULTIPI_SOURCE: path.join(fx.dir, "upstream") });
		const out = r.stdout + r.stderr;
		assert.ok(!out.includes("provenance"), `a stamp-less tree must print no provenance note: ${out.slice(-800)}`);
		assert.match(summary(r), /^doctor: (ready|\d+ problem\(s\))$/, `the pinned summary line must survive: ${summary(r)}`);
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});

test("a stamp with no oid line is silent", () => {
	const fx = makeFx();
	try {
		git(["init", "-q", "-b", "main"], fx.repo, fx.env);
		writeStamp(fx.repo, null);
		const r = runDoctor(fx);
		const out = r.stdout + r.stderr;
		assert.ok(!out.includes("provenance"), `a stamp without an oid must print no note: ${out.slice(-800)}`);
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});

test("a stamp with oid=unknown is silent even when an upstream source resolves (#431)", () => {
	const fx = makeFx();
	try {
		// install.sh degrades to `oid=unknown` when the source tree carries no git
		// metadata (a tree exported without .git). The literal `unknown` is a MISSING-oid
		// marker, not an oid: SPEC §11's "no stamp (or no oid in it): no note" applies.
		git(["init", "-q", "-b", "main"], fx.repo, fx.env);
		writeStamp(fx.repo, "unknown");
		gitInitRepo(path.join(fx.dir, "upstream"), fx.env, "up.txt");
		const r = runDoctor(fx, { MULTIPI_SOURCE: path.join(fx.dir, "upstream") });
		const out = r.stdout + r.stderr;
		assert.ok(!out.includes("provenance"), `a stamp with oid=unknown must print no note, resolving upstream or not: ${out.slice(-800)}`);
		assert.match(summary(r), /^doctor: (ready|\d+ problem\(s\))$/, `the pinned summary line must survive: ${summary(r)}`);
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});

// --- the upstream gap ------------------------------------------------------------------------

/** Shared assertions for a resolved-upstream note: both oids, the gap, a NOTE. */
function assertGapNote(line: string, installedOid: string, upstreamOid: string): void {
	assert.notEqual(line, "", "the stamp printed no provenance note");
	assert.ok(line.startsWith("note"), `the note must ride as a NOTE, never MISSING/PROBLEM: ${line}`);
	assert.ok(line.includes(installedOid), `the note must name the installed oid: ${line}`);
	assert.ok(line.includes(upstreamOid), `the note must name the upstream oid: ${line}`);
}

test("a forged older oid with MULTIPI_SOURCE names both oids and the gap", () => {
	const fx = makeFx();
	try {
		git(["init", "-q", "-b", "main"], fx.repo, fx.env);
		const up = path.join(fx.dir, "upstream");
		const oldOid = gitInitRepo(up, fx.env, "a.txt");
		const headOid = gitSecondCommit(up, fx.env, "b.txt");
		writeStamp(fx.repo, oldOid);
		const r = runDoctor(fx, { MULTIPI_SOURCE: up });
		const line = provenanceLine(r);
		assertGapNote(line, oldOid, headOid);
		assert.ok(line.includes("1 commit ahead"), `the note must name the gap (one commit ahead): ${line}`);
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});

test("a sibling multipi clone resolves the upstream when MULTIPI_SOURCE is unset", () => {
	const fx = makeFx();
	try {
		git(["init", "-q", "-b", "main"], fx.repo, fx.env);
		const sib = path.join(fx.dir, "multipi");
		const oldOid = gitInitRepo(sib, fx.env, "a.txt");
		const headOid = gitSecondCommit(sib, fx.env, "b.txt");
		writeStamp(fx.repo, oldOid);
		const r = runDoctor(fx); // no MULTIPI_SOURCE in the hermetic env
		const line = provenanceLine(r);
		assertGapNote(line, oldOid, headOid);
		assert.ok(line.includes("1 commit ahead"), `the note must name the gap (one commit ahead): ${line}`);
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});

test("a target repo NAMED multipi never resolves the sibling upstream to itself", () => {
	const fx = makeFx();
	try {
		// review-428, SHOULD FIX 1: the naive sibling path `$(dirname DL_ROOT)/multipi`
		// resolves to the TARGET ITSELF when the target repo is named `multipi` and is
		// NOT the source. The doctor then named the target as its own "upstream ... 1
		// commit ahead" — a phantom signal about the target's own history. A sibling is
		// by definition NOT the target: when the canonical paths coincide, the sibling
		// leg must skip and the stamp-alone record must speak.
		const target = path.join(fx.dir, "target", "multipi");
		mkdirSync(target, { recursive: true });
		const oldOid = gitInitRepo(target, fx.env, "a.txt");
		gitSecondCommit(target, fx.env, "b.txt"); // the target is ONE ahead of its own stamp
		writeStamp(target, oldOid);
		const r = runDoctor(fx, {}, target);
		const out = r.stdout + r.stderr;
		const line = provenanceLine(r);
		assert.notEqual(line, "", `the stamp printed no provenance note: ${out.slice(-800)}`);
		assert.ok(line.startsWith("note"), `the note must ride as a NOTE, never MISSING/PROBLEM: ${line}`);
		assert.ok(line.includes(oldOid), `the note must name the installed oid: ${line}`);
		assert.ok(!line.includes(target), `the target must NEVER be named as its own upstream: ${line}`);
		assert.ok(!line.includes("ahead"), `a target named multipi must not claim a gap against itself: ${line}`);
		assert.ok(line.includes("no upstream source resolved"), `without a real sibling the stamp alone is the record: ${line}`);
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});

test("MULTIPI_SOURCE set to an unusable path falls back to the sibling multipi clone", () => {
	const fx = makeFx();
	try {
		git(["init", "-q", "-b", "main"], fx.repo, fx.env);
		// SPEC §13 pins the fallback: MULTIPI_SOURCE "unset or unusable" falls back to
		// a sibling `multipi` clone. "Unusable" includes a path that exists but is NOT
		// a git checkout — the usability probe (git rev-parse --verify HEAD) must
		// reject it and the sibling must still resolve.
		const unusable = path.join(fx.dir, "not-a-checkout");
		mkdirSync(unusable);
		writeFileSync(path.join(unusable, "readme.txt"), "a directory, not a checkout\n");
		const sib = path.join(fx.dir, "multipi");
		const oldOid = gitInitRepo(sib, fx.env, "a.txt");
		const headOid = gitSecondCommit(sib, fx.env, "b.txt");
		writeStamp(fx.repo, oldOid);
		const r = runDoctor(fx, { MULTIPI_SOURCE: unusable });
		const line = provenanceLine(r);
		assertGapNote(line, oldOid, headOid);
		assert.ok(line.includes("1 commit ahead"), `the fallback must still name the gap: ${line}`);
		assert.ok(!line.includes(unusable), `the unusable source must never be named as the upstream: ${line}`);
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});

test("a source tree that is not a git repo is stamped oid=unknown", () => {
	const fx = makeFx();
	try {
		// The nit folded into review-428: install.sh's oid leg degrades to `unknown`
		// when the SOURCE tree carries no git metadata. Export the tracked tree WITHOUT
		// .git to reproduce that source shape, then install from it.
		const src = path.join(fx.dir, "src-no-git");
		mkdirSync(src);
		const exported = spawnSync("bash", ["-c", 'git archive HEAD | tar -x -C "$1"', "export", src], {
			cwd: ROOT, encoding: "utf8", env: fx.env, timeout: 120_000,
		});
		assert.equal(exported.status, 0, `exporting the source tree failed: ${exported.stderr}`);
		assert.ok(!existsSync(path.join(src, ".git")), "fixture error: the exported source must carry no git metadata");
		const target = path.join(fx.dir, "target");
		mkdirSync(target, { recursive: true });
		git(["init", "-q", "-b", "main"], target, fx.env);
		const inst = spawnSync("bash", [path.join(src, "scripts", "install.sh"), target], {
			encoding: "utf8", env: fx.env, timeout: 120_000,
		});
		assert.equal(inst.status, 0, `install.sh failed: ${inst.stderr}`);
		const stamp = readFileSync(path.join(target, ".pi", "MULTIPI-STAMP"), "utf8");
		assert.match(stamp, /^oid=unknown$/m, `a non-git source tree must stamp oid=unknown, never a crash or an empty oid:\n${stamp}`);
		assert.match(stamp, /^installed=\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/m, `the stamp must still carry a UTC install time:\n${stamp}`);
		assert.match(stamp, new RegExp(`^installer=${escapeRe(PKG_VERSION)}$`, "m"), `the stamp must still carry the installer version:\n${stamp}`);
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});

test("a current stamp reads as matching the upstream, never as a gap", () => {
	const fx = makeFx();
	try {
		git(["init", "-q", "-b", "main"], fx.repo, fx.env);
		const up = path.join(fx.dir, "upstream");
		const headOid = gitInitRepo(up, fx.env, "a.txt");
		writeStamp(fx.repo, headOid); // stamped AT the upstream head: fresh
		const r = runDoctor(fx, { MULTIPI_SOURCE: up });
		const line = provenanceLine(r);
		assert.notEqual(line, "", `the fresh stamp printed no provenance note: ${(r.stdout + r.stderr).slice(-600)}`);
		assert.ok(line.startsWith("note"), `the note must ride as a NOTE: ${line}`);
		assert.ok(line.includes(headOid), `the note must name the oid: ${line}`);
		assert.ok(line.includes("matches upstream"), `a fresh stamp must read as matching, never as a gap: ${line}`);
		assert.ok(!line.includes("ahead"), `a fresh stamp must not claim a gap: ${line}`);
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});

test("an oid the upstream does not know prints both oids and says so", () => {
	const fx = makeFx();
	try {
		git(["init", "-q", "-b", "main"], fx.repo, fx.env);
		const up = path.join(fx.dir, "upstream");
		const headOid = gitInitRepo(up, fx.env, "a.txt"); // one commit: the init oid IS the head
		const fakeOid = "deadbeef".repeat(5);
		writeStamp(fx.repo, fakeOid);
		const r = runDoctor(fx, { MULTIPI_SOURCE: up });
		const line = provenanceLine(r);
		assertGapNote(line, fakeOid, headOid);
		assert.ok(line.includes("not in the upstream history"), `the note must say the oid is unknown to the upstream: ${line}`);
	} finally {
		rmSync(fx.dir, { recursive: true, force: true });
	}
});
