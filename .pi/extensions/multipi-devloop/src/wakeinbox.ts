/**
 * The wake inbox (ticket #163): the delivery channel between the watchdog daemon and a
 * live orchestrator session. The daemon WRITES wake intents to `<state>/wake-inbox/`;
 * any live orchestrator session's extension CONSUMES them on its liveness ticker with
 * `pi.sendUserMessage` and atomically moves each delivered intent to `consumed/`.
 * Consumed = delivered — the structural ACK the TTY paste never had (a write to a pts
 * slave was output-direction: every pasted wake was a false-positive delivery).
 *
 * Protocol (owned here, mirrored in scripts/lib/liveness.sh — both sides pinned):
 *  - one intent per file: `<seq>-<kind>.json` = {seq, kind, message, createdAt, daemonStamp}
 *  - writers rename atomically (tmp + rename): a reader only ever sees a COMPLETE file;
 *    a corrupt file in the inbox is external garbage and is DISCARDED on scan (bounded).
 *  - delivery is send-then-consume, oldest first; a rejection leaves the intent pending
 *    (inherent retry on the next tick) and later intents are never overtaken.
 *  - TTL expiry (`sweepWakeExpired`) bounds accumulation — the daemon owns the sweep.
 *
 * Dependency rule (AGENTS.md): pure-node — no pi imports. index.ts injects the send
 * function (`pi.sendUserMessage`); this module never sees the pi API.
 */
import { mkdirSync, readdirSync, readFileSync, renameSync, statSync, unlinkSync } from "node:fs";
import path from "node:path";

export const WAKE_INBOX_FILE = "wake-inbox";
export const CONSUMED_SUBDIR = "consumed";

/** One wake intent as it sits on disk (the daemon's write shape; daemonStamp identifies its code version). */
export interface WakeIntent {
	/** Unique per writer: the file's `<seq>` prefix. */
	seq: string;
	/** tool | wedge | stall | report | blocked | interrupt. */
	kind: string;
	message: string;
	createAt: number;
	daemonStamp?: string;
}

/** A scanned intent: the on-disk document plus the filename it was read from. */
export interface PendingIntent extends WakeIntent {
	fileName: string;
}

export function wakeInboxDir(stateDir: string): string {
	return path.join(stateDir, WAKE_INBOX_FILE);
}

export function consumedDir(stateDir: string): string {
	return path.join(wakeInboxDir(stateDir), CONSUMED_SUBDIR);
}

/**
 * Scan the pending dir: valid intents sorted oldest-first (arrival order — a reordered
 * inbox could deliver a wedge wake after its report), corrupt files DISCARDED (writers
 * rename atomically, so a corrupt file is external garbage that would otherwise
 * accumulate forever and retry endlessly). A missing dir is the common no-op.
 */
export function scanWakeInbox(stateDir: string): PendingIntent[] {
	const dir = wakeInboxDir(stateDir);
	let entries: string[];
	try {
		entries = readdirSync(dir);
	} catch {
		return []; // no inbox yet: most ticks have nothing pending
	}
	const out: PendingIntent[] = [];
	for (const name of entries) {
		if (!name.endsWith(".json")) continue;
		const full = path.join(dir, name);
		try {
			if (!statSync(full).isFile()) continue;
			const doc = JSON.parse(readFileSync(full, "utf8")) as Partial<WakeIntent>;
			if (
				typeof doc !== "object" || doc === null ||
				typeof doc.seq !== "string" || doc.seq === "" ||
				typeof doc.kind !== "string" || doc.kind === "" ||
				typeof doc.message !== "string" ||
				typeof doc.createAt !== "number" || !Number.isFinite(doc.createAt)
			) {
				throw new Error("malformed intent");
			}
			out.push({
				fileName: name,
				seq: doc.seq,
				kind: doc.kind,
				message: doc.message,
				createAt: doc.createAt,
				...(typeof doc.daemonStamp === "string" ? { daemonStamp: doc.daemonStamp } : {}),
			});
		} catch {
			try {
				unlinkSync(full);
			} catch {
				/* best-effort GC: a file we cannot even delete is the filesystem's business */
			}
		}
	}
	out.sort((a, b) => a.createAt - b.createAt || (a.fileName < b.fileName ? -1 : a.fileName > b.fileName ? 1 : 0));
	return out;
}

/**
 * Consume one delivered intent: an atomic rename into `consumed/` — consumed = delivered,
 * and the delivered artifact stays inspectable (the escalation half of #162 reads it).
 */
export function markWakeConsumed(stateDir: string, fileName: string): void {
	mkdirSync(consumedDir(stateDir), { recursive: true });
	renameSync(path.join(wakeInboxDir(stateDir), fileName), path.join(consumedDir(stateDir), fileName));
}

export interface DrainResult {
	/** Filenames delivered and moved to consumed/, in delivery order. */
	consumed: string[];
	/** The intent whose send was rejected (still pending), or null when all drained. */
	failed: PendingIntent | null;
}

export interface DrainOptions {
	/** Called exactly once per intent per failed attempt until the failure clears (no log spam). */
	logFailure?: (intent: PendingIntent, err: unknown) => void;
}

/**
 * Drain the inbox: send each pending intent oldest-first, then consume. Order is
 * preserved — on a rejection (pi refusing the message) the drain STOPS at that intent
 * (later wakes are not overtaken by a failed one) and leaves it pending: the next tick
 * retries inherently. The rejection is logged once per intent until the state changes
 * (the caller's `logged` set), never per tick.
 */
export async function drainWakeInbox(
	stateDir: string,
	send: (message: string) => Promise<void> | void,
	opts: DrainOptions & { logged?: Set<string> } = {},
): Promise<DrainResult> {
	const consumed: string[] = [];
	for (const it of scanWakeInbox(stateDir)) {
		try {
			await send(it.message);
			markWakeConsumed(stateDir, it.fileName);
			consumed.push(it.fileName);
			opts.logged?.delete(it.seq);
		} catch (err) {
			if (opts.logFailure && !opts.logged?.has(it.seq)) {
				opts.logged?.add(it.seq);
				opts.logFailure(it, err);
			}
			return { consumed, failed: it };
		}
	}
	return { consumed, failed: null };
}

/**
 * Remove the intents older than the TTL (createdAt strictly older than now - ttl) and
 * return them — the accumulation bound: an intent no session ever consumes must not
 * live forever. The daemon owns the sweep (one owner, no consumer-side race).
 */
export function sweepWakeExpired(stateDir: string, nowMs: number, ttlMs: number): PendingIntent[] {
	const expired: PendingIntent[] = [];
	for (const it of scanWakeInbox(stateDir)) {
		if (nowMs - it.createAt > ttlMs) {
			expired.push(it);
			try {
				unlinkSync(path.join(wakeInboxDir(stateDir), it.fileName));
			} catch {
				/* already gone */
			}
		}
	}
	return expired;
}