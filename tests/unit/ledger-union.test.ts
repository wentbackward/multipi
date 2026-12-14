// The ledger-row-union rebase resolver (spec 2026-12-12 §5, ticket #189): when both sides
// of a rebase change the ledger, the result has every row of both sides; a row one side
// ticked is ticked; a row one side numbered keeps it — and ONLY when the two sides' edits
// compose as tick and/or number over otherwise identical requirement text. Everything
// else (a reword on either side, two different numbers, a deletion against an edit) is a
// semantic conflict the gate refuses with exit 3 and the branch named.
//
// The regressions these tests guard: a resolver that silently keeps one side (a dropped
// tick lands unremarked on main — only check (b) would catch it, and only when the ticket
// is a train ticket), a resolver that accepts a reword (the reword lands on main with no
// refusal), a ticket mis-assigned by an arbitrary pick between two numbers, and a CLI
// contract the gate's refusal path depends on (rc 0 text on stdout · rc 1 reason on stderr).
import assert from "node:assert/strict";
import test from "node:test";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { ledgerUnion } from "../../extension/src/ledger-union.ts";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const CLI = path.join(ROOT, "extension", "src", "ledger-union.ts");

/** A minimal but valid ledger: one ticketed row, one gap row, an out-of-scope section. */
const BASE = `# Progress — PRD.md
<!-- multipi:ledger prd=PRD.md -->

## Core
- [ ] Alpha feature — #61
- [ ] Beta feature

## Out of scope
- Nothing
`;

/** A three-row ledger (the review-189 round-3 shapes need a middle row: with two rows the
 * move+delete pair always lands in ONE region and the existing modify/delete refusal sees
 * it; the resurrection shapes need the moved row's copy to leap PAST the deleting region). */
const BASE3 = `# Progress — PRD.md
<!-- multipi:ledger prd=PRD.md -->

## Core
- [ ] Alpha feature — #61
- [ ] Beta feature
- [ ] Gamma feature — #62
`;

/** Substitute one line of the base ledger (asserting the line exists first). */
function swap(line: string, replacement: string): string {
	assert.ok(BASE.includes(line), `the base ledger must carry ${JSON.stringify(line)}`);
	return BASE.replace(line, replacement);
}

const okText = (r: ReturnType<typeof ledgerUnion>): string => {
	assert.equal(r.status, "ok", `expected a resolution, got a conflict: ${r.status === "conflict" ? r.reason : ""}`);
	return (r as { status: "ok"; text: string }).text;
};
const conflict = (r: ReturnType<typeof ledgerUnion>): string => {
	assert.equal(r.status, "conflict", "expected a semantic conflict");
	return (r as { status: "conflict"; reason: string }).reason;
};

// --- the composable class: the union lands every effect ---------------------------------

test("tick-vs-numbering on one row composes: the tick and the renumbering both land", () => {
	// The AC shape: one side ticks the row (keeping its number), the other renumbers it.
	// The regression: keeping one side drops the tick (check (b) would catch it only for a
	// train ticket) or drops the renumbering; picking a winner arbitrarily mis-assigns #n.
	const ours = swap("- [ ] Alpha feature — #61", "- [x] Alpha feature — #61");
	const theirs = swap("- [ ] Alpha feature — #61", "- [ ] Alpha feature — #62");
	const text = okText(ledgerUnion(BASE, ours, theirs));
	assert.ok(text.includes("- [x] Alpha feature — #62"), `the composed row must carry the tick AND the new number: ${text}`);
	assert.ok(!text.includes("#61"), `the superseded number must not survive: ${text}`);
	// Everything else rides untouched.
	assert.ok(text.includes("- [ ] Beta feature"), "the untouched row rides");
	assert.ok(text.includes("## Out of scope"), "the untouched section rides");
});

test("a row carrying trailing whitespace composes like the canonical row (tick-vs-renumber)", () => {
	// review-189 SHOULD FIX: dl_ledger_parse trims every line before classifying it, so
	// `- [ ] Alpha feature — #61  ` IS a ticketed row #61 to the check — but rowOf matched
	// the ticket suffix against the RAW line and read the row as text carrying the suffix,
	// so this composable edit refused with a misleading reword/deletion reason. The union
	// must read the file the way the check reads it.
	const base = BASE.replace("- [ ] Alpha feature — #61", "- [ ] Alpha feature — #61   ");
	const ours = base.replace("- [ ] Alpha feature — #61   ", "- [ ] Alpha feature — #62");
	const theirs = base.replace("- [ ] Alpha feature — #61   ", "- [x] Alpha feature — #61");
	const text = okText(ledgerUnion(base, ours, theirs));
	assert.ok(text.includes("- [x] Alpha feature — #62"), `the tick and the renumbering must both land: ${text}`);
	assert.ok(!text.includes("- [ ] Alpha feature"), `the superseded unticked row must not survive: ${text}`);
});

test("parallel ticks on adjacent rows survive together", () => {
	// The regression: the union drops one side's tick on a neighbouring row.
	const ours = swap("- [ ] Alpha feature — #61", "- [x] Alpha feature — #61");
	const theirs = swap("- [ ] Beta feature", "- [x] Beta feature — #62");
	const text = okText(ledgerUnion(BASE, ours, theirs));
	assert.ok(text.includes("- [x] Alpha feature — #61"), "our tick survives");
	assert.ok(text.includes("- [x] Beta feature — #62"), "their tick survives");
});

test("edits on distant rows of the file both apply (the stable walk rides through)", () => {
	// The regression: the region machinery corrupts or drops lines far from the edit.
	const ours = swap("- [ ] Alpha feature — #61", "- [x] Alpha feature — #61");
	const theirs = swap("- Nothing", "- Something else — parked");
	const text = okText(ledgerUnion(BASE, ours, theirs));
	assert.ok(text.includes("- [x] Alpha feature — #61"), "the row edit applies");
	assert.ok(text.includes("- Something else — parked"), "the distant note edit applies");
	assert.ok(text.includes("- [ ] Beta feature"), "the untouched row rides");
});

test("insertions from both sides survive (ours first) and the row edit applies", () => {
	// The regression: an inserted line on one side is swallowed by the other side's edit.
	const ours = swap("- [ ] Alpha feature — #61", "- [x] Alpha feature — #61\n- [ ] (new) An enhancement from our side");
	const theirs = swap("- [ ] Beta feature", "- [ ] Beta feature — #62\n- [ ] (new) An enhancement from their side");
	const text = okText(ledgerUnion(BASE, ours, theirs));
	assert.ok(text.includes("- [x] Alpha feature — #61"), "the row edit applies");
	assert.ok(text.includes("- [ ] (new) An enhancement from our side"), "our insertion survives");
	assert.ok(text.includes("- [ ] (new) An enhancement from their side"), "their insertion survives");
	assert.ok(
		text.indexOf("An enhancement from our side") < text.indexOf("An enhancement from their side"),
		"the lower branch's insertions come first",
	);
});

test("both sides insert a row at the same position: both new rows survive (the stable-span gap)", () => {
	// The review-189 MUST FIX #1 reproduced shape 1: the file-level walk emitted a
	// stably-matched base line and LEAPT past the ours/theirs lines sitting between
	// the previous stable line and this one without opening a region — an add/add at
	// one position lost BOTH sides' new rows and reported ok. Regression prevented:
	// two parallel branches each append their ticket's row before `## Out of scope`
	// (the most common parallel-row-edit shape) → main permanently loses both rows.
	const ours = BASE.replace("## Out of scope", "- [ ] Our row at the boundary — #91\n## Out of scope");
	const theirs = BASE.replace("## Out of scope", "- [ ] Their row at the boundary — #92\n## Out of scope");
	const text = okText(ledgerUnion(BASE, ours, theirs));
	assert.ok(text.includes("- [ ] Our row at the boundary — #91"), `our inserted row must survive: ${text}`);
	assert.ok(text.includes("- [ ] Their row at the boundary — #92"), `their inserted row must survive: ${text}`);
	assert.ok(
		text.indexOf("Our row at the boundary") < text.indexOf("Their row at the boundary"),
		"the lower branch's insertion comes first",
	);
	assert.ok(text.includes("- [ ] Beta feature"), "the rest of the ledger rides");
});

test("both sides append a row at the end of the file: both new rows survive (the trailing gap)", () => {
	// The review-189 MUST FIX #1 reproduced shape 2 (the tail): the same leap past an
	// insertion gap, at the end of the file — the loop finishes with no region open and
	// the trailing ours/theirs lines never reach any flush. Same regression, same fix.
	const ours = `${BASE}- [ ] Tail row from ours — #93\n`;
	const theirs = `${BASE}- [ ] Tail row from theirs — #94\n`;
	const text = okText(ledgerUnion(BASE, ours, theirs));
	assert.ok(text.includes("- [ ] Tail row from ours — #93"), `our appended row must survive: ${text}`);
	assert.ok(text.includes("- [ ] Tail row from theirs — #94"), `their appended row must survive: ${text}`);
	assert.ok(
		text.indexOf("Tail row from ours") < text.indexOf("Tail row from theirs"),
		"the lower branch's append comes first",
	);
});

test("the same deletion on both sides drops the row (no resurrection, no false conflict)", () => {
	// The regression: a row both sides removed comes back, or the agreement refuses.
	const ours = swap("- [ ] Alpha feature — #61\n", "");
	const theirs = swap("- [ ] Alpha feature — #61\n", "");
	const text = okText(ledgerUnion(BASE, ours, theirs));
	assert.ok(!text.includes("Alpha feature"), "the row both sides deleted is gone");
	assert.ok(text.includes("- [ ] Beta feature"), "the rest of the ledger rides");
});

test("a row both sides deleted does not refuse an unrelated appended row (the resurrection guard is text-scoped)", () => {
	// The regression the resurrection guard must NOT cause: a lawful deletion and an
	// unrelated new row far from it must resolve — the refusal is keyed to the REMOVED
	// ROW'S TEXT reappearing as an insertion, not to a removal and an insertion merely
	// co-existing. (Adjacent to the deletion the shape is the pre-existing lost-gap
	// refusal — a reword masquerade — so the append sits at the tail, past the stable
	// footer: the deletion's region flushes through the empty-slices shortcut, the
	// append flushes as a trailing gap.)
	const ours = BASE.replace("- [ ] Beta feature\n", "").replace(
		"- Nothing\n",
		"- Nothing\n- [ ] Delta feature — #99\n",
	);
	const theirs = BASE.replace("- [ ] Beta feature\n", "");
	const text = okText(ledgerUnion(BASE, ours, theirs));
	assert.ok(!text.includes("Beta feature"), "the row both sides deleted is gone");
	assert.ok(text.includes("- [ ] Delta feature — #99"), `the unrelated appended row survives: ${text}`);
	assert.ok(text.includes("- [ ] Alpha feature — #61"), "the rest of the ledger rides");
});

test("a section heading inserted on one side rides the union with the other side's tick", () => {
	// The regression: a non-row line (a heading) inserted beside a row edit is dropped.
	const ours = swap("## Core\n", "## Core\n\n### Sub\n");
	const theirs = swap("- [ ] Alpha feature — #61", "- [x] Alpha feature — #61");
	const text = okText(ledgerUnion(BASE, ours, theirs));
	assert.ok(text.includes("### Sub"), "the inserted heading survives");
	assert.ok(text.includes("- [x] Alpha feature — #61"), "the tick survives");
});

// --- the refused class: anything that is not tick/number over identical text -------------

test("divergent rewording of one row refuses (the reword must never land unremarked)", () => {
	// The regression: both sides reword differently and the resolver keeps one — the
	// reword lands on main with no refusal and no check can see it.
	const ours = swap("- [ ] Alpha feature — #61", "- [ ] Alpha feature reworded by us — #61");
	const theirs = swap("- [ ] Alpha feature — #61", "- [ ] Alpha feature reworded by them — #61");
	const reason = conflict(ledgerUnion(BASE, ours, theirs));
	assert.ok(reason.includes("Alpha feature"), `the reason must name the row: ${reason}`);
});

test("the mixed shape refuses: one side rewords the row, the other ticks it", () => {
	// The AC's mixed shape: a resolver that keeps one side drops the reword onto main
	// unremarked (only a dropped TICK would be caught by check (b) — a dropped reword is not).
	const ours = swap("- [ ] Alpha feature — #61", "- [ ] Alpha feature reworded — #61");
	const theirs = swap("- [ ] Alpha feature — #61", "- [x] Alpha feature — #61");
	const reason = conflict(ledgerUnion(BASE, ours, theirs));
	assert.ok(reason.includes("Alpha feature"), `the reason must name the row: ${reason}`);
});

test("two different ticket numbers on one row refuse (no arbitrary pick)", () => {
	// The regression: an arbitrary number pick assigns the row to the wrong ticket —
	// no check can see a mis-assigned number, only a MISSING membership.
	const ours = swap("- [ ] Alpha feature — #61", "- [ ] Alpha feature — #71");
	const theirs = swap("- [ ] Alpha feature — #61", "- [ ] Alpha feature — #72");
	const reason = conflict(ledgerUnion(BASE, ours, theirs));
	assert.ok(reason.includes("71") && reason.includes("72"), `the reason must name both numbers: ${reason}`);
});

test("one side deletes the row the other edited refuses (modify/delete)", () => {
	// The regression: a deletion swallowed by a parallel edit drops the row silently.
	const ours = swap("- [ ] Alpha feature — #61\n", "");
	const theirs = swap("- [ ] Alpha feature — #61", "- [x] Alpha feature — #61");
	const reason = conflict(ledgerUnion(BASE, ours, theirs));
	assert.ok(reason.includes("Alpha feature"), `the reason must name the row: ${reason}`);
});

test("a row moved to the top on one side and deleted on the other refuses (no resurrection)", () => {
	// review-189 MUST FIX (round 3): ours MOVES the row, theirs DELETES it. The moving
	// side's copy surfaces at a stable-span gap flush BEFORE the region that consumes the
	// deleting side's removal is flushed — a pure insertion that never consults the base
	// row just dropped: the deleted row came back with status ok, the gate certified it
	// GREEN and the ledger lied on main. A deletion against the other side's edit is a
	// refusal exactly like a reword — a move IS that edit.
	const ours = BASE3.replace(
		"- [ ] Alpha feature — #61\n- [ ] Beta feature\n- [ ] Gamma feature — #62",
		"- [ ] Gamma feature — #62\n- [ ] Alpha feature — #61\n- [ ] Beta feature",
	);
	const theirs = BASE3.replace("- [ ] Gamma feature — #62\n", "");
	const reason = conflict(ledgerUnion(BASE3, ours, theirs));
	assert.ok(reason.includes("Gamma feature"), `the reason must name the row: ${reason}`);
});

test("a row moved down on one side and deleted on the other refuses (no resurrection — the trailing-gap shape)", () => {
	// The same ambiguity in its other direction (direction-independent): the moved row's
	// copy surfaces at the TRAILING gap flush, after the region that dropped the base row
	// — the deleted row still comes back. One guard, both flush sites.
	const ours = BASE3.replace(
		"- [ ] Alpha feature — #61\n- [ ] Beta feature\n- [ ] Gamma feature — #62",
		"- [ ] Alpha feature — #61\n- [ ] Gamma feature — #62\n- [ ] Beta feature",
	);
	const theirs = BASE3.replace("- [ ] Beta feature\n", "");
	const reason = conflict(ledgerUnion(BASE3, ours, theirs));
	assert.ok(reason.includes("Beta feature"), `the reason must name the row: ${reason}`);
});

test("a row BOTH sides moved to the same new position resolves (the coordinated move)", () => {
	// The guard's boundary in the other direction: a coordinated relocation — both branches
	// carry the same move (the cherry-pick shape down a stacked train) — RESOLVES at the
	// moved position. Removal is read from the FILES: a row in both files was removed by
	// nobody, so the verdict cannot fire. A region-local removal reading false-refused
	// exactly this shape — the vacated base slot "drops" the row while both sides' copies
	// re-enter as insertions.
	const moved = BASE3.replace(
		"- [ ] Alpha feature — #61\n- [ ] Beta feature\n- [ ] Gamma feature — #62",
		"- [ ] Gamma feature — #62\n- [ ] Alpha feature — #61\n- [ ] Beta feature",
	);
	const text = okText(ledgerUnion(BASE3, moved, moved));
	assert.ok(
		text.indexOf("- [ ] Gamma feature — #62\n") < text.indexOf("- [ ] Alpha feature — #61\n"),
		`the moved row lands ahead of the rows it passed: ${JSON.stringify(text)}`,
	);
	assert.equal(text.match(/Gamma feature/g)?.length, 1, `exactly one Gamma row: ${JSON.stringify(text)}`);
});

test("a row one side moved and the other side left be resolves at the moved position", () => {
	// The most ordinary stacked-train shape: one branch relocates a row, its sibling never
	// touches it. The mover's file CARRIES the row (moved, not deleted) and the sibling's
	// file carries it unchanged — no side removed it — so the move applies. A region-local
	// removal reading false-refused this shape too (the vacated base slot "dropped" the row
	// against the mover's own copy).
	const ours = BASE3.replace(
		"- [ ] Alpha feature — #61\n- [ ] Beta feature\n- [ ] Gamma feature — #62",
		"- [ ] Gamma feature — #62\n- [ ] Alpha feature — #61\n- [ ] Beta feature",
	);
	const text = okText(ledgerUnion(BASE3, ours, BASE3));
	assert.ok(
		text.indexOf("- [ ] Gamma feature — #62\n") < text.indexOf("- [ ] Alpha feature — #61\n"),
		`the move applies: ${JSON.stringify(text)}`,
	);
});

test("an ambiguous row (two candidates for one base row) refuses", () => {
	// The regression: a split/duplicated row mis-pairs against the other side's edit.
	const ours = swap(
		"- [ ] Alpha feature — #61",
		"- [ ] Alpha feature — #71\n- [ ] Alpha feature — #72",
	);
	const theirs = swap("- [ ] Alpha feature — #61", "- [x] Alpha feature — #73");
	const reason = conflict(ledgerUnion(BASE, ours, theirs));
	assert.ok(reason.includes("Alpha feature"), `the reason must name the row: ${reason}`);
});

// --- the CLI contract the gate's refusal path depends on ----------------------------------

test("the CLI prints the resolution on stdout (rc 0), the reason on stderr (rc 1), usage rc 2", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "ledger-union-cli-"));
	try {
		const b = path.join(dir, "base");
		const o = path.join(dir, "ours");
		const t = path.join(dir, "theirs");
		writeFileSync(b, BASE);
		writeFileSync(o, swap("- [ ] Alpha feature — #61", "- [x] Alpha feature — #61"));
		writeFileSync(t, swap("- [ ] Alpha feature — #61", "- [ ] Alpha feature — #62"));
		const out = execFileSync("node", [CLI, b, o, t], { encoding: "utf8" });
		assert.ok(out.includes("- [x] Alpha feature — #62"), `the resolved file goes to stdout: ${out}`);
		// A conflict: rc 1, the reason on stderr, NOTHING on stdout (the gate writes
		// stdout to the resolved-artifact path — a partial line there would be a lie).
		writeFileSync(t, swap("- [ ] Alpha feature — #61", "- [ ] Alpha reworded — #61"));
		try {
			execFileSync("node", [CLI, b, o, t], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
			assert.fail("the CLI must refuse a semantic conflict with rc 1");
		} catch (e) {
			const err = e as { status?: number; stderr?: string; stdout?: string };
			assert.equal(err.status, 1, "rc 1 = semantic conflict");
			assert.ok((err.stderr ?? "").includes("Alpha"), `the reason goes to stderr: ${err.stderr}`);
			assert.equal(err.stdout ?? "", "", "a refused resolution prints nothing on stdout");
		}
		// Bad usage: rc 2.
		try {
			execFileSync("node", [CLI, b], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
			assert.fail("the CLI must refuse bad usage with rc 2");
		} catch (e) {
			assert.equal((e as { status?: number }).status, 2, "rc 2 = usage");
		}
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});