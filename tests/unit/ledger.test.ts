// The spec ledger parser (spec 2026-12-12 §2, ticket #187): one markdown file, one row per
// requirement. The line classification is pinned IDENTICALLY on both parser sides —
// parseLedger (extension/src/ledger.ts) and dl_ledger_parse (scripts/lib/common.sh) — on ONE
// fixture: tests/fixtures/ledger-example.md, the spec §2 example verbatim plus one `###`
// subsection (the agreement rule depsFromBody / dl_deps_from_text follow). The regressions
// these tests guard: a state or a ticket number read differently by the two sides (the gate
// and the extension would disagree about the same file), a malformed line silently accepted
// (the ledger stops being a contract), a section-done computed where no row exists, and the
// two parity gaps review round 1 reproduced — a UTF-8 BOM (JS trim strips U+FEFF, awk
// [[:space:]] does not) and a zero-padded/oversized ticket id (numeric coercion vs the digit
// string) making the two sides disagree on the same file.
import assert from "node:assert/strict";
import test from "node:test";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { countGapRows, parseLedger } from "../../extension/src/ledger.ts";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const FIXTURE = path.join(ROOT, "tests", "fixtures", "ledger-example.md");

/** The structured shape the TWO parsers must agree on: sections, row text, state, ticket.
 * A ticket is the DIGIT STRING as written (`#012` stays "012") — neither parser coerces
 * numerically, so a zero-padded or oversized id cannot diverge between the two sides. */
interface Flat {
	level: number;
	title: string;
	rows: { text: string; state: string; ticket: string | null }[];
	notes: { text: string }[];
}

/** dl_ledger_parse on a file: the TSV back into the agreed shape (rc 1 + stderr on a defect). */
function shellParse(file: string): Flat[] {
	const out = execFileSync("bash", ["-c", `. "$1" && dl_ledger_parse "$2"`, "bash", path.join(ROOT, "scripts", "lib", "common.sh"), file], { encoding: "utf8" });
	const sections: Flat[] = [];
	for (const line of out.split("\n")) {
		if (line === "") continue;
		const [kind, a, b, c] = line.split("\t");
		if (kind === "section") sections.push({ level: Number(a), title: b, rows: [], notes: [] });
		else if (kind === "row") sections.at(-1)!.rows.push({ text: c, state: a, ticket: b === "-" ? null : b });
		else if (kind === "note") sections.at(-1)!.notes.push({ text: a });
		else assert.fail(`unexpected dl_ledger_parse line: ${line}`);
	}
	return sections;
}

const FIXTURE_FLAT: Flat[] = [
	{
		level: 2,
		title: "World generation",
		rows: [
			{ text: "Terrain is generated from a seed", state: "merged", ticket: "12" },
			{ text: "Caves appear below layer 10", state: "ticketed", ticket: "13" },
			{ text: "Ores are placed by depth", state: "gap", ticket: null },
		],
		notes: [],
	},
	{
		level: 3,
		title: "Water",
		rows: [{ text: "Lakes form in low terrain", state: "ticketed", ticket: "15" }],
		notes: [],
	},
	{
		level: 2,
		title: "Inventory",
		rows: [
			{ text: "Items stack to 64", state: "ticketed", ticket: "14" },
			{ text: "(new) Sort the inventory by type", state: "gap", ticket: null },
		],
		notes: [],
	},
	{ level: 2, title: "Out of scope", rows: [], notes: [{ text: 'Multiplayer — PRD §9 "Future"' }] },
];

test("the fixture parses into the PRD sections in file order (## and ### levels, titles verbatim)", () => {
	const res = parseLedger(readFileSync(FIXTURE, "utf8"));
	assert.equal(res.ok, true, JSON.stringify(res));
	assert.ok(res.ok);
	assert.deepEqual(
		res.sections.map((s) => ({ level: s.level, title: s.title })),
		FIXTURE_FLAT.map(({ level, title }) => ({ level, title })),
		"sections in file order, ### kept as its own level-3 section",
	);
});

test("the three row states parse: gap, ticketed and merged, each with its ticket number", () => {
	const res = parseLedger(readFileSync(FIXTURE, "utf8"));
	assert.ok(res.ok);
	assert.deepEqual(
		res.sections.flatMap((s) => s.rows),
		FIXTURE_FLAT.flatMap((s) => s.rows),
	);
});

test("a (new) row parses as a gap row, keeping its (new) prefix in the text", () => {
	const res = parseLedger("## S\n- [ ] (new) Sort the inventory by type\n");
	assert.ok(res.ok);
	assert.deepEqual(res.sections[0]!.rows, [{ text: "(new) Sort the inventory by type", state: "gap", ticket: null }]);
});

test("the marker line and the leading H1 title are skipped — neither a section nor a row", () => {
	const res = parseLedger(readFileSync(FIXTURE, "utf8"));
	assert.ok(res.ok);
	// The fixture's first two lines are the H1 title and the marker: a skip that regressed
	// into content would surface here (an extra section, or a malformed rejection).
	assert.equal(res.sections.length, 4);
	assert.ok(!res.sections.some((s) => /Progress|multipi:ledger/.test(s.title)));
	// Without them the same content parses identically.
	const bare = parseLedger("## World generation\n- [ ] Caves appear below layer 10 — #13\n");
	assert.ok(bare.ok);
	assert.deepEqual(bare.sections.map((s) => s.title), ["World generation"]);
});

test("a section is done when all its rows are [x]; a rowless section is never done", () => {
	const res = parseLedger("## Done\n- [x] A — #1\n- [x] B — #2\n\n## Part\n- [x] C — #3\n- [ ] D — #4\n\n## Bare\n");
	assert.ok(res.ok);
	const [done, part, bare] = res.sections;
	assert.equal(done!.done, true, "every row merged");
	assert.equal(part!.done, false, "one gap row");
	assert.equal(bare!.done, false, "no rows at all — never done (an Out of scope section has no rows)");
});

test("Out of scope entries are plain notes: no state, no ticket number", () => {
	const res = parseLedger(readFileSync(FIXTURE, "utf8"));
	assert.ok(res.ok);
	const oos = res.sections.find((s) => s.title === "Out of scope");
	assert.ok(oos);
	assert.deepEqual(oos!.notes, FIXTURE_FLAT[3]!.notes);
	assert.deepEqual(oos!.rows, []);
});

test("#191 countGapRows: the drive fuel counts GAP rows only — ticketed, merged and out-of-scope notes never count; the zero-row and all-covered extremes are 0", () => {
	// The shared fixture holds one merged, three ticketed and two gap rows ("Ores are placed
	// by depth"; "(new) Sort the inventory by type") plus one Out of scope note: the count is 2.
	const full = parseLedger(readFileSync(FIXTURE, "utf8"));
	assert.ok(full.ok);
	assert.equal(countGapRows(full), 2, "only the unticketed rows feed the next-slice drive");
	// All covered: every row ticketed or merged — the drive has no fuel.
	const covered = parseLedger("## S\n- [x] A — #1\n- [ ] B — #2\n");
	assert.ok(covered.ok);
	assert.equal(countGapRows(covered), 0, "a ticketed or merged row is never a gap");
	// The zero-row extremes: a rowless section (with an Out of scope note beside it), and the empty ledger.
	const rowless = parseLedger("## S\n\n## Out of scope\n- sync\n");
	assert.ok(rowless.ok);
	assert.equal(countGapRows(rowless), 0, "a ledger without rows has no gaps");
	const empty = parseLedger("");
	assert.ok(empty.ok);
	assert.equal(countGapRows(empty), 0, "the empty ledger");
});

test("an empty ledger parses to zero sections", () => {
	assert.deepEqual(parseLedger(""), { ok: true, sections: [] });
	assert.deepEqual(parseLedger("\n\n  \n"), { ok: true, sections: [] }, "blank lines only");
});

test("a merged row without its ticket number is malformed, naming the line", () => {
	const res = parseLedger("## S\n- [x] Terrain is generated from a seed\n");
	assert.equal(res.ok, false);
	assert.ok(!res.ok);
	assert.equal(res.line, 2);
	assert.match(res.reason, /merged/);
});

test("a plain bullet outside ## Out of scope is malformed, naming the line", () => {
	const res = parseLedger("## S\n- Multiplayer — PRD §9\n");
	assert.equal(res.ok, false);
	assert.ok(!res.ok);
	assert.equal(res.line, 2);
	assert.match(res.reason, /Out of scope/);
});

test("prose, a #### heading and a row before the first section are malformed, each naming its line", () => {
	const prose = parseLedger("## S\nSome prose about the world.\n");
	assert.equal(prose.ok, false);
	assert.ok(!prose.ok);
	assert.equal(prose.line, 2);
	const deep = parseLedger("## S\n#### Deep heading\n");
	assert.equal(deep.ok, false);
	assert.ok(!deep.ok);
	assert.equal(deep.line, 2);
	const early = parseLedger("- [ ] Ors are placed by depth\n## S\n");
	assert.equal(early.ok, false);
	assert.ok(!early.ok);
	assert.equal(early.line, 1);
});

test("a second H1 after the first section is malformed, naming the line (the title leads, once)", () => {
	const res = parseLedger("# Progress — X\n## S\n- [ ] A\n# Progress again\n");
	assert.equal(res.ok, false);
	assert.ok(!res.ok);
	assert.equal(res.line, 4);
});

test("the shell parser dl_ledger_parse agrees with parseLedger on the fixture (sections, rows, states, tickets, notes)", () => {
	const res = parseLedger(readFileSync(FIXTURE, "utf8"));
	assert.ok(res.ok);
	const ts = res.sections.map((s) => ({ level: s.level, title: s.title, rows: s.rows, notes: s.notes }));
	assert.deepEqual(shellParse(FIXTURE), ts as Flat[], "the two parsers read the fixture identically");
	assert.deepEqual(shellParse(FIXTURE), FIXTURE_FLAT, "and the fixture is the agreed shape");
});

test("a UTF-8 BOM is stripped before classification on both sides — a BOM'd ledger parses exactly like the same file without one", () => {
	const bare = "## S\n- [ ] A — #1\n- [x] B — #2\n";
	const bareRes = parseLedger(bare);
	assert.ok(bareRes.ok);
	// A leading BOM (the hand-edited-file case) AND a stray BOM inside a line: both removed,
	// the parse equals the BOM-free file's on the TS side.
	const res = parseLedger("\uFEFF## S\n- [ ] A\uFEFF — #1\n- [x] B — #2\n");
	assert.ok(res.ok);
	assert.deepEqual(res.sections, bareRes.sections, "the BOM changes nothing");
	assert.deepEqual(parseLedger("\uFEFF"), { ok: true, sections: [] }, "a BOM-only file is an empty ledger");
	// The shell side strips the same bytes: rc 0, the identical shape (review round 1: the
	// BOM'd file was refused shell-side with rc 1 while the TS side parsed it).
	const dir = mkdtempSync(path.join(tmpdir(), "ledger-bom-"));
	try {
		const f = path.join(dir, "bom.md");
		writeFileSync(f, "\uFEFF## S\n- [ ] A\uFEFF — #1\n- [x] B — #2\n");
		assert.deepEqual(shellParse(f), [
			{ level: 2, title: "S", rows: [{ text: "A", state: "ticketed", ticket: "1" }, { text: "B", state: "merged", ticket: "2" }], notes: [] },
		]);
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});

test("a zero-padded or oversized ticket stays the digit string as written on both sides — no numeric coercion", () => {
	// Review round 1: `— #012` yielded TS 12 vs shell 012, and an id past 2^53 lost precision
	// in TS (Number) while the shell column passed the digits through exactly.
	const src = "## S\n- [x] Padded — #012\n- [ ] Huge — #99999999999999999999\n";
	const res = parseLedger(src);
	assert.ok(res.ok);
	assert.deepEqual(res.sections[0]!.rows, [
		{ text: "Padded", state: "merged", ticket: "012" },
		{ text: "Huge", state: "ticketed", ticket: "99999999999999999999" },
	]);
	const dir = mkdtempSync(path.join(tmpdir(), "ledger-ticket-"));
	try {
		const f = path.join(dir, "tickets.md");
		writeFileSync(f, src);
		assert.deepEqual(shellParse(f), [
			{ level: 2, title: "S", rows: [{ text: "Padded", state: "merged", ticket: "012" }, { text: "Huge", state: "ticketed", ticket: "99999999999999999999" }], notes: [] },
		]);
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});

test("the shell parser rejects a malformed line with rc 1, naming the line", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "ledger-shell-"));
	try {
		const bad = path.join(dir, "bad.md");
		writeFileSync(bad, "## S\n- [ ] A — #1\n- [x] B without a ticket\n");
		assert.throws(
			() => execFileSync("bash", ["-c", `. "$1" && dl_ledger_parse "$2"`, "bash", path.join(ROOT, "scripts", "lib", "common.sh"), bad], { stdio: "pipe" }),
			(err) => {
				const e = err as { status: number | null; stderr: Buffer };
				assert.equal(e.status, 1);
				assert.match(e.stderr.toString(), /line 3/);
				return true;
			},
		);
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});