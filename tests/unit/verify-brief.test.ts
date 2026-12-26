import assert from "node:assert/strict";
import test from "node:test";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

// Ticket #108 pins: standard post-merge independent verification is a TEMPLATE
// (never re-improvised per train), a SKILL-DOCUMENTED automatic trigger with a
// pinned threshold, and a pinned rc contract. This file is the doc-pin half; the
// behavioural half is the "verify-brief.sh" section of tests/smoke.sh.
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const read = (...p: string[]): string => readFileSync(path.join(ROOT, ...p), "utf8");

const TEMPLATE = read("templates", "verify-brief.md");
const SKILL = read("skills", "devloop", "SKILL.md");
const SCRIPT = read("scripts", "verify-brief.sh");
const INSTALL = read("scripts", "install.sh");

// Every journal file a reader may consult: the live journal plus the dated compaction
// archives. Compaction moves old entries verbatim to docs/archive/DECISIONS-*.md, so a
// record pinned by live-file read alone breaks the moment it is archived. The archive
// dir does not exist before the first compaction — an absent dir is just no extra files.
const JOURNALS: string[] = [read("docs", "DECISIONS.md")];
if (existsSync(path.join(ROOT, "docs", "archive"))) {
	for (const f of readdirSync(path.join(ROOT, "docs", "archive"))) {
		if (/^DECISIONS-.*\.md$/.test(f)) JOURNALS.push(read("docs", "archive", f));
	}
}

/** A journal file carries the #108 record: one line names #108 AND verify-brief. */
const carries108 = (text: string): boolean =>
	text.split("\n").some((l) => l.includes("#108") && l.includes("verify-brief"));

/** Extract the skill's "## 7. …" section. */
function skillSection7(): string {
	const rest = SKILL.split("## 7.");
	assert.ok(rest.length >= 2, "the devloop skill must carry a '## 7.' section");
	const body = rest.slice(1).join("## 7.");
	const nl = body.indexOf("\n## ");
	return nl === -1 ? body : body.slice(0, nl);
}

test("the standard brief template holds the fixed steps of the clean-environment proof", () => {
	for (const [needle, what] of [
		["mktemp -d", "a fresh clone in a temp dir"],
		["{{REPO_URL}}", "of THIS repo, rendered per train"],
		["NEVER", "never the session repo or the gate worktree"],
		["Scrub PATH", "unjudged by the loop's policy shims"],
		["make check", "the full check set, each rc recorded"],
		["scripts/doctor.sh", "doctor on the clone"],
		["scripts/install.sh", "install into a throwaway repo"],
		["BYTE-IDENTICAL", "installed copies are byte-identical mirrors"],
		["VERIFICATION: PASS", "the verdict line the report header keys off"],
		["Clean up", "temp dirs removed at the end"],
	] as const) {
		assert.ok(TEMPLATE.includes(needle), `the brief template must carry: ${what} (${needle})`);
	}
});

test("the brief template exempts step-mandated environmental state from the FAIL bar", () => {
	// #278 history: step 2's PATH scrub used to induce a literal "MISSING policy shims on
	// PATH" doctor line, and a strict PASS reading FAILed a healthy train over the scrub
	// artifact (the #273 train resolved it by a base-commit control run). #468 removed the
	// doctor check that emitted the line — no script carries it today — so the template
	// no longer asserts the line, and this pin drops its needle with it (#476). The
	// exemption SURVIVES because the principle is general: any state a step mandates is
	// procedural, and the control run stays the adjudication technique for unexpected
	// non-ok lines. Deleting the whole leg would hand the next scrub artifact back to
	// per-train re-derivation — the #273 harm, uncovered.
	for (const [needle, what] of [
		["procedural", "the classification of a step-mandated state"],
		["train-attributable", "what a procedural state is not"],
		["control run", "the adjudication technique, named rather than re-derived"],
		["BASE commit", "the control run clones the base commit"],
		["identical scrub", "the control reproduces the exact scrubbed environment"],
		["clean of train-caused defects", "the PASS bar keys on train-caused defects"],
		["exempt from the PASS bar", "the exclusion covers any state a step mandates"],
	] as const) {
		assert.ok(TEMPLATE.includes(needle), `the brief template must carry: ${what} (${needle})`);
	}
});

test("the brief template names the install-dependencies prerequisite before make check", () => {
	// #293: a fresh clone has no node_modules, so `make check` dies with
	// `tsc: not found` (rc 127). Without the prerequisite named in the brief, every
	// fresh-clone verifier pays the same discovery tax before the first real check.
	for (const [needle, what] of [
		["npm ci", "the install command for this repo"],
		["tsc: not found", "the symptom a dep-less clone produces"],
		["127", "the rc of that failure, so the verifier recognises it"],
	] as const) {
		assert.ok(TEMPLATE.includes(needle), `the brief template must carry: ${what} (${needle})`);
	}
});

test("the brief's mirror-pair list is one unambiguous pair per line, matching install.sh", () => {
	// #377: the flowing pair list let a verifier attribute the twin's installed path to
	// the previous line's `.pi/templates/` prefix. It reported the phantom
	// `.pi/templates/verify-brief.template.md` on #370's run. The list is now one pair
	// per line, `installed <path> <- source <path>`, and the pairs below mirror
	// scripts/install.sh's cp lines (deliberately no line numbers — they rot on
	// every install.sh edit; the deepEqual pins the pairs). A reflowed list, a
	// phantom pair or a changed mapping fails here.
	const pairs = [...TEMPLATE.matchAll(/installed `([^`]+)` <- source `([^`]+)`/g)]
		.map((m): [string, string] => [m[1], m[2]]);
	assert.deepEqual(pairs, [
		[".pi/agents/*.md", "agents/*.md"],
		[".pi/skills/<name>/SKILL.md", "skills/<name>/SKILL.md"],
		[".pi/extensions/multipi-devloop/index.ts", "extension/index.ts"],
		[".pi/extensions/multipi-devloop/src/*.ts", "extension/src/*.ts"],
		[".pi/templates/devloop.json", "templates/devloop.json"],
		["scripts/verify-brief.template.md", "templates/verify-brief.md"],
	]);
	assert.ok(
		!TEMPLATE.includes(".pi/templates/verify-brief.template.md"),
		"the phantom path #370's verifier misread must never return",
	);
});

test("the brief template carries exactly the four per-train render placeholders", () => {
	const found = [...TEMPLATE.matchAll(/\{\{[A-Z_]+\}\}/g)].map((m) => m[0]).sort();
	assert.deepEqual(found, ["{{EXERCISE}}", "{{RANGE}}", "{{REPO_URL}}", "{{TOUCHED}}"]);
});

test("skill §7 documents the automatic trigger, the threshold and the report attachment", () => {
	const sec = skillSection7();
	for (const needle of [
		"verify-brief.sh", // the deterministic half the orchestrator runs after the merge
		"VERIFY DISPATCH",
		"VERIFY SKIP",
		"extension/",
		"scripts/",
		"agents/",
		"skills/",
		".devloop.json",
		"templates/verify-brief.md", // the brief template is its own threshold category
		"docs/superpowers/specs/",
		"report", // the report subcommand attaches the proof to the issues
	]) {
		assert.ok(sec.includes(needle), `skill §7 must name: ${needle}`);
	}
	assert.ok(/default.?ON/i.test(sec), "skill §7 must state the default-ON direction");
});

test("the script's pinned rc contract is in its header (0 dispatch · 2 usage · 3 internal · 10 skip)", () => {
	for (const needle of ["0 contract touched", "2 usage", "3 internal", "10 docs/test-only"]) {
		assert.ok(SCRIPT.includes(needle), `the header must pin: ${needle}`);
	}
});

test("install.sh ships the brief template beside the scripts", () => {
	assert.ok(
		INSTALL.includes("verify-brief.template.md"),
		"install.sh must copy the template into the target's scripts/",
	);
});

test("the brief carries the narrow true claim about the installed target's templates/ dir", () => {
	// #382: the #377 wording "Installed targets carry no `templates/` dir" was
	// literally false — install.sh ships templates/style.md into every fresh target,
	// and .pi/templates/ always holds devloop.json. A literal verifier saw the dir,
	// found the claim false, and would flag a healthy train (#370's harm class).
	//
	// #386 dropped the negative pin that stood beside this needle: a regex forbidding
	// the verbatim old shape. A sentence-grep cannot police prose. The old pin caught
	// only the exact lie; a re-worded lie passed it. Every wider regex misses the next
	// wording, and the phrase-pin family is rejected by ruling (#284) and false-alarms
	// on benign reflows (#315). The guarantee rides on two surfaces that cannot lie:
	//
	// - This needle. The claim's object is "a copy of the brief", not the dir, so a
	//   no-dir lie cannot displace it without reddening here.
	// - The two smoke legs in tests/smoke-parts/10-verify-extension.sh. They pin the
	//   installed truth: the target's templates/ dir exists with style.md, and it
	//   carries no copy of the brief. The world matches the claim.
	//
	// A lie re-added ALONGSIDE the true claim passes every check — it also passed the
	// old pin. No grep family closes that gap; the documented history (this comment,
	// the #382 journal entry, the smoke legs' "falsifier" labels) defends the paragraph.
	assert.ok(
		TEMPLATE.includes("carries no copy of the brief"),
		"the brief must state the narrow truth: the target's templates/ dir carries no copy of the brief",
	);
});

test("the #108 record survives compaction in exactly one journal file — live or archive", () => {
	// The pinned property is WHERE THE READER FINDS IT, not which file: the live journal
	// or one docs/archive/DECISIONS-*.md. Zero carriers = compaction lost the record;
	// two = the same entry lives both live and archived, a duplication the compaction
	// invariant forbids. (Several matching LINES inside one file are legitimate — later
	// entries cite #108 in passing — so the count is per FILE, not per line.)
	const carriers = JOURNALS.filter(carries108);
	assert.equal(
		carriers.length,
		1,
		"the #108 record must live in exactly one journal file — the live DECISIONS.md or one docs/archive/DECISIONS-*.md, never neither and never both",
	);
	const line = carriers[0]
		.split("\n")
		.find((l) => l.includes("#108") && l.includes("verify-brief"));
	assert.ok(/default-?ON|default on/i.test(line ?? ""), "the entry must record the default direction");
});

test("the dogfood skill mirror tracks the source §7 byte-for-byte", () => {
	assert.equal(
		read(".pi", "skills", "devloop", "SKILL.md"),
		SKILL,
		".pi/skills/devloop/SKILL.md diverges from skills/devloop/SKILL.md",
	);
});
