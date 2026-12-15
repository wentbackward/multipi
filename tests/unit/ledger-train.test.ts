// The ledger train-shape leg (ticket #215): git's line merge can ABSORB a ledger edit away
// without any conflict — one branch deletes a row, another branch's move hunk re-adds the
// same row elsewhere (the hunks never touch), and the train carries the deleted row; or
// opposing moves yield TWO copies of one row. Every row-level ledger check reads the rows
// THAT EXIST on the train — an absorbed-away or duplicated row is invisible to all of them
// (the #189 review round 3 residual risk, this ticket's contract surface). The leg measures
// each branch's OWN stacked range (S_{i-1}..S_i — never the cumulative base..train-top,
// which hides a per-branch deletion whenever the train ends up carrying the row again):
// a key DELETED by a branch yet carried by the train is a RESURRECTION naming the deleting
// branch; a key COUNTED twice on the train is a DUPLICATION naming the branch whose own
// range raised the count (null when it predates the train). An unparsable range snapshot
// fails CLOSED naming the producer branch.
//
// The regressions these tests guard: the cumulative-range reading that misses a resurrection
// (base and train both carry the row — the ticket's shape 1), a duplication that sails
// through as TRAIN GREEN (shape 2), false reds on the legitimate shapes (tick, append,
// number-carrying compaction, renumbering), and the CLI rc contract the gate wires to its
// failing list (rc 0 clean · rc 1 findings · rc 2 usage or unreadable input).
import assert from "node:assert/strict";
import test from "node:test";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { formatTrainShapeFinding, ledgerTrainShape } from "../../extension/src/ledger-train.ts";
import type { TrainShapeBranch, TrainShapeFinding } from "../../extension/src/ledger-train.ts";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const CLI = path.join(ROOT, "extension", "src", "ledger-train.ts");

/** The fixture ledger (the grammar the writers emit): one merged, one ticketed, one gap. */
const BASE = `# Progress — PRD.md
<!-- multipi:ledger prd=PRD.md -->

## Core
- [x] Delta feature is done — #11
- [ ] Alpha feature — #61
- [ ] Beta feature
- [ ] Gamma feature — #62

## Out of scope
- Nothing
`;

const ALPHA = "- [ ] Alpha feature — #61";
const GAMMA = "- [ ] Gamma feature — #62";
const CORE_HEAD = "## Core\n";

const kinds = (fs: TrainShapeFinding[]): string[] => fs.map((f) => f.kind);

// --- shape 1: RESURRECTION — a branch's deletion absorbed back by the train ---------------

test("a row one branch deleted but the train carries is a resurrection naming the deleting branch", () => {
	// The ticket's shape 1, at the range level: the lower branch deletes the Gamma row, the
	// upper branch's move hunk re-adds it elsewhere, git's line merge absorbs the pair (the
	// hunks never touch) and the train carries the row. The regression: a CUMULATIVE
	// base..train-top comparison sees the row in BOTH ends and measures nothing — the leg
	// must read each branch's OWN range, where the lower branch's deletion is plain.
	const bottom = BASE.replace(`${GAMMA}\n`, "");
	const train = bottom.replace(CORE_HEAD, `${CORE_HEAD}${GAMMA}\n`);
	assert.ok(BASE.includes(GAMMA), "the fixture base carries the row");
	assert.ok(train.includes(GAMMA), "the train carries the row the lower branch deleted");
	const findings = ledgerTrainShape(BASE, [
		{ branch: "feat/1-a", text: bottom },
		{ branch: "feat/1-b", text: train },
	]);
	assert.deepEqual(kinds(findings), ["resurrection"], `one resurrection expected: ${JSON.stringify(findings)}`);
	const f = findings[0];
	assert.equal(f.kind === "resurrection" && f.branch, "feat/1-a", "the DELETING branch is named, not the re-adder");
	assert.equal(f.kind === "resurrection" && f.text, "Gamma feature");
	assert.equal(f.kind === "resurrection" && f.ticket, "62");
	const line = formatTrainShapeFinding(f);
	assert.ok(line.includes(`row "Gamma feature" (#62)`), `the line names the row: ${line}`);
	assert.ok(line.includes("feat/1-a"), `the line names the branch: ${line}`);
	assert.ok(line.includes("resurrection"), `the line names the shape: ${line}`);
});

test("a deletion that stays deleted draws no resurrection (the compaction green companion)", () => {
	// The same deletion WITHOUT the re-add — a legitimate pruning of a merged/old row must
	// stay green: the finding fires only when the train CARRIES the deleted row.
	const bottom = BASE.replace(`${GAMMA}\n`, "");
	assert.deepEqual(ledgerTrainShape(BASE, [{ branch: "feat/1-a", text: bottom }]), []);
	// The two-branch form: the upper branch does not touch the ledger at all (an empty
	// range) — still green, and the deletion's branch is not blamed for nothing.
	assert.deepEqual(
		ledgerTrainShape(BASE, [
			{ branch: "feat/1-a", text: bottom },
			{ branch: "feat/1-b", text: bottom },
		]),
		[],
	);
});

// --- shape 2: DUPLICATION — opposing moves yield two copies of one row --------------------

test("two copies of one row on the train are a duplication naming the branch that added the second", () => {
	// The ticket's shape 2: both branches move the same row; the moves merge cleanly and the
	// train ends up with the row at BOTH positions. The attribution: the branch whose OWN
	// range raised the count from one to two (the upper mover here), never the first mover.
	const moved = BASE.replace(`${ALPHA}\n`, "").replace(`${GAMMA}\n`, `${GAMMA}\n${ALPHA}\n`);
	const doubled = moved.replace(CORE_HEAD, `${CORE_HEAD}${ALPHA}\n`);
	const findings = ledgerTrainShape(BASE, [
		{ branch: "feat/2-a", text: moved },
		{ branch: "feat/2-b", text: doubled },
	]);
	assert.deepEqual(kinds(findings), ["duplication"], `one duplication expected: ${JSON.stringify(findings)}`);
	const f = findings[0];
	assert.equal(f.kind === "duplication" && f.branch, "feat/2-b", "the branch that added the second copy is named");
	assert.equal(f.kind === "duplication" && f.text, "Alpha feature");
	assert.equal(f.kind === "duplication" && f.ticket, "61");
	assert.equal(f.kind === "duplication" && f.count, 2);
	const line = formatTrainShapeFinding(f);
	assert.ok(line.includes(`row "Alpha feature" (#61)`), `the line names the row: ${line}`);
	assert.ok(line.includes("feat/2-b"), `the line names the branch: ${line}`);
	assert.ok(line.includes("2 times"), `the line carries the count: ${line}`);
});

test("a duplicated row that predates the train still reddens with no branch named", () => {
	// The duplication was already on the base: no branch's range raised the count, so the
	// finding carries no branch — the train still carries the lie and must not go green.
	const baseDup = BASE.replace(ALPHA, `${ALPHA}\n${ALPHA}`);
	const findings = ledgerTrainShape(baseDup, [{ branch: "feat/4-a", text: baseDup }]);
	assert.deepEqual(kinds(findings), ["duplication"]);
	const f = findings[0];
	assert.equal(f.kind === "duplication" && f.branch, null, "no branch created it — none is named");
	assert.equal(f.kind === "duplication" && f.count, 2);
	assert.ok(formatTrainShapeFinding(f).includes("before the train"), "the line says it predates the train");
});

test("zero-padded twins of one row are the duplication (the key is the canonical number)", () => {
	// The regression: a raw-digit key reads "#61" and "#061" as two different rows and the
	// duplication sails through; the canonical key (num_canon's shape) counts them as one.
	const noAlpha = BASE.replace(`${ALPHA}\n`, "");
	const twinText = `${noAlpha.replace(CORE_HEAD, `${CORE_HEAD}${ALPHA}\n- [ ] Alpha feature — #061\n`)}`;
	const findings = ledgerTrainShape(noAlpha, [{ branch: "feat/5-a", text: twinText }]);
	assert.deepEqual(kinds(findings), ["duplication"]);
	const f = findings[0];
	assert.equal(f.kind === "duplication" && f.ticket, "61", "the canonical number keys the twins");
	assert.equal(f.kind === "duplication" && f.count, 2);
	assert.equal(f.kind === "duplication" && f.branch, "feat/5-a", "the branch that wrote both copies is named");
});

// --- the green companions: the legitimate ledger changes draw NOTHING ----------------------

test("a legitimate tick stays green", () => {
	// The state is NOT part of the row key: ticking a row changes no count, deletes nothing.
	const ticked = BASE.replace(ALPHA, "- [x] Alpha feature — #61");
	assert.deepEqual(ledgerTrainShape(BASE, [{ branch: "feat/6-a", text: ticked }]), []);
});

test("an appended row stays green (including the seed shape on an empty base)", () => {
	const appended = BASE.replace("## Out of scope", "- [ ] New feature — #70\n\n## Out of scope");
	assert.deepEqual(ledgerTrainShape(BASE, [{ branch: "feat/7-a", text: appended }]), []);
	// The seed shape (#189 decision 2): base absent (empty snapshot), train present — every
	// row is an addition; nothing is a deletion and nothing is duplicated.
	assert.deepEqual(ledgerTrainShape("", [{ branch: "feat/7-b", text: BASE }]), []);
});

test("a number-carrying compaction — rows reordered, all numbers kept — stays green", () => {
	// A move is set-preserving: the row is present at BOTH ends of the branch's range, so no
	// deletion and no count change. The compaction's whole point is that nothing is lost.
	const compacted = BASE.replace(`${GAMMA}\n`, "").replace(CORE_HEAD, `${CORE_HEAD}${GAMMA}\n`);
	assert.deepEqual(ledgerTrainShape(BASE, [{ branch: "feat/8-a", text: compacted }]), []);
});

test("a renumbering is not a resurrection (the deleted number is not on the train)", () => {
	// Renumber #61 -> #63: the old number leaves the ledger and the new one joins — a
	// deletion AND an addition of DIFFERENT keys. The old key is absent from the train, so
	// no resurrection fires; the ticked variant composes the same reading.
	const renumbered = BASE.replace(ALPHA, "- [ ] Alpha feature — #63");
	assert.deepEqual(ledgerTrainShape(BASE, [{ branch: "feat/9-a", text: renumbered }]), []);
	const tickedRenumbered = BASE.replace(ALPHA, "- [x] Alpha feature — #63");
	assert.deepEqual(ledgerTrainShape(BASE, [{ branch: "feat/9-b", text: tickedRenumbered }]), []);
});

// --- fail-closed: a range snapshot that does not parse ------------------------------------

test("an unparsable range ledger reddens fail-closed naming the producer branch", () => {
	// The intermediate snapshot is the lower branch's output: the leg cannot measure any
	// deletion below a file it cannot read, and an unreadable snapshot is never a green light.
	const findings = ledgerTrainShape(BASE, [
		{ branch: "feat/10-a", text: "just prose\n" },
		{ branch: "feat/10-b", text: BASE },
	]);
	assert.deepEqual(kinds(findings), ["unparsable"], `fail-closed red expected: ${JSON.stringify(findings)}`);
	const f = findings[0];
	assert.equal(f.kind === "unparsable" && f.branch, "feat/10-a", "the producer branch is named");
	assert.equal(f.kind === "unparsable" && f.line, 1);
	assert.ok(formatTrainShapeFinding(f).includes("does not parse"), "the line says the ledger does not parse");
	assert.ok(formatTrainShapeFinding(f).includes("fail-closed"), "the line states the fail-closed verdict");
});

test("an unparsable BASE ledger is named as the base, not as a branch", () => {
	const findings = ledgerTrainShape("garbage\n", [{ branch: "feat/11-a", text: BASE }]);
	assert.deepEqual(kinds(findings), ["unparsable"]);
	const f = findings[0];
	assert.equal(f.kind === "unparsable" && f.branch, null, "the base carries no branch");
	assert.ok(formatTrainShapeFinding(f).startsWith("ledger: the base ledger does not parse"), formatTrainShapeFinding(f));
});

// --- the CLI contract the gate wires to its failing list -----------------------------------

/** Run the CLI; returns {status, stdout} for rc 0, or the thrown error's fields for rc != 0. */
function cli(args: string[]): { status: number; stdout: string; stderr: string } {
	try {
		const stdout = execFileSync("node", [CLI, ...args], { encoding: "utf8" });
		return { status: 0, stdout, stderr: "" };
	} catch (e) {
		const err = e as { status?: number; stdout?: string; stderr?: string };
		return { status: err.status ?? -1, stdout: err.stdout ?? "", stderr: err.stderr ?? "" };
	}
}

test("the CLI prints one line per finding (rc 1), is silent when clean (rc 0), usage rc 2", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "ledger-train-cli-"));
	try {
		const baseF = path.join(dir, "base");
		const b1F = path.join(dir, "b1");
		const b2F = path.join(dir, "b2");
		writeFileSync(baseF, BASE);
		// Clean: the tick shape draws no finding — rc 0, NO output (the gate's ok line is its own).
		writeFileSync(b1F, BASE.replace(ALPHA, "- [x] Alpha feature — #61"));
		const clean = cli([baseF, b1F, "--", "feat/1-a"]);
		assert.equal(clean.status, 0, `the clean run exits 0: ${clean.stderr}`);
		assert.equal(clean.stdout, "", "the clean run prints nothing");
		// Red: the resurrection shape — rc 1, the finding line on STDOUT (the gate tees it).
		const bottom = BASE.replace(`${GAMMA}\n`, "");
		const train = bottom.replace(CORE_HEAD, `${CORE_HEAD}${GAMMA}\n`);
		writeFileSync(b1F, bottom);
		writeFileSync(b2F, train);
		const red = cli([baseF, b1F, b2F, "--", "feat/1-a", "feat/1-b"]);
		assert.equal(red.status, 1, `the resurrection run exits 1: ${red.stderr}`);
		assert.ok(red.stdout.includes('row "Gamma feature" (#62)'), `the finding goes to stdout: ${red.stdout}`);
		assert.ok(red.stdout.includes("feat/1-a"), `the stdout line names the branch: ${red.stdout}`);
		// Usage: no separator, a name-count mismatch, and an unreadable file are all rc 2.
		assert.equal(cli([baseF, b1F, b2F, "feat/1-a", "feat/1-b"]).status, 2, "no -- separator is usage");
		assert.equal(cli([baseF, b1F, b2F, "--", "feat/1-a"]).status, 2, "the name count must match files - 1");
		assert.equal(cli([path.join(dir, "absent"), b1F, "--", "feat/1-a"]).status, 2, "an unreadable file is rc 2");
		assert.equal(cli([]).status, 2, "no arguments is usage");
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});

// --- the type surface compiles against the gate's wiring shape ------------------------------

test("the branch input type carries the name and the range-top text (the gate's chain shape)", () => {
	// The gate builds one entry per stacked branch: the branch name and the ledger text at
	// the TOP of that branch's own range. The type pin keeps the CLI and the module honest.
	const chain: TrainShapeBranch[] = [{ branch: "feat/12-a", text: BASE }];
	assert.deepEqual(ledgerTrainShape(BASE, chain), []);
	// An empty chain measures nothing (vacuous, never a crash).
	assert.deepEqual(ledgerTrainShape(BASE, []), []);
});