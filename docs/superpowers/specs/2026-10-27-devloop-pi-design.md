# multipi — dev-loop extension for pi (design spec)

Date: 2026-10-27
Status: shipped — implemented, dogfooded and live (this repository is its own first installed instance; post-shipping changes land as the dated addenda below and in the sibling specs)
Repo: `wentbackward/multipi` (this repository is both the product and the first loop-managed project)

## 1. Purpose

Port the autonomous multi-agent development loop from `wentbackward/claude-dev-loop` (a Claude Code
plugin) to the pi coding agent, as a pi extension + skills + deterministic scripts.

Core invariant, unchanged from the reference: **the model orchestrates; the machine decides.**
Reliability lives in deterministic scripts and structured tools; the LLM (the main pi session)
schedules, interprets and talks to the user. The loop *continues coding while there are open,
unblocked requirements*; it stops only for stop conditions.

### Philosophy carried over

- The reviewer is independent of the implementer.
- A red gate is never merged, not even for an apparent flake.
- The full check suite runs once per batch (the gate), never once per branch.
- Heavy jobs queue through a machine-wide slot queue so the machine never runs out of memory.
- Decisions the spec leaves open go into a log; the user hears results in plain language.

### Non-goals (v1)

| Item | Disposition |
|---|---|
| Per-role GitHub identities (apps, rulesets, `as-role.sh`) | Out. The loop works under the user's own `gh` login. Documented as a later addition. |
| `test-engineer` role | Out. The implementer writes failing tests first; the reviewer verifies each acceptance criterion has a behaviour test. Revisit only if weakened tests are observed in practice. |
| Local ticket folder / other ticketing backends | Out. GitHub issues are the ticket system in v1. The orchestrator's ticket vocabulary (list/create/comment/close/view/label) is kept narrow so a different backend is a later adapter, not a rewrite. |
| Live steering of running children (RPC mid-turn messaging) | Out. In-flight requirement changes go through: edit issue → `devloop_cancel` → re-dispatch. Documented as a v2 option (§8.4). |

## 2. Architecture

Three layers, each independently testable:

### 2.1 Skills (orchestrator brain)

- `.pi/skills/devloop/SKILL.md` — the orchestrator workflow: ticketing, scheduling (up to `heavy.slots` implementers,
  pair tickets that don't touch the same files), the review loop, gate/merge rules incl. red-train
  bisection, run-and-verify, decisions log discipline, stop conditions, plain-language reporting.
  Ported from the reference `dev-loop` skill, adapted to pi (no `CLAUDE_PLUGIN_ROOT`, no identity
  mode, pi tool names, this spec's report protocol).
- `.pi/skills/devloop-setup/SKILL.md` — bootstrap a project: inspect repo (language, toolchain,
  Makefile, CI, spec), ask once only for what cannot be inferred, write `.devloop.json`,
  AGENTS.md sections, `docs/DECISIONS.md`, missing Makefile targets. Never overwrites a file
  wholesale; merges and shows the delta.

### 2.2 Extension (`.pi/extensions/devloop/`, TypeScript)

Seven tools, sharing the `devloop_` name prefix:

| Tool | Parameters | Behaviour |
|---|---|---|
| `devloop_dispatch` | `{role?: "implementer"|"code-reviewer"|"verifier"|"analyst"|"scenario-writer"|"<project role>", stage?, ticket?, branch?, worktree?, task?, spec?, focus?}` | Spawns the role as an isolated headless `pi -p --no-session --mode json` subprocess with the role's system prompt (`agents/<role>.md`) via `--append-system-prompt`, cwd = the ticket's worktree (analyst and scenario-writer run at the repo root — no worktree, no capacity slot; the verifier likewise, except when it is dispatched with an explicit `worktree`). **Fire-and-poll** (ticket #133): returns a RECEIPT immediately (child key, ticket, role, branch, worktree, notes path, report file path, expected-duration hint) with the child running in the BACKGROUND — the orchestrator's main thread stays free for the operator. The child's tool calls stream via `onUpdate` (visible in the user's TUI); its report is persisted to `<state_dir>/reports/<key>.md` and presented EXACTLY ONCE under `devloop_status`'s "Late reports" (the #121 late-report/ack ledger); the watchdog wakes the session when a report lands (`multipi-watch.sh` report-landing wake). The `orchestrator.tool_timeout_minutes` bound remains as the preflight safety net only. For `implementer`: deterministically computes the branch name (`<type>/<n>-<slug>`), creates the worktree on the latest base (or a dependency branch), allocates a port range outside the gate's range, resolves the notes file path, and assembles the full brief from the template + config. The orchestrator supplies the *ticket*, not the paths. Enforces at most `heavy.slots` in-flight implementers (default 2) via a state file (survives restarts): a further concurrent dispatch is **refused** with the list of in-flight tickets (the orchestrator re-issues once a report lands; children are background, so slots free as children terminate). If the ticket's worktree/branch already exists (a re-dispatch after cancel or crash), dispatch reuses it instead of recreating it. |
| `devloop_cancel` | `{ticket}` | Kills one running child (SIGTERM, SIGKILL after 5s) recorded in the dispatch state file (pid + worktree per ticket), frees its slot. The worktree and its commits survive; re-dispatch resumes. |
| `devloop_pause` | — | Interrupts EVERY running child (SIGTERM to the whole process tree; bounded 15 s kill-wait, children that do not die are reported as laggards), writes `HANDOFF.md` to the notes dir (per-child positions + the open-board snapshot at that instant), and comments each interrupted ticket with a one-line operator note. Worktrees and branches survive; resume is a fresh session that reads the handoff and re-dispatches. Full contract in the 2026-11-01 addendum. |
| `devloop_gate` | `{branches: string[]}` (merge order) | Wraps `scripts/gate-train.sh`. Stacks the approved branches on the latest base in the gate worktree, runs every configured check once (heavy ones through `heavy.sh`). Structured result: `{status: "green"|"red"|"conflict", branch?, failures[{check, summary}], logs: <path>}`. Script exit codes: 0 green, 1 red (incl. `gate_setup` failure, log kept), 2 usage/config, 3 rebase conflict (branch named in output). |
| `devloop_merge` | `{branches: string[]}` (same order as the gate) | Wraps `scripts/merge-train.sh`. Replays each branch on the current base, verifies the replayed tree is *exactly* the gated tree, pushes, opens the PR from the notes file, squash-merges, deletes the branch. Structured per-branch outcome + exit-code meaning surfaced to the model. Script exit codes: 0 all merged, 2 usage/config, 3 replay conflict, 4 tree differs from the gated one (re-gate), 5 notes file missing, 6 branch changed since the gate, 7 PR not merged / gh failed, 8 not gated green. |
| `devloop_status` | — | Derived snapshot, for restart-recovery and user reporting: open issues with phase labels, worktrees, in-flight dispatches (from the state file), last gate result. Everything is derivable from GitHub + git + state file; nothing is stored that cannot be reconstructed. |
| `devloop_overrule` | `{ticket, stage?, reason}` | The orchestrator sets aside a `CHANGES REQUIRED` verdict of the code review, or of one review stage, with a recorded reason (ticket #185; the current contract is in `docs/SPEC.md` §3). |

Two hooks:

- **Stop-gate** (`agent_before_settle`), active only when `.devloop.json` exists. Three checks:
  1. `fast_check` failing → force one continuation, feeding the failure tail to the model.
     Bounded by `stop_gate.max_blocks` (default 5), counted in `.git/devloop-stop-count`; the
     counter resets when green. An unfixable state cannot loop the session forever.
  2. Dirty tree (when `stop_gate.require_clean_tree`) → force one continuation (same bound).
  3. **Phased loop drive** (ticket #147): every open, non-`dl/blocked` ticket classifies into
     exactly one drive clause from its phase labels + child entries — (a) *dispatchable*: no
     child in flight, no delivered entry, dependencies satisfied (closed or in flight; scenario-
     covered when the store is on) → drive a dispatch (`devloop_dispatch`), firing only while a
     slot is free; (b) *delivered, awaiting review*: implementer entry `done` with no RUNNING
     review (any/absent phase label — a label anomaly must not re-dispatch the implementer) →
     drive the code-reviewer; (c) `dl/approved` not yet `dl/gated` → drive the gate
     (`devloop_gate`); (d) `dl/gated` → drive the merge (`devloop_merge`). A child in flight —
     implementer running, or a review running — drives NOTHING. Each clause NAMES the tickets it
     counts: the 2026-11-25 livelock was an identical, unnamed "2 tickets startable" that named
     an impossible action (an in-review ticket counted as startable). All four clauses are
     *unbounded* (the harness invariant) and never bump the bounded counter. **Repeat breaker**:
     consecutive settles against an UNCHANGED drive state (stable fingerprint over the four clause
     lists, running/cap, fast-check and tree-dirtiness) block at most `DRIVE_REPEAT_LIMIT` = 3
     times, after which the gate passes and emits a console AUDIT line — an identical repeated
     message must not livelock the session; any change to the drive state re-blocks (count
     restarts). State: per-repo `devloop-stop-drive` next to the counter file, CLEARED on the
     passed settles that evaluated the drive (the K-cycle release or a settle where no clause
     drives) — a drive state that vanishes and later returns under the same fingerprint
     restarts the K-cycle from block 1 rather than inheriting the stale count. A gaveUp pass
     (exhausted red fast-check / dirty clause) gave up before the drive classification and
     leaves the state INTACT: the identical fingerprint that returns continues the cycle
     (n=K → release) instead of re-burning the full 3-block cycle. Settles when no
     clause names a ticket. This makes "continues coding while there are requirements" a
     property of the harness, not of the model's discipline.
- **Format-on-edit** (`tool_result`): after a successful `write`/`edit`, if `format` is configured
  and the file matches `format_extensions`, run the format command on that file (`{file}` = path).

Extension hygiene: handlers report errors loudly (fail-closed where a safety decision is involved);
no long-lived processes started in the factory — the ONE sanctioned exception being the liveness spec's auto-started `scripts/multipi-watch.sh --daemon` (spec `2026-11-15-orchestrator-liveness.md` §4: single-instance via pidfile + lockfile, TUI sessions only, idempotent spawn, serves the NEXT session, not a per-child process); state file writes atomic; cleanup idempotent.

### 2.3 Scripts (ported, shell, shellcheck-clean)

| Script | Job | Carried over from reference |
|---|---|---|
| `heavy.sh` | Machine-wide queue: `heavy.sh <cmd>` waits for one of `heavy.slots` (default 2) `flock`ed slots in `${MULTIPI_LOCK_DIR:-${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/multipi-heavy-slots}` (`MULTIPI_LOCK_DIR` replaces the whole directory; `TMPDIR` or `/tmp` is the fallback parent), optional systemd user-scope memory cap (`heavy.memory_max`), per-slot port env (`port_env/base/step`), stale-temp cleanup. | Yes, near-verbatim. |
| `gate-train.sh b1 b2 ...` | Stack branches in the gate worktree, run configured checks once on top; heavy checks via `heavy.sh`; parse `summary` regexes; write log to `logs_dir`; post nothing (no identity mode). Exit: 0 green, 1 red (incl. gate_setup failure), 2 usage/config, 3 rebase conflict (branch named). | Yes, near-verbatim. |
| `merge-train.sh b1 b2 ...` | Replay each branch on current base; assert tree equality with the gated tree; push; open PR from notes file (leading `#` stripped); squash-merge exactly that head; delete branch. Exit: 0 ok, 2 usage/config, 3 replay conflict, 4 tree differs (re-gate), 5 notes missing, 6 branch changed since gate, 7 PR not merged / gh failed, 8 not gated green. | Yes, minus identity-mode status/approval code (no exit 9). |
| `paths.sh` | Resolve `notes <branch>` / `logs` paths (`~/.multipi/<repo>/{notes,logs}`, or configured). | Yes. |
| `doctor.sh` | Prerequisites (git ≥2.31, gh logged in, jq/python3, flock), resolved paths, config sanity. | Yes. |
| `lib/common.sh` | Shared config reading (jq with python3 fallback) and helpers. | Yes. |

## 3. Roles

Prompt files in `agents/`, each with YAML frontmatter (`name`, `description`, `tools`, optional
`model`) + system-prompt body, loaded by `dispatch` (project `.pi/agents/<role>.md` overrides the
bundled one).

| Role | Tools | Brief (ported, identity sections removed) |
|---|---|---|
| `implementer` | all defaults | One ticket, end to end, in its own worktree. Ground rules (work only in worktree; never base branch / force-push / PRs; no secrets or personal identifiers ever; fakes and sandboxes only, nothing that spends money or touches production). Test-first: every acceptance criterion → named test, confirmed failing for the right reason, then smallest implementation, small Conventional Commits `Refs #n`. Targeted tests + fast check only — never the full suite; one unavoidable heavy run goes through `heavy.sh`. Spec silence → simplest option + `docs/DECISIONS.md` entry, continue. Push when green; write the PR notes file (title line, Summary, `Closes #n`, Decisions, Test evidence). Resumes from `git status`/`git log` on re-dispatch. Report ends with `STATUS:` line (§6.3). |
| `code-reviewer` | read, grep, find, ls, bash | Strict, independent review of one branch diff vs base: read every changed file in full + callers; correctness vs every acceptance criterion (name each unmet); safety/data; tests check behaviour and are deterministic; clean code; simplicity. Reproduce suspected bugs with throwaway tests, record, delete — tree ends clean, never commits. Deeper safety checklist (guards + refusal tests, idempotency, validation, audit logging, boundary/refusal coverage) when the diff touches money, orders, auth, secrets, deletion, migrations. Runs targeted tests + fast check only. Output: Must fix / Should fix lists + `VERDICT: APPROVE|CHANGES REQUIRED`. |
| `verifier` | read, grep, find, ls, bash | Read-only audit of a real run's outputs against the ticket's expectation: spot-check data, invariants, logs; report anomalies with evidence. Never modifies anything. |

The review loop is mechanical: CHANGES REQUIRED → re-dispatch the same implementer with the
must-fix list verbatim → re-review until APPROVE. Never skipped because the implementer
self-reviewed; never merged on anything but a final APPROVE.

## 4. Loop & state

Phase is tracked **by GitHub issue labels** — the only loop state; no local ticket store:

```
open → dl/in-progress → dl/in-review → dl/approved → dl/gated → dl/merged (issue closed)
        └────────────── dl/blocked (any phase; with a comment explaining why and what unblocks it)
```

Flow (owned by the `devloop` skill):

1. **Tickets.** One issue per work item of the spec's breakdown: acceptance criteria as a
   checklist, `Depends on #n`, labels. Spec lives in git (e.g. `docs/spec/`), committed and pushed.
2. **Schedule.** Up to `heavy.slots` implementers at once (default 2), one ticket each; a ticket starts when its dependencies
   are merged (or may stack on a dependency's pushed branch). Pair tickets that touch different
   areas. After every merge or report, start the next ticket immediately — no pausing to report.
3. **Implement.** `devloop_dispatch {role: implementer, ticket}` (parallel tool calls give the
   concurrency; the tool enforces the cap).
4. **Review.** On green report + pushed branch: `devloop_dispatch {role: code-reviewer, branch}`.
   Loop to APPROVE per §3.
5. **Gate.** One or more approved → `devloop_gate [b1 b2 ...]` in merge order (heavy job; the
   orchestrator continues other work while it runs where practical).
   - GREEN → merge.
   - RED → never merge. Re-run once (flake vs failure). Still red → bisect the train (half, then
     rest), send the culprit's log excerpt to its implementer, gate the rest without it, issue for
     a real flake.
   - CONFLICT at bn → drop it, gate/merge the rest, implementer rebases on the new base, re-gate.
6. **Merge.** `devloop_merge [same branches, same order]`. Base moved (exit 4) → re-gate first.
   Afterwards: remove merged worktrees, comment on issues, then CLOSE MANUALLY — the orchestrator runs
   `gh issue close <n> --comment …` once the squash merge is confirmed. Closing is NOT automatic via the PR's
   `Closes #n` body (the close keyword only fires on MERGE), and the delete-then-push rebase path is a trap:
   deleting a branch with an open, unmerged PR closes that PR without merging (an already-merged PR is
   unaffected by branch deletion); a PR closed that way must be reopened (or re-created) and re-merged before
   its issue is closed (observed on #55). Start next tickets.
   Stacked branches rebase `--onto` after the lower merges, never carrying foreign commits.
7. **Run & verify.** A merged ticket that adds/changes a job: run it for real (background if long),
   record result on the issue, `devloop_dispatch {role: verifier}` on the outputs. Deploy only when
   the user is not actively using the system.
8. **Decide & stop.** Spec silence → decide, log, continue. Stop and ask Paul only for:
   missing/rejected credentials; a paid action above the project cost cap; a spec contradiction
   where both readings change stored data or relied-upon behaviour; anything unsafe or
   irreversible (production data, real money/orders, deleting history, security settings).
9. **Talk.** Plain language, lead with the result, no internal jargon. Ask only when the answer
   changes what happens; ask everything needed at once. No secrets or personal identifiers in repo,
   commits, issues, PRs or prompts.

Restart-recovery: on session start the skill reads AGENTS.md, the spec, `.devloop.json`,
`docs/DECISIONS.md`, runs `doctor.sh`, then `devloop_status` to find work in flight (labels,
worktrees, state file) before starting anything new.

## 5. Project config: `.devloop.json`

Repo root, committed. Same keys/defaults as the reference (state dir renamed to
`~/.multipi/<repo>/`): `base_branch` (main), `remote` (origin), `fast_check`, `format` +
`format_extensions`, `checks[]` (`{name, command, heavy, summary}` or plain string; required for
the gate), `gate_setup`, `gate_worktree` (default `../<repo>-gate`), `notes_dir`, `logs_dir`,
`heavy.{slots=2, memory_max, port_env, port_base=8600, port_step=10, clean_temp=[], clean_temp_minutes=120, poll_seconds=10}`,
`stop_gate.{require_clean_tree=true, max_blocks=5}`, `merge.{method=squash, delete_branch=true}`, `worktree_dir` (default `<state_dir>/worktrees/<repo>`; relative resolves against the repo's parent), `child_silence_minutes` (default 30 — the child-output watchdog), `orchestrator.tool_timeout_minutes` (default 45 — the devloop_* tool-call bound; spec 2026-11-15 §2), `cleanup.stale_days` (default 14 — read by `scripts/cleanup-worktrees.sh`), `policy.{posture=allow, repos=["self"], secondaries=[], token_ttl_minutes=10}` (permission-policy spec §11-P1; the rule ARRAYS live in the sibling permissions.json), `factory` ("collaborative" | "dark", default collaborative — a preset that only sets defaults; an explicit option always wins), `scenarios` (block present ⇒ store on in any mode; `false` ⇒ off — the only off-switch; spec 2026-11-01 §1/§2), `github.repo` (default from remote URL), `deploy`, `review.max_followup_depth` (default 2 — per-ticket should-fix re-dispatch count before the review tail is ACCEPTED and parked in the per-area `Polish backlog — <area>` ticket; must-fix rounds never count; ticket #105).

## 6. Child-process protocol

### 6.1 Spawn

`pi -p --no-session --mode json [--model m] [--tools t,...] --append-system-prompt <role.md>`,
`Task: <brief>` as the prompt, cwd = worktree, `stdio` pipes; stdout consumed as newline-delimited
JSON events (`message_end`, `tool_result_end`) for streaming + usage aggregation. Model defaults to
the parent session's model and thinking level (overridable per agent frontmatter). Aborts:
`ctx.signal` (parent Ctrl+C or `devloop_cancel`) → SIGTERM, SIGKILL after 5s. Invocation resolution
follows the pi subagent example (re-execute `process.argv[1]` when it is the pi entry script).

### 6.2 Context a child builds from

Role system prompt + the worktree's AGENTS.md (injected by the child's own pi startup) + the ticket
(`gh issue view`) + spec sections it cites. Nothing about sibling tickets beyond what the brief says
(files other agents are editing — avoid them).

### 6.3 Report protocol

Every child's final message ends with:

```
STATUS: DONE
```
or
```
STATUS: BLOCKED — <one-line reason>
```
preceded by the role's report body; a `## Questions` section (may be empty) lists anything needing
the orchestrator or the user. `DONE` with open questions is allowed: the orchestrator re-dispatches
with answers embedded, or escalates. `BLOCKED` → ticket labelled `dl/blocked` + explanatory issue
comment; the stop-gate won't spin on it; the orchestrator reports to the user.

### 6.4 In-flight changes & interruption

- Global: Ctrl+C kills all running children (signal propagation).
- Selective: `devloop_cancel {ticket}`.
- Requirement change in flight: edit the issue (source of truth) → cancel → re-dispatch. The
  resumed child re-reads the ticket first; invalidated partial work is discarded per brief and the
  decision logged in `docs/DECISIONS.md`. Audit trail = issue history + commits + decisions log.
- The user watches children live (streamed tool calls/text) and can message the orchestrator
  mid-run; it reaches the orchestrator at the next tool boundary. Granularity is per-ticket.

## 7. Error handling summary

| Failure | Behaviour |
|---|---|
| Dispatch spawn/exec failure, `stopReason: error` | Structured error to orchestrator (stderr tail + exit code); slot freed; ticket stays `dl/in-progress` for re-dispatch. |
| Child reports BLOCKED | Label `dl/blocked`, comment issue, escalate if user input required (stop-condition path). |
| Gate red | Never merged; re-run once; bisect; issue for real flakes. Logs in `logs_dir` always kept. |
| Gate/merge conflict | Branch dropped from train; rest proceed; implementer rebases; re-gate. |
| Merge tree mismatch / base moved | Branch aborts cleanly (exit 2 / 4); nothing merges silently; re-gate required. |
| Stop-gate exhaustion | Gives up after `max_blocks` consecutive blocks, says so on stderr→model, allows the stop; expects an issue describing the blocker. |
| Extension handler errors | Reported by pi, fail-closed where a safety decision is involved (e.g. format hook failure does not corrupt the file; stop-gate failure → allow stop, report error). |
| Restart mid-loop | `devloop_status` reconstructs phase from labels + worktrees + state file; stale state-file entries (dead pids) are pruned on read. |

## 8. v2 options (documented, not built)

1. `test-engineer` role: tests authored blind from acceptance criteria before implementation;
   implementer commits them. Trigger to reconsider: reviewers finding weakened tests in practice.
2. Live steering: children kept as RPC sessions, mid-turn requirement deltas pushed to a running
   child. Trade-off: persistent state + more machinery vs the clean cancel/resume semantics of v1.
3. Other ticketing backends: adapter behind the orchestrator's narrow ticket vocabulary.
4. Per-role GitHub identities (apps/rulesets/status gates) from the reference.

## 9. Repository layout

```
extension/index.ts        # entry: registers tools, hooks
extension/src/config.ts   # .devloop.json parsing + defaults + validation
extension/src/dispatch.ts # child spawn, state file, concurrency cap, brief assembly
extension/src/gate.ts     # gate-train wrapper + result parsing
extension/src/merge.ts    # merge-train wrapper + result parsing
extension/src/status.ts   # derived snapshot
extension/src/stopgate.ts # agent_before_settle logic
extension/src/formatter.ts# format-on-edit hook
agents/                   # implementer.md, code-reviewer.md, verifier.md
skills/devloop/SKILL.md   # orchestrator workflow
skills/devloop-setup/SKILL.md
scripts/                  # heavy.sh gate-train.sh merge-train.sh paths.sh doctor.sh lib/
templates/                # devloop.json, AGENTS.md skeleton, DECISIONS.md
tests/                    # smoke.sh + fakes (fake-gh, fake-pi)
Makefile                  # check: tsc --noEmit, shellcheck (skip w/ notice if absent), tests/smoke.sh
README.md
```

Install into a target project: the extension + agents + scripts + skills (a small `install` step
or pi package; decided during implementation). This repo is its own first installed instance
(dogfood: the build-out tickets of multipi itself live as GitHub issues on this repo).

## 10. Testing

- **Type level**: `tsc --noEmit` over extension + src (types imported from
  `@earendil-works/pi-coding-agent`).
- **Shell**: shellcheck over all scripts (Make target degrades to a warning when the binary is
  absent — Paul installs it; the loop does not silently skip).
- **Smoke** (`tests/smoke.sh`, offline): throwaway repo + local bare origin + `fake-gh` (records
  issues/PRs/labels to a JSON file) + `fake-pi` (emits scripted JSON events: tool calls, final
  report with STATUS line, usage; honours SIGTERM; configurable failure modes). Covers:
  - worktree/branch/port/notes-path computation in `dispatch`;
  - concurrency cap: the dispatch beyond `heavy.slots` refused with the in-flight list; re-dispatch of a
    cancelled ticket reuses the existing worktree (no duplicate branch error); state-file staleness
    pruning (dead pids pruned on read);
  - cancel kills the fake child and frees the slot;
  - resume: re-dispatch after cancel produces a fresh child in the same worktree;
  - gate green / red (log kept) / conflict drop-out; heavy queue (3 jobs on 2 slots);
  - merge order + tree-equality rejection + base-moved (exit 4);
  - PR opened from notes file (fake-gh asserts title/body, `Closes #n`);
  - stop-gate: fast-check red forces continuation, exhaustion allows stop, blocked labels exempt
    from loop-drive.
- **Dogfood**: after the smoke suite passes, the remaining polish tickets of multipi itself are run
  through the loop on this repo.

## 11. Delivery sequence (informative; the implementation plan will refine)

1. Skeleton: repo layout, config module, `doctor.sh`, templates; `make check` green.
2. Scripts: `heavy.sh`, `gate-train.sh`, `merge-train.sh` + smoke tests with fakes.
3. Dispatch: spawn protocol, state file, cap, cancel, brief assembly + tests with fake-pi.
4. Gate/merge/status tools; hooks (stop-gate 3-way, format-on-edit) + tests.
5. Role prompts + skills; manual end-to-end pass on a trivial ticket in a scratch repo.
6. Dogfood bootstrap of this repo; loop-driven completion of remaining tickets.

---

## Addendum 2026-10-29 — self-seeding and steering (analyst role)

The loop must not require a human-pre-populated board, and operator feedback during a
session must become tickets without leaving the loop.

**Role: `analyst`** (`agents/analyst.md`)
- Tools: `read, grep, find, ls, bash`. Bash is inspection-only; mutating `gh`/git calls are
  forbidden by the role prompt and produce no loop state.
- Disposition: free-form like the verifier — NO ticket required, consumes NO implementer
  capacity slot, runs at the repo root (read-only).
- Two modes via `devloop_dispatch` params:
  - `spec: "<path>"` — decompose the spec into a complete ordered ticket plan.
  - `focus: "<text>"` — turn operator feedback into 1–3 tickets.
- Key: `analyst-<slug>` (slug = `branchSlug(basename(spec))` or `operator-feedback`); a second
  concurrent analyst for the same slug is refused (busy), terminal re-runs reuse the key.

**Deliverable contract** (brief: `assembleAnalystBrief`)
- Plan written to `<notesDir>/tickets-<slug>.md` (outside git) AND repeated verbatim in the
  report (the report is what the orchestrator tool call returns).
- Per-ticket block: imperative title (≤10 words), `Why` (anchored in spec/feedback), falsifiable
  `- [ ]` acceptance criteria, `Depends on: <earlier title | none>`, `Size: S|M`; plan ordered by
  dependency; closing `## Out of scope` list (deliverable, not afterthought).
- Dedupes against `gh issue list --state open` before planning.
- Report contract: `STATUS: DONE` / `STATUS: BLOCKED — <reason>` (blocked spec ⇒ orchestrator
  stops for a human decision).

**Ticket creation stays with the orchestrator** (deliberate): the analyst proposes, the main
session disposes — `gh issue create` in plan order, resolving `Depends on` titles to numbers,
Out-of-scope commented on the first ticket. Rationale: an unattended child inventing scope is
the failure mode the loop exists to prevent; the human-auditable unit is the ticket, and exactly
one component owns its creation.

**Phase 0 (skill §0.5/§1.1)**: no open tickets + spec exists ⇒ dispatch analyst on the spec ⇒
raise the planned tickets ⇒ continue. The user never pre-populates the board.

**Steering (skill §8)**: any user report/request in session becomes a ticket the same turn —
direct `gh issue create` (single obvious item, body carries a `## Reported` section quoting the
user verbatim) or analyst `focus` mode (multi-item/ambiguous), then triage: reproducible defect
⇒ dispatch now; enhancement ⇒ queue; judgement needed ⇒ `dl/blocked`. No live messaging into
running children (unchanged).

## Addendum 2026-11-01 — pause, visibility, child isolation, watchdog

Observed in live operation and added without changing any pinned contract above (label
vocabulary, exit codes, state-file shape, gate/merge semantics all unchanged).

**`devloop_pause` — operator checkpoint.** Interrupts every running child (SIGTERM to the
whole process tree; worktrees and branches kept), writes `HANDOFF.md` to the notes dir
(per-child positions — ticket, branch, elapsed, worktree HEAD, dirty-file count — plus the
open-board snapshot at that instant), and comments each interrupted ticket with a one-line
operator note. Bounded 15 s kill-wait; children that do not die are reported as laggards.
Resume is a fresh session: skill step 0.3 reads the handoff and re-dispatches the listed
children (same ticket → same worktree). `buildHandoff` is pure and unit-tested.

**Agent visibility (TUI).** While any child runs, a below-editor widget shows one line per
child (`● implementer #2 · 12:03 · tok 132k · $1.44 · bash: npm test:unit`), refreshed every
second; `/devloop-agents` opens a browse panel (↑/↓ select, PgUp/PgDn scroll the selected
child's event ring, `q` close). Data comes from an IN-PROCESS registry (`childreg.ts`) fed by
`spawnAndTrack` — children run in the orchestrator's process, so their live progress is
directly observable; the registry is bounded (40-event ring per child, 8 finished entries)
because it is UI data, not truth. Renderers are pure and unit-tested.

**Child status streaming.** `spawnPi` accumulates turns/tokens/cost/current-activity from the
child's NDJSON stream and emits tool updates on every completed turn plus a 30 s heartbeat
(rate-limited to one per 20 s while events flow), rendered as
`[role mm:ss · tok N · $C · activity]` in the dispatch tool output.

**Child isolation (`MULTIPI_CHILD`).** `spawnPi` sets `MULTIPI_CHILD=1` in the child's env;
the extension registers NOTHING (no tools, no hooks) when it is present. Rationale (observed
live): an analyst child that loaded the loop sat in the stop-gate's "startable + free slot"
continue loop for 30+ minutes after delivering, and the tools would have let a child dispatch
grandchildren. Children are executors; only the orchestrator drives.

**Watchdog (`child_silence_minutes`, config, default 30).** A child whose stream produces no
OUTPUT for that long is killed as a whole process tree (SIGTERM, SIGKILL after a 15 s grace),
recorded as crashed with `errorMessage: WATCHDOG: no child output for Nm (last activity: …)`
and exitCode 124; the ordinary crashed-entry recovery re-dispatches it. The metric is stream
silence, not wall time — a chatty 4-hour child is fine. Rationale (observed live): a child
wedged inside one tool call ran 10+ hours with nobody noticing.

**Process-tree discipline.** Children are spawned `detached` (own process group; pgid ==
child pid) so their entire descendant tree is signallable as one unit:
- abort/cancel/pause/watchdog kill the GROUP, not just the child;
- every child EXIT sweeps the group: survivors get SIGTERM, then SIGKILL after 5 s, and the
  report notes how many orphaned subprocesses were reaped;
- the orchestrator registers an `exit` hook that SIGKILLs every still-live child tree, so
  "Ctrl+C kills everything" is true (hard kills bypass hooks; residue is what step-0
  recovery finds).
- Settlement is driven by the child's `exit` event, NOT `close`: a leaked grandchild (an
  abandoned browser) inherits the child's stdio and holds the pipes open, so `close` would
  never fire while the child is long dead. `close` remains the fast path; a 150 ms
  post-exit fallback settles (and sweeps) if the pipes stay held.

**Report classification.** Dispatch entries are classified ONE UNIFORM way, anchored on the
report's LAST non-empty line checked against the role's contract: implementer / scenario-writer /
analyst / verifier end with `STATUS: DONE` / `STATUS: BLOCKED` (blocked → `blocked`), the
code-reviewer ends with `VERDICT: APPROVE` / `VERDICT: CHANGES [REQUIRED]` (both a finished
job → `done`). Marker mentions anywhere else in the body (quotes, documented contracts) can
never decide; a report lacking a terminal marker is `crashed`. History: reviews were first
classified on the implementer's `STATUS` contract (every successful review recorded `crashed`,
observed live in two projects), then on WHOLE-TEXT scans (an analyst plan quoting
`STATUS: BLOCKED` as documentation was recorded `blocked`, observed live 2026-11-06, ticket
#22); state consumers must never be lied to.

**Worktree lifecycle.** `worktree_dir` (config; default `~/.multipi/<repo>/worktrees/<repo>`,
absolute / `~/` / relative-to-repo-parent) holds all issue worktrees
(`<dir>/issue-<ticket>`) and, by default, the gate worktree (`<dir>/gate`). Re-dispatch
reuses the worktree recorded in the dispatch entry. `devloop_merge` removes each merged
branch's worktree when its tree is clean (dirty ⇒ kept and reported). `scripts/
cleanup-worktrees.sh [--apply] [repo]` collects ticket-worktree litter with consent semantics (dark-factory
spec §1/§6): without `--apply` it prints removal candidates as DRYRUN and deletes nothing; with `--apply` it
removes them (exit 0 done, idempotent; 2 usage/config). Candidates are CLEAN worktrees whose branch is gone
from the remote AND whose tracked work is done or abandoned: CLOSED (a PR is MERGED — the work has landed;
the PR query is `pr list --head B --state all`, because the gh CLI defaults to the open state and would
hide every merged PR — or the branch's ticket is closed without a live PR) or STALE
(no live PR, no open issue, last commit older than `cleanup.stale_days`, default 14). A branch number
counts as a ticket only when that number is present in the tracker's open+closed issue set; a bare number
that matches no ticket (e.g. `chore/2026-backup`) is not one and falls into the STALE bucket. An OPEN issue
always wins over every removal reason. Classification is fail-closed: any tracker query failure (missing or
unauthenticated gh, a failed issue-list fetch, a failed per-branch pr query) keeps the worktree as
`cannot classify` — a failure is never read as `does not exist`. It keeps everything else
with a stated reason.

## Addendum 2026-12-17 — the implementer capacity split (ticket #287)

The capacity claims above predate the split and stay as written. This body is history; the living spec (`docs/SPEC.md`) is the rebuild source of truth. `heavy.slots` sized two limits at once: the in-flight implementers and the machine-wide heavy test jobs. The two costs differ. An implementer is a pi child served by the operator's model servers; a heavy job loads the machine. Ticket #287 splits them.

The new `implementers.max` defaults to `heavy.slots`, so existing configs behave the same. It is the implementer capacity of `devloop_dispatch`, the stop gate and the board census. The plan-loop ticket review and the ledger slice cap (2 ×) follow it too. `heavy.slots` is now only the heavy-job limit of `heavy.sh` and the gate. This repository sets `implementers.max` to 3 and keeps `heavy.slots` at 2.
