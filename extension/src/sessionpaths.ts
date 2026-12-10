/**
 * The notes and reports folders of ONE orchestrator session (spec
 * 2026-12-10-state-dir-variables). `notes_dir` and `reports_dir` expand project variables;
 * the value is resolved once at session start, recorded in the liveness sidecar
 * (`paths`), and read back from the record by every reader and writer. With no live
 * session the same resolver runs on the current project values. Pure node.
 */
import path from "node:path";
import { resolvePaths, type DevloopConfig } from "./config.ts";
import { loadState, type SessionPathsRecord } from "./liveness.ts";
import { expand, placeholders, resolveVars, SPEC_VAR, type VarValues } from "./vars.ts";

export type { SessionPathsRecord };

type Cfg = Pick<DevloopConfig, "root" | "vars" | "notesDir" | "reportsDir">;

/** The two keys, as the config names them. */
const KEYS = [
	{ key: "notes_dir", of: (c: Cfg) => c.notesDir ?? "" },
	{ key: "reports_dir", of: (c: Cfg) => c.reportsDir ?? "" },
] as const;

/** The variable names `notes_dir` and `reports_dir` hold, without repeats. */
export function sessionVarNames(cfg: Cfg): string[] {
	return [...new Set(KEYS.flatMap((k) => placeholders(k.of(cfg))))];
}

/**
 * The config faults of the two keys that need no value to see (the doctor's question too):
 * `{{spec}}` (not fixed for a session) and a placeholder that names no variable of `vars`.
 */
export function sessionDirProblems(cfg: Cfg): string[] {
	const out: string[] = [];
	for (const k of KEYS) {
		for (const name of placeholders(k.of(cfg))) {
			if (name === SPEC_VAR) out.push(`${k.key}: {{${SPEC_VAR}}} is not available in this key (one session plans and builds several specs)`);
			else if (!Object.hasOwn(cfg.vars, name)) out.push(`${k.key}: {{${name}}} names no variable of the \`vars\` block`);
		}
	}
	return out;
}

/**
 * Resolve the two folders NOW from the current project values. Fail closed: a `{{spec}}`,
 * an unknown variable or a variable with no value gives `errors` (each names the key and
 * the variable) and no paths — never an empty segment, never the literal text.
 */
export function resolveSessionPaths(cfg: DevloopConfig, env: NodeJS.ProcessEnv = process.env): { paths?: SessionPathsRecord; errors: string[] } {
	const errors = sessionDirProblems(cfg);
	const names = sessionVarNames(cfg);
	const resolved = names.length > 0 ? resolveVars(cfg) : { values: {} as VarValues, warnings: [] };
	for (const k of KEYS) {
		for (const name of placeholders(k.of(cfg))) {
			if (name === SPEC_VAR || !Object.hasOwn(cfg.vars, name) || Object.hasOwn(resolved.values, name)) continue;
			const why = resolved.warnings.find((w) => w.startsWith(`variable ${name} is unset: `))?.slice(`variable ${name} is unset: `.length);
			errors.push(`${k.key}: the variable {{${name}}} has no value${why ? ` (${why})` : ""}`);
		}
	}
	if (errors.length > 0) return { errors };
	const templates = resolvePaths(cfg, env);
	return {
		paths: {
			notes: path.resolve(expand(templates.notesDir, resolved.values).text),
			reports: path.resolve(expand(templates.reportsDir, resolved.values).text),
			vars: Object.fromEntries(names.map((n) => [n, resolved.values[n]])),
		},
		errors: [],
	};
}

function pidAlive(pid: unknown): boolean {
	if (typeof pid !== "number" || !Number.isInteger(pid) || pid <= 0) return false;
	try {
		process.kill(pid, 0);
		return true;
	} catch (e) {
		return (e as NodeJS.ErrnoException).code === "EPERM";
	}
}

/**
 * The record of the LIVE session, or null: the sidecar holds a well-formed `paths` object,
 * its state is not "ended" and its pid is alive. The record of a dead session is not used
 * (a new session, or a script with no session, resolves from the current values).
 */
export function recordedSessionPaths(stateDir: string): SessionPathsRecord | null {
	const s = loadState(stateDir);
	const p = s?.paths as Partial<SessionPathsRecord> | undefined;
	if (!s || s.state === "ended" || !pidAlive(s.pid)) return null;
	if (typeof p !== "object" || p === null || typeof p.notes !== "string" || typeof p.reports !== "string" || !path.isAbsolute(p.notes) || !path.isAbsolute(p.reports)) return null;
	const vars = typeof p.vars === "object" && p.vars !== null ? Object.fromEntries(Object.entries(p.vars).filter(([, v]) => typeof v === "string")) : {};
	return { notes: p.notes, reports: p.reports, vars, ...(p.changed ? { changed: p.changed } : {}) };
}

/** The ONE resolver (spec §4): the live session's record, else the current values. Throws
 * with the fail-closed error when there is no record and the keys do not resolve. */
export function sessionPaths(cfg: DevloopConfig, stateDir: string, env: NodeJS.ProcessEnv = process.env): { paths: SessionPathsRecord; recorded: boolean } {
	const rec = recordedSessionPaths(stateDir);
	if (rec) return { paths: rec, recorded: true };
	const r = resolveSessionPaths(cfg, env);
	if (!r.paths) throw new Error(`the session cannot start — ${r.errors.join("; ")}`);
	return { paths: r.paths, recorded: false };
}

export interface VarChange {
	name: string;
	was: string;
	now: string;
}

/** The first recorded value that differs from the CURRENT project value (spec §3.3), or null. */
export function changedVar(rec: Pick<SessionPathsRecord, "vars">, cfg: Pick<DevloopConfig, "root" | "vars">): VarChange | null {
	const names = Object.keys(rec.vars).sort();
	if (names.length === 0) return null;
	const now = resolveVars(cfg).values;
	for (const name of names) {
		const cur = Object.hasOwn(now, name) ? now[name] : "(unset)";
		if (cur !== rec.vars[name]) return { name, was: rec.vars[name], now: cur };
	}
	return null;
}

/** The one line `devloop_status`, the dispatch refusal and the watcher report (spec §3.3). */
export function changedLine(c: VarChange): string {
	return `variable \`${c.name}\` changed during the session (was \`${c.was}\`, now \`${c.now}\`): end the session and start a new one`;
}

/**
 * A ticket from another scope (spec §3.4): its stamp gives a value for a variable the two
 * folders name, and that value is not the session value. A ticket with no stamp (null) is
 * never refused.
 */
export function scopeMismatch(rec: Pick<SessionPathsRecord, "vars">, stamp: VarValues | null): { name: string; ticket: string; session: string } | null {
	if (!stamp) return null;
	for (const name of Object.keys(rec.vars).sort()) {
		if (Object.hasOwn(stamp, name) && stamp[name] !== rec.vars[name]) return { name, ticket: stamp[name], session: rec.vars[name] };
	}
	return null;
}
