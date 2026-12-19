// Regression guards (#308): the smoke suite runs as parallel parts under a runner that
// aggregates rc and leg counts, and the fixture-config snapshot/restore pair restores
// LOUDLY instead of silently consuming a stale backup.
//
// What each test prevents:
//   1. an aggregated run that stays GREEN while a part failed (the aggregation blind spot
//      that made the monolith's silent restore survivable), or hides WHICH part failed;
//   2. a leg lost or added between parts without the manifest noticing (the parity gate);
//   3. the #308 bug class itself: a restore that writes nothing because its backup was
//      consumed earlier — the entry config must come back after a mid-run dirty;
//   4. a restore whose failure is silent — a missing snapshot must redden loudly;
//   5. the runner's own scratch root surviving the run — one leaked root per suite run
//      until the 24 h sweep, against the #224 removal policy;
//   6. a runner knob leaking into the part: heavy.sh exports MULTIPI_SLOT=<outer slot>,
//      and a part reading it would act on a slot number that is not its own.
//   7. the summary understating the legs a reader sees (#326): a part whose trailer is
//      missing or malformed contributed nothing to the counts while its PASS/FAIL lines
//      still printed — the legs must be counted from the emitter's own log lines;
//   8. the summary understating a part KILLED before its rc file landed (#333): the
//      died-before-it-reported shape counted nothing while its legs still printed;
//   9. the manifest's Totals comment drifting false from the part sums (#333,
//      review-322 r2): the stated total must equal the sum of the part counts;
//   10. a config key the seed fixture carries but the mkcfg no-extra restore drops —
//      every `mkcfg ''` restore then leaves tracked dirt behind, and a clean-tree
//      precondition reddens the sections downstream of it (the #417 part-06 leak).
import assert from "node:assert/strict";
import test from "node:test";
import { spawn } from "node:child_process";
import { mkdtempSync, mkdirSync, writeFileSync, rmSync, readdirSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const RUNNER = path.join(REPO, "tests", "smoke-runner.sh");
const LIB = path.join(REPO, "tests", "smoke-lib.sh");

/** Run a command, capturing stdout+stderr and the exit code. */
function run(cmd: string, args: string[], opts: { cwd: string; env: NodeJS.ProcessEnv }): Promise<{ rc: number | null; out: string }> {
	return new Promise((resolve) => {
		const child = spawn(cmd, args, { ...opts, stdio: ["ignore", "pipe", "pipe"] });
		let out = "";
		child.stdout.on("data", (d: Buffer) => (out += d.toString()));
		child.stderr.on("data", (d: Buffer) => (out += d.toString()));
		child.on("exit", (rc) => resolve({ rc, out }));
	});
}

/** A fake part that exercises the real lib contract: init, legs, trailer, exit code. */
function writePart(dir: string, name: string, legs: { ok: boolean; text: string }[]): void {
	const script = [
		"#!/usr/bin/env bash",
		"set -u",
		`. "${LIB}"`,
		`smoke_part_init "${name}"`,
		...legs.map((l) => `${l.ok ? "pass" : "fail"} "${l.text}"`),
		"smoke_part_done",
		"",
	].join("\n");
	writeFileSync(path.join(dir, `${name}.sh`), script);
}

function writeManifest(dir: string, entries: [string, number][]): void {
	writeFileSync(path.join(dir, "manifest"), entries.map(([n, c]) => `${n} ${c}`).join("\n") + "\n");
}

function makePartsFixture(): { fx: string; parts: string; env: NodeJS.ProcessEnv } {
	const fx = mkdtempSync(path.join(tmpdir(), "smoke-split-308-"));
	const parts = path.join(fx, "parts");
	const tmp = path.join(fx, "tmp");
	mkdirSync(parts, { recursive: true });
	mkdirSync(tmp, { recursive: true });
	return { fx, parts, env: { ...process.env, TMPDIR: tmp } };
}

test("the runner reddens a single failing part, naming that part's legs", async () => {
	const { fx, parts, env } = makePartsFixture();
	writePart(parts, "01-good", [{ ok: true, text: "good leg one" }, { ok: true, text: "good leg two" }]);
	writePart(parts, "02-bad", [{ ok: true, text: "bad leg ok" }, { ok: false, text: "bad leg that must fail" }]);
	writeManifest(parts, [["01-good", 2], ["02-bad", 2]]);
	try {
		const { rc, out } = await run("bash", [RUNNER, parts], { cwd: REPO, env });
		assert.notEqual(rc, 0, "one failing part must redden the whole run");
		assert.match(out, /02-bad/, "the failing part is named");
		assert.match(out, /FAIL bad leg that must fail/, "the failing part's legs are named");
		assert.match(out, /PASS good leg one/, "the healthy part's legs survive the report");
		assert.match(out, /^smoke: 3 passed, 1 failed$/m, "the summary keeps the pinned shape");
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

test("the runner reddens when a part's leg count drifts from the manifest", async () => {
	const { fx, parts, env } = makePartsFixture();
	writePart(parts, "01-drift", [{ ok: true, text: "one leg ran" }]);
	writeManifest(parts, [["01-drift", 3]]);
	try {
		const { rc, out } = await run("bash", [RUNNER, parts], { cwd: REPO, env });
		assert.notEqual(rc, 0, "a lost or unannounced leg must redden the run");
		assert.match(out, /01-drift/, "the drifting part is named");
		assert.match(out, /manifest/i, "the report names the manifest as the contract");
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

test("the config snapshot survives a mid-run dirty: the entry config comes back", async () => {
	const script = `
set -u
. "${LIB}"
d=$(mktemp -d)
cd "$d"
printf '{"base_branch":"main"}' >.devloop.json
cp .devloop.json entry
smoke_cfg_snapshot snap || { echo SNAPSHOT_FAILED; exit 1; }
printf '{"base_branch":"DIRTY"}' >.devloop.json
smoke_cfg_restore snap || { echo RESTORE_FAILED; exit 1; }
cmp -s .devloop.json entry && echo RESTORED_MATCH || echo RESTORE_MISMATCH
`;
	const { fx } = makePartsFixture();
	try {
		const { rc, out } = await run("bash", ["-c", script], { cwd: fx, env: { ...process.env, TMPDIR: fx } });
		assert.equal(rc, 0, `the round-trip succeeds (output: ${out})`);
		assert.match(out, /RESTORED_MATCH/, "the entry config bytes are back after the dirty");
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

test("a restore with no snapshot fails loudly instead of writing nothing", async () => {
	const script = `
set -u
. "${LIB}"
d=$(mktemp -d)
cd "$d"
printf '{"base_branch":"main"}' >.devloop.json
msg=$(smoke_cfg_restore "$d/no-such-snapshot" 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then echo SILENT_SUCCESS; exit 1; fi
printf '%s' "$msg" | grep -qi snapshot || { echo NO_NAMED_SNAPSHOT; exit 1; }
echo LOUD_FAILURE_OK
`;
	const { fx } = makePartsFixture();
	try {
		const { rc, out } = await run("bash", ["-c", script], { cwd: fx, env: { ...process.env, TMPDIR: fx } });
		assert.equal(rc, 0, `the guard itself passes (output: ${out})`);
		assert.match(out, /LOUD_FAILURE_OK/, "the restore reported a non-zero rc and named the snapshot");
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

test("the runner removes its own scratch root on exit, green runs included", async () => {
	// The reviewer's repro shape: one trivial part, a green run, rc 0 — then the run root
	// must be ABSENT. Before the trap fix the root survived with heavy-pool/log-*/rc-*.
	const { fx, parts, env } = makePartsFixture();
	writePart(parts, "01-trivial", [{ ok: true, text: "trivial leg" }]);
	writeManifest(parts, [["01-trivial", 1]]);
	try {
		const { rc, out } = await run("bash", [RUNNER, parts], { cwd: REPO, env });
		assert.equal(rc, 0, `the green run exits 0 (output: ${out})`);
		assert.match(out, /^smoke: 1 passed, 0 failed$/m, "the pinned summary still prints before the root goes");
		const leftovers = readdirSync(path.join(fx, "tmp")).filter((n) => n.startsWith("multipi-smoke."));
		assert.deepEqual(leftovers, [], `no scratch root may survive the run (#224); found: ${leftovers.join(", ")}`);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

test("the runner's knobs never reach the part: no outer slot number leaks in", async () => {
	// heavy.sh exports MULTIPI_SLOT=<outer slot> for the command it wraps. The part must
	// see no slot number at all — same leak family as the slot-count bug 7a0c081 fixed.
	const { fx, parts, env } = makePartsFixture();
	writePart(parts, "01-slot", [{ ok: true, text: "slot knob after init: ${MULTIPI_SLOT:-UNSET}" }]);
	writeManifest(parts, [["01-slot", 1]]);
	try {
		const { rc, out } = await run("bash", [RUNNER, parts], { cwd: REPO, env });
		assert.equal(rc, 0, `the green run exits 0 (output: ${out})`);
		assert.match(out, /slot knob after init: UNSET/, "MULTIPI_SLOT must not leak from the wrapper's heavy slot into the part");
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

test("a part with an unusable trailer still counts its emitted legs in the summary", async () => {
	// #326: the deleted-trailer acceptance criterion, through the runner's parsed output.
	// One part exits without ever writing its trailer; one writes a malformed trailer
	// (empty passed= field). Both are red and named as before; their emitted PASS/FAIL
	// legs must ALSO land in the summary, so the counts agree with the printed legs.
	const { fx, parts, env } = makePartsFixture();
	writePart(parts, "01-good", [{ ok: true, text: "good leg" }]);
	writeFileSync(
		path.join(parts, "02-no-trailer.sh"),
		[
			"#!/usr/bin/env bash",
			"set -u",
			`. "${LIB}"`,
			'smoke_part_init "02-no-trailer"',
			'pass "counted despite no trailer"',
			'fail "counted despite no trailer"',
			"exit 0",
			"",
		].join("\n"),
	);
	writeFileSync(
		path.join(parts, "03-malformed.sh"),
		[
			"#!/usr/bin/env bash",
			"set -u",
			`. "${LIB}"`,
			'smoke_part_init "03-malformed"',
			'fail "counted despite a malformed trailer"',
			'fail "counted despite a malformed trailer"',
			'echo "# SMOKE_PART_RESULT name=03-malformed passed= failed=2 rc=1"',
			"exit 1",
			"",
		].join("\n"),
	);
	writeManifest(parts, [
		["01-good", 1],
		["02-no-trailer", 2],
		["03-malformed", 2],
	]);
	try {
		const { rc, out } = await run("bash", [RUNNER, parts], { cwd: REPO, env });
		assert.notEqual(rc, 0, "an unusable trailer must still redden the run");
		assert.match(out, /02-no-trailer/, "the no-trailer part is named red");
		assert.match(out, /03-malformed/, "the malformed-trailer part is named red");
		assert.match(
			out,
			/^smoke: 2 passed, 3 failed$/m,
			"the summary counts both unusable-trailer parts' emitted legs (1+1 passed, 1+2 failed)",
		);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

test("a part killed mid-run has its emitted legs counted in the summary", async () => {
	// #333 (review-326 SHOULD FIX): a part whose process group is killed before the
	// wrapper writes the rc file took the died-before-it-reported branch, which counted
	// nothing — the report printed its emitted legs while the summary said 0. The shape
	// must count its emitted legs like every other unusable-trailer shape.
	const { fx, parts, env } = makePartsFixture();
	writeFileSync(
		path.join(parts, "01-killed.sh"),
		[
			"#!/usr/bin/env bash",
			"set -u",
			`. "${LIB}"`,
			'smoke_part_init "01-killed"',
			'pass "counted despite the group kill"',
			"kill -9 0",
			"",
		].join("\n"),
	);
	writeManifest(parts, [["01-killed", 1]]);
	try {
		const { rc, out } = await run("bash", [RUNNER, parts], { cwd: REPO, env });
		assert.notEqual(rc, 0, "a part killed before it reported must redden the run");
		assert.match(out, /died before it reported/, "the killed part is named with the missing-trailer reason");
		assert.match(out, /PASS counted despite the group kill/, "the part's emitted leg is shown");
		assert.match(
			out,
			/^smoke: 1 passed, 0 failed$/m,
			"the summary counts the killed part's emitted leg",
		);
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});

test("the smoke-parts manifest Totals comment equals the sum of its part counts", () => {
	// #333 (review-322 r2 SHOULD FIX 2): the Totals line claimed a delta the part entries
	// contradicted — arithmetically false, and nothing reddened because the runner does
	// not enforce the comment. Pin the arithmetic on the real manifest: the stated total
	// must equal the sum of the part counts.
	const text = readFileSync(path.join(REPO, "tests", "smoke-parts", "manifest"), "utf8");
	const totals = /Totals: ([0-9]+) legs/.exec(text);
	assert.ok(totals, "the manifest header states its Totals leg count");
	let sum = 0;
	let entries = 0;
	for (const line of text.split("\n")) {
		const fields = line.trim().split(/\s+/);
		if (fields.length !== 2 || fields[0].startsWith("#")) continue;
		assert.match(fields[1], /^[0-9]+$/, `manifest entry '${fields[0]}' carries a numeric leg count`);
		sum += Number(fields[1]);
		entries += 1;
	}
	assert.ok(entries >= 12, `the manifest lists at least twelve parts (found ${entries})`);
	assert.equal(sum, Number(totals?.[1]), `the part entries (${sum}) must sum to the stated Totals`);
});

test("the mkcfg no-extra restore is byte-identical to the committed seed fixture", async () => {
	// The #417 leak: the seed gained "prose": {} but the mkcfg no-extra heredoc did not,
	// so every `mkcfg ''` restore dropped the key and left `M .devloop.json` dirt — the
	// part-06 reclaim precondition (a clean tree) reddened on a prior section's leak.
	// The restore's own contract is byte identity with the committed fixture config.
	const { fx, env } = makePartsFixture();
	const seedCopy = path.join(fx, "seed.cfg");
	const script = [
		"set -u",
		`. "${LIB}"`,
		'smoke_part_init "00-mkcfg-restore"',
		"smoke_seed_project",
		`cp .devloop.json "${seedCopy}"`,
		"mkcfg ''",
		`cmp -s .devloop.json "${seedCopy}" && { echo RESTORE_IDENTICAL; exit 0; }`,
		"echo RESTORE_DRIFT",
		`diff -u "${seedCopy}" .devloop.json || true`,
		"exit 1",
		"",
	].join("\n");
	try {
		const { rc, out } = await run("bash", ["-c", script], { cwd: fx, env });
		assert.equal(rc, 0, `the restore must come back byte-identical (output: ${out})`);
		assert.match(out, /RESTORE_IDENTICAL/, "mkcfg '' reproduces the seed fixture bytes");
	} finally {
		rmSync(fx, { recursive: true, force: true });
	}
});
