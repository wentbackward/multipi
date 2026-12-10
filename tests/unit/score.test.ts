import assert from "node:assert/strict";
import test from "node:test";
import { decideScore, parseScore, DEFAULT_SCORE_THRESHOLD } from "../../extension/src/score.ts";

const line = (o: unknown): string => `Report body.\n\n${JSON.stringify(o)}\n`;

test("parseScore reads the LAST non-empty line; a score quoted mid-body never decides", () => {
	const r = parseScore(`{"scores":{"a":0}}\nmore text\n${JSON.stringify({ scores: { a: 0.9 }, findings: [{ where: "x.css", problem: "p", fix: "f" }] })}\n\n`);
	assert.deepEqual(r, { scores: { a: 0.9 }, findings: [{ where: "x.css", problem: "p", fix: "f" }] });
	assert.equal(parseScore(`${JSON.stringify({ scores: { a: 1 } })}\nSTATUS: DONE`), null, "the last line is not a score line");
});

test("parseScore: an invalid line is null (not JSON, no scores, a score outside 0..1, a non-number)", () => {
	assert.equal(parseScore("no json here"), null);
	assert.equal(parseScore(""), null);
	assert.equal(parseScore("{not json"), null);
	assert.equal(parseScore(line({ findings: [] })), null);
	assert.equal(parseScore(line({ scores: [] })), null);
	assert.equal(parseScore(line({ scores: { a: 1.2 } })), null);
	assert.equal(parseScore(line({ scores: { a: -0.1 } })), null);
	assert.equal(parseScore(line({ scores: { a: "0.9" } })), null);
});

test("parseScore: findings are optional; malformed entries are dropped, missing fields read empty", () => {
	assert.deepEqual(parseScore(line({ scores: { a: 1 } })), { scores: { a: 1 }, findings: [] });
	assert.deepEqual(parseScore(line({ scores: {}, findings: ["x", null, { where: "w" }] })), { scores: {}, findings: [{ where: "w", problem: "", fix: "" }] });
});

test("decideScore: every rubric item at or above the threshold is APPROVE", () => {
	assert.equal(DEFAULT_SCORE_THRESHOLD, 0.7);
	assert.deepEqual(decideScore({ scores: { a: 0.7, b: 1 }, findings: [] }, ["a", "b"]), { result: "APPROVE", failed: [] });
});

test("decideScore: one item below, one item missing, or an invalid report is not APPROVE", () => {
	assert.deepEqual(decideScore({ scores: { a: 0.69, b: 1 }, findings: [] }, ["a", "b"]), { result: "CHANGES", failed: ["a"] });
	assert.deepEqual(decideScore({ scores: { a: 1 }, findings: [] }, ["a", "b"]), { result: "CHANGES", failed: ["b"] });
	assert.deepEqual(decideScore(null, ["a", "b"]), { result: "CHANGES", failed: ["a", "b"] });
	assert.deepEqual(decideScore({ scores: { a: 0.8 }, findings: [] }, ["a"], 0.9), { result: "CHANGES", failed: ["a"] });
});

test("decideScore: skipped items do not count; an empty rubric fails closed; extra scores are ignored", () => {
	assert.deepEqual(decideScore({ scores: { a: 1 }, findings: [] }, ["a", "img"], 0.7, ["img"]), { result: "APPROVE", failed: [] });
	assert.deepEqual(decideScore({ scores: { a: 1 }, findings: [] }, []), { result: "CHANGES", failed: [] });
	assert.deepEqual(decideScore({ scores: { a: 1, zzz: 0 }, findings: [] }, ["a"]), { result: "APPROVE", failed: [] });
});
