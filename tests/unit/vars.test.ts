import assert from "node:assert/strict";
import test from "node:test";
import { mkdirSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import path from "node:path";
import { tmpdir } from "node:os";
import { expand, expandAll, formatStamp, parseStamp, parseVarsBlock, placeholders, resolveVars, specVar, varEnv, varFileProblem } from "../../extension/src/vars.ts";

function repo(): { root: string; cleanup: () => void } {
	const dir = mkdtempSync(path.join(tmpdir(), "vars-"));
	const root = path.join(dir, "repo");
	mkdirSync(root);
	return { root, cleanup: () => rmSync(dir, { recursive: true, force: true }) };
}

test("expand fills {{name}}; a single-brace glob and a ${name} are unchanged", () => {
	const v = { sandbox: "alpha", spec: "2048" };
	assert.deepEqual(expand("models/{{sandbox}}/docs/{{spec}}.md", v), { text: "models/alpha/docs/2048.md", missing: [] });
	assert.equal(expand("src/**/*.{html,css}", v).text, "src/**/*.{html,css}");
	assert.equal(expand("out/${sandbox}/$sandbox", v).text, "out/${sandbox}/$sandbox");
	assert.equal(expand("{{ sandbox }} {{Sandbox}} {sandbox}", v).text, "{{ sandbox }} {{Sandbox}} {sandbox}", "only the exact form is a placeholder");
	// an unset variable is reported and left in place — never an empty string
	assert.deepEqual(expand("a/{{nope}}/{{sandbox}}/{{nope}}", v), { text: "a/{{nope}}/alpha/{{nope}}", missing: ["nope"] });
	assert.deepEqual(expandAll(["{{sandbox}}/*.css", "{{x}}/a", "{{x}}/b"], v), { texts: ["alpha/*.css", "{{x}}/a", "{{x}}/b"], missing: ["x"] });
	assert.deepEqual(placeholders("{{a}}/{{b}}/{{a}}"), ["a", "b"]);
});

test("resolveVars: a string and a {file} both resolve; the file form takes the first line, trimmed", () => {
	const r = repo();
	try {
		writeFileSync(path.join(r.root, "ACTIVE_MODEL"), "  inkling-2-mini-r2  \nsecond line\n");
		const out = resolveVars({ root: r.root, vars: { tier: "small", sandbox: { file: "ACTIVE_MODEL" } } }, { spec: "2048" });
		assert.deepEqual(out.values, { tier: "small", sandbox: "inkling-2-mini-r2", spec: "2048" });
		assert.deepEqual(out.warnings, []);
		assert.deepEqual(resolveVars({ root: r.root, vars: {} }).values, {}, "no spec given: no spec value");
	} finally { r.cleanup(); }
});

test("resolveVars fails closed: outside the repo, a missing file, a value with /, .. or a space — unset, and the warning never prints the value", () => {
	const r = repo();
	try {
		writeFileSync(path.join(r.root, "..", "outside"), "leak\n");
		symlinkSync(path.join(r.root, "..", "outside"), path.join(r.root, "link"));
		writeFileSync(path.join(r.root, "slash"), "SECRET/value\n");
		writeFileSync(path.join(r.root, "dots"), "..\n");
		writeFileSync(path.join(r.root, "space"), "SECRET value\n");
		writeFileSync(path.join(r.root, "empty"), "\n");
		const out = resolveVars({ root: r.root, vars: {
			a: { file: "../outside" }, b: { file: "link" }, c: { file: "missing" }, d: { file: "slash" }, e: { file: "dots" }, f: { file: "space" }, g: { file: "empty" }, h: "x;rm", ok: "v1.2_a-b",
		} }, { spec: "bad/spec" });
		assert.deepEqual(out.values, { ok: "v1.2_a-b" });
		assert.equal(out.warnings.length, 9);
		for (const n of ["a", "b", "c", "d", "e", "f", "g", "h", "spec"]) assert.ok(out.warnings.some((w) => w.startsWith(`variable ${n} is unset`)), n);
		assert.ok(!out.warnings.join("\n").includes("SECRET") && !out.warnings.join("\n").includes("leak") && !out.warnings.join("\n").includes("rm"), "no value in a warning");
		assert.match(varFileProblem(r.root, "../outside") ?? "", /outside the repository/);
		assert.match(varFileProblem(r.root, "link") ?? "", /outside the repository/);
		assert.match(varFileProblem(r.root, "missing") ?? "", /missing or unreadable/);
		assert.equal(varFileProblem(r.root, "slash"), null);
	} finally { r.cleanup(); }
});

test("specVar: the base name up to its first dot, lower case", () => {
	assert.equal(specVar("2048.PRD.md"), "2048");
	assert.equal(specVar("docs/SPEC.md"), "spec");
	assert.equal(specVar("/abs/ASTEROIDS.PRD.md"), "asteroids");
	assert.equal(specVar(".hidden"), undefined);
	assert.equal(specVar("my spec.md"), undefined);
	assert.equal(specVar(undefined), undefined);
});

test("parseVarsBlock drops an invalid name, the reserved name spec, and a wrong shape — each with a warning", () => {
	const warns: string[] = [];
	const out = parseVarsBlock({ ok: "a", f: { file: "X" }, Bad: "a", "1x": "a", spec: "a", n: 3, o: { path: "X" } }, (w) => warns.push(w));
	assert.deepEqual(out, { ok: "a", f: { file: "X" } });
	assert.equal(warns.length, 5);
	assert.ok(warns.some((w) => /vars\.spec: the name is reserved/.test(w)));
	assert.deepEqual(parseVarsBlock(undefined), {});
	assert.deepEqual(parseVarsBlock([1]), {});
});

test("the stamp: names in alphabetical order, single spaces; parse reads it back and applies the value grammar", () => {
	assert.equal(formatStamp({ spec: "2048", sandbox: "inkling-2-mini-r2" }), "<!-- multipi:vars sandbox=inkling-2-mini-r2 spec=2048 -->");
	assert.equal(formatStamp({}), null);
	const body = "Why.\n\n- [ ] x\n<!-- multipi:vars sandbox=inkling-2-mini-r2 spec=2048 -->\n";
	assert.deepEqual(parseStamp(body), { sandbox: "inkling-2-mini-r2", spec: "2048" });
	assert.equal(parseStamp("no stamp here"), null);
	assert.deepEqual(parseStamp("<!-- multipi:vars -->"), {}, "an empty stamp is a stamp with no value");
	assert.deepEqual(parseStamp("<!-- multipi:vars a=../x b=ok c=a/b Bad=1 d= =e junk -->"), { b: "ok" }, "a pair that fails the grammar is unset");
	assert.deepEqual(parseStamp("<!-- multipi:vars a=1 -->\n<!-- multipi:vars a=2 -->"), { a: "1" }, "the first stamp wins");
});

test("varEnv: MULTIPI_VAR_<NAME> in upper case", () => {
	assert.deepEqual(varEnv({ sandbox: "a", spec_x: "b" }), { MULTIPI_VAR_SANDBOX: "a", MULTIPI_VAR_SPEC_X: "b" });
});
