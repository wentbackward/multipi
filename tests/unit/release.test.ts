// The release manifest pins: the version the package manifests read, the changelog
// section the release carries, and the decision record the release leaves behind.
// Each release ticket updates these pins in the same change. The regressions guarded:
// a version bump that misses package-lock.json (the 0.2.0 lesson — a hand-edited
// package.json left the lockfile lagging, fixed after the fact in 52a8c1f); a
// changelog section appended in the wrong place (the file is newest last); a lost or
// malformed decision record for the release. The manifest check JSON.parses both package
// files; the changelog and decision-record checks match their pinned strings.
import assert from "node:assert/strict";
import test from "node:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { DEFAULT_DECISION_WORDS } from "../../extension/src/config.ts";
import { countReportWords } from "../../extension/src/prose.ts";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const RELEASE = "0.3.1";
const RELEASE_HEADING = `## ${RELEASE} (2026-12-25)`;

test("package.json and package-lock.json both parse to release version 0.3.1", () => {
	const pkg = JSON.parse(readFileSync(path.join(ROOT, "package.json"), "utf8"));
	const lock = JSON.parse(readFileSync(path.join(ROOT, "package-lock.json"), "utf8"));
	assert.equal(pkg.version, RELEASE, "package.json version");
	assert.equal(lock.version, RELEASE, "package-lock.json top-level version");
	assert.equal(lock.packages[""].version, RELEASE, "package-lock.json root package version");
});

test("CHANGELOG.md carries the 0.3.1 section newest-last, after the 0.2.0 and 0.3.0 sections", () => {
	const lines = readFileSync(path.join(ROOT, "CHANGELOG.md"), "utf8").split("\n");
	const versionHeadings = lines
		.map((text, index) => ({ text, index }))
		.filter(({ text }) => /^## \d+\.\d+\.\d+ /.test(text));
	assert.ok(versionHeadings.length >= 3, "the changelog carries the 0.2.0, 0.3.0 and 0.3.1 sections");
	assert.equal(
		versionHeadings[versionHeadings.length - 1].text,
		RELEASE_HEADING,
		"the newest (last) version section is the 0.3.1 release heading — the file is newest last",
	);
	assert.ok(
		versionHeadings.some(({ text }) => text === "## 0.2.0 (2026-12-22)"),
		"the 0.2.0 section stays in place",
	);
	assert.ok(
		versionHeadings.some(({ text }) => text === "## 0.3.0 (2026-12-24)"),
		"the 0.3.0 section stays in place",
	);
	// The 0.3.0 subsections persist above 0.3.1; the pins guard that history stays readable.
	const changelog = lines.join("\n");
	assert.ok(
		changelog.includes("### The permissions experience: measured, predictable, armable, grantable (#453–#458)"),
		"the permissions-experience subsection of 0.3.0 stays in place",
	);
	assert.ok(
		changelog.includes("### Escalation rules: the absorb-or-block filter (#452)"),
		"the escalation-filter subsection of 0.3.0 stays in place",
	);
});

test("the decisions journal carries the #466 and #470 release-ticket lane-deviation records in journal grammar, within the word budget", () => {
	const journal = readFileSync(path.join(ROOT, "docs", "DECISIONS.md"), "utf8");
	const lanes: [string, string][] = [
		["466", "The 0.3.0 release rides a ticket branch"],
		["470", "The 0.3.1 release rides a ticket branch"],
	];
	for (const [ticket, fragment] of lanes) {
		const entries = journal
			.split("\n")
			.filter((line) => new RegExp(`^- \\d{4}-\\d{2}-\\d{2} — #${ticket} `).test(line));
		assert.ok(entries.length >= 1, `the journal carries the #${ticket} record(s)`);
		// The lane-deviation record is the ticket-mandated entry. Its opening fragment is
		// a stable pin: the journal is append-only, so the line never changes.
		const lane = entries.filter((line) => line.includes(fragment));
		assert.equal(lane.length, 1, `the #${ticket} lane-deviation record is present exactly once`);
		for (const line of entries) {
			assert.ok(
				countReportWords(line) <= DEFAULT_DECISION_WORDS,
				`every #${ticket} entry sits within the ${DEFAULT_DECISION_WORDS}-word budget`,
			);
		}
	}
});
