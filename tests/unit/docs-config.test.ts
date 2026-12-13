// The docs config keys (spec 2026-12-12 §1, ticket #187): `docs.prd` (path | path[]) and
// `docs.ledger` (default docs/PROGRESS.md WHEN docs.prd is set), parsed in config.ts and
// resolved by the shared resolver resolveDocsPaths — stamp-first where a ticket context
// exists (the ticketValues/designDirectionOnBase pattern), current project values otherwise.
// The shell side reaches the same resolver through `vars-cli.ts path docs.prd|docs.ledger`:
// one resolved path per line in array order, rc 2 naming the key and the variable on an
// unresolved placeholder, no session-record semantics. The regressions these tests guard:
// a stamp's value losing to the current project values (the wrong product's paths), the
// default ledger leaking without docs.prd (the feature must stay dormant), an unresolved
// placeholder answering with an empty string (never — misconfigured, named), and the
// existing `paths` contract drifting while the CLI grows its new subcommand.
import assert from "node:assert/strict";
import test from "node:test";
import { execFileSync } from "node:child_process";
import { writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { loadConfig, resolveDocsPaths } from "../../extension/src/config.ts";
import { makeFixture, BASE_CONFIG } from "../fixtures.ts";

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..", "..");
const CLI = path.join(ROOT, "extension", "src", "vars-cli.ts");

/** The CLI as the shell runs it: one line per resolved path; the error pair for a failure. */
function cli(cwd: string, ...args: string[]): { rc: number; out: string; err: string } {
	try {
		return { rc: 0, out: execFileSync("node", [CLI, ...args], { cwd, encoding: "utf8" }), err: "" };
	} catch (e) {
		const err = e as { status?: number | null; stdout?: string; stderr?: string };
		return { rc: err.status ?? 1, out: err.stdout ?? "", err: err.stderr ?? "" };
	}
}

function cfgFor(docs: unknown, extra: Record<string, unknown> = {}) {
	const fx = makeFixture(JSON.stringify({ ...JSON.parse(BASE_CONFIG), docs, ...extra }));
	return fx;
}

test("loadConfig parses docs.prd (a path or a path[]) and docs.ledger; malformed shapes coerce to unset", () => {
	const fx = cfgFor({ prd: "docs/PRD.md", ledger: "docs/P.md" });
	try {
		const cfg = loadConfig(fx.repo);
		assert.ok(cfg);
		assert.deepEqual(cfg.docs, { prd: ["docs/PRD.md"], ledger: "docs/P.md" }, "a single path reads as a one-entry list");
	} finally { fx.cleanup(); }
	const fx2 = cfgFor({ prd: ["a/PRD.md", "", 42, "b/PRD.md"], ledger: 7 });
	try {
		const cfg = loadConfig(fx2.repo);
		assert.ok(cfg);
		assert.deepEqual(cfg.docs.prd, ["a/PRD.md", "b/PRD.md"], "non-string and empty entries drop");
		assert.equal(cfg.docs.ledger, undefined, "a non-string ledger is unset");
	} finally { fx2.cleanup(); }
	for (const docs of ["x", 42, [], { prd: [] }, { prd: "" }]) {
		const f = cfgFor(docs);
		try {
			const cfg = loadConfig(f.repo);
			assert.ok(cfg);
			assert.deepEqual(cfg.docs, {}, `docs ${JSON.stringify(docs)} leaves both keys unset`);
		} finally { f.cleanup(); }
	}
});

test("resolveDocsPaths is off when docs.prd is unset — an explicit docs.ledger stays undefined too", () => {
	const fx = cfgFor(undefined);
	try {
		assert.deepEqual(resolveDocsPaths(loadConfig(fx.repo)!), { status: "off" }, "no docs block");
	} finally { fx.cleanup(); }
	const fx2 = cfgFor({ ledger: "docs/PROGRESS.md" });
	try {
		assert.deepEqual(resolveDocsPaths(loadConfig(fx2.repo)!), { status: "off" }, "a ledger without a PRD is dormant — the spec's off-by-default rule");
	} finally { fx2.cleanup(); }
});

test("resolveDocsPaths defaults docs.ledger to docs/PROGRESS.md only when docs.prd is set", () => {
	const fx = cfgFor({ prd: "docs/PRD.md" });
	try {
		const cfg = loadConfig(fx.repo)!;
		const res = resolveDocsPaths(cfg);
		assert.equal(res.status, "ok");
		assert.ok(res.status === "ok");
		assert.deepEqual(res.prd, [path.join(fx.repo, "docs/PRD.md")], "repo-relative resolves against the repo root");
		assert.equal(res.ledger, path.join(fx.repo, "docs/PROGRESS.md"), "the default applies with docs.prd set");
	} finally { fx.cleanup(); }
	const fx2 = cfgFor({ prd: "/abs/PRD.md", ledger: "/abs/P.md" });
	try {
		const res = resolveDocsPaths(loadConfig(fx2.repo)!);
		assert.ok(res.status === "ok");
		assert.deepEqual(res.prd, ["/abs/PRD.md"], "an absolute entry passes through");
		assert.equal(res.ledger, "/abs/P.md");
	} finally { fx2.cleanup(); }
});

test("resolveDocsPaths prefers the ticket stamp over the current project values; without a stamp the current values apply", () => {
	const fx = cfgFor(
		{ prd: ["docs/{{sandbox}}/PRD.md", "docs/OTHER.md"] },
		{ vars: { sandbox: { file: "ACTIVE_MODEL" } } },
	);
	try {
		writeFileSync(path.join(fx.repo, "ACTIVE_MODEL"), "alpha\n");
		const cfg = loadConfig(fx.repo)!;
		const stamped = resolveDocsPaths(cfg, { sandbox: "stamped" });
		assert.ok(stamped.status === "ok");
		assert.deepEqual(stamped.prd, [path.join(fx.repo, "docs/stamped/PRD.md"), path.join(fx.repo, "docs/OTHER.md")], "the stamp's value wins, array order kept");
		const current = resolveDocsPaths(cfg);
		assert.ok(current.status === "ok");
		assert.deepEqual(current.prd, [path.join(fx.repo, "docs/alpha/PRD.md"), path.join(fx.repo, "docs/OTHER.md")], "no stamp: the current project values");
		const nullStamp = resolveDocsPaths(cfg, null);
		assert.deepEqual(nullStamp, current, "an explicit null stamp is the unstamped fallback");
	} finally { fx.cleanup(); }
});

test("resolveDocsPaths errors naming the key and the variable on an unresolved placeholder — the pinned §6 wording", () => {
	const fx = cfgFor({ prd: "docs/{{nope}}/PRD.md" });
	try {
		const res = resolveDocsPaths(loadConfig(fx.repo)!);
		assert.deepEqual(res, {
			status: "error",
			error: "docs.prd: cannot resolve `{{nope}}` — the variable has no value (a config error: fix .devloop.json or the variable's file)",
		});
	} finally { fx.cleanup(); }
	const fx2 = cfgFor({ prd: "docs/PRD.md", ledger: "models/{{nope}}/PROGRESS.md" });
	try {
		const res = resolveDocsPaths(loadConfig(fx2.repo)!);
		assert.equal(res.status, "error");
		assert.ok(res.status === "error");
		assert.match(res.error, /^docs\.ledger: cannot resolve `\{\{nope\}\}`/);
	} finally { fx2.cleanup(); }
});

test("vars-cli path docs.prd prints one resolved line per entry in array order, from the current values", () => {
	const fx = cfgFor(
		{ prd: ["docs/{{sandbox}}/PRD.md", "docs/OTHER.md"] },
		{ vars: { sandbox: { file: "ACTIVE_MODEL" } } },
	);
	try {
		writeFileSync(path.join(fx.repo, "ACTIVE_MODEL"), "alpha\n");
		const res = cli(fx.repo, "path", "docs.prd");
		assert.equal(res.rc, 0, res.err);
		assert.equal(res.out, `${path.join(fx.repo, "docs/alpha/PRD.md")}\n${path.join(fx.repo, "docs/OTHER.md")}\n`, "file-backed {{sandbox}}, one line per entry, array order");
	} finally { fx.cleanup(); }
});

test("vars-cli path docs.ledger prints the default only when docs.prd is set; unset prints nothing at rc 0", () => {
	const fx = cfgFor({ prd: "docs/PRD.md" });
	try {
		const res = cli(fx.repo, "path", "docs.ledger");
		assert.equal(res.rc, 0, res.err);
		assert.equal(res.out, `${path.join(fx.repo, "docs/PROGRESS.md")}\n`, "the default resolves with docs.prd set");
	} finally { fx.cleanup(); }
	const fx2 = cfgFor(undefined);
	try {
		for (const key of ["docs.prd", "docs.ledger"]) {
			const res = cli(fx2.repo, "path", key);
			assert.equal(res.rc, 0, `${key}: ${res.err}`);
			assert.equal(res.out, "", `${key}: dormant prints no line`);
		}
	} finally { fx2.cleanup(); }
	const fx3 = cfgFor({ ledger: "docs/PROGRESS.md" });
	try {
		const res = cli(fx3.repo, "path", "docs.ledger");
		assert.equal(res.rc, 0);
		assert.equal(res.out, "", "an explicit ledger without docs.prd stays dormant");
	} finally { fx3.cleanup(); }
});

test("vars-cli path exits 2 naming the key and the variable on an unresolved placeholder", () => {
	const fx = cfgFor({ prd: "docs/{{nope}}/PRD.md" });
	try {
		const res = cli(fx.repo, "path", "docs.prd");
		assert.equal(res.rc, 2);
		assert.equal(res.out, "", "nothing is printed on a misconfigured key");
		assert.match(res.err, /docs\.prd/);
		assert.match(res.err, /\{\{nope\}\}/);
	} finally { fx.cleanup(); }
});

test("vars-cli path refuses an unknown key with the usage rc 4", () => {
	const fx = cfgFor({ prd: "docs/PRD.md" });
	try {
		const res = cli(fx.repo, "path", "notes_dir");
		assert.equal(res.rc, 4);
		assert.match(res.err, /usage/);
	} finally { fx.cleanup(); }
});

test("the existing vars-cli paths contract is unchanged by the new subcommand", () => {
	const fx = cfgFor(undefined);
	try {
		const res = cli(fx.repo, "paths");
		assert.equal(res.rc, 0, res.err);
		const lines = res.out.trim().split("\n");
		assert.equal(lines.length, 4, "notes, reports, vars, source");
		assert.match(lines[0]!, /^notes\t\//);
		assert.match(lines[1]!, /^reports\t\//);
		assert.match(lines[2]!, /^vars\t/);
		assert.match(lines[3]!, /^source\t(recorded|resolved)$/);
	} finally { fx.cleanup(); }
});