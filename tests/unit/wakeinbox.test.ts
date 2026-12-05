import assert from "node:assert/strict";
import test from "node:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import {
	consumedDir,
	drainWakeInbox,
	markWakeConsumed,
	scanWakeInbox,
	sweepWakeExpired,
	wakeInboxDir,
	type PendingIntent,
} from "../../extension/src/wakeinbox.ts";

/**
 * Wake-inbox pins (ticket #163): the daemon WRITES wake intents to <state>/wake-inbox and
 * the extension CONSUMES them with pi.sendUserMessage — consumed = delivered, structurally.
 * Each test names the regression it prevents on the delivery channel that replaced the
 * TTY paste (whose writes were output-direction: every pasted wake was a false delivery).
 */

function withDir(fn: (dir: string) => void): void {
	const dir = mkdtempSync(path.join(tmpdir(), "multipi-wakeinbox-"));
	try {
		fn(dir);
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
}

const intent = (seq: string, kind: string, message: string, createdAt: number, daemonStamp = "abc123"): PendingIntent => ({
	fileName: `${seq}-${kind}.json`,
	seq,
	kind,
	message,
	createAt: createdAt,
	daemonStamp,
});

function writeIntentFile(dir: string, it: PendingIntent): void {
	mkdirSync(wakeInboxDir(dir), { recursive: true });
	const { fileName, ...doc } = it;
	writeFileSync(path.join(wakeInboxDir(dir), fileName), JSON.stringify(doc));
}

// --- scan: the inbox reads as intents, oldest first; junk cannot poison the read -----

test("scanWakeInbox returns pending intents sorted oldest-first (drain order is arrival order)", () => {
	withDir((dir) => {
		writeIntentFile(dir, intent("30.report", "report", "third", 30));
		writeIntentFile(dir, intent("10.wedge", "wedge", "first", 10));
		writeIntentFile(dir, intent("20.tool", "tool", "second", 20));
		const got = scanWakeInbox(dir);
		assert.deepEqual(
			got.map((i) => i.message),
			["first", "second", "third"],
			"the wake order must be arrival order — a reordered inbox delivers a wedge wake after its report",
		);
		assert.equal(got[0]!.kind, "wedge");
		assert.equal(got[0]!.fileName, "10.wedge-wedge.json");
		assert.equal(got[0]!.daemonStamp, "abc123");
	});
});

test("scanWakeInbox on an empty or missing inbox yields nothing (the common tick is a no-op)", () => {
	withDir((dir) => {
		assert.deepEqual(scanWakeInbox(dir), [], "a missing inbox dir is not an error — most ticks have nothing pending");
		mkdirSync(wakeInboxDir(dir), { recursive: true });
		assert.deepEqual(scanWakeInbox(dir), []);
	});
});

test("scanWakeInbox discards a corrupt intent file (writers rename atomically; a corrupt file is external garbage, never a crash or an infinite retry)", () => {
	withDir((dir) => {
		mkdirSync(wakeInboxDir(dir), { recursive: true });
		writeFileSync(path.join(wakeInboxDir(dir), "5.tool-broken.json"), "not json at all{");
		writeIntentFile(dir, intent("9.report", "report", "ok", 9));
		const got = scanWakeInbox(dir);
		assert.deepEqual(got.map((i) => i.message), ["ok"], "the valid intent still reads");
		assert.ok(!existsSync(path.join(wakeInboxDir(dir), "5.tool-broken.json")), "the corrupt file is discarded, so accumulation is bounded");
	});
});

test("scanWakeInbox ignores the consumed/ subdirectory (consumed = delivered, never re-delivered)", () => {
	withDir((dir) => {
		writeIntentFile(dir, intent("1.interrupt", "interrupt", "already delivered", 1));
		markWakeConsumed(dir, "1.interrupt-interrupt.json");
		assert.deepEqual(scanWakeInbox(dir), [], "a consumed intent must never surface again");
		assert.ok(existsSync(path.join(consumedDir(dir), "1.interrupt-interrupt.json")));
	});
});

// --- consume: the move is atomic; consumed = delivered -------------------------------

test("markWakeConsumed atomically moves the intent out of the pending dir (consumed = delivered)", () => {
	withDir((dir) => {
		writeIntentFile(dir, intent("7.blocked", "blocked", "resume?", 7));
		markWakeConsumed(dir, "7.blocked-blocked.json");
		assert.ok(!existsSync(path.join(wakeInboxDir(dir), "7.blocked-blocked.json")), "pending is empty after consumption");
		const inConsumed = JSON.parse(readFileSync(path.join(consumedDir(dir), "7.blocked-blocked.json"), "utf8")) as PendingIntent;
		assert.equal(inConsumed.message, "resume?", "the consumed artifact carries the delivered payload");
	});
});

// --- drain: send-then-consume, in order; a rejection leaves the intent pending --------

test("drainWakeInbox delivers every pending intent in order and consumes each (the delivery loop of the inbox channel)", async () => {
	const dir = mkdtempSync(path.join(tmpdir(), "multipi-wakeinbox-"));
	try {
		writeIntentFile(dir, intent("1.tool", "tool", "tool wake", 1));
		writeIntentFile(dir, intent("2.report", "report", "report wake", 2));
		const sent: string[] = [];
		const res = await drainWakeInbox(dir, async (m) => {
			sent.push(m);
		});
		assert.deepEqual(sent, ["tool wake", "report wake"]);
		assert.deepEqual(res.consumed, ["1.tool-tool.json", "2.report-report.json"]);
		assert.equal(res.failed, null);
		assert.deepEqual(scanWakeInbox(dir), [], "everything pending was delivered");
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});

test("drainWakeInbox on a sendUserMessage rejection leaves the intent pending for the next tick and logs the failure once per intent (no spam, no loss)", async () => {
	const dir = mkdtempSync(path.join(tmpdir(), "multipi-wakeinbox-"));
	try {
		writeIntentFile(dir, intent("1.tool", "tool", "tool wake", 1));
		writeIntentFile(dir, intent("2.report", "report", "report wake", 2));
		const logged: string[] = [];
		const loggedSeqs = new Set<string>();
		const logFailure = (it: PendingIntent): void => {
			logged.push(it.seq);
		};
		let fail = true;
		const r1 = await drainWakeInbox(dir, async () => {
			if (fail) throw new Error("session busy");
		}, { logFailure, logged: loggedSeqs });
		assert.equal(r1.failed?.seq, "1.tool", "the rejected intent is reported");
		assert.deepEqual(r1.consumed, [], "NOTHING is consumed on failure — consumed stays honest (delivered)");
		assert.ok(existsSync(path.join(wakeInboxDir(dir), "1.tool-tool.json")), "the intent is still pending (inherent retry)");
		assert.ok(existsSync(path.join(wakeInboxDir(dir), "2.report-report.json")), "order is preserved: a later intent is not overtaken by a rejected one");
		assert.deepEqual(logged, ["1.tool"], "the failure is logged once");
		// A second tick with the same rejection must not spam the log.
		await drainWakeInbox(dir, async () => {
			throw new Error("session busy");
		}, { logFailure, logged: loggedSeqs });
		assert.deepEqual(logged, ["1.tool"], "the same rejection logs exactly once until the state changes");
		// The rejection clears: everything drains on the next successful tick.
		fail = false;
		const sent: string[] = [];
		const r3 = await drainWakeInbox(dir, async (m) => {
			sent.push(m);
		}, { logFailure, logged: loggedSeqs });
		assert.deepEqual(sent, ["tool wake", "report wake"], "the retry delivers in order");
		assert.deepEqual(scanWakeInbox(dir), []);
	} finally {
		rmSync(dir, { recursive: true, force: true });
	}
});

// --- expiry: TTL bounds accumulation ---------------------------------------------------

test("sweepWakeExpired removes only intents older than the TTL and returns them (accumulation is bounded)", () => {
	withDir((dir) => {
		writeIntentFile(dir, intent("1.tool", "tool", "ancient", 1_000));
		writeIntentFile(dir, intent("2.report", "report", "fresh", 950_000));
		const expired = sweepWakeExpired(dir, 1_000_000, 60_000);
		assert.deepEqual(expired.map((i) => i.seq), ["1.tool"], "only the past-TTL intent expired");
		assert.ok(!existsSync(path.join(wakeInboxDir(dir), "1.tool-tool.json")), "the expired file is REMOVED (bounds accumulation)");
		assert.ok(existsSync(path.join(wakeInboxDir(dir), "2.report-report.json")), "the fresh intent survives");
		assert.deepEqual(sweepWakeExpired(dir, 1_000_000, 60_000), [], "a second sweep finds nothing (idempotent)");
	});
});

test("sweepWakeExpired with an unreadable inbox dir is a quiet no-op (housekeeping never crashes the watcher)", () => {
	withDir((dir) => {
		assert.deepEqual(sweepWakeExpired(dir, 5_000, 1_000), []);
		mkdirSync(wakeInboxDir(dir));
		writeFileSync(path.join(wakeInboxDir(dir), "junk"), "no .json suffix");
		assert.deepEqual(scanWakeInbox(dir), []);
	});
});

test("wakeInboxDir and consumedDir are stable, separate locations under the state dir (the contract surfaces of the channel)", () => {
	withDir((dir) => {
		assert.equal(wakeInboxDir(dir), path.join(dir, "wake-inbox"));
		assert.equal(consumedDir(dir), path.join(dir, "wake-inbox", "consumed"));
		assert.notEqual(wakeInboxDir(dir), consumedDir(dir));
		assert.ok(!existsSync(wakeInboxDir(dir)), "the path helpers never create the dirs eagerly");
	});
});