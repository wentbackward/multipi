/**
 * Variables in config path values (spec 2026-12-09-config-variables). A placeholder is
 * `{{name}}`; a value is ONE path segment. Values are resolved once at plan time, stamped on
 * every ticket of the plan, and read back from the stamp at use time. Pure node.
 */
import { readFileSync, realpathSync } from "node:fs";
import path from "node:path";

/** A project variable as configured: a fixed text, or the first line of a repo file. */
export type VarDef = string | { file: string };

export type VarValues = Record<string, string>;

/** The built-in variable: the spec file's name (§2.2). A project variable may not take it. */
export const SPEC_VAR = "spec";

const NAME = /^[a-z][a-z0-9_]*$/;
const VALUE = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const PLACEHOLDER = /\{\{([a-z][a-z0-9_]*)\}\}/g;

export const isVarName = (s: string): boolean => NAME.test(s);
/** The value grammar (§2.3): one path segment — no `/`, no space, no shell character. */
export const isVarValue = (s: string): boolean => VALUE.test(s);

/** `{{spec}}` for a spec path: the base name up to its first dot, lower case; undefined when
 * the result is not a valid value. */
export function specVar(specPath: string | undefined): string | undefined {
	if (!specPath) return undefined;
	const v = path.basename(specPath).split(".")[0].toLowerCase();
	return isVarValue(v) ? v : undefined;
}

/**
 * Parse the `vars` config block. An entry with an invalid or reserved name, or with a value
 * that is neither a string nor `{file: string}`, is dropped with a warning.
 */
export function parseVarsBlock(raw: unknown, warn: (m: string) => void = () => {}): Record<string, VarDef> {
	const out: Record<string, VarDef> = {};
	if (typeof raw !== "object" || raw === null || Array.isArray(raw)) return out;
	for (const [name, v] of Object.entries(raw as Record<string, unknown>)) {
		if (!isVarName(name)) warn(`vars: the name ${JSON.stringify(name)} is invalid ([a-z][a-z0-9_]*) — dropped`);
		else if (name === SPEC_VAR) warn(`vars.${name}: the name is reserved for the built-in variable — dropped`);
		else if (typeof v === "string") out[name] = v;
		else if (typeof v === "object" && v !== null && typeof (v as { file?: unknown }).file === "string") out[name] = { file: (v as { file: string }).file };
		else warn(`vars.${name}: neither a string nor {"file": "<repo path>"} — dropped`);
	}
	return out;
}

/** Why a `{file}` variable cannot be read, or null when it can (the doctor's question too). */
export function varFileProblem(root: string, file: string): string | null {
	const abs = path.resolve(root, file);
	try {
		const real = realpathSync(abs);
		const realRoot = realpathSync(root);
		if (real !== realRoot && !real.startsWith(realRoot + path.sep)) return "the file is outside the repository";
		readFileSync(real);
		return null;
	} catch {
		return path.relative(root, abs).startsWith("..") ? "the file is outside the repository" : "the file is missing or unreadable";
	}
}

/**
 * Resolve every variable NOW (§2): the project variables from the config, plus `spec` when
 * given. A value that fails the grammar, and a file that is missing or outside the repo,
 * leave the variable UNSET with a warning that names the variable and never the value.
 */
export function resolveVars(cfg: { root: string; vars: Record<string, VarDef> }, o: { spec?: string } = {}): { values: VarValues; warnings: string[] } {
	const values: VarValues = {};
	const warnings: string[] = [];
	for (const [name, def] of Object.entries(cfg.vars)) {
		let v: string;
		if (typeof def === "string") v = def;
		else {
			const problem = varFileProblem(cfg.root, def.file);
			if (problem) {
				warnings.push(`variable ${name} is unset: ${problem}`);
				continue;
			}
			v = readFileSync(path.resolve(cfg.root, def.file), "utf8").split("\n")[0].trim();
		}
		if (isVarValue(v)) values[name] = v;
		else warnings.push(`variable ${name} is unset: its value is not one path segment ([A-Za-z0-9][A-Za-z0-9._-]*)`);
	}
	if (o.spec !== undefined) {
		if (isVarValue(o.spec)) values[SPEC_VAR] = o.spec;
		else warnings.push(`variable ${SPEC_VAR} is unset: its value is not one path segment`);
	}
	return { values, warnings };
}

/** The variable names a text holds as placeholders, in order, without repeats. */
export function placeholders(text: string): string[] {
	return [...new Set([...text.matchAll(PLACEHOLDER)].map((m) => m[1]))];
}

/** Fill `{{name}}`; `missing` lists the placeholders with no value (they stay in the text). */
export function expand(text: string, values: VarValues): { text: string; missing: string[] } {
	const missing: string[] = [];
	const out = text.replace(PLACEHOLDER, (whole, name: string) => {
		if (Object.hasOwn(values, name)) return values[name];
		if (!missing.includes(name)) missing.push(name);
		return whole;
	});
	return { text: out, missing };
}

/** `expand` over a list. */
export function expandAll(texts: readonly string[], values: VarValues): { texts: string[]; missing: string[] } {
	const missing: string[] = [];
	const out = texts.map((t) => {
		const e = expand(t, values);
		for (const m of e.missing) if (!missing.includes(m)) missing.push(m);
		return e.text;
	});
	return { texts: out, missing };
}

/** `name=value` pairs, names in alphabetical order, single spaces ("" for no value). */
export function formatPairs(values: VarValues): string {
	return Object.keys(values).sort().map((k) => `${k}=${values[k]}`).join(" ");
}

/** The stamp line every ticket of a plan carries (§4.2); null when there is no value. */
export function formatStamp(values: VarValues): string | null {
	const pairs = formatPairs(values);
	return pairs ? `<!-- multipi:vars ${pairs} -->` : null;
}

/**
 * The values stamped on a ticket body; null when the body has no stamp. A pair with an
 * invalid name or value is unset (the §2.3 grammar). The first stamp wins.
 */
export function parseStamp(body: string): VarValues | null {
	const m = /<!--\s*multipi:vars((?:\s+\S+)*?)\s*-->/.exec(body);
	if (!m) return null;
	const values: VarValues = {};
	for (const pair of m[1].trim().split(/\s+/).filter(Boolean)) {
		const eq = pair.indexOf("=");
		const name = eq > 0 ? pair.slice(0, eq) : "";
		const value = eq > 0 ? pair.slice(eq + 1) : "";
		if (isVarName(name) && isVarValue(value)) values[name] = value;
	}
	return values;
}

/** The `MULTIPI_VAR_<NAME>` exports of a stage's `prepare` command (§3). */
export function varEnv(values: VarValues): Record<string, string> {
	return Object.fromEntries(Object.entries(values).map(([k, v]) => [`MULTIPI_VAR_${k.toUpperCase()}`, v]));
}
