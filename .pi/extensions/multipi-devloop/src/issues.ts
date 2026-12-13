import { execFileSync } from "node:child_process";

export interface Issue {
	number: number;
	title: string;
	labels: string[];
	body: string;
}

/**
 * Parse the output of `gh ... --json`. Observed gh variants emit either a single JSON array
 * (compact, one line) or NDJSON (one object per line); accept both. Pure: unit-tested directly.
 */
export function parseGhOutput(out: string): unknown[] {
	const trimmed = out.trim();
	if (!trimmed) return [];
	try {
		const v = JSON.parse(trimmed);
		return Array.isArray(v) ? v : [v];
	} catch {
		return trimmed
			.split("\n")
			.filter((l) => l.trim())
			.map((l) => JSON.parse(l));
	}
}

function ghJson(repo: string, args: string[]): unknown[] {
	const full = repo ? ["--repo", repo, ...args] : args;
	const out = execFileSync("gh", full, {
		env: process.env,
		stdio: ["ignore", "pipe", "pipe"],
		maxBuffer: 32 * 1024 * 1024,
	}).toString();
	return parseGhOutput(out);
}

export function listOpenIssues(repo: string): Issue[] {
	const rows = ghJson(repo, ["issue", "list", "--state", "open", "--limit", "200", "--json", "number,title,labels,body"]) as {
		number: number;
		title: string;
		labels: { name: string }[];
		body: string;
	}[];
	return rows.map((r) => ({ number: r.number, title: r.title, labels: (r.labels ?? []).map((l) => l.name), body: r.body ?? "" }));
}

/**
 * The ticket numbers a ticket body depends on (ticket #182). After each "Depends on" marker
 * (any case, an optional colon) comes a cluster of `#<n>` references, separated by white
 * space, commas or "and": `Depends on #1`, `Depends on: #1, #2`, `Depends on #1 and #2`. The
 * first other token ends the cluster, so `Depends on #2 (see #3)` gives 2 alone. Deduped, in
 * order. The watcher's `dl_deps_from_text` (scripts/lib/common.sh) reads by the same rule.
 */
export function depsFromBody(body: string): number[] {
	const out: number[] = [];
	for (const m of body.matchAll(/depends on\s*:?((?:(?:\s|,|\band\b)*#\d+)*)/gi)) {
		for (const r of m[1].matchAll(/#(\d+)/g)) {
			const n = Number(r[1]);
			if (!out.includes(n)) out.push(n);
		}
	}
	return out;
}

/** The GraphQL texts of the native dependency edges: the mutation and the list query. */
const ADD_BLOCKED_BY = "mutation($issue:ID!,$blocker:ID!){addBlockedBy(input:{issueId:$issue,blockingIssueId:$blocker}){issue{number}}}";
const BLOCKED_BY_QUERY = "query($owner:String!,$name:String!,$cursor:String){repository(owner:$owner,name:$name){issues(states:OPEN,first:100,after:$cursor){pageInfo{hasNextPage endCursor} nodes{id number blockedBy(first:50){nodes{number state repository{nameWithOwner}}}}}}}";

interface EdgeRow {
	/** The GraphQL node id (the mutation needs it). */
	id: string;
	/** Every same-repository ticket that blocks this one, open or closed. */
	blockers: number[];
	/** The OPEN ones of `blockers`. */
	open: number[];
}

function ghGraphql(fields: string[]): unknown {
	const args = ["api", "graphql", ...fields.flatMap((f) => ["-f", f])];
	return JSON.parse(execFileSync("gh", args, { env: process.env, stdio: ["ignore", "pipe", "pipe"], maxBuffer: 32 * 1024 * 1024 }).toString());
}

/** Every open ticket with its node id and its "blocked by" edges. Throws when the tracker
 * cannot say (no slug, a `gh` without the field, a failed call). At most 5 pages (500 tickets). */
function fetchEdges(repo: string): Map<number, EdgeRow> {
	const [owner, name] = repo.split("/");
	if (!owner || !name) throw new Error("no repository slug");
	const out = new Map<number, EdgeRow>();
	let cursor: string | undefined;
	for (let page = 0; page < 5; page++) {
		const res = ghGraphql([`query=${BLOCKED_BY_QUERY}`, `owner=${owner}`, `name=${name}`, ...(cursor ? [`cursor=${cursor}`] : [])]);
		const issues = (res as { data?: { repository?: { issues?: { pageInfo?: { hasNextPage?: boolean; endCursor?: string }; nodes?: Array<{ id: string; number: number; blockedBy?: { nodes?: Array<{ number: number; state?: string; repository?: { nameWithOwner?: string } }> } }> } } } }).data?.repository?.issues;
		if (!issues || !Array.isArray(issues.nodes)) throw new Error("the tracker gave no dependency data");
		for (const i of issues.nodes) {
			const same = (i.blockedBy?.nodes ?? []).filter((b) => (b.repository?.nameWithOwner ?? repo).toLowerCase() === repo.toLowerCase());
			out.set(i.number, { id: i.id, blockers: same.map((b) => b.number), open: same.filter((b) => b.state === "OPEN").map((b) => b.number) });
		}
		if (!issues.pageInfo?.hasNextPage || !issues.pageInfo.endCursor) break;
		cursor = issues.pageInfo.endCursor;
	}
	return out;
}

/**
 * GitHub's native dependencies (ticket #182): for each open ticket, the numbers of the OPEN
 * tickets of the same repository that block it (the "blocked by" edges). Returns null when
 * the tracker cannot say, and the caller then reads the body text alone.
 */
export function listBlockedBy(repo: string): Map<number, number[]> | null {
	try {
		const out = new Map<number, number[]>();
		for (const [n, row] of fetchEdges(repo)) if (row.open.length > 0) out.set(n, row.open);
		return out;
	} catch {
		return null;
	}
}

/**
 * Set the native "blocked by" edges of tickets from the `Depends on` line of their bodies
 * (ticket #182; the hand behind scripts/ticket-deps.sh). For each ticket: every dependency
 * that is an OPEN ticket and has no edge yet gets one. A closed or unknown dependency needs
 * no edge. Never removes an edge. `ok` is false when the tracker could not be read or a
 * ticket or an edge failed; `lines` say what happened, one per ticket.
 */
export function syncBlockedBy(repo: string, tickets: number[]): { ok: boolean; lines: string[] } {
	let edges: Map<number, EdgeRow>;
	let open: Issue[];
	try {
		edges = fetchEdges(repo);
		open = listOpenIssues(repo);
	} catch (e) {
		return { ok: false, lines: [`cannot read the dependencies of ${repo || "(no repository)"}: ${(e as Error).message.split("\n")[0]}`] };
	}
	let ok = true;
	const lines: string[] = [];
	for (const n of tickets) {
		const issue = open.find((i) => i.number === n);
		const row = edges.get(n);
		if (!issue || !row) {
			ok = false;
			lines.push(`#${n}: not an open ticket`);
			continue;
		}
		const deps = depsFromBody(issue.body).filter((d) => d !== n);
		const added: number[] = [], kept: number[] = [], skipped: number[] = [], failed: number[] = [];
		for (const d of deps) {
			const blocker = edges.get(d);
			if (row.blockers.includes(d)) kept.push(d);
			else if (!blocker) skipped.push(d);
			else {
				try {
					ghGraphql([`query=${ADD_BLOCKED_BY}`, `issue=${row.id}`, `blocker=${blocker.id}`]);
					added.push(d);
				} catch {
					failed.push(d);
				}
			}
		}
		if (failed.length > 0) ok = false;
		const part = (label: string, xs: number[]) => (xs.length > 0 ? [`${label} ${xs.map((x) => `#${x}`).join(" ")}`] : []);
		const parts = [...part("added", added), ...part("already set", kept), ...part("not open (no edge needed)", skipped), ...part("FAILED", failed)];
		lines.push(`#${n}: ${deps.length === 0 ? "no dependency in the body" : parts.join(" · ")}`);
	}
	return { ok, lines };
}

/**
 * The dependencies of every open ticket, from BOTH sources (ticket #182): the native
 * "blocked by" edges and the `Depends on` line of the body. A ticket is held when either
 * names a ticket that is not done — a missing edge or a slip in the text cannot make a
 * blocked ticket startable. Returns a reader for one ticket.
 */
export function ticketDeps(repo: string): (issue: Issue) => number[] {
	const edges = listBlockedBy(repo);
	return (issue) => [...new Set([...depsFromBody(issue.body), ...(edges?.get(issue.number) ?? [])])];
}

/** A closed issue with its labels — the merged-dependency rule (ticket #186) reads
 * `dl/merged` from here: done = CLOSED + the label. */
export interface ClosedIssue {
	number: number;
	labels: string[];
}

/** The closed issues with their labels (one list query). The hold-expiry axis reads the
 * NUMBERS; the dependency rule reads the `dl/merged` labels (ticket #186). */
export function listClosedIssues(repo: string): ClosedIssue[] {
	const rows = ghJson(repo, ["issue", "list", "--state", "closed", "--limit", "200", "--json", "number,labels"]) as {
		number: number;
		labels: { name: string }[];
	}[];
	return rows.map((r) => ({ number: r.number, labels: (r.labels ?? []).map((l) => l.name) }));
}

/**
 * The state of ONE issue for the dependency check (ticket #186): open, or closed with/without
 * `dl/merged`. `null` when the tracker cannot answer (the issue does not exist, `gh` failed)
 * — the caller fails closed, never guesses. One view call: state and labels in the same query.
 */
export function issueDepState(repo: string, number: number): { closed: boolean; merged: boolean } | null {
	try {
		const rows = ghJson(repo, ["issue", "view", String(number), "--json", "state,labels"]) as {
			state?: string;
			labels?: { name: string }[];
		}[];
		const row = rows[0];
		if (!row || !row.state) return null;
		return { closed: row.state === "CLOSED", merged: (row.labels ?? []).some((l) => l.name === "dl/merged") };
	} catch {
		return null;
	}
}

/** Latest issue comment (review findings ride here), or "". Truncated to maxChars. */
export function latestComment(repo: string, number: number, maxChars = 6000): string {
	let rows: { comments?: { body: string }[] }[];
	try {
		rows = ghJson(repo, ["issue", "view", String(number), "--json", "title,comments"]) as { comments?: { body: string }[] }[];
	} catch {
		return "";
	}
	const comments = rows[0]?.comments ?? [];
	if (!comments.length) return "";
	return (comments[comments.length - 1].body ?? "").slice(0, maxChars);
}

/** Every comment on an issue, oldest first (ticket #105). Throws when the tracker query
 * fails or the issue does not exist — a VERDICT must never count on a silent empty history.
 * (latestComment above stays fail-soft: its brief context tolerates lossy history.) */
export function issueComments(repo: string, number: number): string[] {
	const rows = ghJson(repo, ["issue", "view", String(number), "--json", "title,comments"]) as { comments?: { body: string }[] }[];
	return (rows[0]?.comments ?? []).map((c) => c.body ?? "");
}

/** Create an issue; returns its number, parsed from the tracker's issue-URL reply.
 * Speaks the REAL CLI's contract — `issue create --title <t> --body <b>`: positional
 * title/body is rejected by `gh` ("unknown arguments"), which a positional fake had masked. */
export function createIssue(repo: string, title: string, body = ""): number {
	const args = ["issue", "create", "--title", title, "--body", body];
	const out = execFileSync("gh", repo ? ["--repo", repo, ...args] : args, { env: process.env, stdio: ["ignore", "pipe", "pipe"] }).toString().trim();
	const m = out.match(/issues\/(\d+)\s*$/);
	if (!m) throw new Error(`cannot parse the issue number from the tracker reply: ${out.slice(0, 120)}`);
	return Number(m[1]);
}

export function issueTitle(repo: string, number: number): string {
	const rows = ghJson(repo, ["issue", "view", String(number), "--json", "title"]) as { title: string }[];
	return rows[0]?.title ?? "";
}

export function addLabel(repo: string, number: number, label: string): void {
	try {
		execFileSync("gh", repo ? ["--repo", repo, "issue", "edit", String(number), "--add-label", label] : ["issue", "edit", String(number), "--add-label", label], {
			env: process.env,
			stdio: ["ignore", "pipe", "pipe"],
		});
	} catch (e) {
		const msg = (e as { stderr?: NodeJS.ArrayBufferView }).stderr?.toString() ?? String(e);
		if (/not found|no matching/i.test(msg)) {
			// First use of a label in this repo: create it, then retry once.
			execFileSync("gh", ["label", "create", label, "--force"], { env: process.env, stdio: ["ignore", "pipe", "pipe"] });
			execFileSync("gh", ["issue", "edit", String(number), "--add-label", label], {
				env: process.env,
				stdio: ["ignore", "pipe", "pipe"],
			});
			return;
		}
		throw e;
	}
}

/** Remove one label. Tolerant of the real CLI's no-op contract: removing a label the
 * issue does not carry is a success, so callers never need a present-first probe. */
export function removeLabel(repo: string, number: number, label: string): void {
	execFileSync("gh", repo ? ["--repo", repo, "issue", "edit", String(number), "--remove-label", label] : ["issue", "edit", String(number), "--remove-label", label], {
		env: process.env,
		stdio: ["ignore", "pipe", "pipe"],
	});
}

/** Every label currently on the issue ([] when the issue carries none). */
export function issueLabels(repo: string, number: number): string[] {
	const rows = ghJson(repo, ["issue", "view", String(number), "--json", "title,labels"]) as { labels?: { name: string }[] }[];
	return (rows[0]?.labels ?? []).map((l) => l.name);
}

/** The lifecycle labels (ticket #143). The labels ARE the loop state, so at most one is
 * current at a time: every transition retires the previous lifecycle label. `dl/blocked`
 * and `dl/area/*` are NOT lifecycle labels — blocked pauses (its unblock is a separate
 * step that drops the label), and area labels classify. */
export const LIFECYCLE_LABELS: readonly string[] = [
	"dl/in-progress",
	"dl/in-review",
	"dl/approved",
	"dl/gated",
	"dl/merged",
];

/**
 * Set the ticket's current lifecycle state: ADD `label` first, then remove
 * every OTHER lifecycle label the issue carries. Idempotent — re-setting the
 * carried label is a no-op — and tolerant of absent labels: nothing present
 * means nothing removed, so a first-ever transition never throws. Every
 * lifecycle transition goes through here (the bare addLabel accumulates and
 * would leave a done ticket carrying its whole history). The add-before-remove
 * order is deliberate: a partial failure leaves a DETECTABLE accumulation
 * (the doctor's stale-lifecycle note fires) instead of a zero-label blank that
 * silently shows no current state. The success-time final state is exactly one
 * lifecycle label present.
 */
export function setLifecycleLabel(repo: string, number: number, label: string): void {
	addLabel(repo, number, label);
	const present = issueLabels(repo, number);
	for (const other of LIFECYCLE_LABELS) {
		if (other !== label && present.includes(other)) {
			removeLabel(repo, number, other);
		}
	}
}

export function addComment(repo: string, number: number, body: string): void {
	execFileSync("gh", repo ? ["--repo", repo, "issue", "comment", String(number), "--body", body] : ["issue", "comment", String(number), "--body", body], {
		env: process.env,
		stdio: ["ignore", "pipe", "pipe"],
	});
}

export function closeIssue(repo: string, number: number, comment: string): void {
	execFileSync("gh", repo ? ["--repo", repo, "issue", "close", String(number), "--comment", comment] : ["issue", "close", String(number), "--comment", comment], {
		env: process.env,
		stdio: ["ignore", "pipe", "pipe"],
	});
}
