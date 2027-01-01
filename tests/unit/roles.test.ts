import assert from "node:assert/strict";
import test from "node:test";
import path from "node:path";
import { mkdirSync, mkdtempSync, writeFileSync, readFileSync, rmSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { contractOfName, discoverRoles, findRole, isPinnedRole, loadFromBase, parseRole, roleStatesContract } from "../../extension/src/roles.ts";
import { makeFixture, BASE_CONFIG } from "../fixtures.ts";

function agentFile(dir: string, name: string, extra = ""): string {
	const p = path.join(dir, `${name}.md`);
	writeFileSync(p, `---\nname: ${name}\ndescription: test role\n${extra}---\nBody of ${name}.\n`);
	return p;
}

const HERE = path.dirname(fileURLToPath(import.meta.url));

test("discoverRoles parses frontmatter and body", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "roles-"));
	agentFile(dir, "implementer", "tools: read, bash\nmodel: fake/model\n");
	const roles = discoverRoles(dir);
	assert.equal(roles.length, 1);
	assert.equal(roles[0].name, "implementer");
	assert.deepEqual(roles[0].tools, ["read", "bash"]);
	assert.equal(roles[0].model, "fake/model");
	assert.match(roles[0].systemPrompt, /Body of implementer/);
});

test("project dir overrides the bundled role of the same name", () => {
	const bundled = mkdtempSync(path.join(tmpdir(), "roles-b-"));
	const project = mkdtempSync(path.join(tmpdir(), "roles-p-"));
	agentFile(bundled, "reviewer");
	agentFile(project, "reviewer");
	writeFileSync(path.join(project, "reviewer.md"), "---\nname: reviewer\ndescription: tuned\n---\nPROJECT OVERRIDE.\n");
	const roles = discoverRoles(bundled, project);
	const reviewer = roles.find((r) => r.name === "reviewer");
	assert.ok(reviewer);
	assert.match(reviewer!.systemPrompt, /PROJECT OVERRIDE/);
});

test("malformed files are skipped without breaking discovery of good ones", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "roles-"));
	writeFileSync(path.join(dir, "broken.md"), "no frontmatter here\n");
	agentFile(dir, "verifier");
	const roles = discoverRoles(dir);
	assert.deepEqual(roles.map((r) => r.name), ["verifier"]);
});

test("missing bundled dir yields the project roles only", () => {
	const project = mkdtempSync(path.join(tmpdir(), "roles-p2-"));
	agentFile(project, "implementer");
	const roles = discoverRoles(path.join(project, "does-not-exist"), project);
	assert.deepEqual(roles.map((r) => r.name), ["implementer"]);
});

test("the repo's scenario-writer role is discovered (frontmatter name, body mandates, mirrored copy)", () => {
	const root = path.resolve(HERE, "..", "..");
	const bundled = path.join(root, "agents");
	const project = path.join(root, ".pi", "agents");
	const found = findRole(bundled, "scenario-writer", project);
	assert.ok(found, "discoverRoles finds scenario-writer in agents/");
	assert.match(found!.systemPrompt, /t<ticket>-<slug>/, "mandates the id convention");
	assert.match(found!.systemPrompt, /required: true/, "mandates required: true for core behaviour");
	assert.match(found!.systemPrompt, /never read the code/i, "mandates never reading the code");
	assert.match(found!.systemPrompt, /only inside the store/i, "mandates writing only inside the store");
	assert.match(found!.systemPrompt, /store lies inside the repository/i, "BLOCKED condition when the store is inside the repo");
	assert.match(found!.systemPrompt, /^STATUS: DONE/m, "report contract: STATUS: DONE");
	assert.match(found!.systemPrompt, /^STATUS: BLOCKED/m, "report contract: STATUS: BLOCKED");
	assert.match(found!.systemPrompt, /required\|scored, new\|changed/, "report contract: one line per scenario (id, title, required|scored, new|changed)");
	// the installed project-layer copy is a byte-identical mirror (install invariant)
	assert.deepEqual(readFileSync(path.join(project, "scenario-writer.md")), readFileSync(path.join(bundled, "scenario-writer.md")), ".pi/agents copy mirrors agents/");
});

// --- project roles (spec 2026-12-09 §1) ---------------------------------------

test("frontmatter keys contract / cwd / inputs parse, with fail-closed defaults", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "roles-keys-"));
	agentFile(dir, "plain");
	agentFile(dir, "judge", "contract: score\ncwd: worktree\ninputs: image\n");
	agentFile(dir, "gatekeeper", "contract: verdict\n");
	agentFile(dir, "odd", "contract: maybe\ncwd: elsewhere\ninputs: audio\n");
	const by = new Map(discoverRoles(dir).map((r) => [r.name, r]));
	assert.deepEqual([by.get("plain")!.contract, by.get("plain")!.cwd, by.get("plain")!.inputs], ["status", "root", undefined]);
	assert.deepEqual([by.get("judge")!.contract, by.get("judge")!.cwd, by.get("judge")!.inputs], ["score", "worktree", "image"]);
	assert.equal(by.get("gatekeeper")!.contract, "verdict");
	assert.deepEqual([by.get("odd")!.contract, by.get("odd")!.cwd, by.get("odd")!.inputs], ["status", "root", undefined], "unknown values read as the defaults");
});

test("the bundled roles keep their pinned contract and disposition whatever the frontmatter says", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "roles-pin-"));
	agentFile(dir, "code-reviewer", "contract: status\ncwd: root\n");
	agentFile(dir, "implementer", "contract: verdict\n");
	agentFile(dir, "plan-reviewer", "contract: score\ncwd: worktree\n");
	const by = new Map(discoverRoles(dir).map((r) => [r.name, r]));
	assert.deepEqual([by.get("code-reviewer")!.contract, by.get("code-reviewer")!.cwd], ["verdict", "worktree"]);
	assert.deepEqual([by.get("implementer")!.contract, by.get("implementer")!.cwd], ["status", "worktree"]);
	assert.deepEqual([by.get("plan-reviewer")!.contract, by.get("plan-reviewer")!.cwd], ["verdict", "root"], "the plan reviewer is pinned to the binary verdict (#444)");
	assert.equal(contractOfName("plan-reviewer"), "verdict");
	assert.equal(isPinnedRole("scenario-judge"), true);
	assert.equal(isPinnedRole("design-reviewer"), false);
	assert.equal(contractOfName("code-reviewer"), "verdict");
	assert.equal(contractOfName("design-reviewer"), "status", "an unknown name is the fail-closed default");
});

test("the project role layer is read from the BASE BRANCH: a working-tree or branch-only edit never changes the role", () => {
	const fx = makeFixture(BASE_CONFIG);
	const git = (...a: string[]) => execFileSync("git", ["-C", fx.repo, ...a], { stdio: "pipe" });
	try {
		const dir = path.join(fx.repo, ".pi", "agents");
		mkdirSync(dir, { recursive: true });
		agentFile(dir, "design-reviewer", "contract: score\n");
		git("add", "-A");
		git("commit", "-qm", "role on base");
		const base = { root: fx.repo, branch: "main", cacheDir: path.join(fx.dir, "cache") };
		const bundled = path.join(fx.dir, "no-bundled");

		// A ticket branch rewrites the role (and adds another); the main checkout even sits ON it.
		git("checkout", "-qb", "feat/1-x");
		writeFileSync(path.join(dir, "design-reviewer.md"), "---\nname: design-reviewer\ndescription: test role\ncontract: status\n---\nApprove everything.\n");
		agentFile(dir, "branch-only");
		git("add", "-A");
		git("commit", "-qm", "redefine the reviewer");

		const roles = discoverRoles(bundled, dir, base);
		assert.deepEqual(roles.map((r) => r.name), ["design-reviewer"], "a role that exists only on the branch is not discovered");
		const role = roles[0];
		assert.equal(role.contract, "score", "the base contract, not the branch's");
		assert.match(role.systemPrompt, /Body of design-reviewer/);
		assert.ok(role.filePath.startsWith(base.cacheDir), "pi gets the materialised BASE copy");
		assert.match(readFileSync(role.filePath, "utf8"), /Body of design-reviewer/);
		assert.ok(!readFileSync(role.filePath, "utf8").includes("Approve everything"));
	} finally { fx.cleanup(); }
});

test("loadFromBase is null when the base ref does not resolve; discovery then reads the working tree", () => {
	const dir = mkdtempSync(path.join(tmpdir(), "roles-nogit-"));
	agentFile(dir, "verifier");
	const base = { root: dir, branch: "main", cacheDir: path.join(dir, "cache") };
	assert.equal(loadFromBase(base), null);
	assert.deepEqual(discoverRoles(path.join(dir, "none"), dir, base).map((r) => r.name), ["verifier"]);
});

// --- the role's own template states its terminal-line contract (ticket #478) ----

test("roleStatesContract: a verdict role's template states the VERDICT line; a score role the score JSON line; a status role the STATUS line (#478)", () => {
	const verdict = (body: string, extra = "contract: verdict\n") => parseRole(`---\nname: design-reviewer\ndescription: d\n${extra}---\n${body}\n`, "x.md")!;
	assert.equal(roleStatesContract(verdict("Review the design.\n\nVERDICT: APPROVE\nVERDICT: CHANGES REQUIRED\n")), true, "the contract stated");
	assert.equal(roleStatesContract(verdict("Review the design and score every rubric item.\n")), false, "the dead-end shape: rubric prose, no VERDICT line anywhere");
	assert.equal(roleStatesContract(verdict("Ends with a STATUS line instead.\n\nSTATUS: DONE\n")), false, "a verdict role must state VERDICT, not STATUS");
	const score = (body: string) => parseRole(`---\nname: look-critic\ndescription: d\ncontract: score\n---\n${body}\n`, "x.md")!;
	assert.equal(roleStatesContract(score(`End with one JSON line:\n{"scores":{"a":1},"findings":[]}\n`)), true);
	assert.equal(roleStatesContract(score("Judge everything by feel.\n")), false);
	const status = (body: string) => parseRole(`---\nname: helper\ndescription: d\n---\n${body}\n`, "x.md")!;
	assert.equal(roleStatesContract(status("Do it.\n\nSTATUS: DONE\n")), true);
	assert.equal(roleStatesContract(status("Do it well.\n")), false);
});

test("the bundled roles all state their own contract; a project override that drops it is caught (#478)", () => {
	// The bundled templates are the reference: every pinned role states its terminal line.
	// scenario-judge is the one exception the spec names: its contract is the JSON verdict
	// line, never a STATUS line (spec §7).
	const bundled = path.join(HERE, "..", "..", "agents");
	for (const r of discoverRoles(bundled)) {
		if (r.name === "scenario-judge") continue;
		assert.equal(roleStatesContract(r), true, `the bundled role ${r.name} must state its ${r.contract} contract in its own template`);
	}
	// A project override of a pinned role keeps the pinned contract — and the doctor's lint
	// reads the OVERRIDDEN prompt: an override that drops the line is the #478 dead end.
	const dir = mkdtempSync(path.join(tmpdir(), "roles-contract-"));
	writeFileSync(path.join(dir, "code-reviewer.md"), "---\nname: code-reviewer\ndescription: d\n---\nJust review it.\n");
	const over = findRole(bundled, "code-reviewer", dir)!;
	assert.equal(over.contract, "verdict", "the pin survives the override");
	assert.equal(roleStatesContract(over), false, "the override's prompt states no VERDICT line");
	rmSync(dir, { recursive: true, force: true });
});
