/**
 * Orchestrator liveness (spec 2026-11-15 §1/§2). The pure-node half of the liveness surface:
 * the JSON sidecar at <state dir>/orchestrator-state.json, the status render decisions behind
 * scripts/multipi-status.sh, and the withTimeout bound behind every devloop_* tool call.
 *
 * Dependency rule (AGENTS.md): pure-node — NO pi imports. Only index.ts talks to pi events;
 * the operators' bash scripts talk to the sidecar via scripts/lib/liveness.sh. Both sides are
 * pinned by tests to the same rc table and sidecar shape, so neither can drift silently.
 */
import { mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import path from "node:path";

export const LIVENESS_FILE = "orchestrator-state.json";

/** In-flight tool call (spec §1): `seq` increments on every start — the watchdog's per-tool dedupe key. */
export interface LivenessTool {
	name: string;
	startedAt: number;
	seq: number;
}
export type LivenessPhase = "active" | "idle" | "ended";

/**
 * The session's notes and reports folders (spec 2026-12-10-state-dir-variables §3): resolved
 * ONCE at session start and recorded here; every reader and writer uses the record.
 */
export interface SessionPathsRecord {
	/** Absolute notes folder of the session. */
	notes: string;
	/** Absolute reports folder of the session. */
	reports: string;
	/** The variable values the two folders used ({} when they hold no placeholder). */
	vars: Record<string, string>;
	/** Set by the tick while a recorded value differs from the current project value. */
	changed?: { name: string; was: string; now: string };
}

/** The sidecar document (spec §1 shape; schema 1). */
export interface LivenessState {
	schema: 1;
	sessionId: string;
	pid: number;
	state: LivenessPhase;
	tool: LivenessTool | null;
	lastEventAt: number;
	lastTickAt: number;
	/** Last tool.seq for which the watchdog already sent a wake (−1 = none / wedge wake). */
	lastWakeSeq: number;
	/** The session folders; absent when the session could not resolve them (it did not start). */
	paths?: SessionPathsRecord;
}

export function sidecarPath(stateDir: string): string {
	return path.join(stateDir, LIVENESS_FILE);
}

/** Missing or corrupt sidecar reads as null (fail soft — a reader never throws on liveness). */
export function loadState(stateDir: string): LivenessState | null {
	try {
		const s = JSON.parse(readFileSync(sidecarPath(stateDir), "utf8")) as LivenessState;
		return typeof s === "object" && s !== null ? s : null;
	} catch {
		return null;
	}
}

/** Atomic publish: unique-per-process tmp file + rename — a reader only ever sees a complete document. */
export function writeState(stateDir: string, state: LivenessState): void {
	mkdirSync(stateDir, { recursive: true });
	const final = sidecarPath(stateDir);
	const tmp = `${final}.tmp.${process.pid}.${Date.now()}.${Math.random().toString(36).slice(2, 8)}`;
	writeFileSync(tmp, JSON.stringify(state, null, 2));
	renameSync(tmp, final);
}

/**
 * Watermark-safe publisher (review round-1 item 4): publishes `state` while ADOPTING a HIGHER
 * externally-raised lastWakeSeq — the watchdog bumps the same sidecar between our writes, and
 * a naive read-merge-write can lose that bump (two writers, one document). Bounded CAS loop:
 * snapshot the file, merge the watermark, re-read, and rename ONLY if the file is byte-
 * identical to the snapshot; ≤ 3 attempts total. Returns false — and writes NOTHING — on
 * exhaustion: the give-up is bounded by design (a lost bump costs at most one duplicate wake,
 * and the watchdog's 3600 s wall axis caps the damage). The shell twin (lv_bump_wake_seq,
 * scripts/lib/liveness.sh) closes the same window the same way.
 */
export function publishState(stateDir: string, state: LivenessState): boolean {
	mkdirSync(stateDir, { recursive: true });
	const final = sidecarPath(stateDir);
	for (let attempt = 0; attempt < 3; attempt++) {
		let snapshot: string | null = null;
		let baseSeq = -1;
		try {
			snapshot = readFileSync(final, "utf8");
			const doc = JSON.parse(snapshot) as LivenessState;
			if (typeof doc?.lastWakeSeq === "number") baseSeq = doc.lastWakeSeq;
		} catch { /* missing or corrupt sidecar: publish a fresh doc over it */ }
		const merged: LivenessState = { ...state, lastWakeSeq: Math.max(state.lastWakeSeq, baseSeq) };
		const tmp = `${final}.tmp.${process.pid}.${Date.now()}.${Math.random().toString(36).slice(2, 8)}`;
		writeFileSync(tmp, JSON.stringify(merged, null, 2));
		let current: string | null = null;
		try { current = readFileSync(final, "utf8"); } catch { /* still missing */ }
		if (current === snapshot) {
			renameSync(tmp, final);
			return true;
		}
		// Stale: a concurrent writer published between the snapshot and the re-read — retry
		// against the fresh base instead of overwriting its watermark.
		try { unlinkSync(tmp); } catch { /* best-effort sweep of the abandoned tmp */ }
	}
	return false;
}

/** The heartbeat: the newer of high-frequency event activity and the 15 s tick. */
export function heartbeatOf(state: LivenessState): number {
	return Math.max(state.lastEventAt, state.lastTickAt);
}

// ---------------------------------------------------------------------------
// Sessions registry (ticket #153): which ORCHESTRATOR sessions are live in this repo.
// Keyed by pi session id. The extension's liveness seat maintains it (session_start
// adds the entry, session_shutdown removes it) and the watchdog reads it to target its
// wakes at the CURRENT session — not the daemon's launcher, whose mounted terminal once
// swallowed every report wake invisibly (the #153 incident).
// ---------------------------------------------------------------------------

export const SESSIONS_FILE = "orchestrator-sessions.json";

export interface SessionEntry {
	pid: number;
	startedAt: number;
}

export function sessionsPath(stateDir: string): string {
	return path.join(stateDir, SESSIONS_FILE);
}

/** Missing or corrupt registry reads as null (fail soft, like loadState: the watchdog
 * degrades to the sidecar's pid when no usable registry is available). */
export function loadSessions(stateDir: string): Record<string, SessionEntry> | null {
	try {
		const doc = JSON.parse(readFileSync(sessionsPath(stateDir), "utf8")) as { schema?: unknown; sessions?: unknown };
		if (typeof doc !== "object" || doc === null || doc.schema !== 1 || typeof doc.sessions !== "object" || doc.sessions === null) return null;
		return doc.sessions as Record<string, SessionEntry>;
	} catch {
		return null;
	}
}

/**
 * Merge-safe sessions-registry publisher (ticket #153). Several orchestrator extensions
 * can be CO-RESIDENT in one repo (an abandoned launcher + the working session), so this is
 * a read–merge–write against the CURRENT file inside a bounded CAS loop (≤ 3), the
 * publishState pattern: snapshot the bytes, apply our mutation (add/replace the entry, or
 * remove it when entry is null) onto the file's OWN map, re-snapshot, and rename ONLY if
 * the file is unchanged. Returns false and writes NOTHING on exhaustion — the give-up is
 * bounded: the next session_start re-asserts the entry, and a stale registry only degrades
 * targeting to the sidecar fallback, never to a wrong session's terminal.
 */
export function publishSessions(stateDir: string, sessionId: string, entry: SessionEntry | null): boolean {
	mkdirSync(stateDir, { recursive: true });
	const final = sessionsPath(stateDir);
	for (let attempt = 0; attempt < 3; attempt++) {
		let snapshot: string | null = null;
		let sessions: Record<string, SessionEntry> = {};
		try {
			snapshot = readFileSync(final, "utf8");
			const doc = JSON.parse(snapshot) as { schema?: unknown; sessions?: unknown };
			if (doc && typeof doc === "object" && doc.schema === 1 && doc.sessions && typeof doc.sessions === "object") {
				sessions = { ...(doc.sessions as Record<string, SessionEntry>) };
			}
		} catch { /* missing or corrupt registry: publish a fresh doc over it */ }
		if (entry === null) delete sessions[sessionId];
		else sessions[sessionId] = entry;
		const tmp = `${final}.tmp.${process.pid}.${Date.now()}.${Math.random().toString(36).slice(2, 8)}`;
		writeFileSync(tmp, JSON.stringify({ schema: 1, sessions }, null, 2));
		let current: string | null = null;
		try { current = readFileSync(final, "utf8"); } catch { /* still missing */ }
		if (current === snapshot) {
			renameSync(tmp, final);
			return true;
		}
		// Stale: a co-resident session's publish landed between the snapshot and the re-read
		// — retry against the fresh base instead of dropping its entry.
		try { unlinkSync(tmp); } catch { /* best-effort sweep of the abandoned tmp */ }
	}
	return false;
}

// ---------------------------------------------------------------------------
// Status render (the PINNED rc table of spec §1a — mirrored in scripts/multipi-status.sh)
// ---------------------------------------------------------------------------

export interface StatusVerdict {
	/** 0 live · 1 alive-idle · 2 STALE/suspected WEDGE · 3 dead (rc 4 is decided by the reader). */
	rc: 0 | 1 | 2 | 3;
	line: string;
}

/** Optional /proc/meminfo figures for the line (addendum 2026-11-15 21:20): omitted ⇒ no figures. */
export interface MemFigures {
	ramKib: number;
	swapFreeKib: number;
}

/** Human-readable kibibytes for the meminfo figures: GiB with one decimal, else integral MiB. */
export function humanMem(kib: number): string {
	return kib >= 1_048_576 ? `${(kib / 1_048_576).toFixed(1)}G` : `${Math.round(kib / 1024)}M`;
}

/**
 * Decide the operator's one-line status + rc. `processAlive` is the script's liveness probe:
 * the sidecar's pid running, or (no sidecar) a pi-like process resident in the repo. Judgement
 * order (a dead process is dead no matter what the document claims):
 *   ended ⇒ 3 · process gone ⇒ 3 · heartbeat strictly older than the bound ⇒ 2 · tool ⇒ 0 · else 1.
 * No sidecar: 3 when nothing matches, 1 (ALIVE, no liveness claim) when a process runs.
 * `mem` rides on EVERY line as ` ram=<..> swapfree=<..>` — a vanishing session is usually an
 * OOM story (the confirmed root cause, addendum 2026-11-15 21:20), and the vanished-pid dead
 * text names the oom-kill journal check. The bash twin (scripts/lib/liveness.sh) renders the
 * same line skeleton and the same rc table (it appends the resolved ` tty=` when the pid is
 * alive — a kernel fact a pure render cannot know); both are pinned by tests.
 */
export function renderStatus(opts: { state: LivenessState | null; now: number; staleMs: number; processAlive: boolean; mem?: MemFigures }): StatusVerdict {
	const { state, now, staleMs } = opts;
	const age = (ms: number): string => humanDur(Math.max(0, ms));
	const mem = opts.mem ? ` ram=${humanMem(opts.mem.ramKib)} swapfree=${humanMem(opts.mem.swapFreeKib)}` : "";
	if (state === null) {
		return opts.processAlive
			? { rc: 1, line: `ALIVE (no liveness sidecar; a matching process is running)${mem}` }
			: { rc: 3, line: `DEAD (no sidecar, no matching process)${mem}` };
	}
	if (state.state === "ended") return { rc: 3, line: `ENDED pid=${state.pid} (session ended)${mem}` };
	if (!opts.processAlive) {
		return { rc: 3, line: `DEAD pid=${state.pid} not running (state was ${state.state}) — likely OOM-killed; check: journalctl --since <start> | grep oom-kill${mem}` };
	}
	const hb = heartbeatOf(state);
	if (now - hb > staleMs) {
		const tool = state.tool ? ` tool=${state.tool.name} (${age(now - state.tool.startedAt)})` : "";
		return { rc: 2, line: `STALE (suspected WEDGE) pid=${state.pid} heartbeat ${age(now - hb)} ago${tool}${mem}` };
	}
	if (state.tool) {
		return { rc: 0, line: `LIVE pid=${state.pid} tool=${state.tool.name} (${age(now - state.tool.startedAt)}) heartbeat ${age(now - hb)} ago${mem}` };
	}
	return { rc: 1, line: `IDLE pid=${state.pid} heartbeat ${age(now - hb)} ago (no tool in flight)${mem}` };
}

function humanDur(ms: number): string {
	const s = Math.floor(ms / 1000);
	if (s < 60) return `${s}s`;
	const m = Math.floor(s / 60);
	if (m < 60) return `${m}m`;
	const h = Math.floor(m / 60);
	return h < 48 ? `${h}h${m % 60}m` : `${Math.floor(h / 24)}d`;
}

// ---------------------------------------------------------------------------
// Bounded tool calls (spec §2) — the unwedge
// ---------------------------------------------------------------------------

export interface OkOutcome<T> { status: "ok"; value: T; }
export interface TimedOutOutcome { status: "timeout"; ms: number; }
export type TimeoutResult<T> = OkOutcome<T> | TimedOutOutcome;

/**
 * Race impl against a bound. On expiry RESOLVES (never rejects, never hangs) with
 * `{status:"timeout"}`; the underlying promise is deliberately ABANDONED — its side effects
 * (a spawned child, a pushed branch) continue, which is exactly what the timeout text tells
 * the operator to reconcile. `ms === null` = disabled: always await the impl. An impl that
 * REJECTS still propagates — the bound governs expiry only, not failures.
 */
export async function withTimeout<T>(impl: () => Promise<T>, ms: number | null): Promise<TimeoutResult<T>> {
	if (ms === null) return { status: "ok", value: await impl() };
	let timer: ReturnType<typeof setTimeout> | undefined;
	const guard = new Promise<TimeoutResult<T>>((resolve) => {
		timer = setTimeout(() => resolve({ status: "timeout", ms }), ms);
		timer.unref?.(); // the bound must not hold the event loop open on its own
	});
	try {
		return await Promise.race([
			impl().then((value) => ({ status: "ok" as const, value }) as TimeoutResult<T>),
			guard,
		]);
	} finally {
		clearTimeout(timer);
	}
}

/** Documented seam `MULTIPI_TOOL_TIMEOUT_MS` (integer ms; 0 = disabled).
 * Malformed or negative values fall back to the config minutes — never a bogus bound. */
export function resolveToolTimeoutMs(configMinutes: number, env: NodeJS.ProcessEnv = process.env): number | null {
	const raw = env.MULTIPI_TOOL_TIMEOUT_MS;
	if (raw !== undefined && raw !== "") {
		const n = Number(raw);
		if (Number.isInteger(n) && n >= 0) return n === 0 ? null : n;
	}
	return Math.round(configMinutes * 60000);
}

/** The exact reconciliation text a timed-out devloop_* tool resolves with (spec §2). Minute-scale
 * bounds render `<N>m` (the spec's pin); sub-minute seam bounds render `<N>s` so the line never
 * claims "0m". */
export function timeoutText(name: string, ms: number): string {
	const dur = ms < 60_000 ? `${Math.max(1, Math.round(ms / 1000))}s` : `${Math.round(ms / 60_000)}m`;
	return `${name} timed out after ${dur} — external state (branch, worktree, child) is UNTOUCHED; check scripts/multipi-status.sh and devloop_status, then retry or devloop_cancel <ticket>.`;
}
