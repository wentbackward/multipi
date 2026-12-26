// Ticket #476: the docs/templates coherence pins. The ticket fixed genuine drift —
// a stale tool count, a stop-gate knob missing from the doc rundowns, a template that
// hid the knob — in user-facing prose. What is pinned here are the facts code and
// config can contradict: the registered tool set (toolnames.ts), the stop_gate knobs
// config.ts parses, and the template's JSON. The prose around them stays free; these
// pins only redden when the registry, the config surface or the template moves and a
// user-facing surface silently lags.
import assert from "node:assert/strict";
import test from "node:test";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { REGISTERED_TOOL_NAMES } from "../../extension/src/toolnames.ts";
import { DEFAULT_NUDGE_INTERVAL_MS, DEVLOOP_CONFIG_KEYS } from "../../extension/src/config.ts";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const read = (...p: string[]): string => readFileSync(path.join(ROOT, ...p), "utf8");

const README = read("README.md");
const SETUP_SKILL = read("skills", "devloop-setup", "SKILL.md");
const TEMPLATE_CFG = JSON.parse(read("templates", "devloop.json")) as {
	stop_gate?: { require_clean_tree?: unknown; max_blocks?: unknown; nudge_interval_ms?: unknown };
};

/** Count-in-words, the shape the README install section uses ("the seven ... tools"). */
const NUMBER_WORDS: readonly string[] = [
	"zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
];

test("the README install section states the registered tool count in words", () => {
	// The drift #476 fixes: the install section said "five" while the registry holds
	// seven and the README's own tool table lists seven. A tool added without a README
	// update reddens here instead of shipping a lying install section.
	// Flatten whitespace first: an editor rewrap must not split the phrase across
	// lines and redden a healthy README (#315 recorded harm).
	const flat = README.replace(/\s+/g, " ");
	const m = flat.match(/the (\w+) `devloop_\*` tools/);
	assert.ok(m, "the README install section must state the devloop_* tool count in words");
	const count = REGISTERED_TOOL_NAMES.length;
	assert.ok(count <= NUMBER_WORDS.length, `registry holds ${count} tools — extend NUMBER_WORDS`);
	assert.equal(m[1], NUMBER_WORDS[count], `the README says "the ${m[1]} \`devloop_*\` tools" — the registry holds ${count}`);
});

test("the README tool table lists exactly the registered devloop_* tools", () => {
	const listed = [...README.matchAll(/^\| `(devloop_[a-z]+)` \|/gm)].map((m) => m[1]);
	assert.ok(listed.length > 0, "the README must carry a devloop_* tool table");
	assert.deepEqual(
		[...listed].sort(),
		[...REGISTERED_TOOL_NAMES].sort(),
		"the README tool table and the registry disagree — a tool gained or lost a name, or the table drifted",
	);
});

test("the README project-config rundown names every stop_gate knob", () => {
	// The drift #476 fixes: the rundown omitted nudge_interval_ms (#472). The brace
	// content is matched by key name, so an explanatory parenthesis cannot break it.
	// The expected keys derive from the config registry, not a frozen list: any
	// stop_gate knob added to config without a README update must redden here —
	// a hardcoded trio left a fourth knob invisible to this pin (fix-round review).
	const m = README.match(/`stop_gate\.\{([^}]*)\}/);
	assert.ok(m, "the README project-config section must carry a stop_gate.{...} rundown");
	const knobs = DEVLOOP_CONFIG_KEYS.filter((k) => k.startsWith("stop_gate.")).map((k) => k.slice("stop_gate.".length));
	assert.ok(knobs.length > 0, "DEVLOOP_CONFIG_KEYS must carry stop_gate.* entries — the derivation broke");
	for (const key of knobs) {
		assert.ok(m[1].includes(key), `the README stop_gate rundown omits ${key} — DEVLOOP_CONFIG_KEYS names it, the docs lag the registry`);
	}
});

test("the devloop-setup skill's defaults name the stop-gate nudge interval", () => {
	const m = SETUP_SKILL.match(/`stop_gate\.\{([^}]*)\}/);
	assert.ok(m, "the devloop-setup skill must carry a stop_gate.{...} defaults rundown");
	const pairs: Record<string, string> = {};
	for (const kv of m[1].split(",")) {
		const [k, v] = kv.split("=");
		pairs[k.trim()] = (v ?? "").trim();
	}
	assert.equal(pairs.require_clean_tree, "true");
	assert.equal(pairs.max_blocks, "5");
	assert.equal(
		pairs.nudge_interval_ms,
		String(DEFAULT_NUDGE_INTERVAL_MS),
		"the skill's defaults must name the nudge interval at its default value",
	);
});

test("the devloop.json template exposes the stop-gate nudge interval as a parseable knob", () => {
	// #476 judgement: the template carries the knob at its default — discoverability
	// beats a minimal template when the default applies either way (DECISIONS record).
	const sg = TEMPLATE_CFG.stop_gate;
	assert.ok(sg, "the template must carry a stop_gate block");
	assert.ok(
		typeof sg.nudge_interval_ms === "number" && Number.isInteger(sg.nudge_interval_ms) && (sg.nudge_interval_ms as number) >= 0,
		"the template's stop_gate must carry a non-negative integer nudge_interval_ms",
	);
	assert.equal(sg.nudge_interval_ms, DEFAULT_NUDGE_INTERVAL_MS, "the template exposes the knob at the parsed default");
});
