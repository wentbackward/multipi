import { execFileSync } from "node:child_process";
import { mkdirSync, readdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import path from "node:path";
import { parseFrontmatter } from "@earendil-works/pi-coding-agent";

/** The role's terminal-line contract (spec 2026-12-09 §1.3):
 *  - `status`  — `STATUS: DONE` | `STATUS: BLOCKED — <reason>`
 *  - `verdict` — `VERDICT: APPROVE` | `VERDICT: CHANGES [REQUIRED]` (the model decides)
 *  - `score`   — one JSON line of rubric scores (the TOOL decides — `score.ts`) */
export type RoleContract = "status" | "verdict" | "score";
export type RoleCwd = "root" | "worktree";

/** The roles that may read the scenario store. EVERY other role is guarded (spec §1.5):
 * the guard is a rule, not a list, so a project role can never be born unguarded. */
export const STORE_ROLES = ["analyst", "scenario-writer", "scenario-judge"] as const;

/** A role child that carries this name loads the store guard (the rule of spec §1.5). */
export function isGuardedRole(name: string): boolean {
	return !(STORE_ROLES as readonly string[]).includes(name);
}

/** The bundled roles keep their pinned contract and disposition: frontmatter `contract` /
 * `cwd` keys never change them (spec §1.3), even in a project-layer override file. */
const PINNED_ROLES: Readonly<Record<string, { contract: RoleContract; cwd: RoleCwd }>> = {
	implementer: { contract: "status", cwd: "worktree" },
	"code-reviewer": { contract: "verdict", cwd: "worktree" },
	verifier: { contract: "status", cwd: "root" },
	analyst: { contract: "status", cwd: "root" },
	"scenario-writer": { contract: "status", cwd: "root" },
	"scenario-judge": { contract: "status", cwd: "root" },
	"plan-reviewer": { contract: "verdict", cwd: "root" },
};

/** True for the roles the loop ships with a dedicated dispatch path (or, for the judge, none). */
export function isPinnedRole(name: string): boolean {
	return Object.hasOwn(PINNED_ROLES, name);
}

/** The contract a role NAME implies when no role definition is at hand (legacy state
 * entries): the pinned one, else the fail-closed default `status`. */
export function contractOfName(name: string): RoleContract {
	return PINNED_ROLES[name]?.contract ?? "status";
}

export interface RoleDef {
	name: string;
	description: string;
	tools?: string[];
	model?: string;
	/** Terminal-line contract; default `status` (fail closed: an unknown value is `status`). */
	contract: RoleContract;
	/** Where the child runs; default `root`. `worktree` needs a ticket. */
	cwd: RoleCwd;
	/** `image`: the role wants to see images — the dispatch selects the model (spec §1.7). */
	inputs?: "image";
	systemPrompt: string;
	filePath: string;
}

function parseToolList(value: unknown): string[] | undefined {
	const raw = Array.isArray(value) ? value : typeof value === "string" ? value.split(",") : [];
	const tools = raw
		.filter((t): t is string => typeof t === "string")
		.map((t) => t.trim())
		.filter(Boolean);
	return tools.length > 0 ? tools : undefined;
}

/** Parse one role file. Null when the frontmatter lacks `name` or `description`. */
export function parseRole(content: string, filePath: string): RoleDef | null {
	const { frontmatter, body } = parseFrontmatter<Record<string, unknown>>(content);
	if (typeof frontmatter.name !== "string" || typeof frontmatter.description !== "string") return null;
	const pinned = PINNED_ROLES[frontmatter.name];
	const contract: RoleContract = frontmatter.contract === "verdict" || frontmatter.contract === "score" ? frontmatter.contract : "status";
	const cwd: RoleCwd = frontmatter.cwd === "worktree" ? "worktree" : "root";
	return {
		name: frontmatter.name,
		description: frontmatter.description,
		tools: parseToolList(frontmatter.tools),
		model: typeof frontmatter.model === "string" ? frontmatter.model : undefined,
		contract: pinned?.contract ?? contract,
		cwd: pinned?.cwd ?? cwd,
		inputs: frontmatter.inputs === "image" ? "image" : undefined,
		systemPrompt: body,
		filePath,
	};
}

function loadFromDir(dir: string): RoleDef[] {
	let entries;
	try {
		entries = readdirSync(dir, { withFileTypes: true });
	} catch {
		return [];
	}
	const roles: RoleDef[] = [];
	for (const e of entries) {
		if (!e.name.endsWith(".md")) continue;
		const filePath = path.join(dir, e.name);
		let content: string;
		try {
			content = readFileSync(filePath, "utf8");
		} catch {
			continue;
		}
		const role = parseRole(content, filePath);
		if (role) roles.push(role);
	}
	return roles;
}

/** Where the PROJECT role layer is read from the base branch (spec §1.2). */
export interface BaseRoleSource {
	/** The MAIN repo root. */
	root: string;
	/** The base branch name (a local ref). */
	branch: string;
	/** Where the base copies are materialised (pi takes the role prompt as a FILE path). */
	cacheDir: string;
}

const git = (root: string, args: string[]): string =>
	execFileSync("git", ["-C", root, ...args], { stdio: ["ignore", "pipe", "ignore"], maxBuffer: 16 * 1024 * 1024 }).toString();

/**
 * The project's `.pi/agents/*.md` AS COMMITTED ON THE BASE BRANCH — never the working tree,
 * never a ticket worktree: a gated branch cannot redefine the role that reviews it (the
 * same rule as `checks`). Each file is materialised under `cacheDir` and that copy is the
 * role's `filePath`. Returns null when the base ref does not resolve (not a git repo, no
 * such branch): the caller then falls back to the working-tree directory.
 */
export function loadFromBase(src: BaseRoleSource): RoleDef[] | null {
	let names: string[];
	try {
		git(src.root, ["rev-parse", "--verify", "--quiet", `${src.branch}^{commit}`]);
		names = git(src.root, ["ls-tree", "--name-only", src.branch, ".pi/agents/"]).split("\n").filter((n) => n.endsWith(".md"));
	} catch {
		return null;
	}
	const roles: RoleDef[] = [];
	for (const rel of names) {
		let content: string;
		try {
			content = git(src.root, ["show", `${src.branch}:${rel}`]);
		} catch {
			continue;
		}
		const filePath = path.join(src.cacheDir, path.basename(rel));
		const role = parseRole(content, filePath);
		if (!role) continue;
		try {
			mkdirSync(src.cacheDir, { recursive: true });
			const tmp = `${filePath}.${process.pid}.tmp`;
			writeFileSync(tmp, content);
			renameSync(tmp, filePath);
		} catch {
			continue; // an unwritable cache drops the role: it cannot be handed to pi
		}
		roles.push(role);
	}
	return roles;
}

/**
 * Discover role definitions: bundled agents dir first, then the project layer, where a
 * same-named file OVERRIDES the bundled one (projects may tune role behaviour). With `base`
 * the project layer is the base branch's committed `.pi/agents` (spec §1.2); the
 * working-tree `projectDir` is used only when the base ref does not resolve.
 */
export function discoverRoles(bundledDir: string, projectDir?: string, base?: BaseRoleSource): RoleDef[] {
	const map = new Map<string, RoleDef>();
	for (const r of loadFromDir(bundledDir)) map.set(r.name, r);
	const fromBase = base ? loadFromBase(base) : null;
	const project = fromBase ?? (projectDir ? loadFromDir(projectDir) : []);
	for (const r of project) map.set(r.name, r);
	return [...map.values()];
}

export function findRole(bundledDir: string, name: string, projectDir?: string, base?: BaseRoleSource): RoleDef | undefined {
	return discoverRoles(bundledDir, projectDir, base).find((r) => r.name === name);
}

/**
 * True when the role's OWN template states its terminal-line contract (ticket #478): a
 * `verdict` role's prompt mentions `VERDICT:`, a `score` role's mentions the score JSON
 * (`"scores"`), a `status` role's mentions `STATUS:`. This is the lint behind the doctor's
 * setup check and the dispatch receipt note — the dead end it catches: a project stage role
 * that declares `contract: verdict` but whose template never shows the model the line the
 * stage state machine parses (its reports then satisfy nothing, ever). A mention anywhere in
 * the prompt counts (a lint, not a verdict parser: quotes in prose never decide a verdict).
 */
export function roleStatesContract(role: Pick<RoleDef, "contract" | "systemPrompt">): boolean {
	switch (role.contract) {
		case "verdict":
			return /VERDICT:/.test(role.systemPrompt);
		case "score":
			return /"scores"/.test(role.systemPrompt);
		default:
			return /STATUS:/.test(role.systemPrompt);
	}
}
