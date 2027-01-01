# multipi — system specification (living spec, current state)

Status: live. This document is the **rebuild source of truth** for multipi: the single
human- and agent-readable description of what the system IS today — enough to rebuild it from
scratch. It consolidates the four dated design specs, the post-shipping addenda and the
`docs/DECISIONS.md` learnings into one coherent current-state document.

Relationship to the other documents:

- `docs/superpowers/specs/*.md` — **history**: the four dated specs are the audit trail of
  *why* the system became this (design, dark factory, permission policy, orchestrator liveness).
  They are superseded here descriptively, not destructively — never rewritten except by a
  documented drift fix.
- `docs/LEARNINGS.md` — the operational lessons (symptom → root cause → prevention → pin).
- `docs/DECISIONS.md` — the decision log (spec-silent choices).
- `AGENTS.md` — how to work in this repo: the working rules, plus pointers into this spec.

**Freshness discipline (pinned):** if a change alters a contract surface — a control-plane tool,
a loop label, a script exit code, a `.devloop.json` key, or the child protocol — update this
document in the same change. The freshness check (`tests/unit/spec-freshness.test.ts`, part of
the `unit` check that the batch gate runs) asserts this document against the code on the
already-pinned surfaces (tool names, label vocabulary, exit tables, config keys, the dispatch
parameter cell, the roles' tool sets, the environment-seams inventory) and is red on drift. Grow it: a new pinned surface joins the test as it gains
ground truth.

## 1. What multipi is

multipi is an autonomous multi-agent development loop for the **pi** coding agent: one
orchestrator pi session drives one-shot role children: implementer and code-reviewer in the
ticket's isolated git worktree, analyst / scenario-writer / verifier at the repo root (the
verifier only leaves it for an explicit `worktree`) — plus the stage-spawned scenario-judge of
the dark-factory gate (running in the gate worktree); the dispatched children's branches are
reviewed independently, gated in batches, and squash-merged in order. GitHub issues are the tickets;
issue labels are the loop state; the deterministic scripts and structured extension tools are
the hands.

Core invariant: **the model orchestrates; the machine decides.** Reliability lives in
deterministic scripts and structured tools; the LLM schedules, interprets and reports. The loop
*continues coding while there are open, unblocked requirements* and stops only for the stop
conditions (credentials, spec contradictions that change pinned contracts, unsafe/irreversible
actions).

Before a stop, the orchestrator applies the **absorb-or-block filter** — rule #1 of the repo's
`LOOP-RULES.md`, the committed process-rules file at the repo root (beside `.devloop.json`): a
finding, review verdict or open debt stops the loop ONLY IF continuing would fundamentally
impact the system design or change the spec in a meaningful way; otherwise the debt is absorbed
through an existing abstraction (a config knob or seam, a `docs/DECISIONS.md` deviation with a
named owner, an owning ticket, a documented limitation) or taken as the cheapest reversible
step. Every escalation cites a `LOOP-RULES.md` rule ID or wears the tag "ruleless — genuine
uncertainty"; the ruleless tag is itself the trigger to ask (§4 carries the check). The filter
refines the stop conditions; it does not remove them.

Operating modes: `"factory": "collaborative"` (default — a human reviews outcomes) and
`"dark"` (dark factory — holdout scenario gates plus a role guard stand in for human diff
review; spec `2026-11-01-multipi-dark-factory.md`). This repository is its own first installed
instance (dogfood): `.devloop.json` is committed and the loop runs on this repo's own tickets.

## 2. Architecture

Three layers, each independently testable, plus the operator console:

| Layer | Where | Job |
|---|---|---|
| Skills | `skills/` (installed to `.pi/skills/`) | `devloop` — the orchestrator workflow (ticketing, scheduling, review, gate, merge, verify, stop conditions under the absorb-or-block filter); `devloop-setup` — bootstrap a project. |
| Extension | `extension/` (installed to `.pi/extensions/multipi-devloop/`) | TypeScript, erasable-only syntax, `tsc --noEmit`, no build step (Node 24 type stripping). Registers the seven control-plane tools and the hooks (§3, §4). Only `tools.ts` and `index.ts` import pi types; every `src/` module they delegate to is pure node (testable without pi). |
| Scripts | `scripts/` (bash 4+, `set -u`, shellcheck-clean) | The deterministic hands: heavy queue, gate/merge trains, cleanup, scenario stage, spec ledger, maintenance branch writer, doctor, install, operator console, permission classifier. Exit codes are pinned contracts (§12). |
| Roles | `agents/` (installed to `.pi/agents/`) | System-prompt files per role (frontmatter: `name`, `description`, `tools`, optional `model`, and for project roles `contract` / `cwd` / `inputs`, §8); the project layer shadows the bundled copy and may add roles. |
| Console | `scripts/multipi` (dispatcher) + `scripts/multipi-*.sh` | Operator surfaces: status, board, interrupt, watch daemon, doctor (§11). |

Install layout: `scripts/install.sh <repo>` copies scripts/ into the target's `scripts/`. The
extension (self-contained, with its own `agents/` fallback copy), roles and skills go into the
target's `.pi/` tree. `templates/style.md` — the plain-language style block every brief carries
(§8) — goes into the target's `templates/` dir. Targets become self-contained and re-install is
a sync. Every successful run ends with a provenance stamp: `.pi/MULTIPI-STAMP` in the target carries
the source commit oid, the UTC install time and the installer version (ticket #428); a re-run
overwrites it. The stamp is the record the doctor's advisory note reads (§11). In THIS repo the installed `.pi/` copies are
byte-identical mirrors of their sources, pinned by `tests/unit/installsync.test.ts`.

Where state lives (everything is derivable; nothing is stored that cannot be reconstructed):

- Issue tracker: tickets, labels (the phase), comments (the audit trail).
- `$MULTIPI_HOME/<repo>/` (default `~/.multipi/<repo>`, seam `MULTIPI_HOME`): `dispatch.json`
  (dispatch-state entries), `reports/<key>.md` (child report files — the default place; `reports_dir` can move the folder, as `notes_dir` moves the notes, §6 "Session folders"), `stages.json` (the review-stage records, §8), `review-overrules.json` (the overruled code reviews, §3), `plan.json` (the plan record, §8 "The plan loop"), `roles-base/` (the project role files as committed on the base
  branch — a cache, rewritten at every role discovery), `watch-stall.json`
  (the watchdog's zero-progress streak counter: last observed artifact mtime + tick count —
  ticket #157; lost or corrupt ⇒ the baseline restarts), `loop-holds.json` (the DECLARED
  orchestrator holds: `[{tickets, reason, heldAt, blocker}]` — the stop-gate withholds held
  tickets from its dispatch nudge and the board surfaces them; ticket #164; missing/corrupt
  or entries without a positive blocker read as no holds), `gate-last.txt` (the last-gate
  artifact, one line `result=green|red ts=<ms> detail=… logdir=… branches=<csv>` — the
  `branches` field (ticket #176) names the train's branches so the stop-gate and the board can
  represent the TRAIN state), `merge-followups.json` (the pending merge bookkeeping —
  `{"<ticket>": {branch, mergedAt}}`: tickets whose `dl/merged` label or close failed at
  `devloop_merge`; `devloop_status` retries each until the issue is closed and labelled, and
  the dispatch dependency check reads the ledger as a local "merged" answer — ticket #186),
  `ledger-pending.json` (the queued `(new)` enhancement rows — `[{text, under}]` — that
  `scripts/ledger.sh add` parks for the next seed/tickets branch to write and clear,
  ticket #188), `notes/`, `logs/`,
  `worktrees/<repo>/` (issue worktrees `<dir>/issue-<n>` + the gate worktree), `scenarios/`
  (scenario store, dark mode).
- Repo git common dir: `devloop-stop-count` (stop-gate counter, never committed). The
  stop-gate drive state rides beside it: `devloop-stop-drive` (clause key → nudge count) and
  `devloop-stop-fires` (clause key → epoch ms of the last delivered nudge, #472) — never
  committed; a new orchestrator session clears both.
- Runtime dir (`${MULTIPI_LOCK_DIR:-${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/multipi-heavy-slots}`): machine-wide
  heavy-job slot locks. `MULTIPI_LOCK_DIR` replaces the whole directory; with no
  `XDG_RUNTIME_DIR`, `TMPDIR` or `/tmp` is the parent.

Testing: fully offline — `make check` (tsc + unit tests, smoke, hygiene, shellcheck) runs with
no network and no real GitHub; `tests/fake-gh` and `tests/fake-pi` are the stand-ins. A test
that needs the network is a design smell, not a flake.

## 3. Control-plane tools

Seven tools, underscored names (no dots: the OpenAI function-name grammar rejects a dot —
see `docs/LEARNINGS.md`, Kimi). The names live in one place —
`TOOL_NAMES`/`REGISTERED_TOOL_NAMES` in `extension/src/toolnames.ts` — shared by the
registration, the bounded-run labels, the provider grammar probe and the pins below.

| Tool | Parameters | Behaviour |
|---|---|---|
| `devloop_dispatch` | `{role?: "implementer"|"code-reviewer"|"verifier"|"analyst"|"scenario-writer"|"<project role>", stage?, ticket?, branch?, worktree?, task?, spec?, focus?}` | Spawns the role as an isolated headless child with its role prompt; the behaviour detail follows the table. Capacity: at most `implementers.max` in-flight implementers (default `heavy.slots`); a further dispatch is refused with the in-flight list. An unmerged dependency refuses the dispatch (`deps-unmerged`), resolved local-first and fail-closed, before any side effect. A drafted plan refuses implementers (`plan-pending`); a `stage` runs the configured review stage for the ticket or the plan. Fire-and-poll: a receipt lands at once; the report rides the next `devloop_status` late-report ledger. The `orchestrator.tool_timeout_minutes` bound remains as the preflight safety net only. |
| `devloop_cancel` | `{ticket}` | Kills one running child (SIGTERM to its process group, SIGKILL after the grace); the worktree and branch survive, a re-dispatch resumes. A pid<=0 entry (the spawn placeholder that never landed) is never signalled — `process.kill(0, …)` would target the caller's own process group; the cancel simply marks it interrupted (the same reclaim `pruneDead`'s grace applies later) and the result says so (#171; `devloop_pause` guards its kill sites identically). |
| `devloop_pause` | — | Operator checkpoint: terminates every running child (bounded 15 s kill-wait, laggards reported), writes `HANDOFF.md` to the notes dir (per-child positions + open-board snapshot), comments each interrupted ticket. Resume = fresh session reading the handoff. |
| `devloop_gate` | `{branches: string[]}` (merge order) | Local refusal first — `stage-pending`: a branch whose REQUIRED review stage is not satisfied for its current content (§8) is named with its stages, and nothing runs (no script, no check, no remote call of the gate). The refusal's remedy list follows the STATE (ticket #478): each pending stage names the escapes the current state offers — `pending`: re-dispatch, or the waiver; `overrule` is named UNAVAILABLE with its reason (no CHANGES verdict on record); `changes`: the implementer's fix round, `devloop_overrule`, or the waiver; `running`: wait for the report. Then wraps `scripts/gate-train.sh`: stacks the branches on the latest base in the gate worktree, runs every configured check once (heavy ones through `heavy.sh`) — plus, whenever `docs.prd` is set, the built-in `ledger` check on the stacked train (§6: a red ledger is a red check like any other, `ledger` in the failing list; unset ⇒ one skip line in the gate output and its log) — then the scenario stage (store on). Result: green / red (failing tail) / conflict (branch named) / error. |
| `devloop_merge` | `{branches: string[]}` (same order as the gate) | Wraps `scripts/merge-train.sh`: replays each branch on the current base, asserts the replayed tree is exactly the gated tree, opens the PR from the notes file, squash-merges, deletes branches and worktrees (clean ones). The squash subject is chosen by merge-train (ticket #430): the PR title — the branch's Conventional subject by the child protocol — or the branch's own first (oldest) non-synthesis commit subject when the title is absent or wears the gate's `stack:` synthesis, or the notes file's first line when a resumed run's remote head is already the synthesis; the PR-number suffix is composed, so the synthesized `stack:` subject never reaches the base. Refusals: replay-conflict / tree-differs / notes-missing / branch-changed / pr-not-merged / not-gated-green. On success the tool books the merge itself (ticket #186): every merged branch's ticket is labelled `dl/merged` and closed (the result names it); a label/close failure is reported as `MERGE FOLLOW-UP #<n>` and ledgred in `<state>/merge-followups.json` — the merge outcome never changes; `devloop_status` retries the ledger. |
| `devloop_status` | `{scope?: "focused"|"full"}` (default `"focused"`) | Derived snapshot for recovery and reporting: in-flight children, late reports (terminals since the last status, acked into the ledger), open tickets with `dl/` labels, dependencies, polish depth, last green gate record. Reclaims orphaned children (dead pid → `crashed`, slot freed) as it runs. Retries pending merge follow-ups (ticket #186) before rendering — each ledgred ticket is re-read from the tracker first (an operator's manual label/close completes it too), the missing bookkeeping is attempted, completed entries leave the ledger; the `## Merge follow-ups` section renders until the ledger is empty. The open-tickets table marks a merged dependency with `✓` (done = closed + `dl/merged`). The children TABLE renders per `scope` (ticket #167): `focused` (default) keeps current work only — in-flight children, anomalous terminals (`crashed`/`interrupted`/`blocked`, any age) and terminals within the last 48 h (legacy entries measure from `startedAt`) — with a note naming the hidden count; `full` renders the complete children history. An unknown scope is an error result (never a silent guess); every other section is identical, and the `dispatch.json` read path is untouched by either. The header prints the process-rules line `Loop rules: <path> (<n> entries)` — the `LOOP-RULES.md` path and its entry count; an absent file reads `(absent)` and never fails the status (ticket #452). |
| `devloop_overrule` | `{ticket, stage?, reason, waive?}` | The orchestrator sets aside a `CHANGES REQUIRED` verdict of a reviewer (ticket #185): the code review (no `stage`) or one `review` stage. Refusals (error results, nothing changes): a reason under 20 characters; a running implementer, code review or stage child of the ticket; no stored review, a review with no verdict, an `APPROVE`; an unknown stage; a stage whose state is not `changes` for the current content (so a verdict that does not exist cannot be overruled); a ticket comment that cannot be written. Effect: one ticket comment (`devloop: OVERRULED — …` with the reason and the path of the report that was set aside), then the record — a stage record gets the result `OVERRULED` and the reason (same fingerprint: a content change makes the stage `pending` again); a code review gets an entry in `<state>/review-overrules.json` bound to the sha256 of the stored report (a new review report ends it; a `VERDICT: OVERRULED` line that a child writes in its own report is no verdict). An overruled review counts as passed wherever the stored verdict is read (the implementer mission, the stop gate, the gate pipeline); an overruled stage is satisfied (§8). The tool sets no label, and it cannot overrule the batch gate, the scenario stage or the plan loop. With `waive: true` the tool WAIVES one review stage instead (ticket #478): the recorded escape from a stage the loop cannot satisfy — a role whose reports carry no parsable verdict line dead-ends the stage at `pending`, where overrule (a CHANGES-only ground) cannot reach. Refusals (error results, nothing changes): no `stage` (a waiver needs its stage); a stage whose state is not `pending` or `changes` for the current content; content that cannot be fingerprinted (an unresolved stage variable or an unresolvable branch ref — a waiver cannot bind to content that does not resolve, so fix the branch ref or the stage's variables first). Effect: one ticket comment (`devloop: WAIVED — …` with the reason), then the record — the stage record gets the result `WAIVED` and the reason (same fingerprint: a content change makes the stage `pending` again); the waived stage is satisfied (§8) and re-dispatch reads `waived by the orchestrator for this content`. |

**The dispatch tool in detail (ticket #287).** `role` is a plain string validated in the handler, never a per-session enum (the provider grammar). Any discovered role (§8) is accepted; an unknown name is an error result listing the known names. `scenario-judge` is refused — the stage spawns it. A project role takes the generic path: `ticket`, `task`, `spec` or `focus`, the generic brief, and no implementer slot. Its key is `<role>-<ticket>`, or `<role>-<timestamp>` without a ticket.

An implementer dispatch is refused with `plan-pending` while a ticket plan is drafted and not approved (§8 "The plan loop"). With `stage` the role comes from the configured stage; a differing `role` is an error. A `ticket` or `plan` stage takes no ticket and runs the plan loop's review; `skipped` and `already approved` return at once with no child. Fire-and-poll returns a receipt immediately: key, branch, worktree, the notes and report paths, the duration hint. The child runs in the background; the report lands on the next `devloop_status` late-report ledger, presented exactly once. The watchdog wakes the session when a report lands.

Capacity reads `implementers.max` (default `heavy.slots`) from the config, counted over the dispatch state file, so a restart keeps it. A dependency counts as done only when its ticket is MERGED — closed and carrying `dl/merged` — or its implementer is in flight (the stacking allowance). An implementer whose ticket has an unmerged dependency is refused with `deps-unmerged`. The refusal names each dependency and its state (`open` or `closed, not merged`), and precedes any worktree, branch or label side effect.

Resolution is local-first: the dispatch state answers first (a running implementer entry, the merged-train record `<state>/train-green.txt`, the merge follow-ups ledger `<state>/merge-followups.json`). The tracker is queried only for dependencies the state cannot answer. A dependency neither can answer refuses the dispatch: fail-closed — an unreachable tracker is never a pass. Branch, worktree, port range, notes path and brief are computed deterministically from the ticket. Local refusals (busy ticket, capacity, startability with the scenario store on) precede any remote call.

**Dispatch prose warning (#209).** The implementer dispatch lints the ticket body when `prose` is on (plain-language spec §4.4, #209). A receipt with findings carries a `WARNING prose` block. It names the finding count and shows at most the first 5 findings. Each finding renders as `line <n> <rule>: <quote>`.

Findings sharing one rendered line carry a `[hit i/m]` per-hit marker — two identical over-long sentences can share one line. A body longer than 16384 characters is linted only up to that cap, and the block says so (`body truncated`). The dispatch proceeds regardless. `prose: false` never warns, and a clean body adds no warning line.

**Report budgets (#208).** `finishEntry` persists the child report's word count on the dispatch entry when the child completes, without code fences. `prose: false` is the off-switch: no count is persisted. An over-budget late report swaps its tail in `devloop_status`. It shows the note `report over budget: <n>/<budget> words`, the contract lines (`STATUS:`, `VERDICT:`, `VERIFICATION:`), the section headings and the report path. The full report stays in its file. An entry without a persisted count is never over budget.

Both `devloop_status` and `scripts/multipi-board.sh` count the over-budget reports per role over the dispatch history: every entry whose persisted count passes its role's `prose.report_words` budget. The status line reads `Over-budget reports: 2 implementers, 1 code-reviewer`; the board line is the same shape, lower-case. Both lines are suppressed at zero. The board's rc contract is untouched. A role the map does not name has no budget. An absent, `null` or non-object `prose` block grants no budget either (#417).

The status reads the parsed config; the board reads the raw one. Both read an off block as no budget, so stale pre-flip counts never flag on an upgraded project.

**Journal compaction (ticket #212; hysteresis #280).** `devloop_status` prints the line `decisions: compact — <n> entries over the prose.decision_entries trigger (<b>): the gate compacts to prose.decision_keep (<k>) on the next train` when the journal's entries pass the trigger (default 100). `scripts/doctor.sh` prints the same information line (`info decisions: compact …`). Neither surface ever blocks: the doctor's rc and ready count are unchanged, the status line never names a ticket, and `prose: false` suppresses both. The GATE compacts: `gate-train.sh` runs `scripts/docs-archive.sh journal --apply` on the stacked train when it is over the trigger — ONE extra commit before the checks (§14). The move lands at the `prose.decision_keep` FLOOR (default 40), and the gate's `decisions` check verifies the reconstruction (§14). The devloop skill never raises a compaction ticket; it raises a Standing decisions summary ticket only after every third compaction archive file.

The doctor shows the `(<k>)` floor only for a canonical `prose.decision_keep` (ticket #366). A leading-zero value is refused by docs-archive. The line omits the floor instead of promising a refused move. The doctor guards the TRIGGER the same way (ticket #370). A non-canonical `prose.decision_entries` skips the count. The skip note carries the canonical refusal wording docs-archive shares, and never shows the value as `(<b>)`.

Every `devloop_*` call is bounded by `orchestrator.tool_timeout_minutes` (default 45 min;
`MULTIPI_TOOL_TIMEOUT_MS` overrides, 0 disables): on expiry the call RESOLVES with a
reconciliation error text — it never rejects and never hangs; abandoned side effects (a spawned
child, a pushed branch) continue, and the text tells the operator how to reconcile.

## 4. Hooks and guards

- **Stop-gate** (`agent_before_settle`, active only when `.devloop.json` exists):
  **orchestrator-only** (ticket #472): a child session — `MULTIPI_CHILD` or
  `MULTIPI_CHILD_ROLE` set — settles freely. The loop gate never drives a child; its own
  report governs its completion. The guard sits at the settle boundary (`evaluateSettle`),
  below the loader-level child isolation. (1)
  `fast_check` failing → one forced continuation with the failure tail; (2) dirty tree (when
  `stop_gate.require_clean_tree`) → one forced continuation; (1) and (2) are bounded by
  `stop_gate.max_blocks` (counter in the git common dir, resets when green). (3) **Loop drive**:
  a startable ticket (its dependencies done — §13 "Ticket dependencies") exists and an implementer slot is free → one forced continuation.
  The drive never uses the `max_blocks` counter. **Repeat limit** (tickets #147, #184): each
  drive clause (plan, dispatch, review, stage, stage changes, gate, merge) has its own count,
  keyed by the clause name and its OWN tickets (`<git common dir>/devloop-stop-drive`, a JSON
  object key → count). A clause gives the same instruction at most 3 times
  (`DRIVE_REPEAT_LIMIT`); then it is quiet until its tickets change. A change in another
  clause, in the running count or in the cap does not start the count again. **Nudge
  interval** (ticket #472): identical fires of the same clause key are SPACED — a fire inside
  `stop_gate.nudge_interval_ms` (default 60000 ms; `0` disables) of that key's last DELIVERED
  fire is suppressed: audited on the console, not delivered, and its count does not advance.
  Last-fire stamps persist in `<git common dir>/devloop-stop-fires` and prune with the counts.
  The interval spaces fires; the count bounds them — the two breakers stay distinct. When
  every clause that could nudge is quiet or spaced, the gate passes with one audit line on
  the console. A new orchestrator session clears the counts and the stamps. Each nudge line starts with `[n/3]`, and the message
  ends with the time and the way out: if the orchestrator cannot do the instruction, it
  records a hold or sets `dl/blocked`, gives the reason one time and ends the turn — it does
  not act against its own judgement. **The gate clause obeys dependencies** (ticket #184): a
  `dl/approved` ticket is named only when each dependency is closed, or `dl/gated`, or
  `dl/approved` and ready by the same rule (a chain is followed); if not, the ticket is in no
  clause and the settle line says which ticket it waits on. A delivered (done) branch whose ticket still sits
  in the review window with no running review also drives (the late-report drive). With the
  scenario store on, "startable" additionally requires a valid `t<n>-` scenario in the store
  (unreadable store covers nothing — fail-closed). **Declared holds** (ticket #164):
  tickets the orchestrator legitimately withholds in `<state>/loop-holds.json` (same-hot-file
  pairing, rule-capacity, operator stop) leave the dispatch clause; when every startable
  ticket is held the gate settles with ONE informational console line (`held: … — settling`)
  instead of re-injecting the dispatch nudge — the K-repeat backstop is never burned. Expiry
  runs BEFORE suppression (the anti-masking invariant): a hold whose blocker ticket is closed
  or whose blocker dispatch entry is terminal expires at gate-read time and its tickets nudge
  again the same turn. Only the dispatch clause is affected — the review/gate/merge clauses
  own pipeline work and ignore such a hold. A hold that carries `"until": "closed"` (ticket
  #184; any other value makes the entry malformed) withholds its tickets from EVERY drive
  clause and expires only when the blocker ticket is closed; the board lists it with
  `until it is closed`. **Review stages** (§8): for a `dl/in-review` ticket whose
  stored review is APPROVE and whose branch is at rest, each REQUIRED stage that is `pending`
  drives ("#n awaiting stage <name>", with the `devloop_dispatch {stage, ticket}` call, and the
  waiver `devloop_overrule {ticket, stage, reason, waive: true}` named beside it — ticket #478), and
  one that asked for changes on the current content drives the implementer's fix round
  instead; each is its own drive clause. A ticket whose implementer finished AFTER
  its review landed while a stage record says CHANGES has a stale APPROVE: it leaves the gate
  pipeline, so the review clause asks for the re-review first. **Gate pipeline** (ticket #176): a ticket whose latest
  stored review verdict is APPROVE (`reports/review-<n>.md`) or whose branch (`feat/<n>…`)
  rides the current/last train record (`gate-last.txt`'s additive `branches=` field or
  `train-green.txt`) is IN THE GATE PIPELINE and leaves the REVIEW clause — a branch in the
  gate's hands is not "awaiting reviewer"; when the suppression empties the drive the gate
  settles with ONE informational console line (`in gate pipeline: … — settling`), the same
  #164 pattern. Only the review clause is affected (red-train fix work stays dispatchable);
  missing/corrupt artifacts contribute nothing to the pipeline set (a broken file may not
  suppress a nudge). A broken gate never wedges the session: it
  fails open, reporting the error.
- **Escalation citation check (ticket #452): warn, never block.** Where the loop observes an
  escalation — a child's `STATUS: BLOCKED` report transitioning its ticket to `dl/blocked`
  (the implementer and scenario-writer completions) — a report that cites neither a
  `LOOP-RULES.md` rule ID nor the "ruleless" tag draws ONE visible warning appended to the
  collected report (the late-report tail the orchestrator reads). The label still applies: no
  block class is added, and the stop gate gains no block class. The citation grammar is small:
  "rule"/"rules" plus a number (an optional `#` in between), or the word "ruleless". The
  tool-decided stage-budget block carries no warning — its comment is the tool's own and cannot
  cite. The stop-gate drive footer states the same citation duty on its way out. `LOOP-RULES.md`
  entries are append-only (`ID | date | scope | source | statement | examples`); supersession is
  by reference to the old ID. The operator commits entries directly; agents propose them through
  a ticket comment or a PR; `devloop-setup` (via the installer) seeds the file on first install
  with rule #1 = absorb-or-block, and never overwrites an existing rules file.
- **Train fill** (ticket #286, #317): a ticket is related when it shares a NAMED `dl/area/*`
  label or a dependency edge with another ticket. A bare `dl/area/` label with no area name
  relates nothing. While a related ticket is `dl/in-review`, the gate clause holds the
  approved branch it would name. The hold lifts at `gate.train_max` (default 3) waiting
  branches. A full train never waits. When the related review ends the clause nudges again:
  both branches when both are approved, the approved one alone otherwise.
- **Train fill status** (ticket #317): a related ticket back in `dl/in-progress`, or blocked,
  never holds the train. `devloop_status` shows the fill as
  `train: filling #a (waiting on review of #b)`; the settle line names it too, and the
  orchestrator may still gate at once with a stated reason. Both surfaces build their issue
  facts through ONE shared builder and resolve declared holds through ONE shared step. A
  ticket an active `until: "closed"` hold withholds never enters the fill set. The status
  cannot attribute the quiet gate clause to a fill the gate never applies. A plain #164 hold
  withholds from the dispatch clause only; the fill line stands.
- **Format-on-edit** (`tool_result`): after a successful write/edit, if `format` is configured
  and the file matches `format_extensions` (plain suffix matching — list every distinct
  extension), run the format command with `{file}` substituted.
- **Compaction deferral** (ticket #405, `session_before_compact`): auto-compaction can fire
  mid-wave while the orchestrator loads reports. The extension cancels a threshold-triggered
  compaction when dispatch children run AND the projected context (`preparation.tokensBefore`)
  sits strictly below the hard ceiling. The ceiling is the context window minus the hard
  reserve. `COMPACTION_HARD_RESERVE` (32768) is the default; `compaction.hard_reserve`
  overrides it (#408). At or above the ceiling compaction proceeds regardless.
  At the wake boundary (no children running) the hook allows — the convenient idle-adjacent
  moment.
- **Compaction deferral, fail-open edges** (ticket #405): a manual `/compact` and an
  overflow-recovery compaction are never cancelled; provider overflow recovery stays the
  backstop. An unknown context window fails open. A non-finite token projection fails open too:
  that is a harness-defect guard, never a cancellation signal. The pure `decideCompaction`
  function is node-testable, and the THRESHOLD itself is untouched — this owns cancellation
  timing only.
- **Compaction deferral, operator knobs** (ticket #408): the timing is configuration, carried by
  the `compaction` block of `.devloop.json`. `defer_mid_wave` (boolean, default `true`):
  `false` never cancels — compaction is pure threshold behaviour. `hard_reserve` (number,
  default `32768`): the ceiling is `contextWindow − hard_reserve`, and `COMPACTION_HARD_RESERVE`
  is the fallback of an absent or invalid value. A present-but-invalid value warns and falls
  back (the `implementers.max` discipline); a malformed block falls back silently. A reserve at
  or beyond the window leaves no positive ceiling, and compaction proceeds — fail open, like an
  unknown window. The hook loads the config per compaction event from the session cwd; an
  unreadable config lands on the #405 defaults.
- **Child isolation**: `spawnPi` stamps `MULTIPI_CHILD=1` in the child env; the extension
  registers NOTHING (no tools, no hooks) for such a process — with one exception: a child of a
  guarded role loads the guard-only extension (next bullet). Children are executors; only the
  orchestrator drives (an isolated child that loaded the loop sat in the stop-gate continue loop
  for 30+ minutes — learned the hard way, `docs/LEARNINGS.md`).
- **Role guard** (dark factory): a child of a guarded role loads a guard-ONLY extension — one block-capable `tool_call` hook that refuses any
  tool call naming a path inside the scenario store, nothing else — keyed on
  `MULTIPI_CHILD_ROLE`. The guard is a RULE (`isGuardedRole`, `roles.ts`): every role but the
  three store roles `analyst`, `scenario-writer` and `scenario-judge` is guarded — the bundled
  `implementer`, `code-reviewer`, `verifier` and EVERY project role, with no opt-out. The
  store path is resolved from the committed config at load (no env seam carries it);
  missing/unparseable config fails CLOSED. Honest limits: the guard reads the command line, not
  what runs — a script the child writes, a runtime-assembled path, and a recursive ancestor
  search are not caught; the default store location (outside every worktree) is the cheap first
  defence, and an OS user without read access is the documented escalation.

## 5. Loop and label state machine

Phase is tracked **by GitHub issue labels — the only loop state**; no local ticket store:

```
open → dl/in-progress → dl/in-review → dl/approved → dl/gated → dl/merged (issue closed)
        └────────────── dl/blocked (any phase; a comment explains what unblocks it)
```

| Label | Meaning | Set by |
|---|---|---|
| `dl/in-progress` | a child is working the ticket | automatically on implementer dispatch |
| `dl/in-review` | branch pushed, PR open, review may run | automatically on a green implementer report (with the PR open) |
| `dl/approved` | `VERDICT: APPROVE` received (after the polish budget, §8) | the orchestrator |
| `dl/gated` | included in a green gate train | the orchestrator, after `devloop_gate` green |
| `dl/merged` | squash-merged into the base | `devloop_merge` itself (labels + closes the ticket, ticket #186) |
| `dl/blocked` | needs a human decision; the body/comment states the question | the orchestrator (triage) or on a `STATUS: BLOCKED` report |

One lifecycle label at a time: `dl/blocked` and `dl/area/*` aside, a ticket carries exactly
ONE of the five lifecycle labels — every transition retires the previous one (the loop's own
transitions go through `setLifecycleLabel`, which adds the new label and removes every other
lifecycle label present; skill §1.2 states the same rule for manual edits, and
`scripts/doctor.sh` notes any issue still carrying a stale pile). `dl/blocked` keeps its
meaning — a human decision is needed — and the absorb-or-block filter (§1, §4) informs WHICH
questions deserve the label: a finding the architecture can absorb is not a stop.

Closing is MANUAL: once the squash merge is confirmed the orchestrator runs
`gh issue close <n> --comment …`. The PR's `Closes #n` body is not the close mechanism (the
keyword only fires on MERGE), and the delete-then-push rebase path is a trap: **deleting a
branch with an open, unmerged PR closes that PR without merging** — an already-merged PR is
unaffected by branch deletion. A PR closed that way must be reopened (or re-created) and
re-merged before its issue is closed (observed on #55; `docs/LEARNINGS.md`).

Restart-recovery: every session start reads AGENTS.md, the spec, `.devloop.json`,
`LOOP-RULES.md` (the process rules) and `docs/DECISIONS.md`.
Then it calls `devloop_status` — labels, worktrees and the dispatch state say where every
ticket stands; interrupted children re-dispatch into the same worktree. With `docs.prd` set,
the FIRST restart read is the ledger on the base (skill §0 step 1, ticket #193). It says what
is built, what is ticketed and what is the gap. The labels, `dispatch.json` and `HANDOFF.md`
then describe only the work in flight. A base without the ledger runs the Phase 0 self-seeding,
and the next slice follows the ledger slicing (skill §1.1).

## 6. Configuration

Repo-root `.devloop.json`, committed. The schema has ONE source of truth:
`DEVLOOP_CONFIG_KEYS` in `extension/src/config.ts` (next to the parser that consumes it).
This table asserts against that list — a key in that list missing from the table, or a table
row that the loop does not accept, both make the freshness check red (add the key to the
list first, then here); the list's own completeness against the parser is held by review.

Unknown keys are ignored; malformed values coerce to the default (config-layer discipline), and
a present-but-invalid `review.max_followup_depth` falls back WITH a console warning.

| key | type | default | notes |
|---|---|---|---|
| `base_branch` | string | `main` | the base the loop builds and merges onto |
| `remote` | string | `origin` | the git remote gh/git address |
| `fast_check` | string | (unset) | cheap check the stop-gate and children run after edits |
| `format` | string \| null | (unset) | format command, `{file}` = path |
| `format_extensions` | string[] | (unset) | plain suffixes (list every distinct extension) |
| `checks` | array | `[]` | the gate's check set; required for the gate; read from the MAIN repo root (a gated branch cannot redefine the checks validating it) |
| `checks[].name` | string | `check-<n>` | check label — unique across the config. A duplicate is refused at load (rc 2, the config loader and the gate both), naming the duplicate and its check positions (#309) |
| `checks[].command` | string | — | what to run (a plain-string entry sets only this) |
| `checks[].heavy` | boolean | `true` | route through `heavy.sh` (machine-wide slots) |
| `checks[].serial` | boolean | `false` | keeps the check out of the gate's parallel set — it runs alone, after the parallel set drains (for a check that cannot share the machine) |
| `checks[].stall_minutes` | number | (unset) | stall guard. The check is stopped when its log goes quiet this many minutes; a fraction is allowed (0.05 = 3 s). Exponential renderings are valid, not malformed — the JSON readers print a tiny bound exponentially (jq `1E-7`, python3 `1e-05`) (#309). The whole process group is killed and the check turns red (rc 124). 0, negative or malformed ⇒ no guard |
| `checks[].summary` | string | — | regex that extracts the one-line summary from the check output |
| `gate` | object | — | gate-train composition (ticket #286) |
| `gate.train_max` | number | `3` | the most branches in one train. The stop-gate fill rule (§4) holds an approved branch for a related review while the train has room. Invalid values fall back to 3 with a warning |
| `gate_setup` | string | (unset) | run in the gate worktree before the checks |
| `gate_worktree` | path | `<worktree_dir>/gate` | absolute, `~/`, or relative to the repo root |
| `worktree_dir` | path | `<state_dir>/worktrees/<repo>` | one dir holds every issue worktree + the gate worktree; relative resolves against the repo parent, absolute passes through |
| `factory` | `"collaborative"` \| `"dark"` | `collaborative` | operating-mode preset: only sets defaults; any explicit option wins; any other value coerces to collaborative |
| `scenarios` | object \| false | (absent) | the scenario store: the block's presence turns it ON in any mode; `false` is the only off-switch; absent, `dark` turns it on |
| `scenarios.dir` | path | `<state_dir>/scenarios` | resolves like `worktree_dir`; relative resolves against the repo parent, absolute passes through |
| `scenarios.run` | string | (unset) | shell snippet that starts the system under test; its first printed line is the target |
| `scenarios.run_seconds` | number | `120` | run cap |
| `scenarios.judge` | string | (unset) | shell snippet judging one scenario (default: headless `scenario-judge` child) |
| `scenarios.judge_seconds` | number | `600` | judge cap |
| `scenarios.pass` | number | `0.8` | satisfied-ratio floor |
| `scenarios.min_satisfaction` | number | `0.9` | per-scenario average floor |
| `scenarios.sealed` | number | `0.2` | sealed fraction (deterministic checksum rule hides some ids from the writer) |
| `child_silence_minutes` | number | `30` | child stream-silence watchdog (wall time is not the metric) |
| `children` | object | — | what every child reads around its role brief (ticket #285) |
| `children.preamble` | path | (unset) | operator preamble text for the brief. The file's text rides BEFORE the role brief; unset = no preamble. A set path that cannot be read is a dispatch error naming the path — no child starts. Resolves like `notes_dir` (absolute, `~/`, or relative to the repo root) |
| `notes_dir` | path | `<state_dir>/notes` | PR notes / handoff / plan files; expands project variables (§6 "Session folders") |
| `reports_dir` | path | `<state_dir>/reports` | child report files (`<key>.md`); resolves like `notes_dir` (absolute, `~/`, or relative to the repo root); expands project variables (§6 "Session folders") |
| `logs_dir` | path | `<state_dir>/logs` | gate and check logs |
| `heavy` | object | — | heavy-job queue settings |
| `heavy.slots` | number | `2` | machine-wide concurrent heavy jobs (heavy.sh and the gate); the default of `implementers.max` |
| `heavy.memory_max` | string | (unset) | optional systemd user-scope memory cap for jobs |
| `heavy.port_env` | string | (unset) | env var each slot's port is exported into |
| `heavy.port_base` | number | `8600` | per-slot port allocation base |
| `heavy.port_step` | number | `10` | per-slot port step |
| `heavy.clean_temp` | string[] | `[]` | temp prefixes the poller may clean |
| `heavy.clean_temp_minutes` | number | `120` | stale-temp age threshold |
| `heavy.poll_seconds` | number | `10` | slot poll interval |
| `implementers` | object | — | implementer-capacity settings |
| `implementers.max` | number | `heavy.slots` | The in-flight implementers of `devloop_dispatch`, the stop gate, the board census and the plan-loop review. Invalid values fall back to `heavy.slots` with a warning |
| `compaction` | object | — | compaction-deferral timing (#408): when the `session_before_compact` hook cancels a mid-wave compaction |
| `compaction.defer_mid_wave` | boolean | `true` | `false` makes the hook never cancel — compaction is pure threshold behaviour; `true` keeps the #405 mid-wave deferral |
| `compaction.hard_reserve` | number | `32768` | the ceiling is `contextWindow − hard_reserve`; positive integer. An invalid value warns and falls back to 32768. A reserve at or beyond the window leaves no positive ceiling, and compaction proceeds (fail open) (#408) |
| `stop_gate` | object | — | stop-gate bounds |
| `stop_gate.require_clean_tree` | boolean | `true` | dirty tree forces a continuation |
| `stop_gate.max_blocks` | number | `5` | consecutive blocks before the gate concedes |
| `stop_gate.nudge_interval_ms` | number | `60000` | minimum ms between fires of the same drive clause key (#472): a fire inside the window of that key's last delivered fire is suppressed — audited on the console, not delivered, and its count does not advance; `0` disables the spacing. The interval spaces fires; the K=3 count bounds them. Invalid values fall back to 60000 with a warning |
| `merge` | object | — | merge-train behaviour |
| `merge.method` | string | `squash` | merge style |
| `merge.delete_branch` | boolean | `true` | delete merged branches (note the §5 PR-close nuance: it closes an open, unmerged PR — a merged PR is unaffected) |
| `policy` | object | — | the permission-policy knob: the posture is the ONLY key; the allow/deny/ask rule ARRAYS live in the sibling `permissions.json`. The retired keys (`repos`, `secondaries`, `token_ttl_minutes`) parse as inert data in existing configs |
| `policy.posture` | `"allow"` \| `"ask"` | `allow` | the verdict the classifier reports for an unmatched command — `allow` lets routine work pass, `ask` makes every unmatched command a question |
| `orchestrator` | object | — | orchestrator-side bounds |
| `orchestrator.tool_timeout_minutes` | number | `45` | devloop_* tool-call bound (preflight safety net after #133) |
| `review` | object | — | review-loop budget |
| `review.max_followup_depth` | number | `2` | per-ticket should-fix re-dispatch rounds before the tail is accepted (must-fix rounds never count) |
| `cleanup` | object | — | worktree-collection settings (shell-side) |
| `cleanup.stale_days` | number | `14` | read by `scripts/cleanup-worktrees.sh` (shared `cfg` reader) — the STALE bucket's idle window |
| `deploy` | string | (unset) | deploy command. The config accepts it; no script or tool reads it at this time |
| `roles` | object | `{}` | per-role overrides, keyed by role name (bundled or project); a malformed block is `{}`, a non-object entry is dropped |
| `roles.<name>.model` | string | (unset) | the role's `--model`; wins over the role file's `model:`, which wins over the parent session's model (§7) |
| `roles.<name>.thinking` | string | (unset) | passed to the child as `--thinking` |
| `stages` | array | `[]` | roles placed at fixed points of the pipeline (§8); read from the MAIN repo root; an entry with an invalid name, no role, an invalid `at` or a repeated name is dropped with a console warning |
| `stages[].name` | string | — | `[a-z0-9-]+`, unique |
| `stages[].role` | string | — | a discovered role name |
| `stages[].at` | `"ticket"` \| `"plan"` \| `"review"` | — | the hook point; `review` runs per ticket after the code review's APPROVE (`ticket` and `plan` belong to the plan loop) |
| `stages[].required` | boolean | `true` | a required `review` stage blocks the gate |
| `stages[].paths` | string[] | (unset) | `review`: globs; the stage applies only when the branch changes a match (unset = every ticket) |
| `stages[].labels` | string[] | (unset) | `review`: the stage applies only to a ticket carrying one of these labels |
| `stages[].rubric` | string[] | (unset) | the items a `score` role scores; required for a `score` role |
| `stages[].threshold` | number | `0.7` | pass mark of each rubric item, 0..1 |
| `stages[].needs_image` | string[] | (unset) | rubric items only an image can prove; not counted in text mode |
| `stages[].prepare` | string | (unset) | `review`: shell command the TOOL runs before the child |
| `stages[].prepare_seconds` | number | `300` | cap for `prepare` |
| `stages[].prepare_heavy` | boolean | `false` | route `prepare` through `heavy.sh` |
| `stages[].trusted_paths` | string[] | (unset) | `review`: globs of files `prepare` takes from the base, never from the branch |
| `stages[].max_rounds` | number | `3` | CHANGES rounds before a required stage blocks the ticket (a non-required one parks its findings) |
| `plan` | object | `{}` | the plan loop (§8 "The plan loop") |
| `plan.review` | bool | `true` | run the built-in `ticket-review` and `plan-review` stages (role `plan-reviewer`); `false` leaves the plan lint only |
| `plan.max_rounds` | number | `15` | the BACKSTOP: analyst rounds of one plan before the loop stops and asks the user (a wording-fix pass, §8 "The plan loop", consumes a round). A non-positive integer DISABLES the backstop (the round stop never fires); a non-integer warns and falls back to the default. The no-progress stop (§8 "The plan loop") is the main control and never changes. Residual (#410): with the cap disabled, an oscillating plan runs unbounded in cost. Its owed set may change every round, and no automatic detector exists for it. The built-in stages `ticket-review` and `plan-review` carry the same default `max_rounds` |
| `plan.design_direction` | string | unset | repo path of the design direction file; set = the design rules of the plan lint apply, and the briefs name the file once it is on the base branch; expands variables ("Variables" below) |
| `docs` | object | `{}` | the spec-ledger feature (spec 2026-12-12 §1): the PRD file(s) and the ledger file |
| `docs.prd` | path \| path[] | (unset) | the PRD or spec files — the intent; read-only to the loop; expands variables; unset leaves the whole feature dormant ("The docs keys" below) |
| `docs.ledger` | path | `docs/PROGRESS.md` when `docs.prd` is set | the ledger file — one markdown row per requirement; expands variables; the default applies only when `docs.prd` is set |
| `docs.decisions` | path | `docs/DECISIONS.md` | the decisions journal — the append-only log of spec-silent choices (§14). Expands variables. The default applies ALWAYS — the journal has no dormancy, unlike the ledger (ticket #274) |
| `prose` | object \| false \| null | off | the STE-lite prose lint (plain-language spec 2026-12-13 §2). An ABSENT block — or `null` — is OFF — enforcement is opt-in (ticket #417). The raw shell readers answer empty for both, so the TS parse and the shell reads never split. An explicit OBJECT block is ON with the defaults. `false` is the explicit off-switch: it turns every part of the spec off. The style GUIDANCE ships in every brief regardless (§8) |
| `prose.max_sentence_words` | number | `25` | rule 1: the sentence word ceiling — the AUTHORING target; the lint flags only strictly past cap + 5 words (#414, the token-drift buffer) |
| `prose.max_paragraph_sentences` | number | `6` | rule 2: the paragraph sentence ceiling — the AUTHORING target; the lint flags only strictly past cap + 1 sentence (#414) |
| `prose.paths` | glob[] | `["*.md", "docs/**/*.md"]` | the files the gate check reads; expands variables ("Variables" below) |
| `prose.report_words` | object | `{"implementer": 400, "code-reviewer": 600, "verifier": 600, "analyst": 800}` | per-role report budgets (plain-language spec §5). A role not named has no budget; an explicit map REPLACES the default. The style block of every brief (§8) names the role's budget |
| `prose.report_words.<role>` | number | — | one role's report budget in words |
| `prose.decision_words` | number | `150` | the longest entry `scripts/decision.sh` accepts (plain-language spec §7.4) |
| `prose.decision_entries` | number | `100` | the compaction TRIGGER: the journal is compact when its live entries pass it, strictly past and never at it (plain-language spec §7.4; hysteresis #280) |
| `prose.decision_keep` | number | `40` | the compaction FLOOR: an over-trigger compaction moves the oldest entries until the journal holds this many (ticket #280; the pair gives the hysteresis) |
| `vars` | object | `{}` | project variables for the path keys that expand `{{name}}` ("Variables" below); read from the MAIN repo root; an entry with an invalid or reserved name, or a wrong shape, is dropped with a console warning |
| `vars.<name>` | string \| object | — | a fixed value, or `{ "file": … }`; `name` matches `[a-z][a-z0-9_]*`; `spec` is reserved |
| `vars.<name>.file` | string | — | a repo path (relative to the MAIN repo root, inside it): the value is the file's first line, trimmed |

**Variables.** One repository can hold several products, each in its own folder. A
placeholder `{{name}}` in a path key selects the folder. Syntax: `{{name}}` with `name`
matching `[a-z][a-z0-9_]*`; a single-brace glob (`*.{html,css}`) and `${name}` are literal.

- **Values.** The project variables come from `vars`. The built-in `{{spec}}` is the name of
  the spec file given to the analyst: the base name up to its first dot, in lower case
  (`2048.PRD.md` → `2048`); for a `focus` dispatch it is the value stamped on the first open
  ticket the focus names (`#n`), else unset. Every value must match
  `[A-Za-z0-9][A-Za-z0-9._-]*` (one path segment). A value that does not match, a missing
  file, and a file outside the repo leave the variable UNSET, with a console warning that
  names the variable and never the value. A variable is never the output of a command.
- **Keys that expand** (a closed list): `plan.design_direction`, `docs.prd`, `docs.ledger`,
  `docs.decisions`, `prose.paths`, `stages[].paths`,
  `stages[].trusted_paths`. `stages[].prepare` is NOT rewritten: each value is exported to
  the command as `MULTIPI_VAR_<NAME>` (§13). Every other key is literal. No gate key expands
  variables (`checks`, `gate_setup`, `scenarios.*`, `policy.*`, `heavy.*`, `merge.*`,
  `worktree_dir`, `logs_dir`, `gate_worktree`): a ticket's values can select paths, never
  change the checks or the policy. `notes_dir` and `reports_dir` expand project variables
  with a SESSION value, never a ticket's ("Session folders" below).
- **Unresolved placeholder** = misconfigured, never an empty string. For
  `plan.design_direction` the plan lint fails with "cannot resolve `{{name}}`" and no
  brief names a design path. For `paths` / `trusted_paths` the stage dispatch is an error
  result naming the stage and the variable; the stage stays unsatisfied (the gate refuses
  with `stage-pending`). For `docs.prd` / `docs.ledger` / `docs.decisions` every resolving
  surface fails naming the key and the variable. The surfaces: the `vars-cli.ts path`
  entry, the doctor, the gate's ledger and decisions checks, the journal writer, the
  compaction carrier. For `prepare` the variable is not exported.
- **Resolve once, stamp on the ticket.** On an analyst dispatch the tool resolves every
  variable and puts one line in the brief, which every ticket of the plan must carry
  verbatim: `<!-- multipi:vars sandbox=inkling-2-mini-r2 spec=2048 -->` (names in
  alphabetical order, `name=value`, single spaces). The plan lint fails a ticket without the
  exact line. Every later step for a ticket (the design path in the implementer and stage
  briefs, stage `paths` and `trusted_paths`, the `MULTIPI_VAR_*` exports) reads the values
  from the ticket's stamp, parsed with the same value grammar. A ticket with no stamp uses
  the CURRENT project values, and `{{spec}}` is unset for it. The stage fingerprint (§8)
  includes the values the stage used (the ones its globs name; all of them when the stage
  has a `prepare`), so a changed stamp makes the stage run again.
- **Off by default.** A config with no `vars` entry and no placeholder in an expanding key
  uses no variable: no stamp, no lint rule, no change to any fingerprint.
- `devloop_status` shows `Variables: <name>=<value> …` (the current project values); the
  doctor lists them and checks the names, the files and the placeholders.

**The docs keys** (spec 2026-12-12-spec-ledger §1–§2, ticket #187). `docs.prd` names the
PRD file(s) — the intent, read-only to the loop; enhancements go into the ledger, never the
PRD.

`docs.ledger` names the ledger: one markdown file listing every PRD requirement with its
state. The state comes from the PRD's `##`/`###` sections, one row per requirement. A
`- [ ] <requirement>` row is the gap, `- [ ] <requirement> — #<n>` ticketed,
`- [x] <requirement> — #<n>` merged. A `## Out of scope` section holds plain bullets; an
enhancement row starts with `(new)`.

The format is parsed IDENTICALLY by `parseLedger` (`extension/src/ledger.ts`) and
`dl_ledger_parse` (`scripts/lib/common.sh`). The gate and the doctor read through the shell
side. One fixture pins the two sides: `tests/fixtures/ledger-example.md`, the spec §2
example verbatim plus one `###` subsection. The agreement rule `depsFromBody` /
`dl_deps_from_text` follows it.

Both parsers strip every U+FEFF (BOM) before classification. A hand-edited ledger saved
with a BOM parses exactly like the same file without one. A row's ticket is the digit
string AS WRITTEN (`#012` stays `012`, an oversized id keeps every digit). Neither side
coerces numerically, so the two parsers cannot disagree on the number.

The TS resolvers are `resolveDocsPaths` (`extension/src/config.ts`) for
`docs.prd`/`docs.ledger` and `resolveDecisionsPath` for `docs.decisions`. Both are
stamp-first where a ticket context exists: the ticket's `multipi:vars` values win, the
current project values are the unstamped fallback — never merged. Otherwise the current
project values apply. Relative paths resolve against the repo root and print absolute.

The shell side is
`node <extension src>/vars-cli.ts path docs.prd|docs.ledger|docs.decisions`. It prints one
resolved path per line (array order for a multi-entry `docs.prd`). Nothing prints when
`docs.prd` is unset — dormant; an explicit `docs.ledger` without `docs.prd` stays undefined
too. An unresolved placeholder answers rc 2 naming the key and the variable. No
session-record semantics: the `paths` subcommand is unchanged.

The journal has no dormancy: `path docs.decisions` always resolves to a path.
The default `docs/DECISIONS.md` applies with or without `docs.prd` (ticket #274).
Every journal consumer reads that resolved path. The consumers: `scripts/decision.sh`
(the writer), the implementer brief, the gate's `decisions` check (§14), the
`decisions: compact` lines of `devloop_status` and `scripts/doctor.sh`, and
`scripts/docs-archive.sh journal`.

The writer and the compaction carrier map an in-repo journal into the checkout
they run in. A linked worktree's child writes and compacts its OWN copy — the
ledger's tick precedent. The entry rides the child's branch; the main root stays
clean. The gate check carries the `decisions-chronological-union` conflict rule
and the compaction-archive leg. The archive directory derives from the journal
path: `<journal-dir>/archive/DECISIONS-<from>--<to>.md` (`docs/archive/` with
the default path). The gate and the compaction carrier refuse a `docs.decisions`
value that resolves outside the repository — the journal must ride a branch
inside it.

The doctor checks the docs surface only when `docs.prd` is set. A missing PRD file is a
PROBLEM naming the file. An unparseable ledger is a PROBLEM naming the line. An absent
ledger is the note "ledger not seeded yet" (the normal phase-0 state), never a PROBLEM.
There, a resolver that cannot run at all is a note carrying the reason — the factory
posture, never a PROBLEM. That covers any failure other than the named rc 2 (a broken
extension copy, a node crash), and a dormant config stays silent even then.

The doctor's journal lines are the exception to the `docs.prd` gate. The existence line
and the `decisions: compact` count read the resolved `docs.decisions` path in EVERY
configuration. An unresolved placeholder there is a PROBLEM naming the key and the
variable. A resolver that cannot run is a note carrying the reason — in every
configuration, dormant or not. An INVALID config resolves no path at all: the compact
line stays silent there — it never falls back to a root literal (ticket #294).

The writers (`scripts/ledger.sh`:
seed/tickets/tick/add, ticket #188) and the gate surface (ticket #189) ship. The gate surface,
on the stacked train whenever `docs.prd` is set: a built-in check named `ledger` — the train
ledger parses (`dl_ledger_parse`) and PRESENCE IS FAIL-CLOSED (absent on base AND train, or
present on base but deleted by the train ⇒ red naming the path — absence is never a benign
skip; the skip belongs to unset config only), every train ticket having a row has it ticked,
no row `[x]` on the base is `[ ]` on the train — keyed by ticket number when the row carries
one, requirement text otherwise (a reworded-and-unticked completed row is still caught),
and no row is ticked whose ticket is neither
in the train nor MERGED (closed + `dl/merged` on the tracker — the same query shape as the
merged signal, `gh issue list --state closed --limit 200 --json number,labels`, queried
lazily only when a stray tick exists and FAIL-CLOSED: an unanswered tracker reddens naming
its own error line — and likewise when the tracker ANSWERED but no runnable JSON parser
exists (jq off, python3 absent): the cause names the missing parser, never the parse (the
list may parse fine; there is nothing to parse it — review-189 round 3); every failure
names the row and the branch that last touched the ledger
in the train, `ledger` joins the failing checks, the train goes RED. The step's output lands
in `$logs/train-ledger.log` (the same per-check log pattern, located through the `logdir=`
field of `gate-last.txt`) and on the gate output; `docs.prd` unset skips it with one line in
BOTH places. An unresolvable `docs.ledger` placeholder is a RED CHECK (the gate's rc 1), not
the gate's config exit 2 — the exit table is pinned and the docs surface is a check surface.

**The ledger surfaces** (ticket #193). The implementer brief carries the tick rule when
`docs.prd` is set and the resolved ledger exists on the base. The child runs
`scripts/ledger.sh tick <n>` in its worktree before the final commit. It carries the changed
ledger row in that commit; nothing else in the ledger changes. rc 1 ("nothing to tick") is
the normal outcome for a ticket with no row.

`devloop_status` renders a `## Ledger` section whenever `docs.prd` is set. It names the
ledger path and the gap count. Each section renders `done` (every row `[x]`) or `n/m merged`;
a rowless section renders nothing. An absent, unreadable or unparseable ledger degrades to
one warning line; the status never fails on it. The board shows the same per-section state
beside the tickets, from the same shared parse. An absent ledger reads `not seeded yet`;
`docs.prd` unset keeps both surfaces silent; the board's rc contract is untouched.

The rebase rule `ledger-row-union` (next to `decisions-chronological-union` and
`smoke-additive-both`) covers the resolved ledger path when both sides change it: the result
carries every row of both sides, a row one side ticked is ticked, a row one side numbered
keeps its number; anything else — row text changed on both sides, two different numbers, a
modify/delete inside the region, a row one side deleted whose copy the other side's file
carries resurfacing as an insertion (the deletion-vs-move shape: removal is read from the
FILES — a row in both files was removed by nobody, so a coordinated move resolves and a
one-sided move against a deletion refuses) — is a semantic conflict: the train refuses with
exit 3 naming the branch, and each auto-resolution logs `auto-resolved: ledger-row-union on <file>`
with the resolved file kept beside the gate logs. The union itself lives in
`extension/src/ledger-union.ts` (pure node, unit-tested; CLI `ledger-union.ts BASE OURS
THEIRS` — the composed file on stdout rc 0, the conflict reason on stderr rc 1). The plan
loop's `## Ledger` section (§8 "The plan loop") and the `devloop_status` ledger section
ride with their own tickets (#191, #192).

The train-shape leg (ticket #215) closes the git-layer hole the row-level checks cannot see.
Git's line merge can absorb a ledger edit without any conflict: the hunks never touch, so the
union resolver never runs. One branch deletes a row while another branch's move hunk re-adds
it elsewhere, and the train carries the deleted row. Opposing moves can likewise leave two
copies of one row on the train.

The leg reads each branch's OWN stacked range, never the cumulative base..train-top range. A
key a branch deleted yet the train carries is a RESURRECTION, naming the deleting branch. A
key counted twice on the train is a DUPLICATION, naming the branch that raised the count — or
none when the copies predate it. The verdicts live in `extension/src/ledger-train.ts` (pure
node, unit-tested); an unparsable range snapshot fails closed.

**Session folders** (spec 2026-12-10-state-dir-variables). `notes_dir` and `reports_dir`
expand project variables, so each product (or each model run) has its own notes and reports:
`"notes_dir": "~/.multipi/oneshot/notes/{{sandbox}}"`. The state files (`dispatch.json`,
`stages.json`, `plan.json`, `orchestrator-state.json`, `wake-inbox/`, `archive/`) stay at the
root of the state folder: ONE loop runs in a repository at a time.

- **Session value.** At session start the extension resolves the two folders from the
  current project values and records them in `orchestrator-state.json`:
  `"paths": { "notes": "<abs>", "reports": "<abs>", "vars": { "sandbox": "a" } }` (`vars` =
  the values the two keys name). Every reader and writer of the session uses the record and
  does not resolve again. The record of a session that ended, or whose pid is dead, is not
  used. `{{spec}}` is NOT available in these keys (one session plans several specs).
- **Fail closed.** A placeholder that names no variable of `vars`, a `{{spec}}`, or a
  variable with no value: the session does not start — no record is written, every
  `devloop_*` tool refuses, and the error names the key and the variable. Never an empty
  segment, never the literal text.
- **A changed value during a session.** `devloop_dispatch` refuses while a recorded value
  differs from the current project value: "variable `<name>` changed during the session (was
  `<old>`, now `<new>`): end the session and start a new one". The liveness tick marks the
  change in the record (`paths.changed`), `devloop_status` shows the line, and the watcher
  prints it (ledger token `VARS-CHANGED`, rc table untouched). Children that already run
  finish into the recorded folders.
- **A ticket from another scope.** `devloop_dispatch` refuses a ticket whose `multipi:vars`
  stamp gives one of these variables a value that is not the session value; the error names
  the ticket, the variable and both values. A ticket with no stamp is not refused.
- **One resolver.** TypeScript: `ctx.paths.notesDir` / `ctx.paths.reportsDir` (from
  `sessionPaths`, `sessionpaths.ts`). Shell: `scripts/paths.sh notes-dir` / `reports-dir`
  and `dl_notes_dir` / `dl_reports_dir` — the live session's record, else (a placeholder in
  the key) the pure-node entry `node <extension src>/vars-cli.ts paths [notes|reports]`, else
  the plain path. They print the same paths as the extension, with a session and without.
- **The loop never moves or deletes a plan file.** A file at the plan path stays in place
  at every round, so a failed or unclear round can be recovered. An old plan from another
  product cannot leak in: each product has its own `notes_dir` folder.
- `devloop_status` shows `Session folders (…): notes <path> · reports <path> · <values>`;
  the doctor shows the resolved folders and fails on an unknown placeholder, a `{{spec}}`
  and a variable with no value in either key.

## 7. Child protocol

**Spawn.** `pi -p --no-session --mode json [--model m] [--tools …] --append-system-prompt
<role.md>` with the role brief as the prompt, cwd = the child's worktree (repo root for the
dispatched analyst / scenario-writer / verifier — the verifier only leaves it for an explicit
`worktree`; the stage-spawned judge runs in the gate worktree; a project role at the repo root,
or in the ticket's worktree with `cwd: worktree`). Model precedence: config `roles.<name>.model`
> the role file's `model:` > the PARENT SESSION's model (the settings default is only the final
fallback); `roles.<name>.thinking` adds `--thinking`.

**Context: explicit and recorded (ticket #285).** A child inherits nothing of the operator's global
pi context. `spawnPi` passes `--no-context-files` to every child, so no AGENTS.md or CLAUDE.md is
discovered. pi has no switch for `APPEND_SYSTEM.md`. Instead a CLI `--append-system-prompt` replaces
that file's discovery (verified in pi 1.10.0's resource loader: the CLI append sources win, the file
is never discovered). multipi always passes that flag — the role prompt, or an empty value when the
role gives none — so every append source is multipi's.

The project rules ride the brief. When the directory the child runs in (worktree or repo root)
holds an `AGENTS.md`, multipi reads it from there and includes it. `children.preamble` (§6) names an
operator text file: the brief carries that file's text BEFORE the role brief. A set path that cannot
be read is a dispatch error naming the path; no child starts. The dispatch entry records the sha256
of the preamble text and of the included AGENTS.md text (`preambleSha`, `agentsSha`). A run can then
say exactly which text its child read.

**Image input: select, probe, fall back.** For a role with `inputs: image` (§8) the dispatch
selects the model (`modelselect.ts`): (1) the resolved model, when pi's model registry
(`ctx.modelRegistry`, which reads pi's `models.json`) says it accepts image input; (2) else the
first registry model that accepts images, in registry order (at most 5 others are tried);
(3) else the resolved model in TEXT MODE. A candidate of (1) or (2) must answer a probe — one
short headless `pi` run on that model, bounded at 30 s, cached per model for the session — or
it is skipped. Text mode is the graceful fallback: the brief tells the child it cannot see
images and must judge from source and text inputs only, and the receipt, the dispatch entry
(`textMode`) and `devloop_status` mark the run `text mode — no vision model`, so a weaker
review is never silent.
The child runs `detached` in its own process group; `MULTIPI_CHILD=1` is stamped, and any
inherited `MULTIPI_CHILD_ROLE` is deleted unconditionally, before the stamp — the stamp is
then applied to every spawned child that carries a role (an explicit `MULTIPI_CHILD_ROLE` is
never inherited from the orchestrator's env; a stale role must never leak into a role-less
child). The guard-only extension is loaded only for guarded roles (§4).

**Streaming.** The child's NDJSON events stream turns/tokens/cost/current-activity to the
dispatch tool output (per completed turn + heartbeat, rate-limited) and feed the in-process
visibility registry (widget bar, agents panel). The process-group contract: cancel/pause/
watchdog kill the GROUP; every child exit sweeps survivors (SIGTERM → SIGKILL); settlement is
driven by the child's `exit` event, not `close` (a leaked grandchild can hold the pipes open);
an orchestrator `exit` hook SIGKILLs still-live child trees.

**Watchdog.** A child emitting no OUTPUT for `child_silence_minutes` is killed as a whole
process group, recorded crashed with `WATCHDOG: …` and exitCode 124, and re-dispatched by the
ordinary crashed-entry recovery.

**Variables in the briefs** (§6 "Variables"). The analyst brief carries the `multipi:vars`
stamp line (the values resolved at that dispatch) and the resolved design direction path.
The implementer brief and a stage brief name the design direction path resolved from the
ticket's stamp.

**Report.** Every dispatched child's final message ends with exactly one terminal line — the
LAST non-empty line, checked against the role's contract (mid-body marker quotes never decide):
implementer / scenario-writer / analyst / verifier end `STATUS: DONE` or
`STATUS: BLOCKED — <reason>`; code-reviewer and plan-reviewer end `VERDICT: APPROVE` or
`VERDICT: CHANGES [REQUIRED]`. A project role ends per its `contract` key (§8): `status` and
`verdict` as above; `score` ends with ONE JSON line —
`{"scores":{"<item>":<0..1>,…},"findings":[{"where","problem","fix"},…]}` — a valid line is a
finished run, and the TOOL decides APPROVE / CHANGES from a rubric and a threshold
(`score.ts`: every rubric item at or above the threshold, default 0.7; a missing item counts
as 0; an invalid line is a failed run).

**Digest-first reports (ticket #405).** Every report a prose role sends the orchestrator opens
with a fixed `## Digest` block. It carries the verdict line, at most six findings one line each,
and the record pointers: branch, head commit, report path. The orchestrator reads the digest
first. A full read happens only for a CHANGES verdict, or when routing needs the body. Full text
attaches to tickets from disk (`verify-brief.sh report`); it is never re-typed into context. The
digest never moves the terminal line — the STATUS/VERDICT contract above stands.

The five prose roles carry the rule in their prompts. scenario-judge is the loop's only
JSON-contract role: it keeps its pinned final line and carries no digest. plan-reviewer
ends a binary verdict (#444) but carries no digest either — the tool appends the stage
result to its report.

**The STATUS line is a claim; the work decides.** The tool takes the LAST line of the report
that is a whole STATUS line: exactly `STATUS: DONE`, or `STATUS: BLOCKED — <reason>` with a
real reason (`-`, `–` or `:` also separate; bold or italic marks around the line are
ignored). The line can be anywhere: text after it (a `## Questions` section) changes nothing.
A line inside a fenced code block or a quote (`>`), a marker inside a sentence, a template
line whose reason is still a `<placeholder>`, and the `STATUS: DONE` line right above such a
template line never count. A `verdict` role is read from the last non-empty line, as before.

A child that ends with no valid marker has one of two states. `crashed` means the PROCESS
died: a non-zero exit, the watchdog kill, a transport error, or a dead pid found by the
reconcile pass. `no-status` means the child ended normally but made no claim. For
`no-status` the tool looks at the work before it decides:

- **analyst**: the plan file changed in this run → the run is `done`; the plan is linted and
  the round is recorded as for any round (a red STRUCTURAL lint is `plan-invalid`, and the
  next brief carries the errors; prose findings ride a wording-fix pass, §8 "The plan loop").
  The plan file did not change → `no-status`; the plan record is kept.
- **implementer**: the branch is pushed (the worktree HEAD is the remote branch head, ahead
  of the base) and the notes file was written in this run → `done` (PR + `dl/in-review`).
  Else `no-status`, and no PR is opened.
- every other role: `no-status`.

A run that the work proved carries `NOTE (decided by the tool): …` in its report. The
orchestrator handles `no-status` like `crashed`: it reads the report, then re-dispatches.

**scenario-judge** (spawned by the stage script, never dispatched) is different: it ends with
a single JSON verdict line on the last line — `{"id","satisfied","required","evidence","missing"}`
(id must match the judged scenario; `satisfied` a number in 0..1; `required` a boolean; evidence
and missing strings) — parsed by `scripts/scenario-stage.sh` (via `foldJudgeRun`), which decides
green/red, never the agent. An invalid verdict, a non-zero judge exit or a spawn failure both
score 0.

**In-flight changes.** Edit the issue (source of truth) → `devloop_cancel` → re-dispatch; the
resumed child re-reads the ticket first, discards invalidated partial work per brief and logs
the decision. `MULTIPI_LIST_LAG_RETRY_MS` bounds the one GitHub list-lag retry of the
open-ticket lookup (default 1500 ms).

## 8. Roles

| Role | Tools | Disposition | Contract |
|---|---|---|---|
| `implementer` | pi defaults | own worktree per ticket, consumes an implementer slot | one ticket end to end: tests first (each acceptance criterion a named test, failing for the right reason), small Conventional Commits ending `Refs #n`, targeted tests + fast check only, push when green, notes file, terminal `STATUS:` line |
| `code-reviewer` | `read, grep, find, ls, bash` | the ticket's worktree | independent strict review of the branch diff vs base; must-fix / should-fix lists; terminal `VERDICT:` line; CHANGES REQUIRED re-dispatches until APPROVE |
| `verifier` | `read, grep, find, ls, bash` | repo root, free-form task | read-only audit of real run outputs against expectations; one line-anchored `VERIFICATION: PASS\|FAIL` line before the terminal `STATUS:` line — the role file carries the contract (#273) |
| `analyst` | `read, grep, find, ls, edit, bash` (inspects the repo; writes only the plan file) | repo root, no slot | decompose a spec (`spec`) or operator feedback (`focus`) into an ordered ticket plan — one child authors the plan file per round, appending incrementally across rounds (#445); the ORCHESTRATOR raises the issues — a child never creates scope |
| `scenario-writer` | `read, write, edit, ls, bash` | repo root, no slot; reads the ticket + spec, NEVER the code | writes the ticket's holdout scenarios to the store; report lists the scenario titles and posts them as a review comment |
| `scenario-judge` | `read, grep, find, ls, bash` (spawned by the stage script, never dispatched) | per-scenario headless run in the gate worktree | judges ONE scenario (`MULTIPI_SCENARIO_FILE/ID/TARGET`); the script decides green/red, never the agent |
| `plan-reviewer` | `read, grep, find, ls, bash` | repo root, no slot; contract `verdict`; run by the built-in `ticket-review` and `plan-review` stages | reviews ONE planned ticket (alone, as the implementer who gets it and nothing else) or the WHOLE plan against a findings checklist; ends `VERDICT: APPROVE` / `VERDICT: CHANGES REQUIRED`; the tool parses the verdict line, never a score (#444) |

Guarded roles (the role guard, §4): every role but `analyst`, `scenario-writer` and
`scenario-judge` — a project role is always guarded.

**Style block.** Every brief carries the plain-language style block (plain-language spec
2026-12-13 §5, ticket #207). The block is the repo's `templates/style.md`, resolved at dispatch.
It carries the template's rules plus a report-budget line when `prose.report_words` names the
role (§6); a role without a budget gets no line.

The GUIDANCE rides every brief whatever the prose config — enforcement is opt-in (#417),
guidance is not. An absent block or `prose: false` drops only the report-budget line.
A missing, empty or unreadable template yields no block; dispatch never fails on the
template. `scripts/install.sh` ships `templates/style.md` into the target's
`templates/` dir. The bundled role files never copy the block — the template is the one place
to change the rules.

**Project roles.** A project adds a role with one committed file, `.pi/agents/<name>.md`; a
same-named file overrides a bundled role's prompt, tools and model. The project layer is read
from the MAIN repo root AT THE BASE BRANCH (`git show <base>:.pi/agents/…`, materialised under
`<state>/roles-base/`), never from a ticket worktree or an uncommitted working tree: a gated
branch cannot redefine the role that reviews it (the `checks` rule, §6). Only when the base ref
does not resolve is the working-tree directory read. Optional frontmatter keys, with
fail-closed defaults (an unknown value reads as the default):

| key | values | default | meaning |
|---|---|---|---|
| `contract` | `status` \| `verdict` \| `score` | `status` | the terminal line (§7) |
| `cwd` | `root` \| `worktree` | `root` | where the child runs; `worktree` needs a `ticket` whose worktree exists |
| `inputs` | `image` | (unset) | the role wants to see images; the dispatch selects the model (§7) |

The six bundled roles keep their pinned contract and disposition; the keys never change them.
A role with no dedicated brief gets the generic one (`assembleRoleBrief`): the ticket (number,
title, body), branch, base, working directory, the `task` / `spec` / `focus` text and the
terminal-line contract stated verbatim. `scripts/doctor.sh` lists the roles and fails on a
`roles.<name>` config override that names no role.

**Review stages.** A `stages[]` entry with `at: "review"` (§6) places a role after the code
review's `VERDICT: APPROVE` and before `dl/approved`; the ticket stays `dl/in-review` (no new
label). The role's contract must be `verdict` or `score` (a `score` role needs the stage's
`rubric`), and the role's OWN template must state its contract line (ticket #478): a
`verdict` role's prompt mentions `VERDICT:`, a `score` role's the score JSON. `scripts/doctor.sh`
flags a stage role whose template never states the line — the setup-time catch of the #478
dead end (a role that emits no verdict line satisfies the stage never) — and the dispatch
receipt carries the same warning when the gap survives to runtime. `devloop_dispatch {stage, ticket}`:

1. **Fingerprint** (`stages.ts`). A stage record is bound to CONTENT, not to a commit: take the
   files that differ between `merge-base(base, head)` and `head` (base = the remote-tracking
   base when it exists, else the local one), keep those matching `paths` when set, and hash the
   sorted `<path> <blob id at head>` lines (`-` for a deleted file). A rebase onto a base that
   did not touch those files keeps the fingerprint; a commit that changes one changes it. No
   file left, or a `labels` miss → the stage records `skipped` and no child is spawned. A
   stored `APPROVE` with the same fingerprint → `already approved`, no child.
2. **`prepare`**, if set, runs in the child's cwd, in its own process group, bounded by
   `prepare_seconds` (TERM → KILL of the group; the group is swept on every exit), with the
   five `MULTIPI_STAGE_*` seams (§13). Trust rule: the command string comes from the base
   config, and a script it runs must too — the stage lists such files in `trusted_paths` and
   calls them through `$MULTIPI_STAGE_TRUSTED`, which holds their BASE version (`git archive`).
   A `prepare` that fails or times out is a failed round: no child is spawned and the log tail
   is the must-fix finding. It is also the place for machine checks that need no model.
3. **The child** gets the generic brief plus the stage inputs (`MULTIPI_STAGE_OUT` and every
   file in it), the rubric, and the text-mode note when it applies. It takes no implementer
   slot. Dispatch key and report file: `stage-<name>-<ticket>`.
4. **The result is decided by the tool** and appended to the stored report as
   `## Stage result (decided by the tool)` ending `VERDICT: APPROVE` or
   `VERDICT: CHANGES REQUIRED` — a `verdict` role's own line, or `decideScore` over the rubric
   (text mode skips the `needs_image` items); an invalid score line is a failed round. The
   record goes to `<state>/stages.json` (`<name>-<ticket>` → result, round, judged sha,
   fingerprint, report path). An interrupted, crashed or `no-status` child changes no record.

A required stage is SATISFIED for a branch when its record is `APPROVE`, `OVERRULED` or
`WAIVED` for the branch's current fingerprint, or the stage is skipped. `OVERRULED` is the orchestrator's
decision to set a `CHANGES` result aside (`devloop_overrule`, §3): to judge a reviewer's
verdict is the orchestrator's job — it overrules when the findings give no path forward or
are not critical, never for a correctness or security finding. `WAIVED` (ticket #478) is the
recorded waiver of a stage the loop cannot satisfy — the ground distinct from overrule: a
stage role that emits no parsable verdict line leaves the stage `pending` forever, and the
waiver (`devloop_overrule {ticket, stage, reason, waive: true}`) satisfies it until the
content changes. Enforcement: `devloop_gate` refuses with
`stage-pending` (§3); the stop gate names "#n awaiting stage <name>" with the dispatch call,
or — when the stage asked for changes on the current content — sends the implementer back
(§4); `devloop_status` lists each in-review ticket's stages as `pending`, `running`,
`approve`, `changes (round n/max)`, `overruled (was changes, round n/max)`, `waived` or `skipped`. A `CHANGES` result is the re-dispatched
implementer's mission exactly like an outstanding review verdict (the #172 brief names the
stage report); after the fix round the code review runs again, then each stage whose
fingerprint changed. Budget: at `max_rounds` consecutive CHANGES rounds a required stage sets
`dl/blocked` with a comment holding the last findings; a non-required stage parks its
findings as a ticket comment and never holds the gate.

**The review loop** is mechanical and bounded: CHANGES REQUIRED → comment the must-fix list
verbatim → re-dispatch the same implementer → re-review. A re-dispatch onto a ticket whose stored
review report (`review-<n>`, verdict parsed from its last parsable `VERDICT:` line — `parseReviewVerdict`)
carries an outstanding verdict (anything but APPROVE, or no parsable verdict) states the mission IN
the brief: the child implements every finding and cites each with its commit in a `## Findings
addressed` section — a verify-only fix round is FAILED (ticket #172), and the orchestrator's
collection check is branch-head-moved-past-the-reviewed-commit + findings-cited, else re-dispatch.
Must-fix rounds never count toward the
budget; at/over `review.max_followup_depth` the should-fix tail is ACCEPTED (`scripts/polish-tail.sh`)
and parks verbatim as a comment on the reviewed ticket — the ticket's own comment thread is the
record, and no polish-backlog ticket is ever created — while the ticket proceeds as `dl/approved`.
Terminus: the comment is where polish converges (see `docs/LEARNINGS.md`).

**The plan loop.** A ticket plan is not raised as tickets until the machine and a reviewer
accept it (spec 2026-12-09 §4). The order is fixed and the dispatch tool enforces it:

1. **Analyst** — `devloop_dispatch {role: "analyst", spec|focus}` writes the plan file
   `<notes>/tickets-<slug>.md`. Format per ticket: `## Ticket: <title>`, `Why:`, `- [ ]`
   acceptance criteria, `Depends on:` (an earlier ticket title of this plan, an open ticket
   `#<n>`, or `none`), `Size:`, `Visual: yes|no`; then `## Out of scope`,
   `## Coverage` (spec mode: one line `<spec heading> → <ticket titles>` or `→ out of scope`
   per `##`/`###` heading of the spec) and, with `plan.design_direction`, `## Design direction`.
   With `docs.prd` set, every ticket also carries `Ledger:` lines, and the first-slice plan
   carries a `## Ledger` section (below, ticket #192).

   **One child per round** (ticket #445 — the #435 FOUNDATION/TICKETS chaining is removed
   as over-engineered). One analyst child authors the plan file per round: the opening
   sections first, then each ticket, appended incrementally with bash heredocs and verified
   as it goes. A plan larger than one reply accumulates across rounds — each round's brief
   starts from the file on disk, editing named units in place and appending new sections.
   Every recording spends exactly one round; no phase sub-state and no `chainOf` tag exist
   on records or dispatch entries. Legacy state reads cleanly: an untagged dispatch entry
   blocks its own re-dispatch as always, and a record carrying the retired `phase` field is
   ignored (the #416 optional-field precedent).
2. **Plan lint** (the machine, `plan.ts`, no model time) — on the analyst's `STATUS: DONE`.
   Errors, each naming the ticket or the heading: a ticket with no criterion / `Size:` /
   `Visual:`; a duplicate title; a `Depends on` that names no EARLIER ticket of the plan —
   and, for a `#<n>` entry, no open ticket either (the open set is one `gh issue list` read
   at lint time; an unreadable tracker accepts `#<n>` structurally, because dependency states
   are enforced at dispatch, never here); no
   `## Out of scope`; and in spec mode no `## Coverage`, a spec heading the coverage omits, a
   coverage line that names no ticket, a ticket no coverage line names. With
   `plan.design_direction`: no `## Design direction`; and when a ticket is `Visual: yes`, the
   first ticket must be the design foundation (title starts "Design foundation"; its text
   commits the token file and the check that fails on a literal colour value outside it) and
   every other visual ticket must depend on it, directly or through its dependencies. The
   lint returns TWO lists (ticket #416): `structural` and `prose`. A red STRUCTURAL list is
   the result `plan-invalid`: no review runs. A prose finding never invalidates the round
   on its own.

   With the `prose` block on, every ticket block is prose-linted too (plain-language spec
   §4.1, ticket #205), and the findings ride the PROSE list (ticket #416). Each finding
   names the ticket, shaped `line <n> <rule>: <quote>` — the line counts inside the ticket
   block. Prose off (`prose: false`, or an absent config block — #417) skips the lint
   entirely (Configuration table). Identical finding lines carry a `[hit i/m]` marker. A
   block past the 16384-character lint window is linted only to the cut, and the cut is a
   prose finding of its own (the wording-fix pass trims the block).

   **The wording-fix pass** (ticket #416). A prose-only red does not kill the round: the
   next step is a WORDING-FIX pass — re-dispatch the analyst; its brief (`## Wording fix`)
   quotes the exact findings and instructs the child to adjust the wording of the named
   units only, keeping the structure, the ticket set and every other line byte-for-byte. A
   full analyst round (a structural error or a required stage's CHANGES) carries the prose
   findings beside the lint errors, so one rewrite can clear everything. The pass consumes
   a round and is recorded in the plan record as the `proseFix` marker (round, findings,
   streak) — not a no-progress round: the content-hash keys move with the wording. Bound:
   TWO consecutive passes that leave the SAME findings stop the loop on the BLOCKED analyst
   path (stop-and-ask), naming the stubborn units; findings that moved are progress. A
   required stage's CHANGES outranks the prose red (the round must carry the review
   findings); a NON-required stage's does not.
3. **Ticket review** — `devloop_dispatch {stage: "ticket-review"}`: one child per planned
   ticket with no result for its CURRENT text (sha256 of the ticket block). At most
   `implementers.max` run at a time; keys `stage-<name>-t<n>`. Each child gets that ticket and nothing
   else. Findings checklist (ticket level): testable criteria, self-containment,
   right-sizing, grounding.
4. **Plan review** — `devloop_dispatch {stage: "plan-review"}`: one child for the whole plan,
   key `stage-<name>`. Findings checklist (plan level): real coverage, substantive
   duplication, sound ordering, invented scope.
5. **Approved** — the orchestrator raises the tickets, verbatim, in plan order.

Stages 3 and 4 are the built-in stages (role `plan-reviewer`, required, binary verdict — no
rubric, no threshold, #444): the tool reads the reviewer's `VERDICT:` line; a report with no
verdict line is no claim — the stage re-dispatches and spends no round. A
`stages[]` entry with `at: "ticket"` or `at: "plan"` adds a stage at that point; one with a
built-in's name replaces it; `plan.review: false` removes both built-ins. A stage is refused
unless it is the next step. A failed required stage or a red STRUCTURAL lint sends the
analyst back: the next analyst brief carries the lint errors, the prose findings and the
paths of the reports with findings (`## Plan round n/max`); a prose-only red sends the
wording-fix pass instead. A ticket whose text did not change keeps its result; a changed plan
file always gets a new plan review.

**The ledger slice of the plan** (spec-ledger §4, tickets #191/#192). With `docs.prd` set,
the plan is sliced against the spec ledger. The increment is UNCAPPED (ticket #440): the
slice size is the analyst's judgment under the quality rules — the minimal-complete set for
the Definition of Done, vertical slices, falsifiable criteria, dependency order. The FIRST
slice (no ledger on the base) carries a `## Ledger` section. One entry per PRD heading, in
PRD order, carrying the PRD's own heading text. Markers and backticks are tolerated exactly
as the coverage parser tolerates them.

Each entry carries its requirement rows as `- [ ] <requirement>` lines. An excluded
heading appears as `<heading> → out of scope: <reason>` and carries no rows. Every LATER
slice carries NO `## Ledger` section: its tickets name the base ledger's gap rows. Each
ticket stays a bounded unit: one implementer pass each.

Every planned ticket carries `Ledger:` lines — one line per named row. The value is the
row's requirement text verbatim: the exact string after the `- [ ] ` checkbox prefix,
trimmed; no checkbox, no ` — #<n>` suffix. Several rows are several repeated `Ledger:`
lines. `Ledger: none` is the single exception form, for a ticket with no PRD requirement;
it names no row and never triggers the title match below. The `Ledger:` grammar is ONE
grammar on both parser sides. `plan.ts` (the lint) and `scripts/ledger.sh` (the writers)
read the same lines by the same rule, pinned on the same fixture strings in
`tests/unit/plan.test.ts` and `tests/smoke.sh`.

The plan lint enforces both shapes (ticket #191). Mode "first" demands the `## Ledger`
section covering every spec heading, an out-of-scope entry counting. Mode "later"
validates the tickets' `Ledger:` lines against the base ledger and refuses a `## Ledger`
section. A focus dispatch is exempt from both modes. In both modes the lint runs the
second direction too (ticket #446): every GAP row of the row set — the plan's `## Ledger`
section in mode "first", the base ledger in mode "later" — must be named by at least one
ticket's `Ledger:` line; the error names the unclaimed row. Ticketed or merged rows are
exempt, and a plan linted without the ledger option never runs the check.

**The slice flow after APPROVED** (ticket #192). Raise the tickets first — their titles
are what the ledger writers resolve. Then `scripts/ledger.sh seed <plan-file>` on the
first slice (the seed branch rides FIRST in the next gate train), or
`scripts/ledger.sh tickets <plan-file>` on later slices. Seed writes the covered rows as
`- [ ] <requirement> — #<n>`. Each out-of-scope entry maps to a `- <heading> — <reason>`
bullet under the ledger's `## Out of scope`, and the heading appears in no other section.

A planned ticket title matching no open issue is rc 2 on BOTH subcommands, naming the
title, before any branch is written. `Ledger: none` never triggers it. A tracker that is
unreachable warns instead and leaves the rows unnumbered.

**When the loop stops** (the tool says STOP: the orchestrator raises nothing and asks the
user). (1) The **no-progress stop**, at any round: three rounds in a row owe exactly
the same (one repeat can be a failed try at a fix; the stop is lenient on purpose) — the same set of lint errors, and CHANGES (required stages)
on the same UNCHANGED content: a planned ticket whose text the analyst did not change (case
and white space ignored), or a plan stage on an unchanged plan file. A ticket that is
rewritten and gets CHANGES again is progress, not a repeat — many review turns on one
ticket are the normal work of the loop, and only the backstop bounds them. The
STOP text names the errors or the items that repeated. Dispatching the next analyst round
records the round's owed set (`owed`): the lint errors, the CHANGES items, the `streak` of equal rounds.

(2) The **backstop**: `plan.max_rounds` analyst rounds (default 15). It caps runaway cost;
a plan that makes progress in every round is not stopped by it early. A non-positive integer
DISABLES the backstop (ticket #410): the round stop never fires, and every round line
renders `round N (no cap)`. The residual is named: an oscillating plan whose owed set changes
every round runs unbounded in cost. No automatic detector exists for it — the watchdog wakes
silent sessions; it does not judge plan economics. Disabling is an operator decision taken
with that sentence in view.

**Format rules the lint is strict or lenient about** (ticket #181). A ticket title must not
hold `,` or `;` (they separate titles in `Depends on` and Coverage): a lint error. A
Coverage line may carry the `#` marks and backticks of the heading (`- ## Storage → …`):
they are removed before the match. A coverage error for a spec heading shows the nearest
Coverage line that matched no heading, when one exists (`found "…" — write the heading text
only, exactly as in the spec`).

**The heading backtick rule** (ticket #240). Spec headings follow the SAME rule as the
Coverage lines: surrounding backticks and a leading `#` marker are not part of a heading.
`specHeadings` normalises every heading by it, and the seed reader's awk `norm` is the
same rule. A backticked PRD heading therefore matches a plan line spelling the stripped
text, under either arrow.

The record is `<state>/plan.json`: the analyst key, the spec path and its sha256 (or the
sha256 of the focus text), the plan path and sha256, `drafted|approved`, the round, the
lint errors, and per stage the result marks (each bound to the sha of what
was reviewed).
**Enforcement:** while the record is `drafted`, `devloop_dispatch` of an implementer is
refused with `plan-pending`, the stop gate withholds the "startable" clause and drives the
next plan step, and `devloop_status` shows a `## Plan` section (state, round, lint, each
ticket's result, the next step). **Restart from any point:** the record is reconciled on
every read — kept when the plan file and the spec still match their recorded sha256 (the
loop continues from the recorded step), dropped with the logged reason (`plan record
dropped: …`) when the plan file is missing or differs, or the spec changed. An abandoned
plan needs no flag: delete the plan file, or dispatch the analyst on another source.

**Design direction.** With `plan.design_direction` set, the analyst decides the product's
look and feel itself (from the spec's guidance when the spec gives any), writes it as the
plan's `## Design direction`, and plans the design foundation ticket that commits it to the
configured path together with the design tokens (named values: colours, spacing, type). No
other ticket may hold a literal design value — the foundation's check fails on one — so the
design can be changed later in one place. Once the file exists on the base branch, the
implementer brief and every stage brief name it.

## 9. Dark factory: scenario store, stage, guard

The **store** is a directory of Markdown scenario files (any depth, nothing under `.git`):
`id` frontmatter (`[A-Za-z0-9._-]+`), `required` flag, user/goal + preconditions + steps +
`Satisfied when` in the USER'S terms. Duplicate ids: first file in path-sorted order wins.
Sealed ids (the deterministic checksum fraction) stay hidden from the writer. A `t<ticket>-`
prefix is the ticket-coverage grammar (exact prefix: `t12-` covers 12, never 123). With the
store on, a ticket is startable only when a valid scenario covers it.

The **stage** (`scripts/scenario-stage.sh`) runs in the gate AFTER the checks, on the train top:
it starts the system under test (`scenarios.run`, first printed line = target), runs every
valid scenario through a judge, scores against `pass` / `min_satisfaction`, and folds its
verdict into the gate's UNCHANGED exit contract (red stage → the gate is TRAIN RED exit 1 with
no train record; stage usage/config → exit 2 without the TRAIN RED word; store off → the gate
keeps its pre-stage behaviour (the stage is not run and nothing is printed); store on but a
check failed → the gate prints `scenarios skipped`). Judges are one-shot headless children
spawned by the script itself (own process group, TERM→KILL); a non-zero judge exit scores 0
even with a well-formed verdict line. **Log hygiene (pinned):** `train-scenario-results.jsonl`,
`train-scenario-judge/` and `train-scenarios-run.log` hold judge evidence and sealed ids — they
are NEVER forwarded to an implementer/reviewer/verifier; only the `missing` text of
unsatisfied scenarios travels back.

## 10. Permission model

The agent is a trusted partner inside the sandbox. The permission model is an advisor, not
a wall. Nothing mechanically blocks a command. The classifier reports a posture; the agent
honours it by judgment.

Three rule classes live in `permissions.json`:

- **allow** — the agent does it, no question.
- **deny** — the agent stops. A chat "yes" does NOT lift a deny; only a settings change does.
- **ask** — the agent asks the operator in chat. The operator's "yes" permits that one instance.

The `"ask"` posture (`policy.posture`) is the strict flip: an unmatched command reports
`ask` instead of `allow`.

The classifier is `extension/src/policy.ts` — a deterministic string-pattern matcher.
`loadPolicy` reads the policy; `evaluate` returns a verdict (`allow`/`deny`/`ask`) plus the
deciding rule id. Precedence is deny > ask > allow. An unusable policy fails closed: every
command reports `deny` until the files are repaired. `policy.sh show` and `policy.sh explain`
are the operator-facing surfaces; both import the SAME evaluator, so what you see is what the
classifier reports. The exit code never blocks — `explain` is a report, exit 0 for any verdict.

There is NO mechanical hard-block and NO absolute-deny class. There are no ask-tokens, no
minter CLI, no token store, no consumption path, and no policy shims. The audit trail is the
chat history: an ask and the operator's answer live in the conversation. The 2026-11-09
separation-of-duties spec (per-role OS users + a secure audit log) is PAUSED — neither was
built, so the mechanical enforcement it described has no ground to stand on.

**Honest limits.** The classifier sees the command STRING. Quoting, wrapping, substitution
and compound lines (`cd … && …`) can hide what really runs. The structural grammar
(`scripts/policy-shims/lib/classify.sh`) adds git/gh predictions over the string; `policy.sh
explain` renders them as a PREDICTIONS section. These are signals for judgment, never gates.

**Guided arming (opt-in).** A fresh install carries no armed policy: the doctor's "policy not
configured" line stays `optional` and points at `scripts/policy.sh seed`. The installer copies
the seed into the target's `.pi/templates/permissions.json`; it NEVER writes the target's
`permissions.json` — arming stays opt-in. `policy.sh seed` writes the seed to the repo root
(refusing an overwrite without `--force`, or a DIRECTORY at the destination), prints every rule
class present with its one-line reason, then runs the doctor's policy-validation leg — the same
`loadPolicy` import — and reports the loaded verdict, posture and rule counts.

**The sanctioned carrier** (`scripts/push-rebased.sh`, ticket #199) is the loop's lease-pinned
feature-branch force-push. It is a self-guarding loop script, not an exemption: it refuses the
base branch before any push, its lease is mandatory and pinned to the caller's exact expected
pre-image (`--force-with-lease=<ref>:<oid>`), and every push attempt appends one JSONL audit
line to `<logs_dir>/push-rebased-audit.jsonl`. rc: 0 pushed · 2 usage/config · 3 base-refused ·
anything else the git push's own exit.

## 11. Liveness and operator console

The **sidecar** (per-TUI-session heartbeat document) records session liveness, the in-flight
devloop tool + elapsed, and the watchdog's wake watermarks. One command dispatches the
operator surfaces: `scripts/multipi` → `status | board | interrupt | watch | doctor`, rc
passthrough; `multipi help` shows the rc contracts; an unknown subcommand is the dispatcher's
own rc 2. The named scripts remain fully standalone.

**The two-family wake model** (ticket #472) frames the boundary. Family A is the settle-time
stop gate (§4): in-session, synchronous, ORCHESTRATOR-ONLY — a child session settles freely,
the loop gate never drives it. Family A dedupes by the K=3 per-clause repeat count and the
nudge interval (`stop_gate.nudge_interval_ms`). Family B is the watchdog + wake inbox (below):
the async daemon, targeted at the live orchestrator PROCESS, deduped on the 3600 s wall axis,
per tool-seq and provenance seq, consumed-equals-delivered. A one-shot child belongs to
NEITHER family: it is KILLED, not woken, when silent (`child_silence_minutes`), and its report
wakes the orchestrator through Family B.

- `multipi-status.sh` — one line (state, in-flight tool + elapsed, heartbeat age, pid, tty,
  RAM/swap). rc 0 live · 1 idle · 2 STALE/wedge · 3 dead (the line says OOM-kill is the
  likely cause and points at `journalctl --since <start> | grep oom-kill`) · 4 bad usage /
  unreadable sidecar.
- `multipi-interrupt.sh [--dry-run] "msg"` — queue a message into the project's wake inbox
  (ticket #163: the channel every wake uses — see below); a live orchestrator session's
  extension delivers it via `pi.sendUserMessage`. rc 0 queued · 4 usage · 5 no live session
  (no sidecar, or state not active|idle) · 6 no live session to target (the kill-and-resume
  fallback is printed — a dead orchestrator has no inbox reader).
- `multipi-ack.sh <key>` — the orchestrator-side report ack (ticket #252). Books one
  dispatch entry's current terminal generation into the seen ledger
  (`<state>/reconcile-seen.json`), the cursor `devloop_status` books on collection. A
  report collected OUTSIDE `devloop_status` — read directly — acks here, so the
  watchdog's wake condition sees it collected and a deferred wake never re-fires for it.
  The report wake names the generation's landed age: `(landed <age> ago)`; a deferred wake
  for an already-collected report self-identifies as stale from the text alone.
  A running entry, an unknown key, missing state or a corrupt ledger refuse (rc 2,
  nothing half-written). A corrupt ledger is never rewritten — the other bookings would be
  lost; the write is atomic and write-only-on-change.
- **The wake inbox** (ticket #163) is the delivery channel between the watchdog, the
  interrupt surface and any live orchestrator session: `<state>/wake-inbox/<seq>-<kind>.json`
  (`{seq, kind, message, createAt, daemonStamp}`, written atomically, ledgred
  `INBOX kind=<k> seq=<s>` in watch.log; kinds tool/wedge/stall/report/blocked/interrupt).
  Every live session's extension scans the inbox on its liveness tick (15 s). It
  delivers each pending intent via `pi.sendUserMessage(message, { deliverAs: "steer" })`
  and moves it to `consumed/` — consumed = delivered, structurally. The retired
  pts-paste channel was output-direction: every pasted wake was a false-positive
  delivery.

  Every daemon-composed wake message embeds its own intent seq — `[seq=<seq>]` right
  after the kind label (ticket #243). `lv_write_intent` substitutes the seq at the
  compose site, so the message's seq, the filename's seq and the `INBOX` ledger's seq
  agree by construction. The collector cross-references the embedded seq against
  `consumed/`. A wake whose seq is absent or unmatchable is UNPROVENANCED — refuse it,
  ledger the refusal, never act on it. Unprovenanced "REPORT LANDED" wakes were
  observed arriving from outside every recorded delivery path. The interrupt surface's
  operator text carries no embedded seq — the operator's own action is its provenance.

  The `deliverAs` mode is load-bearing: pi REJECTS a sendUserMessage while the agent
  is streaming unless a delivery mode is declared. The runtime binding folds that
  rejection into an extension error the extension cannot observe. `"steer"` folds the
  wake into the current turn (the stall/wedge wakes fire precisely mid-turn); an idle
  session still triggers a turn
  immediately. A rejection leaves the
  intent pending (logged once, retried next tick); intents are per-project, so any live
  session consumes first (the resumed-session semantics); the daemon owns TTL expiry
  (`MULTIPI_WAKE_INBOX_TTL_MS`, default 24 h — `INBOX-EXPIRED` bounds accumulation); an
  intent unconsumed past `MULTIPI_WAKE_INBOX_GRACE_MS` (default 120 s) while the session's
  heartbeat is not advancing escalates `WAKE-DEAD session=<pid>` + the kill-and-resume hint
  (once per session per 3600 s; informational — the rc table is untouched), and the board
  renders past-grace pendings as rc 2.
- `multipi-watch.sh` — the watchdog. As a one-shot it checks: a tool in flight > 12 min
  (`MULTIPI_WATCH_TOOL_MS`) → WAKE. A heartbeat silent > 10 min → WEDGE (outranks the WAKE).
  A zero-progress stall (ticket #157) → `ZERO-PROGRESS STALL …` (outranked by the WEDGE and
  the long-tool WAKE, outranking the report wake). It counts K consecutive ticks
  (`MULTIPI_WATCH_STALL_TICKS`, canonical decimal, default 6; 0 = disabled; malformed ⇒
  silent default) where NO loop-state artifact changed. The newest mtime of `dispatch.json`,
  the gate-train records, the `trains/` ledger entries, `logs/train-*.log` and `reports/`
  is unchanged.

  And at least one artifact exists: a loop with no state artifacts has nothing to measure;
  the pre-dispatch phase is the stop gate's business.

  Every in-flight child is within its expected bound
  (`MULTIPI_BOARD_CHILD_BOUND_MIN`, the board's child-bound seam, default 480 min.
  0 = disabled means a legitimately slow child never starts a streak). And the heartbeat
  is fresh (dead/idle sessions are the existing conditions' business, not this one's).
  Evaluated on ACTIVE ticks only (the sidecar's state is the authoritative busy/idle
  signal — "active" = a tool in flight. An idle no-op, e.g. an acked report, stays the
  plain HEALTHY no-op, never a stall.

  And a non-active tick neither accrues nor resets the streak — it
  freezes it). Any triad miss resets
  the streak (an artifact mtime move — a child report landing among them — an over-bound
  child, a non-fresh heartbeat); the wake dedupes on the shared 3600 s wall axis (a
  delivered wake ledgered as a `WAKE stall ticks=<n> kids=<k>` line starts the window; a
  due repeat logs `STALL-SKIP recent ticks=<n>`, an undelivered one `STALL-NO-TARGET
  ticks=<n>` and starts no window — the existing rc 6 row; accumulating ticks log `STALL
  n=<n>`); the streak state is `<state>/watch-stall.json` (atomic; lost/corrupt ⇒ a fresh
  baseline); the one-shot rc table is untouched; a child that turned terminal in `dispatch.json` with an uncollected report → one `REPORT
  LANDED` intent queued per report; an open `dl/blocked` ticket past 4 h (`MULTIPI_WATCH_BLOCKED_MS`)
  → at most one nudge per ticket per 24 h, naming the ticket and its question, with
  "now resumable" wording only when every `Depends on #k` is verifiably MERGED (closed +
  `dl/merged`, #186 — closed alone is the hand-closed shape and never claims). The blocked
  timer RESETS on ticket activity (ticket #478): the age counts from the NEWEST of the
  `dl/blocked` label event and the newest comment's `created_at` — time during which the
  ticket was worked on is not waiting time, and a reset pulls the age under the bound the
  nudge stays silent. The question reader is `dl_blocked_question_thread` (the board's same
  reader): the newest text with a marker wins, else the newest with a `?` line, else the
  newest with a numbered-options question — a lead-in line ending in `:` above a numbered
  option, or a bare numbered option line (#478: the shape that read as "(no question found
  in issue)"). A REPEAT nudge — one already delivered for the ticket and the 24 h window
  lapsed — does not nag again (the wording says "no decision since the earlier nudge",
  never "no response": a comment older than the blocked bound does not suppress the
  nudge, #478): it advises the least-degrading
  reversible step (record the assumption and proceed, or park the ticket with a comment
  naming the wait), and the log line carries `activity=1` when a comment reset the start.
  Deduped: one
  wake per tool-seq AND per 3600 s on the wall axis; blocked and report ledgers are the watch
  log itself. Targeting (ticket #153, retargeted by #163): every wake resolves its target
  FRESH per check — the sessions
  registry (`<state>/orchestrator-sessions.json`, schema 1: sessionId → {pid, startedAt} —
  maintained by the extension's liveness seat: session_start adds, session_shutdown removes;
  a merge-safe bounded-CAS publish, so co-resident sessions never drop each other's entries)
  supplies the newest LIVE session, else the sidecar's pid WHEN IT IS STILL ALIVE — a target
  is a live orchestrator PROCESS, not a terminal (delivery runs through the wake inbox, so
  liveness is the only qualification); "" = no live session to target = the rc 6 row.

  A change of the resolved pid
  is ledgered in the watch log: `TARGET pid=<n>` on the first recorded resolution,
  `RETARGET pid=<n>` thereafter (the audit of which session is current). The daemon is
  repo-owned, not launcher-owned: its pidfile is the only ownership token — a live pidfile
  wins (a second launch, from any TUI session, is a no-op), and a DEAD pidfile is swept at
  the next launch and taken over; a launcher's death never kills the daemon, and the daemon
  serves whatever session is current through the registry.

  The daemon's pidfile is VERSION-STAMPED (ticket #149 — the stale-resident incident: bash
  parses the script once at startup, so a liveness-only pidfile can never notice a resident
  running an older file): one line `<pid>\t<16-hex>` — the stamp is the first 16 of the
  sha256 of the `<sha256>:<path>` lines of the scripts the daemon runs (the script and
  the glob of `lib/*.sh` it sources), written once at acquisition and removed by the
  daemon's traps. The launcher also verifies the PID ITSELF (ticket #149 review round
  1): a live pid whose cmdline does not carry `multipi-watch.sh` + `--daemon` (a
  recycled pid — an innocent process) is swept like a dead line and never TERMed,
  whatever the stamp says. Within a verified daemon: a second launch of the SAME
  script sees a live same-stamp resident and exits 0 ("already running", no kill);
  a launch that cannot verify the resident's code — a legacy numeric-only line
  (stamp UNKNOWN) or a different stamp — UPGRADE-replaces it: `UPGRADE
  old=<pid> new-hash=<16hex>` is logged, TERM is sent, the launcher polls for release
  (every `MULTIPI_WATCH_UPGRADE_STEP_MS`, default 5 s — 0 is refused at startup,
  rc 4, before the pidfile is touched: a zero step would spin the launcher;
  capped at
  `MULTIPI_WATCH_UPGRADE_CAP_MS`, default 120 s = 2× the 60 s interval — the old daemon's
  deferred TERM trap means a live resident may ignore the TERM for up to one full interval)
  and acquires; cap exceeded → `UPGRADE-TIMEOUT old=<pid>` logged and the launcher exits
  rc 4 (never two daemons — the extension's auto-start stays liveness-only, so a launch of
  a newer script self-replaces the older daemon; manual start once the old one exits).
  A dead pid (either line form) is swept quietly; a corrupt line is removed.
  As `--daemon` (auto-started by TUI sessions, single-instance pidfile) it ticks
  on a cadence (`MULTIPI_WATCH_NOW_MS` seam). The one-shot rc table is untouched by all of
  this.

  **Gate leg logs join the stall artifact set** (ticket #249). The newest mtime now also
  covers `logs/train-*.log` — the gate writes them leg by leg during a synchronous run.
  Pre-fix the triad could not see them, so every 7-10 min gate window false-fired the
  stall wake. The logs dir resolves through the gate's own `logs_dir` config. Only the
  `train-*.log` pattern counts: an unrelated write under `logs/` must not mask a real
  zero-progress spin.
- `multipi-board.sh` — the one-glance dashboard for a human product owner: pure-read,
  offline-friendly (gh degrades to a local-only render). rc 0 nothing needs the human · 1 ≥1
  `dl/blocked` (rendered first, with its question) · 2 last gate RED, an over-bound child,
  or a wake-inbox intent past its escalation grace (ticket #163: nothing is consuming) —
  2 shadows 1 · 4 bad usage / unreadable state. The blocking question (ticket #183; the
  watcher's blocked nudge uses the same reader, `dl_blocked_question_thread`) is read from
  the comments, newest to oldest, then the body: the newest text with a marker (a
  `## Questions` section or a `STATUS: BLOCKED` line) wins; with no marker in any text, the
  newest text with a line ending in `?` wins; with neither, the newest text with a
  numbered-options question wins (ticket #478). Declared holds (ticket #164) render as
  `holds: …` lines (ticket, age, reason, blocker) with the gate's expiry rule applied —
  an expired hold (blocker POSITIVELY closed on the tracker, or its dispatch entry
  terminal — a dead-running entry counts as terminal, the reconcileState reclaim) does
  not render, an untracked blocker is unverifiable and the hold stays visible (absence
  from the open-issue list is {closed} ∪ {untracked}, never closed knowledge), and a
  hold aged past `MULTIPI_BOARD_HOLD_MS` (default 4h) renders a `└─ Q: HOLD …` question
  line; the rc contract is deliberately UNAFFECTED by holds (a hold is a machine-verifiable
  wait — its genuinely-stuck shape expires into the gate's nudge on its own). The gate line
  carries the TRAIN state (ticket #176): `gate: … — train: <branch>=<stage>[, …]` naming the
  current/last train's branches and their stage (`red` = rode the last red train ·
  `green` = gated, awaiting merge · `merged` = squashed), from `gate-last.txt`'s `branches=`
  field (falling back to the train-green file's branch column for pre-#176 records).
  The per-branch STAGE reads the train's ledger entry when one matches (ticket #266).
- Since #251 the merge writes progress on `<state>/trains/` and consumes the global slot
  only at full-merge complete. Mid-window the slot would lie — a merged branch stages
  "awaiting merge". The board picks the newest entry whose branch set equals the staged
  set; with no matching entry the slot answers as before.
  A green record whose train-green.txt is ABSENT stages its branches `merged` ONLY when
  the branch's local remote-tracking ref (`refs/remotes/<remote>/<branch>`, never fetched)
  is ALSO gone — merge-train.sh deletes the record at full-merge-complete and removes the
  remote branch after the squash (`merge.delete_branch`, default true), so the vanished ref
  is the merged signal. gate-train.sh deletes the record at ITS start too, and a gate killed
  in that window leaves the same artifact shape as a full merge; a still-resolving ref
  therefore stages the branch `green` (awaiting merge) instead of lying `merged`
  (review-176 round 3). Best effort by design: `delete_branch=false` and stale unpruned
  refs both render the conservative `green`, never a false `merged`.
- `doctor.sh` — the readiness diagnosis: it resolves and validates the config and reports
  the factory/store health, the policy, the roles/stages/variables, the docs surface, the
  extension runtime, the provider tool-name grammar, the orphaned branches, the stale
  lifecycle labels and the install's provenance stamp. One surface is NEVER blocking by design (plain-language spec §4.5,
  ticket #210): the prose trend line `info prose: …`. It is one line, printed when the
  prose lint is on. Naming each `prose.paths` file with its share of sentences strictly
  past the buffered sentence limit (cap + 5 words, §6).

  (`<path> <long>/<total> (<pct>%)`, the share being the file's `long-sentence` finding
  count over its TOTAL sentence count — the denominator comes from the ONE engine's
  `lintProseWithTotals` over the whole file, the trend surface, never a diff, never a
  second sentence splitter); a file whose total sentence count is zero (empty, or all
  fences, headings and separator rows) prints the pinned `n/a` placeholder instead of a
  share — the line never carries `NaN` or `Infinity`; an empty match set says `no files
  matched prose.paths`. The line's last part counts the open tickets whose bodies hold
  findings (every open body linted with both rule ids).
  `open tickets with findings: <n>`, or `open tickets: unavailable (gh)` when
  gh is missing, unauthenticated or the list query fails. The file shares still
  print in that case.

  The line is never a PROBLEM or MISSING. The ready count and the doctor rc are
  untouched whatever the content (long text does not stop the loop).
  Prose off (#417: absent, `null` or `false`) prints
  `info prose: off (default; opt in with a prose block)`. The new default stays
  visible, never silent.
  It shows the trend so the operator can raise a one-time cleanup ticket for a file that
  stays bad.

  **The provenance note (ticket #428).** `scripts/install.sh` writes `.pi/MULTIPI-STAMP` into
  the target at the end of a successful run: the source commit oid, the UTC install time and
  the installer version. The doctor reads the stamp and prints ONE advisory note — a NOTE,
  never a MISSING or a PROBLEM: staleness is discoverable, not breakage. With no upstream
  source resolvable, the stamp alone is the record. With `MULTIPI_SOURCE` set to a usable git
  checkout, or a sibling `multipi` clone beside the target, the note names both oids and the
  gap. No stamp (or no oid in it): no note, and the rc and the ready count are untouched.

  An empty or absent `checks` array is the config schema's own default. The doctor
  notes it and stays ready (ticket #312). The gate itself refuses an empty set
  (§6: checks are required for the gate). The requirement lives at the train, not
  in the install diagnosis.

  **The repair pass (ticket #282).** `doctor.sh --fix` lists each repair it would make, one line
  each, and changes nothing. `doctor.sh --fix --apply` makes them. Plain `doctor.sh` is unchanged.
  The four repairs:

  1. A lifecycle label (`dl/in-progress`, `dl/in-review`, `dl/approved`, `dl/gated`, `dl/blocked`)
     on a CLOSED ticket is removed. `dl/merged` is the correct terminal label of a closed ticket
     and stays.
  2. A `dispatch.json` entry with status `interrupted` or `crashed` whose ticket is CLOSED is
     removed. A `done` entry is never touched. The write goes through the extension's own state
     module. `removeEntries` in `state.ts` holds the same lock the extension uses and renames
     atomically. A run that removes nothing rewrites nothing — the file's mtime feeds the
     watchdog's staleness axes.
  3. A row of the notes-dir `HANDOFF.md` whose first table cell is a CLOSED ticket number is
     removed. The children table and the board snapshot alike lose their rows. The rest of the
     document is kept, and the file is rewritten atomically (tmp + rename).
  4. A registered worktree outside the loop worktree dir is a target when its HEAD is detached.
     Its commit must be reachable from `origin/<base>` or from a closed ticket's branch. Such a
     worktree is removed with `git worktree remove --force`, and the incident shape includes a
     mid-merge worktree. The main checkout, the configured gate worktree and the loop worktree
     dir are never touched. An unverifiable head is kept — fail closed, the cleanup-worktrees
     discipline.

  A live orchestrator session holding the state (the sessions registry) refuses the run, naming
  the pid. The session itself is exempt: skill §0 runs `--fix --apply` at its own session start,
  and that session is an ancestor of the script. When the tracker is unreachable, repairs 1-3
  skip with a message. Repair 4 still runs. Its closed-ticket branch leg needs the closed set;
  origin reachability does not. The exit codes are in §12; skill §0 step 3 runs the apply once
  per session, before `devloop_status`.

## 12. Exit-code contracts

Pinned in each script's header and the design spec §2.3; a contract change is a spec change in
BOTH places plus this table (the freshness check scans it).

| Script | Exit codes |
|---|---|
| `scripts/doctor.sh` | plain: 0 ready · 1 ≥1 problem. `--fix`: 0 completed — a dry run lists the repairs, an offline skip is not a failure. 1 a repair FAILED to apply, named. 2 usage or config. 3 refused — a live orchestrator session holds the state (pid named) |
| `scripts/gate-train.sh` | 0 green (train recorded) · 1 red (incl. `gate_setup` failure; log kept) · 2 usage/config (incl. a `dl/maint-*` lane branch the writer did not write) · 3 rebase conflict (branch named) |
| `scripts/merge-train.sh` | 0 all merged · 2 usage/config · 3 replay conflict · 4 tree differs from the gated one (re-gate) · 5 notes file missing · 6 branch changed since the gate · 7 PR not merged / gh failed · 8 not gated green |
| `scripts/scenario-stage.sh` | 0 green (store off: `scenarios skipped`, still 0) · 1 red (invalid/empty store, failing scenarios) · 2 usage/config |
| `scripts/cleanup-worktrees.sh` | 0 done (dry-run or `--apply`; idempotent) · 2 usage/config. Default DRYRUN; open issues always win; tracker failures keep the worktree (`cannot classify`); it also sweeps `<state>/trains/` entries older than `cleanup.stale_days` (ticket #251) |
| `scripts/ledger.sh` | 0 written · 1 nothing to write · 2 usage or config · 3 the ledger on the base does not parse |
| `scripts/maint-branch.sh` | 0 written (branch pushed, notes file written) · 1 no change (no branch, no notes). 2 usage or config (bad arguments; not a repository; malformed name; base missing; worktree, commit, push or notes failure). Anything else the command's own exit code (a failed command writes nothing) |
| `scripts/multipi-status.sh` | 0 live · 1 idle · 2 STALE/wedge · 3 dead · 4 bad usage / unreadable sidecar |
| `scripts/multipi-interrupt.sh` | 0 intent queued · 4 bad usage · 5 no live session · 6 no live session to target (kill-and-resume fallback printed) |
| `scripts/multipi-board.sh` | 0 nothing needs the human · 1 ≥1 dl/blocked · 2 last gate red, over-bound child, or wake-inbox intent past grace · 4 bad usage / unreadable state |
| `scripts/multipi-ack.sh` | 0 booked (or already booked — idempotent; write-only-on-change) · 2 usage or unbookable (no key, unknown key, still running, missing/unreadable dispatch state, corrupt seen ledger — nothing half-written) |
| `scripts/policy-shims/lib/classify.sh` | 0 rendered (an empty prediction is a valid render) · 2 usage (the structural-prediction CLI the `explain` subcommand sources — ticket #454) |
| `scripts/policy.sh` | 0 ran and rendered (any verdict, any policy state; seed success) · 1 the evaluator is unreachable (no node, no evaluator source, node crashed) · 2 usage/config (bad invocation, no usable dev-loop project; seed: overwrite refused without --force, destination is a directory, template missing, write failed, or the landed policy unusable) |
| `scripts/push-rebased.sh` | 0 pushed (the lease matched; the remote ref now holds the local head) · 2 usage/config (bad arguments, malformed branch or oid, no local commit, not inside a configured repository) · 3 refused — the base branch (feature refs only) · anything else the git push's own exit (a stale/mismatched lease lands here) |
| `scripts/prose-lint.sh` | 0 clean (or prose off — an absent block or `false`; the check runs nothing) · 1 findings (one `<file>:<line>: <rule>: <quote>` line per finding) · 2 usage or config |
| `scripts/decision.sh` | 0 appended · 1 refused (findings printed; file byte-unchanged) · 2 usage, config or write failure. A stamped child (`MULTIPI_CHILD=1`) running from the main checkout lands in rc 2. The refusal names the checkout and the journal by absolute path, and nothing is written (ticket #281). rc 1 is exclusively a content refusal; an IO error never impersonates it. |
| `scripts/docs-archive.sh` | 0 done (dry run or `--apply`; idempotent — a journal within the trigger moves nothing). 2 usage or config: bad arguments; outside a repository; no .devloop.json; prose off; missing journal; a malformed `prose.decision_entries` or `prose.decision_keep`; a newest-first journal. The keep is read only when the journal is over the trigger. An unresolvable `docs.decisions` names the key and the variable; a resolved path outside the repository is refused. 3 verification failed (the byte-identity check reddened; nothing written) |
| child watchdog | 124 the child was killed for stream silence (`WATCHDOG: …` recorded) |

**The `scripts/ledger.sh` exit codes in detail.** 0 written (seed/tickets: branch written · tick: row ticked · add: row queued). 1 nothing to write (seed: byte-identical to the base; tickets: every named row already numbered or ticked). Tick: no row for #n — the normal outcome for a ticket with no row — or the rows for #n already ticked. 2 usage or config: bad arguments. `docs.prd` unset on seed/tickets/tick, never on add.

A seed plan with no `## Ledger` section. A `Ledger:` value matching no base-ledger row, the value named, before any branch is written. On seed or tickets a planned ticket title matching no open issue, the title named, before any branch is written. `Ledger: none` never triggers it; an unreachable tracker warns instead, ticket #192. Tickets with no ledger on the base — seed it first; `--under` naming a section absent from an existing base ledger. `add --under "Out of scope"`; a corrupt `ledger-pending.json`; a branch that could not be committed or pushed.

3 the ledger on the base (or the working tree, for tick) does not parse, the line named — seed/tickets/tick. Add touches no ledger, never exits 3.

## 13. Environment seams

Every `MULTIPI_*` variable is a documented seam; never introduce undocumented ones. This table
is the authoritative inventory; AGENTS.md points here for the seam detail instead of repeating it:

| Seam | Who | Meaning |
|---|---|---|
| `MULTIPI_HOME` | all | state-dir root (default `~/.multipi`) |
| `MULTIPI_CONFIG` | all | alternate `.devloop.json` path (test seam the guard also inherits) |
| `MULTIPI_PI_BIN` | all | which `pi` binary to spawn |
| `MULTIPI_AGENTS_DIR` | all | bundled role-prompts dir override |
| `MULTIPI_LOCK_DIR` | all | heavy-slot lock dir override |
| `MULTIPI_HEAVY_SLOTS` | loop-spawned processes | heavy.sh slot-count override (defaults to `heavy.slots`, 2) |
| `MULTIPI_NO_JQ` | all | force the python3 fallback in the shared JSON readers (`jq` first when installed) |
| `MULTIPI_CHILD` | child | child isolation marker (extension registers nothing; `scripts/decision.sh` refuses a stamped child writing from the main checkout — ticket #281) |
| `MULTIPI_CHILD_ROLE` | child | guarded-role marker (guard-only extension loads) |
| `MULTIPI_STAGE_NAME` / `MULTIPI_STAGE_TICKET` / `MULTIPI_STAGE_BASE` | stage `prepare` | the stage name, the ticket number, the base branch (§8 "Review stages") |
| `MULTIPI_STAGE_OUT` | stage `prepare` | a fresh directory `<logs_dir>/stage-<name>-<ticket>/`; its files are the stage inputs the child's brief lists |
| `MULTIPI_STAGE_TRUSTED` | stage `prepare` | a fresh directory holding the stage's `trusted_paths` files as they are on the base; unset when the stage lists none |
| `MULTIPI_VAR_<NAME>` | stage `prepare` | one per variable that has a value for the ticket (§6 "Variables"): the name in upper case (the variable `sandbox` gives the suffix `SANDBOX`, the built-in `spec` gives `SPEC`); an unset variable is not exported |
| `MULTIPI_SCENARIO_FILE` / `MULTIPI_SCENARIO_ID` / `MULTIPI_SCENARIO_TARGET` | child (judge) | the scenario a judge run judges; the target's first printed line |
| `MULTIPI_LIST_LAG_RETRY_MS` | all | the one open-ticket list-lag retry delay (default 1500 ms) |
| `MULTIPI_TOOL_TIMEOUT_MS` | all | devloop_* tool-call bound override (0 disables) |
| `MULTIPI_DECISION_NOW` | operator | the entry date of `scripts/decision.sh add` (a real `YYYY-MM-DD` calendar date; tests pin the date without a day wait — malformed ⇒ rc 2, empty = unset) |
| `MULTIPI_DOCS_ARCHIVE_TEST_CORRUPT` | tests | set, `scripts/docs-archive.sh journal --apply` corrupts its temporary archive copy, so the byte-identity verification must fail (rc 3, nothing written — fail-safe: a mistaken set only refuses) |
| `MULTIPI_GATE_SCRUB_POLICY_SHIMS` | gate | `1` (default) scrubs a stale install's policy-shims dir from the gate's PATH; `0` restores the inherited PATH for tests |
| `MULTIPI_STATUS_STALE_MS` / `MULTIPI_STATUS_MEMINFO` / `MULTIPI_STATUS_PI_PAT` | operator | status-script test seams |
| `MULTIPI_WATCH_TOOL_MS` / `MULTIPI_WATCH_NOW_MS` / `MULTIPI_WATCH_BLOCKED_MS` | operator | watchdog cadence/threshold overrides |
| `MULTIPI_WATCH_STALL_TICKS` | operator | zero-progress stall streak length in ticks (ticket #157; canonical decimal, default 6; 0 = disabled — the streak still accrues, the wake never fires; malformed ⇒ silent default) |
| `MULTIPI_WATCH_UPGRADE_STEP_MS` / `MULTIPI_WATCH_UPGRADE_CAP_MS` | operator | the daemon upgrade-replace poll step (default 5 s; 0 is refused — rc 4, a zero step would spin) and cap (default 120 s = 2× the interval; a TERM-resistant verified resident then yields rc 4) |
| `MULTIPI_BOARD_REPO` / `MULTIPI_BOARD_CHILD_BOUND_MIN` | operator | board tracker-slug override; the over-bound child threshold (default 480 min — also the watch's zero-progress triad "no over-bound child" clause, ticket #157) |
| `MULTIPI_WAKE_INBOX_TTL_MS` / `MULTIPI_WAKE_INBOX_GRACE_MS` | operator | the wake inbox (ticket #163): intent TTL (default 86400000 = 24 h — the daemon's sweep expires unconsumed intents, bounding accumulation) and escalation grace (default 120000 — unconsumed past it with a non-advancing heartbeat raises `WAKE-DEAD`; the board's past-grace rc-2 class reads the same seam); both malformed ⇒ silent default (the runtime-threshold posture) |
| `MULTIPI_BOARD_HOLD_MS` | operator | the board's aged-hold threshold (canonical decimal ms, default 14400000 = 4h; malformed ⇒ silent default) — past it an active declared hold (ticket #164) renders as a `└─ Q: HOLD` question line; the rc contract is untouched |
| `MULTIPI_LEDGER_ISSUE_LIMIT` | operator | the open-issue-list ceiling of `ledger.sh tickets` (canonical decimal positive integer, default 2000; malformed/non-positive ⇒ silent default — a threshold seam never refuses); a list that REACHES the ceiling warns naming the seam — an issue past the ceiling can never be matched (ticket #188 review round 1: the former silent `--limit 500` hid the numbering gap) |
| `MULTIPI_GH_SETTLE_SECONDS` | loop-spawned processes | merge-train: sleep between PR open and the merge-wait poll (default 3 s) |
| `MULTIPI_PROVIDER` / `MULTIPI_PROBE_TOOL_NAMES` | operator | provider tool-name grammar probe (what-if rename without shipping) |
| `MULTIPI_SOURCE` | doctor | the installed loop's upstream source tree: a git checkout the provenance note compares the stamp's oid against; unset or unusable falls back to a sibling `multipi` clone beside the target (ticket #428) |

The `policy.sh` subcommands (`show`, `explain`, `seed`) are operator verbs, not seams. The
fake stand-ins carry their own seams (`FAKE_PI_*`, `FAKE_GH_*`) — test infrastructure, not loop
contracts. The smoke launcher's own seams are test-only, not operator contracts:
`MULTIPI_PLUGIN_DIR` (the module-path override for the smoke's node one-shots) and
`MULTIPI_SLOT` (heavy.sh's per-slot export, read back by the smoke).

**Ticket dependencies** (ticket #182). A ticket is "startable" only when every ticket it
depends on is done. The stop-gate and the `devloop_status` table read the dependencies from
TWO sources and use both: GitHub's native "blocked by" edges (one GraphQL call for all open
tickets; only OPEN blockers of the same repository count) and the `Depends on` line of the
body. A ticket is held when either source names a ticket that is not done, so a missing edge
or a slip in the text cannot make a blocked ticket startable. When the tracker cannot give
the edges (an old `gh`, a server without the field, a failed call), the body line alone
decides. The body line is read by one rule in two places that must agree — `depsFromBody`
(`issues.ts`) and `dl_deps_from_text` (`scripts/lib/common.sh`, the watcher's resumable
check): the marker "Depends on" in any case, an optional colon, then `#<n>` references
separated by white space, commas or "and"; the first other token ends the list
(`Depends on #2 (see #3)` is 2 alone). `scripts/ticket-deps.sh <ticket>...` SETS the edges
from the body line (the orchestrator runs it after it raises tickets): each dependency that
is an open ticket and has no edge gets one; it never removes an edge. Exit: 0 done · 2 usage,
not a loop repository, or the repository is unknown (set `GH_REPO`) · 7 the tracker failed
(a ticket is not open, an edge was refused, no dependency data). Its work is the pure-node
entry `node <extension src>/deps-cli.ts sync <ticket>...` (exit 0 · 4 usage · 7).

**Done = merged** (ticket #186). A dependency counts as done only when its ticket is MERGED —
closed AND carrying `dl/merged` — or its implementer is in flight (the stacking allowance for
in-flight dependencies, unchanged). `devloop_dispatch` refuses an implementer whose ticket has
an unmerged dependency with the refusal token `deps-unmerged`, naming each unmerged dependency
and its state (`open` or `closed, not merged`), before any worktree/branch/label side effect;
the resolution is local-first (the dispatch state's merged-train record and the merge
follow-ups ledger answer before the tracker) and fail-closed (a dependency neither source can
answer is never assumed done). The stop-gate receives the same fact: `classifyDrive`'s done
set is the merged set (closed + `dl/merged`) plus the in-flight ones — a closed-only
dependency makes a ticket neither dispatchable nor gate-chain-ready. `devloop_merge` records
the merged fact itself (label + close); `devloop_status` retries the pending bookkeeping and
marks a merged dependency with `✓` in the open-tickets table.

**Truthful nudge wording** (ticket #238). The startable nudge states the actual satisfaction
basis. When a named ticket's dependency is satisfied only by the stacking allowance, the line
discloses it: `deps merged or in flight: #<n> running`. Such a line never claims
`dependencies merged` for an unmerged dependency. When every dependency is merged, the plain
parenthetical stands.

**Path helper.** `scripts/paths.sh notes <branch> | notes-dir | reports-dir | logs | gate |
state | config | root` prints the absolute paths of the repository, so prompts and notes use
them. `notes-dir` and `reports-dir` print the SESSION's folders (§6 "Session folders"); rc 2
when a folder does not resolve.

## 14. Checks, gate and freshness

`make check` (offline, this repo) runs four Makefile targets: `ts`, `smoke`, `hygiene` and
`shellcheck`. `ts` runs `npm run check` — `tsc --noEmit` then
`node --test tests/unit/*.test.ts`, INCLUDING the freshness pins. `smoke` runs `tests/smoke.sh`:
throwaway repo + local bare origin + `fake-gh` + `fake-pi`. Since #308 `tests/smoke.sh` is a
thin wrapper for `tests/smoke-runner.sh`, which runs the suite as twelve subsystem parts in
parallel. `hygiene` runs `tests/hygiene.sh`: shellcheck-clean corpus, gate wiring, `fake-gh`
contract, script modes — every shebang file directly in `scripts/` is 100755 in git, #201.
The five named checks — `ts`, `unit` (`node --test tests/unit/*.test.ts`, INCLUDING the
freshness pins), `smoke`, `hygiene`, `shellcheck` — live in the repo's `.devloop.json` and are
what the batch gate runs.

The `make check` legs stay serial even under `-j`: the Makefile declares `.NOTPARALLEL:`,
so no leg races the install guard.

The smoke suite runs as PARALLEL PARTS (`tests/smoke-parts/NN-*.sh`) coordinated by
`tests/smoke-runner.sh` (ticket #308). Each part is an independent process group launched
under `scripts/heavy.sh` from a runner-PRIVATE slot pool sized to the part count. The wrapper
strips `MULTIPI_HEAVY_SLOTS`, `MULTIPI_SLOT` and `MULTIPI_LOCK_DIR` from the part's environment.
`smoke_part_init` gives the part its OWN pool (`$work/locks`) at the config slot count, so a
nested heavy call can never deadlock the pool it holds.

The runner aggregates each part's rc and its leg-count trailer, and asserts leg-count parity
against `tests/smoke-parts/manifest`. A lost or added leg, or a manifest entry without a part
file, reddens the run. The runner fails closed on a missing or malformed trailer: the run
is red and the part is named. Its emitted legs still count, taken from the part's PASS/FAIL
log lines (#326), so the summary agrees with the legs shown. It prints the pinned
summary line `smoke: N passed, M failed`; the gate's regex sees an unchanged contract.
The shared surface (scratch init, fixture project, config snapshot/restore, leg emitters,
the two crossing helpers) lives in `tests/smoke-lib.sh`; sourcing it is side-effect free.

Every part keeps its OWN scratch root — a `TMPDIR` sibling of the runner's own root. It
carries the lifecycle the monolith's single root had: traps remove it on every exit path —
normal exit and INT/TERM/HUP alike. The runner's own root (part logs, rc files, the outer slot pool)
goes by the runner's traps under the same policy. A SIGKILL skips traps, so every init also
sweeps roots older than 24 h (the backstop
for the loop's documented OOM deaths). `TMPDIR` relocates the whole scratch, root and nested
tool temps together. See `tests/smoke-scratch.sh` (ticket #224) and `tests/smoke-lib.sh`
(ticket #308).

The unit suite's fixture roots carry the same policy, inside `tests/fixtures.ts`: every root
is tracked at creation and removed on exit and INT/TERM/HUP. Every import also sweeps
`multipi-unit-*` roots older than 24 h, sparing young roots, foreign prefixes and files
(ticket #232). `TMPDIR` relocates them together, as it relocates the smoke scratch.

The **batch gate** (`devloop_gate` / `gate-train.sh`) runs the checks from the MAIN repo's
`.devloop.json` ONCE per train — never per branch — in the gate worktree, heavy checks through
`heavy.sh`, the scenario stage last (store on). Whenever `docs.prd` is set a built-in `ledger`
check runs on the train top too (ticket #189, §6): a red ledger is a red check like any other;
`docs.prd` unset skips it with one line in the gate output and `$logs/train-ledger.log`.

The configured checks of a train run in parallel (ticket #288). Stacking comes first, then
`gate_setup`, then the in-gate journal compaction step (ticket #280), then the built-in
`ledger`, `prose` and `decisions` steps. Every non-serial check
then launches together, each with its own log. The log name folds the check's index in
(`train-<index>-<sanitised-name>.log`), so no two checks can share a log path (#309). A heavy
check still takes its slot through `heavy.sh`, so the machine-wide `heavy.slots` limit holds.
Light checks run at once.

The stack folds each branch in as its NET DELTA: `git merge --squash` of the branch
against the stack, committed as ONE commit (ticket #425). The merge machinery reads the
history graph, never a commit replay, so a branch carrying a merge commit of the base
stacks like any other — the contradictory hunks a merge commit replayed onto its own
parent's line produced are gone by construction. The machinery stages a conflict exactly
where the old replay staged it, and auto-resolve behaves as before: only when EVERY
unmerged file is covered by a codified rule. The rules: `decisions-chronological-union` on the journal,
`ledger-row-union` on the ledger, `smoke-additive-both` on `tests/smoke.sh` and
`tests/smoke-parts/*`. Ticket #326 extends the smoke rule to the split's part directory:
two smoke-area branches each adding parts collide on the shared manifest. The union keeps
both sides instead of escalating. Each resolution logs `auto-resolved: <rule> on <file>`;
the resolved file stays beside the gate logs. A single uncovered file refuses exactly as
before — exit 3, branch named. The net-delta commit itself fails closed too (review #425):
a failing commit (a pre-commit hook, a missing identity) refuses the train through the
same exit-3 path — the gate never forces the train ref onto the previous head, and never
runs a check on the dirty staged tree.

The squash SUBJECT is merge-train's choice, never the squashed commit's (ticket #430).
The net-delta stacking leaves one synthesized `stack: <branch> as one net-delta commit
(gate step)` commit per branch, and merge-train pushes that head before merging — a
service that derives the squash message from the commit (the GitHub default on a
one-commit PR head, merge 5e3fc19) lands the plumbing subject on main and erases the
feature subject and the `Refs #<n>` trailer from the history. merge-train therefore
passes `--subject` explicitly: the PR title first — the notes file's first line carries
the branch's Conventional subject by the child protocol, and `open-pr.sh` feeds it to
the PR — falling back to the branch's own first (oldest) commit subject that is not the
synthesis when the title is absent or itself wears the `stack:` shape. The branch's own
history is read BEFORE the replay push replaces `<remote>/<branch>`; a resumed run, whose
remote head is already the synthesis, leans on the PR title — and when that title wears
the synthesis too, on the notes file's first line, the title's own source, which survives
the push. The PR-number suffix `(#<n>)` the merge log carries is composed by merge-train
from `gh pr view --json number`: the service default is no contract. Only
`merge.method: squash` carries a subject; rebase and merge methods keep their default
messages.

A `serial: true` check is kept out of the parallel set. It runs alone, after the set drains,
in config order — for a check that cannot share the machine. Every check finishes before the
result is decided. The report lines keep the config order and the same shape as the sequential
runner: the first failing check in config order is named first.

A check carrying `stall_minutes` is stopped when its log goes quiet for that long. A fraction
is allowed: 0.05 means 3 seconds. The bound accepts exponential notation — the JSON readers
render a tiny value exponentially (jq `1E-7`, python3 `1e-05`) and the guard still arms (#309).
The whole process group is killed and the check is red
(rc 124). A stopped or failed check never stops the other checks. The quiet window starts at
launch, so heavy queue time counts toward it.

The built-in ledger check carries the train-shape leg (ticket #215). It measures each
branch's own stacked range — the attribution ranges of #189 — never the cumulative train-top
range. A deleted row the train carries again, or one row in two copies, reddens the check
naming the accountable branch. An unparsable range snapshot fails closed. The engine is
`extension/src/ledger-train.ts`; the gate invokes it on the chain of ledger snapshots.

Whenever the `prose` block is not `false`, a built-in `prose` check runs on the train top too
(ticket #206, plain-language spec §4.2). #417: an absent block parses to `false` — the
default-off config carries no check. It runs `scripts/prose-lint.sh --diff <base>` on the
`prose.paths` files the train changes. The file list comes from `prose-gate.ts` (`off` | `on`
+ files | `err`, rc 0/2) — the same single-source config rule the scenario probe reads. A
finding reddens the train like any other check: `prose` joins the failing list and the finding
lines land in `$logs/train-prose.log`. The check is not heavy and runs directly, never through
`heavy.sh`; `prose: false` removes it entirely — no line, no log file. An undeterminable check
goes red naming the cause — the ledger's fail-closed posture.

Compaction-archive skip (ticket #213; derived archive dir, ticket #274). The check skips
every file under the archive directory beside the journal (`docs/archive/` with the default
path — `docs.decisions` moves with the journal). `scripts/docs-archive.sh` moves the oldest
journal entries there verbatim. The oldest entries hold over-limit
sentences — measured at the first compaction. The archive is old text, never new prose.

The skip is pinned to that directory — the same text at any other path still reddens the
check — and it is recorded through `scripts/decision.sh`. When `docs.decisions` cannot
resolve, the derived archive dir is undeterminable. The skip then falls back to the DEFAULT
dir, so verbatim archives are never linted. The train stays red through the `decisions`
check anyway (ticket #294).

The in-gate journal compaction step (ticket #280) carries the hysteresis. When the `prose`
block is present and not `false` and the resolved journal exists on the train, the gate
counts its live entries. #417: an absent block is off too. OVER the
`prose.decision_entries` trigger (default 100) it runs
`scripts/docs-archive.sh journal --apply`, landing at the `prose.decision_keep` floor, and
commits ONE extra commit before every check. The train-<last> ref and the record's gated
head follow the commit, so merge-train replays and merges it with the last branch. The
compaction reaches main without a ticket, ever.

The commit stages the journal and archive paths wholesale. An uncommitted journal edit
left by `gate_setup` rides along into the compaction commit. That operator setup is
pathological; the `decisions` leg verifies the reconstruction either way (ticket #366).

The built-in `decisions` step then verifies the reconstruction exactly as it verifies a
branch-carried compaction. A failed compaction reddens the train: `compact` joins the
failing list, and the step's lines ride `$logs/train-compact.log`. A malformed trigger
suspends the step with one note, a warning-riding config still gating (#292/#294).
Prose off (`prose: false` or an absent block) removes the step entirely; an undeterminable
journal path leaves the train to the `decisions` check, which reddens fail-closed.

Whenever the `prose` block is not `false`, a built-in `decisions` check runs on the train top too
(ticket #211, plain-language spec §7.1). The journal is the resolved `docs.decisions` path
— `docs/DECISIONS.md` by default (ticket #274). It is append-only: the check is green
exactly when the train's change to it only adds lines at the end. A mid-file edit, a
deletion or a reorder reddens the check, naming the first changed old line.

Exception —
verified compaction (ticket #212). A red append verdict turns green only when the train
adds archive files under the directory beside the journal (`docs/archive/DECISIONS-*.md`
with the default path). Their entries, put back in filename-date order
with the surviving entries of the train-top journal, must carry every base journal entry
in order. Tail appends ride along as extras. Inserting the `## Standing decisions`
section is tolerated — the entry grammar never counts its lines. A dropped or altered
old entry stays red.

The reconstruction proves order, not fidelity: an altered old entry hides behind an archive
copying the whole base — deliberate gaming only, never the script.

A journal absent or empty on the base passes — every line is an append. An unreadable base
reddens the check, fail-closed; so does a `docs.decisions` path that cannot resolve. The
error names the key and the variable — an undeterminable journal path is never a green
light. The check shares the `prose`
selector's on/off: prose off (`prose: false` or an absent block) removes it entirely — no
line, no log file. Writers append
through `scripts/decision.sh add` (§12); the old entries stay frozen.

**The maintenance lane** (ticket #283): a job a script does alone is never a ticket.
It is a maintenance branch that joins the next gate train. The writer is
`scripts/maint-branch.sh <name> -- <command>`. It runs the command in a temporary
worktree cut from `<remote>/<base>`. It commits the result as ONE commit carrying the
trailer `Maintenance-Branch: <branch>`. Then it pushes `dl/maint-<name>-<n>` and writes
the branch's PR notes file.

No change means no branch (rc 1). A failed command exits with its own code and writes
nothing. The round `<n>` counts the name's refs — local and remote — so a reused name
never collides.

A lane branch joins the gate train with no ticket, no review and no stage record.
The gate refuses a `dl/maint-*` branch whose commits on the base are not exactly ONE
carrying the writer trailer: rc 2, before any stacking. A hand-made branch never joins
a train. The full checks still run on the stacked train, and a red check reddens the
train as for any branch. `devloop_merge` merges the branch with no ticket to label or
close.

The CLOSED LIST of scripts that may write a lane branch lives in the extension
(`extension/src/maint.ts`, `MAINTENANCE_LANE_SCRIPTS`). At first it carries
`scripts/docs-archive.sh journal --apply`, the decisions-journal compaction carrier.
Ticket #280 merged first and moved the automatic compaction into the gate itself. The
lane's first runtime user is therefore the next script job that needs a ticket-less
change. `ledger.sh` keeps its own `dl/ledger-*` branch names and is not changed.

Green writes the train record the merge-train verifies against. Since ticket #251 the record
is two surfaces: the global slot and a per-train ledger.

A green run writes `<state>/trains/<ts>-<key>.txt`: the `train-green.txt` rows plus the base
oid in field 5. The key is the first 16 hex of the sha256 of the base oid and the ordered
branch list. It gives the record a unique name; the ts-prefix gives its chronological place.
ACCEPTANCE NEVER READS THE KEY: selection is ts-order plus a pending-row match. Merge accepts
the NEWEST entry whose pending rows match the requested branches exactly, order included.
The base oid rides in the row's field 5 for operators and guards.

Another train's gate run never touches the directory — the interleaving that destroyed an
earlier green train's mergeability is gone. The global slot stays the display surface: the
board, the stop-gate and the dispatch dependency check read it unchanged. It is also the
acceptance fallback for a pre-ledger train: a pending match accepts it as today, a mismatch
refuses as today.

A green record whose base has advanced still refuses: the replay and tree-differs checks
stay authoritative at merge time. A fully merged train's entries are deleted with the
merge; a re-gate supersedes older entries, the newest wins. An abandoned train's entry is
reclaimed by `scripts/cleanup-worktrees.sh` once it is older than `cleanup.stale_days`
(default 14) — DRYRUN without `--apply`, removal with, exactly as for worktrees. A branch
that ADDs a check gets it at the gate only after it lands on main.

**Post-merge verification** (default ON): `scripts/verify-brief.sh <pre>..<post> [exercise]`
classifies a merged train against the shared contracts (extension incl. its `.pi` mirror,
scripts, agents, skills, the config schema, the verifier brief template, the historical
spec docs under `docs/superpowers/specs/`) —
rc 0 `VERIFY DISPATCH` (contract-touching → dispatch the verifier with the rendered brief) or
rc 10 `VERIFY SKIP` (docs/test-only; the one sanctioned skip — note a train touching only
`docs/SPEC.md` itself is docs/test-only and skips, verify-brief.sh classifies only the
historical spec docs). The verifier ends
`VERIFICATION: PASS|FAIL` (line-anchored, before the `STATUS:` line — the verifier role
file carries the contract); the report attaches to each covered ticket. The attach step
warns on stderr when the body lacks the line-anchored marker. The warning names the
defect and the template contract. The attach still succeeds (rc 0) — the trail is never
lost over a hygiene defect (#273).

## 15. Learnings and history

- `docs/LEARNINGS.md` — the operational lessons distilled (wedge + OOM deaths, shim
  mutual-exec, resume-bias, the should-fix cascade and its terminus, tool-name portability,
  the flake class and the `wait_for` idiom, the delete-then-push PR nuance, …) — the
  rebuild-from-scratch institutional memory.
- Dated specs (the audit trail of why): `2026-10-27-devloop-pi-design.md` (architecture, tools,
  loop, config, child protocol + the self-seeding and pause/watchdog addenda),
  `2026-11-01-multipi-dark-factory.md`, `2026-11-09-multipi-permission-policy.md`,
  `2026-11-15-orchestrator-liveness.md`.
- `docs/DECISIONS.md` — every spec-silent decision (one line: date, decision, reason,
  alternatives). `docs/superpowers/plans/` — implementation history.
