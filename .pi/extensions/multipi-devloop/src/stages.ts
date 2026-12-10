/**
 * Review stages (spec 2026-12-09 §2, §3): the content fingerprint that binds a stage
 * record to the judged work, the stage records, and the satisfied/pending decision the
 * gate, the stop gate and the status share. Pure node (git via child_process).
 */
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import path from "node:path";
import type { StageSpec } from "./config.ts";
import { updateJsonFile } from "./state.ts";

/** The outcome a stage record stores. */
export type StageResult = "APPROVE" | "CHANGES" | "skipped";

export interface StageRecord {
	stage: string;
	ticket: number;
	branch: string;
	result: StageResult;
	/** Consecutive CHANGES rounds (an APPROVE resets it). */
	round: number;
	/** The commit that was judged (the branch head at dispatch). */
	sha: string;
	/** The content fingerprint that was judged (§3.1); "" for a skipped stage. */
	fingerprint: string;
	/** Path of the stored stage report (the findings of a CHANGES round). */
	report?: string;
	/** True when the judge ran in text mode (spec §1.7). */
	textMode?: boolean;
	/** True once a NON-required stage reached max_rounds and its findings were parked. */
	parked?: boolean;
	/** Epoch ms of the record. */
	at: number;
}

export const STAGE_RECORDS_FILE = "stages.json";

export const stageKey = (stage: string, ticket: number): string => `${stage}-${ticket}`;
/** The dispatch-state key (and report-file stem) of a stage child. */
export const stageEntryKey = (stage: string, ticket: number): string => `stage-${stage}-${ticket}`;

/** All stage records; a missing or corrupt file reads as none. */
export function readStageRecords(stateDir: string): Record<string, StageRecord> {
	try {
		const o: unknown = JSON.parse(readFileSync(path.join(stateDir, STAGE_RECORDS_FILE), "utf8"));
		return typeof o === "object" && o !== null && !Array.isArray(o) ? (o as Record<string, StageRecord>) : {};
	} catch {
		return {};
	}
}

/** Store one stage record (locked read-modify-write). */
export function putStageRecord(stateDir: string, rec: StageRecord): void {
	updateJsonFile<StageRecord, void>(stateDir, STAGE_RECORDS_FILE, (all) => {
		all[stageKey(rec.stage, rec.ticket)] = rec;
	});
}

const git = (root: string, args: string[]): string =>
	execFileSync("git", ["-C", root, ...args], { stdio: ["ignore", "pipe", "ignore"], maxBuffer: 64 * 1024 * 1024 }).toString();

const resolves = (root: string, ref: string): boolean => {
	try {
		git(root, ["rev-parse", "--verify", "--quiet", `${ref}^{commit}`]);
		return true;
	} catch {
		return false;
	}
};

/** The base the branch is measured against: the remote-tracking base when it exists (what
 * the gate rebases onto), else the local base branch. */
export function baseRef(root: string, remote: string, baseBranch: string): string {
	const tracking = `${remote}/${baseBranch}`;
	return resolves(root, tracking) ? tracking : baseBranch;
}

/** The ref of a ticket branch: the local branch, else its remote-tracking twin; null when neither exists. */
export function branchRef(root: string, remote: string, branch: string): string | null {
	if (resolves(root, `refs/heads/${branch}`)) return `refs/heads/${branch}`;
	if (resolves(root, `refs/remotes/${remote}/${branch}`)) return `refs/remotes/${remote}/${branch}`;
	return null;
}

/** True when `file` matches one of the globs (`**` crosses directories). */
export function matchesAny(file: string, globs: readonly string[]): boolean {
	return globs.some((g) => path.matchesGlob(file, g));
}

export interface Fingerprint {
	/** sha256 over the sorted `<path> <blob id at head>` lines; "" when no file is left. */
	fingerprint: string;
	/** The head commit. */
	sha: string;
	/** The files that entered the fingerprint. */
	files: string[];
}

/**
 * The content fingerprint of a branch for a stage (§3.1): the files that differ between
 * merge-base(base, head) and head — restricted to `paths` when set — each with its blob id
 * at head (`-` for a deleted file). A rebase onto a base that did not touch those files
 * keeps it; a new commit that changes one of them changes it. No file left ⇒ "".
 * Throws when a ref does not resolve (the caller fails closed).
 */
export function stageFingerprint(root: string, base: string, head: string, paths?: readonly string[], salt = ""): Fingerprint {
	const sha = git(root, ["rev-parse", "--verify", `${head}^{commit}`]).trim();
	const mergeBase = git(root, ["merge-base", base, sha]).trim();
	let files = git(root, ["diff", "--name-only", "--no-renames", "-z", mergeBase, sha]).split("\0").filter(Boolean);
	if (paths && paths.length > 0) files = files.filter((f) => matchesAny(f, paths));
	files.sort();
	if (files.length === 0) return { fingerprint: "", sha, files };
	const blobs = new Map<string, string>();
	for (const entry of git(root, ["ls-tree", "-r", "-z", sha, "--", ...files]).split("\0")) {
		const m = /^\S+ \S+ (\S+)\t(.*)$/s.exec(entry);
		if (m) blobs.set(m[2], m[1]);
	}
	const lines = files.map((f) => `${f} ${blobs.get(f) ?? "-"}`);
	// `salt`: the resolved variable values the stage used (config-variables spec §4.5) — a
	// changed value makes the stage run again. Empty = the hash of a loop without variables.
	if (salt) lines.push(`# vars ${salt}`);
	return { fingerprint: createHash("sha256").update(lines.join("\n")).digest("hex"), sha, files };
}

/** The `labels` filter: unset = every ticket; set = the ticket carries at least one. */
export function labelsApply(stage: Pick<StageSpec, "labels">, ticketLabels: readonly string[]): boolean {
	return !stage.labels || stage.labels.some((l) => ticketLabels.includes(l));
}

/** The state of one stage for one branch, as the status shows it. */
export type StageState = "skipped" | "approve" | "pending" | "changes" | "running";

/**
 * Decide a stage's state from its record and the branch's CURRENT fingerprint.
 *  - not applicable (labels miss, or an empty fingerprint) → skipped
 *  - a child in flight → running
 *  - APPROVE for the current fingerprint → approve
 *  - CHANGES for the current fingerprint → changes (the implementer owes a fix)
 *  - anything else (no record, or the judged content changed) → pending
 */
export function stageState(o: { applies: boolean; fingerprint: string; record?: StageRecord; running?: boolean }): StageState {
	if (!o.applies || o.fingerprint === "") return "skipped";
	if (o.running) return "running";
	if (o.record && o.record.fingerprint === o.fingerprint) {
		if (o.record.result === "APPROVE") return "approve";
		if (o.record.result === "CHANGES") return "changes";
	}
	return "pending";
}

/** A stage is satisfied for a branch when it is approved for the current content, or skipped (§3.1). */
export const stageSatisfied = (s: StageState): boolean => s === "approve" || s === "skipped";

/** The configured stages of one hook point, in config order. */
export function stagesAt(stages: readonly StageSpec[], at: StageSpec["at"]): StageSpec[] {
	return stages.filter((s) => s.at === at);
}
