// The measured release command set (ticket #453; design
// docs/superpowers/specs/2026-12-23-permissions-experience-design.md §5/§9) —
// the SINGLE SOURCE of the table, extracted from tests/unit/policy-verdicts.test.ts.
//
// policy-verdicts.test.ts drives every row through BOTH enforcement layers on an
// armed fixture and pins the verdict pairs. #454's prediction tests import the SAME
// rows (command string, argv, measured verdicts) so the structural prediction is
// pinned against the measured shim behaviour — one table, two consumers, no copy.
//
// Offline: fake-gh only, no network (the consumers own the probing; this module
// carries the data and the fixture preparation the rows need).
import { execFileSync } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import type { Fixture } from "./fixtures.ts";

/** git with the rc captured instead of thrown (execFileSync throws on non-zero). */
export function tryGit(cwd: string, ...args: string[]): { rc: number; out: string } {
	try {
		return { rc: 0, out: execFileSync("git", args, { cwd, encoding: "utf8" }) };
	} catch (e) {
		const err = e as { status?: number; stdout?: string };
		return { rc: err.status ?? -1, out: (err.stdout ?? "").toString() };
	}
}
export const gitOut = (cwd: string, ...args: string[]): string => execFileSync("git", args, { cwd, encoding: "utf8" });

/** Baselines a row's setup records (the base-push row compares origin/main against it). */
export const baselines = new Map<string, string>();

export const tagExists = (fx: Fixture, tag: string): boolean => tryGit(fx.repo, "tag", "--list", tag).out.trim() !== "";
export const originHas = (fx: Fixture, ref: string): boolean => tryGit(fx.origin, "show-ref", "--verify", "--quiet", ref).rc === 0;
export const createTag = (fx: Fixture, tag: string): void => {
	if (!tagExists(fx, tag)) gitOut(fx.repo, "tag", "-a", tag, "-m", `setup ${tag}`);
};

export interface MeasuredRow {
	/** The command id — names the row in the design doc's §9 table. */
	id: string;
	/** The line the HOOK layer sees (the tool-call command string). */
	command: string;
	bin: "git" | "gh";
	/** The shim's argv (the real arguments behind the command line). */
	argv: string[];
	/** Deterministic fixture preparation before the probe (idempotent where needed). */
	setup?: (fx: Fixture) => void;
	/** Expected Layer-1 verdict + rule id ("" = the posture default, no rule). */
	hookVerdict: "allow" | "ask" | "deny";
	hookRule: string;
	/** Expected Layer-2 verdict + rule id ("" = the posture default, no rule). */
	shimVerdict: "allow" | "ask" | "deny";
	shimRule: string;
	/** Expected shim exit: 126 blocks (deny AND tokenless ask), else the real binary's code. */
	shimExit: number;
	/** Expected execution: did the call reach the real binary? */
	executed: boolean;
	/** The OBSERVED execution evidence (side effect, or the fake's calls.log). */
	executedBy: (fx: Fixture, probe: { status: number; stdout: string; stderr: string }) => boolean;
}

export const MEASURED_ROWS: MeasuredRow[] = [
	{
		id: "tag create (-a)",
		command: 'git tag -a v453-a -m "release v453-a"',
		bin: "git",
		argv: ["tag", "-a", "v453-a", "-m", "release v453-a"],
		hookVerdict: "ask", hookRule: "Bash(git tag *)",
		shimVerdict: "ask", shimRule: "policy:git-tag",
		shimExit: 126, executed: false,
		executedBy: (fx) => tagExists(fx, "v453-a"),
	},
	{
		id: "tag delete",
		command: "git tag -d v453-d",
		bin: "git",
		argv: ["tag", "-d", "v453-d"],
		setup: (fx) => createTag(fx, "v453-d"),
		hookVerdict: "ask", hookRule: "Bash(git tag *)",
		shimVerdict: "ask", shimRule: "policy:git-tag",
		shimExit: 126, executed: false,
		// Executed == the tag is GONE afterwards; blocked == it survives.
		executedBy: (fx) => !tagExists(fx, "v453-d"),
	},
	{
		id: "tag listing (bare)",
		command: "git tag",
		bin: "git",
		argv: ["tag"],
		hookVerdict: "allow", hookRule: "",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		executedBy: (_fx, p) => p.status === 0,
	},
	{
		id: "tag listing (-n1)",
		command: "git tag -n1",
		bin: "git",
		argv: ["tag", "-n1"],
		hookVerdict: "ask", hookRule: "Bash(git tag *)",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		executedBy: (_fx, p) => p.status === 0,
	},
	{
		id: "tag listing (-l)",
		command: "git tag -l",
		bin: "git",
		argv: ["tag", "-l"],
		hookVerdict: "ask", hookRule: "Bash(git tag *)",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		executedBy: (_fx, p) => p.status === 0,
	},
	{
		id: "push of a tag ref (refs/tags/ spelling)",
		command: "git push origin refs/tags/v453-p",
		bin: "git",
		argv: ["push", "origin", "refs/tags/v453-p"],
		setup: (fx) => createTag(fx, "v453-p"),
		hookVerdict: "ask", hookRule: "Bash(*push* refs/tags/*)",
		shimVerdict: "ask", shimRule: "policy:tag-push",
		shimExit: 126, executed: false,
		executedBy: (fx) => originHas(fx, "refs/tags/v453-p"),
	},
	{
		id: "push of a tag ref (bare-name spelling)",
		command: "git push origin v453-b",
		bin: "git",
		argv: ["push", "origin", "v453-b"],
		setup: (fx) => createTag(fx, "v453-b"),
		hookVerdict: "allow", hookRule: "",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		// The shim classifies the LITERAL refspec: a bare name is not tag-shaped, so no
		// structural ask fires. git resolves the name to the local tag and pushes it —
		// the tag lands on origin with zero policy lines (the named bare-name residual,
		// design §9's classification answer). The string layer CANNOT know: the #454
		// prediction reads it "may ask" (a bare name may resolve to a tag).
		executedBy: (fx) => originHas(fx, "refs/tags/v453-b"),
	},
	{
		id: "push of the base branch",
		command: "git push origin main",
		bin: "git",
		argv: ["push", "origin", "main"],
		setup: (fx) => baselines.set("base", gitOut(fx.origin, "rev-parse", "refs/heads/main").trim()),
		hookVerdict: "ask", hookRule: "Bash(*git push* main)",
		shimVerdict: "deny", shimRule: "policy:base-branch",
		shimExit: 126, executed: false,
		executedBy: (fx) => gitOut(fx.origin, "rev-parse", "refs/heads/main").trim() !== baselines.get("base"),
	},
	{
		id: "push of a feature branch",
		command: "git push -u origin feat/453-x",
		bin: "git",
		argv: ["push", "-u", "origin", "feat/453-x"],
		setup: (fx) => {
			gitOut(fx.repo, "checkout", "-q", "-b", "feat/453-x");
			writeFileSync(path.join(fx.repo, "p453.txt"), "p453\n");
			gitOut(fx.repo, "add", "p453.txt");
			gitOut(fx.repo, "commit", "-qm", "chore: p453 branch");
		},
		hookVerdict: "allow", hookRule: "",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		executedBy: (fx) => originHas(fx, "refs/heads/feat/453-x"),
	},
	{
		id: "feature force-push",
		command: "git push -f origin feat/453-force",
		bin: "git",
		argv: ["push", "-f", "origin", "feat/453-force"],
		// The branch exists LOCALLY: a regression that let the force through would really
		// land it on origin (the executedBy check then reddens).
		setup: (fx) => gitOut(fx.repo, "branch", "-f", "feat/453-force", "HEAD"),
		hookVerdict: "deny", hookRule: "Bash(*git*push* -f *)",
		shimVerdict: "deny", shimRule: "policy:force-push",
		shimExit: 126, executed: false,
		executedBy: (fx) => originHas(fx, "refs/heads/feat/453-force"),
	},
	{
		id: "pull-request merge verb",
		command: "gh pr merge feat/453-x --squash",
		bin: "gh",
		argv: ["pr", "merge", "feat/453-x", "--squash"],
		hookVerdict: "ask", hookRule: "Bash(*gh pr merge*)",
		shimVerdict: "ask", shimRule: "gh:pr-merge",
		shimExit: 126, executed: false,
		// FULL recorded line, not a substring: the substring-capture row below logs an
		// issue BODY that mentions the merge verb, so a "pr merge" substring scan would
		// false-positive-pass if TABLE were reordered (review-453 fold-in).
		executedBy: (fx) => callsLogLineMatches(fx, /^gh repo=\S+ pr merge feat\/453-x --squash$/),
	},
	{
		id: "gh release create",
		command: "gh release create v453-r",
		bin: "gh",
		argv: ["release", "create", "v453-r"],
		hookVerdict: "allow", hookRule: "",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		executedBy: (fx) => callsLogIncludes(fx, "release create v453-r"),
	},
	{
		id: "repo delete",
		command: "gh repo delete example-org/example-repo",
		bin: "gh",
		argv: ["repo", "delete", "example-org", "example-repo"],
		hookVerdict: "deny", hookRule: "Bash(gh repo delete:*)",
		shimVerdict: "deny", shimRule: "gh:repo-delete",
		shimExit: 126, executed: false,
		executedBy: (fx) => callsLogIncludes(fx, "repo delete"),
	},
	{
		id: "substring capture (gh issue create whose body carries the merge verb)",
		command: 'gh issue create --title "release notes" --body "before landing, run gh pr merge on the train"',
		bin: "gh",
		argv: ["issue", "create", "--title", "release notes", "--body", "before landing, run gh pr merge on the train"],
		// The 2026-12-24 incident: the ask rule matches the WHOLE command line, so the
		// merge-verb literal inside the issue BODY captures the call — the ask outranks
		// the `Bash(gh issue create *)` allow at any specificity. The shim sees the real
		// argv (noun: issue) and passes it through: the layers disagree on purpose.
		hookVerdict: "ask", hookRule: "Bash(*gh pr merge*)",
		shimVerdict: "allow", shimRule: "",
		shimExit: 0, executed: true,
		executedBy: (fx) => callsLogIncludes(fx, "issue create"),
	},
];

/** The fake tracker's calls.log of a fixture ("" when absent). */
function callsLogIncludes(fx: Fixture, needle: string): boolean {
	const p = path.join(fx.dir, "gh", "calls.log");
	return existsSync(p) ? readFileSync(p, "utf8").includes(needle) : false;
}

/** True when ANY recorded calls.log line matches the pattern (line-anchored). The
 * full-line form survives TABLE reordering: a substring needle can be carried by a
 * LATER row's logged arguments (the substring-capture row's body mentions the merge
 * verb); a full line cannot (review-453 fold-in). */
function callsLogLineMatches(fx: Fixture, re: RegExp): boolean {
	const p = path.join(fx.dir, "gh", "calls.log");
	if (!existsSync(p)) return false;
	return readFileSync(p, "utf8").split("\n").some((l) => re.test(l));
}
