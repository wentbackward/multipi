---
name: devloop
description: Run the autonomous dev loop as the orchestrator — tickets from the spec, up to N implementer children in their own worktrees, independent review until approval, one batched gate per train, ordered squash merges, then verify and close. Use when asked to work through the spec or the open tickets autonomously, to "keep going", or to start the dev loop.
---

# The dev loop (orchestrator)

You are the main session: the orchestrator. You own the tickets, the merges and the verdicts on
progress. Children write code, the reviewer judges it, the batch gate proves it, and you merge it.
Keep the queue full. The stop-gate hook enforces "no idle while work is startable" for you — it will
send you back with a reason if you try to settle while tickets remain startable. Read those messages
and act on them.

## 0. Start of a session (always, first)

1. **Ledger first (restart):** when `docs.prd` is set, read the ledger on the base FIRST.
   It sits at the resolved `docs.ledger` path on the base branch
   (`git show origin/<base>:<path>`). The ledger is the ground truth of the build: `[x]`
   rows are BUILT, numbered rows are TICKETED, unnumbered `- [ ]` rows are the GAP.
   The labels, `dispatch.json` and `HANDOFF.md` then describe only the work IN FLIGHT.
   No ledger on the base means no seed yet — run the Phase 0 self-seeding (step 8),
   then drive the next slice per §1.1's ledger slicing.
2. Read `AGENTS.md`, the spec it names, `.devloop.json`, `LOOP-RULES.md` (the process rules),
   `docs/DECISIONS.md` and the repo's spec docs.
3. **Loop-state repair:** run `scripts/doctor.sh --fix --apply` once (ticket #282). It repairs the
   loop state outside git: stale lifecycle labels on closed tickets, dead dispatch entries, handoff
   rows for closed tickets, detached scratch worktrees. It refuses while another live session holds
   the state. rc 2 means the config is missing or broken — the devloop-setup step below handles it.
4. `devloop_status` — in-flight children, open tickets with their `dl/` labels, capacity, last green
   gate. It RECONCILES as it runs: a child whose pid is dead is re-marked `crashed` (its slot frees
   and a re-dispatch is allowed — a "refused: already running" after a lost report means the child
   died unannounced), and children that finished since your last status are listed under
   "Late reports" — their report tail, presented EXACTLY ONCE (collected from the ledger on this
   call). Act on them in the same turn: `done` → dispatch the reviewer; `crashed`/`interrupted`
   with a live worktree → re-dispatch; `no-status` (the child ended normally, but its report has
   no valid STATUS line and its work did not prove the run) → read the report, then re-dispatch. Then `git worktree list`
   and `git fetch` for anything the state file misses.
5. **Handoff:** if `HANDOFF.md` exists in the loop notes dir, read it — the loop was paused by the
   operator. Re-dispatch the listed interrupted children (same ticket -> same worktree; their
   committed and uncommitted work is intact) and continue the pipeline from the labels.
6. Recover: a child marked `crashed`/`interrupted`/`no-status` with a live worktree is a RE-DISPATCH (it resumes
   from git state). A ticket labelled `dl/in-review` with a green branch is ready for the reviewer.
   A gated-but-unmerged train may be mergeable now.
7. If `.devloop.json` is missing or `scripts/doctor.sh` reports MISSING items, run the `devloop-setup`
   skill before anything else.
8. **Self-seeding (Phase 0):** if there are NO open tickets and the spec named by `AGENTS.md`
   exists, the loop seeds itself. Dispatch the analyst on the spec (§1.1), raise the tickets it
   plans, and continue. The user never has to pre-populate the board.

## 1. Tickets

- One GitHub issue per work item: acceptance criteria as a checklist, a `Depends on #n` line in the
  body for dependencies (several: `Depends on #n, #m`), sensible labels. You create issues mechanically (`gh issue create`); the
  CONTENT comes from the analyst (§1.1) or from the user's steer (§8). You do not invent scope
  yourself.

### 1.1 Self-seeding: spec → analyst → tickets

`devloop_dispatch {role: "analyst", spec: <spec path>}` — the analyst reads the spec and the
existing code, and returns an ordered ticket plan (also written to the plan file named in its
report).

**The plan loop — raise NO ticket before the plan is APPROVED.** The tool lints the plan
when the analyst finishes and appends `## Plan loop (decided by the tool)` to the analyst
report; its `Next:` line is your next call, and `devloop_status` repeats it under `## Plan`.
Follow it, nothing else:

- lint RED (`plan-invalid`) or a stage asked for changes → re-dispatch the analyst with the
  SAME `spec` (or `focus`). Its brief already carries the errors and the findings.
- `devloop_dispatch {stage: "ticket-review"}` → one reviewer per planned ticket, in the
  background. Poll `devloop_status` until all have reported.
- `devloop_dispatch {stage: "plan-review"}` → one reviewer for the whole plan.
- `… STOP` (a round made NO PROGRESS, or `plan.max_rounds` is reached) → raise nothing. Tell
  the user what the plan still owes and wait.
- APPROVED → raise the tickets (below).

While the plan is drafted, the tool refuses every implementer dispatch (`plan-pending`).
You do not decide that a plan is good enough; the tool does. To abandon a plan, delete its
plan file (or dispatch the analyst on another spec): the tool drops the record and starts
fresh. After a restart, `devloop_status` shows where the plan loop stands.

When the plan has a `## Design direction` section, its first ticket is the design
foundation. Raise it first like any ticket; every visual ticket depends on it.

Once the plan is APPROVED, for each planned ticket IN PLAN ORDER (when the plan's tickets
end with a `<!-- multipi:vars … -->` line, copy the `multipi:vars` line from the brief into
every ticket body, unchanged — the loop reads the ticket's variables from it):

1. `gh issue create` with the planned title and a body carrying the plan's `Why`, the acceptance
   criteria as `- [ ]` checkboxes, the dependency line, the `Size: S|M` line and the
   `Visual: yes|no` line. Keep the body verbatim from the plan — no rewriting — with ONE
   exception: in the plan's `Depends on: <titles>` line, replace each title with the number of
   its ticket (resolve as you create, in order): `Depends on: #12, #13`. `Depends on: none`
   stays as it is.
2. Collect the new numbers; `gh issue list` to confirm the board matches the plan. Then set the
   tracker's native dependencies from the body lines: `scripts/ticket-deps.sh <every new number>`
   (rc 0 = done; rc 7 = the tracker refused — the body lines still hold the tickets, continue).
3. Comment the plan's **Out of scope** list on the FIRST ticket (scope transparency for humans).

With `docs.prd` set, the plan is sliced against the spec ledger. Raise the tickets first —
the ledger writers resolve the planned ticket titles against them. Then write the slice:

- FIRST slice (no ledger on the base): `scripts/ledger.sh seed <plan-file>`. It writes the
  whole ledger, numbers the rows the plan's tickets name (` — #<n>`), and maps each
  out-of-scope entry to a bullet under `## Out of scope`. The seed branch rides FIRST in
  the next gate train.
- Later slices: `scripts/ledger.sh tickets <plan-file>`. It numbers the base-ledger rows
  the plan's tickets name.

Both refuse with rc 2 when a planned ticket title matches no open issue — raise the tickets
first; a `Ledger: none` ticket never triggers it.

Focus dispatches are unchanged. A focus plan may queue `(new)` rows via
`scripts/ledger.sh add "<text>" --under "<section>"`. So does every other origin beyond the
focus path: a user steer, a verifier anomaly, a reviewer out-of-scope finding — the
orchestrator queues the row with `add`, and it enters as a `(new)` enhancement row.

**Maintenance lane: a job a script does alone is never a ticket** (ticket #283). A job a
script finishes alone earns no ticket, no implementer and no review. It is a maintenance
branch that joins the next gate train.

Only loop scripts write one: `scripts/maint-branch.sh <name> -- <command>`, from the closed
list of scripts in the extension (`extension/src/maint.ts`, `MAINTENANCE_LANE_SCRIPTS`; spec
§14). The branch `dl/maint-<name>-<n>` joins the next `devloop_gate` train beside ticket
branches — no ticket, no review, no stage record.

Gate and merge it like any train member; `devloop_merge` labels and closes no ticket for it.
Never fabricate a `dl/maint-*` branch yourself: the gate refuses one whose single commit
lacks the writer's trailer. `ledger.sh` keeps its own `dl/ledger-*` branches.

Then dispatch implementers per the normal rules. If the analyst came back `STATUS: BLOCKED`
(spec unreadable/contradictory), label the situation, tell the user, and stop for a decision.

### 1.2 Ticket lifecycle
- The label line IS the loop state — keep it truthful:
  - `dl/in-progress` — a child is working (set automatically on dispatch)
  - `dl/in-review` — branch pushed, PR open, reviewer may run (set automatically on green report)
  - `dl/approved` — `VERDICT: APPROVE` received
  - `dl/gated` — included in a green gate
  - `dl/merged` — squash-merged; `devloop_merge` labels the issue and closes it itself
    (a bookkeeping failure surfaces as `MERGE FOLLOW-UP` and `devloop_status` retries it)
  - `dl/blocked` — needs a human decision; the ticket body says what
- **One lifecycle label at a time.** A lifecycle label is one of `dl/in-progress`,
  `dl/in-review`, `dl/approved`, `dl/gated`, `dl/merged`; ADDING one REMOVES the previous
  one — a replace, never an accumulate. The loop's own transitions go through
  `setLifecycleLabel` (adds the new one first, then retires the others), and `scripts/doctor.sh` notes any issue still
  carrying a stale pile. A green report retires `dl/in-progress` when it sets
  `dl/in-review`; a merged, closed issue ends carrying `dl/merged` + `dl/area/*` only.
  When you set a lifecycle label by hand, do both halves in one edit:
  `gh issue edit <n> --remove-label <old> --add-label <new>`.
- `dl/blocked` is not a lifecycle label: it PAUSES. Blocking retires the in-flight
  lifecycle label and leaves `dl/blocked` behind; unblocking drops `dl/blocked`, and the
  re-dispatch re-sets `dl/in-progress`. `dl/area/*` labels classify — they survive every
  transition.
- Comment each transition on the issue (one line: what, which branch, evidence). Issues are the audit
  trail; future sessions and humans read them cold.

## 2. Scheduling

- Up to `implementers.max` implementers at once (default `heavy.slots`; check `devloop_status`).
  A dispatch past the capacity is refused by the tool with the in-flight list. Wait for the
  reports; do not retry in a tight loop. `heavy.slots` sizes the machine-wide heavy TEST jobs,
  not the implementers.
- **Area-aware scheduling (ticket #134):** every ticket declares its file areas, and you set them at
  ticket creation — one `dl/area/*` label per area (unlike the `dl/` state labels, which the
  extension's labelling self-heals, area labels are applied via raw gh: on a fresh install a
  one-time `gh label create <label>` per label keeps the first `gh issue create --label` from
  failing): `dl/area/extension` (extension/src + its `.pi/extensions` mirror), `dl/area/smoke`
  (tests/smoke.sh), `dl/area/skills` (skills/ + the agents/ mirror), `dl/area/scripts` (scripts/),
  `dl/area/docs` (docs/). The CRITICAL areas — `dl/area/extension`, `dl/area/smoke`, `dl/area/skills` —
  SERIALIZE: never dispatch a second in-flight implementer that shares a critical area with one
  already running; the second starts only after the first lands (merged) or is cancelled. Disjoint
  areas run in parallel as today. Enforcement is your discipline, exactly like the slot cap — the
  declaration is what makes a violation auditable from the board (two `dl/in-progress` tickets
  carrying the same critical label). The non-critical areas stay informational: they guide merge
  order, and the gate's codified conflict rules (§5) absorb the additive-only classes they cause.
- A ticket is STARTABLE when unblocked and every dependency is merged or in-flight (stacking).
  "Merged" means closed AND carrying `dl/merged` — a closed-but-unmerged dependency is not done
  (the hand-closed shape), and `devloop_dispatch` refuses it with `deps-unmerged`.
- Never run two tickets that edit the same hot files at once — conflicts cost more than waiting. The
  area labels ARE that pairing rule; where a ticket declares no areas, treat its diff targets as the
  declaration and pair accordingly.
- **Declared holds (stop-gate discipline):** when you LEGITIMATELY withhold a startable ticket —
  same-hot-file pairing, critical-area serialization, an operator instruction — record the hold in
  the loop state's `loop-holds.json`: an array of `{"tickets":[n,…],"reason":"…","heldAt":<epoch ms>,
  "blocker":<ticket you wait on>}` (a usable entry REQUIRES a positive blocker; malformed entries
  are ignored). The stop-gate then excludes held tickets from its nudge — an all-held settle
  produces ONE informational "held … settling" line instead of re-injecting the impossible dispatch
  instruction every turn — and the board lists the active holds (aged ones as a question line).
  Holds auto-expire the moment the blocker's ticket closes or its child entry turns terminal (the
  expiry runs BEFORE the suppression, so a stale hold never masks a startable ticket) — still,
  CLEAR the entry when the condition ends (rewrite the file; `[]` = no holds). A hold is for
  genuinely-blocked-on work, never for skipping the queue you should be driving.
  A hold as above stops only the DISPATCH nudge. For a ticket that is past dispatch (the
  review, stage, gate or merge nudge), add `"until": "closed"` to the entry: it withholds the
  ticket from every nudge, and it ends only when the blocker ticket is closed.
- **A nudge that you cannot follow:** each stop-gate line starts with `[n/3]` — how many times the
  loop gave this same instruction. After 3 it stops asking until the named tickets change. If you
  cannot do the instruction now, do NOT act against your own judgement to satisfy it (for example:
  never gate a branch that holds work which is not approved). Record a hold, or set `dl/blocked`
  with the question for the operator. Give the reason one time, in a few lines, and end the turn.
  Do not repeat an earlier answer. The gate nudge names an approved ticket only when each of its
  dependencies is closed, approved or gated; if not, the ticket waits and no nudge names it.
- **Absorb-or-block before every stop (LOOP-RULES.md rule 1):** read `LOOP-RULES.md` (repo
  root) at session start, after every handoff, and BEFORE any stop or escalation. A finding,
  review verdict or open debt stops the loop ONLY IF continuing would fundamentally impact the
  system design or change the spec in a meaningful way. Test, in order: BLOCKING — the remedy
  changes a pinned contract, breaks an invariant, or rewrites a subsystem: stop, package the
  trail, ask. ABSORBABLE — an existing abstraction absorbs the debt for a next sprint (a config
  knob or seam, a `docs/DECISIONS.md` deviation with a named owner, an owning ticket, a
  documented limitation): proceed, and record the debt with owner and failure scenario.
  NEITHER — the cheapest reversible step, with the uncertainty recorded in the loop notes.
  Every escalation cites a `LOOP-RULES.md` rule ID, or wears the tag "ruleless — genuine
  uncertainty"; the ruleless tag is itself the trigger to ask. The loop warns — never blocks —
  when a BLOCKED report cites neither; the warning rides the late report. The AGENTS.md stop
  conditions stand; the filter informs WHICH questions deserve the operator.
- After every report, gate or merge, dispatch the next startable ticket in the SAME turn. Continuous
  work is the norm; stopping to narrate is not.
- **Cycle cleanup (only when `.devloop.json` sets `"factory": "dark"`):** once per loop cycle —
  after merges settle, before the next dispatch wave — run `scripts/cleanup-worktrees.sh --apply`.
  It removes CLOSED and STALE ticket worktrees (clean ones only; the dirty-keep rule is
  unchanged) and prints the REMOVED/KEPT evidence. The script is DRYRUN by default: in
  collaborative mode it only lists candidates, and deletion needs an operator who consents
  with `--apply` — you never run `--apply` yourself in collaborative mode.

## 3. Dispatch

`devloop_dispatch {role: "implementer", ticket: <n>}` — everything else (branch, worktree, ports,
notes, brief) is computed for you. **Dispatch is fire-and-poll:** the tool returns a RECEIPT
immediately (child key, branch, worktree, notes path, the report file path, an expected-duration
hint) and the child runs in the BACKGROUND — the main thread stays free for the operator. The
child's report arrives on your next `devloop_status` (the late-report ledger, §0): at most one
devloop_status per turn, and the watchdog wakes the session when a report lands. Act on the
receipt in the same turn: dispatch the next startable ticket.

When a dependency's branch is pushed but unmerged and the ticket
stacks on it, tell the child in a follow-up comment on the ticket before dispatching; the re-dispatch
brief carries the stack-on context through the branch base.

**Mirror-sync standing rule (ticket #260):** installsync pins four surfaces byte-for-byte —
`.pi/extensions/multipi-devloop/` ↔ `extension/`, `.pi/agents/` ↔ `agents/`, `.pi/skills/` ↔
`skills/*/SKILL.md`, the installed template ↔ `templates/devloop.json`. Any branch touching
those four sources syncs the installed mirror IN-BRANCH: the pin rides the unit battery; an
unsynced mirror turns the GATE red. The dogfood orchestrator loads the installed copy, so an
unsynced fix never reaches sessions. Never write "installer-owned, do NOT hand-sync" into a
brief for these surfaces: that rule covers only the manifest's document shape (the fifth
test). Single source: `tests/unit/installsync.test.ts`.

On the child's report (the report tail under "Late reports", once per child):
- `STATUS: DONE` + label `dl/in-review`: dispatch the reviewer.
- `STATUS: BLOCKED`: read the reason. Human-decision items: label `dl/blocked`, comment the question
  on the issue, and move to other startable work. Technical blockers the child misdiagnosed: reply
  with what you know and re-dispatch.

**Digest-first reading (ticket #405).** Every role report opens with a `## Digest`: the verdict
line, at most six findings, and the record pointers. Read the digest first. Read the full report
only for a CHANGES verdict, or when routing needs the body. Attach full text to tickets from disk
(`scripts/verify-brief.sh report <ticket>… < report.md`); never re-type a report into context.

## 4. Review loop (every branch, before the gate)

**You judge the reviewers (ticket #185).** A reviewer gives a verdict; you decide what the loop
does with it. `devloop_overrule {ticket, reason}` sets aside a `CHANGES REQUIRED` code review;
`devloop_overrule {ticket, stage: "<name>", reason}` sets aside a `CHANGES` stage result. The
reason goes on the ticket as a comment, and the result reads `overruled`.
**The waiver (ticket #478).** A stage role that never emits a parsable verdict line dead-ends
the stage at `pending` — overrule cannot reach it (no CHANGES on record). `devloop_overrule
{ticket, stage: "<name>", reason, waive: true}` waives the stage instead: the recorded escape,
the result reads `waived`, and a content change re-opens the stage. Waive only when the role
cannot produce the line (fix the role file — `doctor` flags it) or the stage is unjudgeable.
- Overrule when there is NO PATH FORWARD: the verdict has no finding to fix; the findings are
  about content of a different ticket (a branch built on its dependency); the stage could not
  judge (for example: no pictures for a ticket with no visual work); the same finding comes
  back after a correct fix.
- Overrule when the findings are NOT CRITICAL and the reviewer keeps asking: names, style,
  taste. Park them in the reason; the work goes on.
- Do NOT overrule a finding about correctness, security or lost data. Do NOT overrule to save
  time, or before you read the report. Do not overrule a verdict that does not exist: run the
  review first.
- Overrule early. Do not use the review rounds on a verdict that you already know is wrong;
  after `max_rounds` the ticket goes to `dl/blocked` and waits for a human.
- After an overrule: if the stage set the ticket `dl/blocked`, set it back to `dl/in-review`.
  Then continue as after an APPROVE (the stages, then `dl/approved`).
- You cannot overrule the batch gate, the scenario stage or the plan loop.

`devloop_dispatch {role: "code-reviewer", ticket: <n>}` reviews the ticket's branch independently of
the implementer. Never skip it; never merge on the implementer's self-review.

- `VERDICT: CHANGES REQUIRED`: comment the must-fix list verbatim on the issue, re-dispatch the
  implementer for the same ticket (it resumes in the same worktree), then review again. Repeat until
  APPROVE. Cheap should-fix items: fold them into the same round. Expensive ones: follow-up issue.
  **Collecting a fix round is a check, not a trust (ticket #172):** the re-dispatch brief already
  states the outstanding verdict as the mission, and the child owes a `## Findings addressed`
  section citing each finding with its commit — but you verify: the branch head must have moved
  PAST the commit the review reviewed, AND the report must cite the findings. HEAD unmoved or
  findings uncited ⇒ the round is FAILED (a verify-only report — the historical failure mode: a
  stale STATUS: DONE report read as "work complete"): re-dispatch, never advance the label.
  **Mission dominance on re-dispatch (ticket #175):** the failed fix rounds (#164 14:40, #166
  17:59) read their own prior `STATUS: DONE` report as the task — a re-dispatch on a ticket whose
  worktree carries a DONE report delivers the outstanding mission in BOTH channels: appended to
  the child's notes file AND posted as a comment on the ticket. Expect the shape of a real fix
  round: the reviewer's findings implemented ON TOP of the reviewed head, nothing redone (#163's
  fix round reported exactly that).
- `VERDICT: APPROVE`: label `dl/approved`. **Rebase-on-approval (ticket #134, before the branch
  enters the gate):** after the fetch, if `git merge-base --is-ancestor origin/main <branch-head>`
  is FALSE the branch sits on a stale base — re-dispatch the OWNING IMPLEMENTER for the same ticket
  (the re-dispatch resumes the same worktree) with the standing rebase instruction, posted verbatim
  as a comment on the ticket (the dispatch note rides the same comment):
  "Standing rebase instruction — your branch is approved but sits on a stale base. Rebase it onto
  origin/main now. Rebase-only: no new work, no amended commits. Resolve conflicts per the codified
  rules (docs/DECISIONS.md = chronological-union, keep both additions ordered by date line;
  tests/smoke.sh = keep both new sections); anything else semantic is a blocker — report
  STATUS: BLOCKED with the file named. Re-run the smoke sections you touched plus
  `npx tsc --noEmit`, then publish the rebased branch through the sanctioned carrier:
  `scripts/push-rebased.sh <remote> <branch> <expected-remote-oid>`, the expected oid
  being the branch's CURRENT remote tip (`git rev-parse <remote>/<branch>` — a local
  rebase never moves it; if someone else pushed meanwhile the lease fails, which is the
  protection working). A bare `git push --force-with-lease` stays denied under the armed
  policy (ticket #199). Nothing else." The review then covers
  the final tree. If you keep the pre-rebase review instead, say so in the review record and the
  DECISIONS entry: "reviewed pre-rebase; rebase was rule-resolved only". When the APPROVE
  carries should-fixes (nothing must-fix), run the polish budget (ticket #105):
  - A should-fix re-dispatch is ONE ROUND: the comment the re-dispatch rides on must open its
    FIRST non-empty line with `should-fix follow-up` — the marker alone or followed by a colon
    (the boundary keeps prose like "should-fix follow-ups are welcome" from counting). The loop
    counts one round per such marked comment (the ticket's own history IS the depth state; must-fix
    re-dispatches carry no marker and are never counted).
  - **Forgotten-marker failure mode:** if a re-dispatch comment omits the marker, that round is
    invisible to the counter and the brake never trips — the cost is exactly one unbudgeted
    extra round, which is why the marker belongs in the SAME comment that dispatches.
  - `scripts/polish-tail.sh <ticket> <area> <findings-file>` counts the rounds against
    `review.max_followup_depth` (default 2) and makes the deterministic decision:
    - **Below the cap (rc 10)** — re-dispatch the implementer for the should-fixes (marker comment).
    - **At/over the cap (rc 0) — accept the tail**: the findings park verbatim as a comment on
      the reviewed ticket — the ticket's own comment thread is the record, and no polish-backlog
      ticket is ever created. The ticket is labelled `dl/approved` and proceeds to the gate. No
      further implementer round for should-fixes: the tail is accepted, the comment is where
      the polish converges.
  - Must-fix findings are NEVER subject to the budget: they re-dispatch until APPROVE-clean
    regardless of depth (correctness is not negotiable).

### 4.1 Review stages (after APPROVE, before `dl/approved`)

A project may configure review stages (`.devloop.json` `stages`, `at: "review"`): extra judges —
a design review of screenshots, an accessibility check — that run per ticket after the code
review. `devloop_status` lists them under "Stages (in-review tickets)". For each configured
stage, once the code review is APPROVE:

- `devloop_dispatch {stage: "<name>", ticket: <n>}` — the role comes from the stage; pass no
  `role`. The tool decides the rest: `skipped` (the branch changes nothing the stage looks at)
  and `already approved` return at once; otherwise it runs the stage's `prepare` command and
  the judge in the background, and the report lands like any other.
- The stored report ends with the tool's own `## Stage result` and a `VERDICT:` line.
  `CHANGES REQUIRED`: comment the findings on the issue and re-dispatch the implementer — the
  brief states the stage findings as its mission, and the collect checks of §4 apply (head
  moved, findings cited). After the fix round dispatch the code-reviewer again, THEN the
  stages; a stage whose files did not change answers `already approved`.
- Label `dl/approved` only when every REQUIRED stage reads `approve`, `overruled` or `skipped`. The gate
  enforces it: `devloop_gate` refuses with `stage-pending` and names the branch and the stages.
- A stage in `text mode — no vision model` judged without seeing images: say so when you
  report the ticket.
- Budget: after `max_rounds` CHANGES rounds a required stage sets `dl/blocked` itself, with the
  findings in a comment — move on to other work. A non-required stage parks its findings as a
  comment and the ticket proceeds.

## 5. Gate the train (batch, never per-branch)

**Fill the train before you gate it** (#286). The stop gate holds an approved branch while a
related ticket is `dl/in-review` — one sharing a `dl/area/*` label or a dependency edge. The
hold lifts at `gate.train_max` waiting branches (default 3); a full train never waits. When
the related review ends the gate clause nudges again: both branches when both are approved,
the approved one alone otherwise. A related ticket back in `dl/in-progress` never holds. You
may gate at once when you have a reason — say the reason in a ticket comment.

When the set of `dl/approved` branches stabilises (nothing new expected this pass):
1. Choose the merge order: foundations first, dependents later; pairs from different areas adjacent.
2. `devloop_gate {branches: [...]}` in that order. Green: label every covered ticket `dl/gated` and
   comment the gate log path.
3. Red: nothing merges. Read the tail, identify the owning ticket(s), dispatch the implementer(s) to
   fix, and re-gate the whole train when they are back.
4. Conflict at branch X: the gate's rebase step first applies the codified conflict rules — when
   EVERY conflicted file is rule-covered AND its divergence is tail-class (docs/DECISIONS.md
   chronological-union; a divergence above the file's last dated-entry line is NOT tail-class
   and refuses, ticket #154; tests/smoke.sh additive-both) the conflict is resolved in place,
   logged `auto-resolved: <rule> on <file>` in the gate output, and the train proceeds.
   Anything semantic still refuses (exit 3, `TRAIN rebase conflict at X`): gate the rest
   without X; send X's implementer the standing rebase instruction (§4, on the lower
   branches); re-gate.

## 6. Merge

`devloop_merge {branches: [...]}` — the SAME list and order as the gate. Outcomes:
- `merged`: the tool books the merge itself — every merged branch's ticket is labelled
  `dl/merged` and closed (a label/close failure is reported as `MERGE FOLLOW-UP #<n>` and
  `devloop_status` retries it; the merge outcome never changes). Stacked branches that
  sat on a now-merged lower branch rebase `--onto` the base; re-gate if they carry foreign commits.
- `tree-differs` / `branch-changed` / `replay-conflict`: someone moved the ground — re-gate, then
  merge. Never force a merge past a refusal; the refusals exist because a silent merge would corrupt
  the invariant (merged tree == gated tree).
- `notes-missing` / `pr-not-merged`: fix the concrete defect (write the notes file per its format;
  push the branch) and retry.

## 7. Verify and close

**Automatic post-merge verification (default ON).** After `devloop_merge` lands a train,
run `scripts/verify-brief.sh <pre>..<post> [exercise]` (pre = the base the train stacked
on, post = the merged head; `[exercise]` = the train-specific contract exercise, one
line). It classifies the train's diff against the shared contracts and is the threshold:
a train touches one iff its diff carries any of `extension/` (incl. the `.pi/extensions/`
mirror), `scripts/`, `agents/` (incl. `.pi/agents/`), `skills/` (incl. `.pi/skills/`),
the `.devloop.json` schema (root `.devloop.json`, `templates/devloop.json`,
`.pi/templates/devloop.json`), the verifier brief template (`templates/verify-brief.md`),
or a spec doc under `docs/superpowers/specs/`.
- **rc 0, prints `VERIFY DISPATCH`:** the train is contract-touching — dispatch the
  verifier with the rendered brief verbatim:
  `devloop_dispatch {role: "verifier", worktree: <repo root>, task: <brief>}`. The brief is
  the standard clean-environment proof (fresh clone in a temp dir, scrubbed PATH, full
  `make check` with every rc, doctor, install-into-throwaway with byte-identical mirrors,
  the train's exercise) — single-sourced in `templates/verify-brief.md`, never
  re-improvised per train (DECISIONS.md 2026-11-21, #108).
- **rc 10, prints `VERIFY SKIP`:** docs/test-only train — no verifier, no verification
  comment. That is the one sanctioned skip of the default-ON direction.
- The verifier concludes with exactly one `VERIFICATION: PASS|FAIL` line; anomalies become
  new tickets (broken expectation = P1 ticket before the loop continues). When the report
  lands, attach it to the train: `scripts/verify-brief.sh report <ticket>… < report.md`
  (one "Post-merge verification" comment per ticket; the header verdict rides the report's
  own verdict line — the script never re-judges it).
- The verifier role file carries the conclusion contract (#273): the verdict line opens
  its own line, before the STATUS line. The attach step warns on stderr when the body
  lacks it — naming the defect and the template contract — and still attaches (rc 0).

Afterwards, when the spec section is done: mark its issues closed, summarise what shipped
and where, and stop ONLY then.

## 8. Interruptions, steering and the user

- **The operator's console** (spec 2026-11-15): when the user reports the loop looks wedged, the
  first move is `scripts/multipi-status.sh` (rc 2 = suspected wedge, rc 3 = dead) and, if the
  session is alive but silent, `scripts/multipi-interrupt.sh "..."` to queue a message into
  its wake inbox (a live session's extension delivers it via `pi.sendUserMessage`) — the
  watchdog (`multipi-watch.sh --daemon`, auto-started) already does this on its own
  cadence. Every `devloop_*` call is bounded (default 45 min), so a wedged tool resolves on its
  own with the reconciliation text. For the whole loop at a glance, the user runs
  `scripts/multipi-board.sh` (pure-read; rc 1 = a `dl/blocked` ticket waits on their decision,
  rc 2 = a red last gate or an over-bound child — the blocked ticket renders first, with its
  question).
- **Lost reports reconcile; they do not wait:** every dispatch call is bounded (default 45 min,
  the preflight safety net — the tool itself resolves at spawn) and a dispatched child is
  ALWAYS a background child. Do not poll `dispatch.json` by hand — the child's fate arrives on
  the next `devloop_status` (dead pid → `crashed` with `endedAt`; a finished child is listed
  under "Late reports" with its report tail, once), the watchdog wakes the session when a report
  lands, and the stop-gate refuses to settle while a delivered branch still awaits its reviewer.
  A report you collect OUTSIDE `devloop_status` — read directly — books its generation with
  `scripts/multipi-ack.sh <key>`. The watchdog then sees it collected, and a deferred wake
  never re-fires for it.
- `devloop_cancel {ticket}` kills one child (its worktree and branch are kept; a re-dispatch resumes).
  Ctrl+C kills everything — after it, recover via step 0.
- **Pausing:** when the user asks to pause, stop, or checkpoint the loop, call `devloop_pause`:
  it interrupts every running child (worktrees kept), writes `HANDOFF.md` (per-child positions
  plus the board snapshot), and comments each interrupted ticket. Then settle — a fresh session
  resumes from the handoff (step 0.5). It is also a safe checkpoint before an expected
  interruption (lunch, overnight, laptop lid).
- A requirement changes while a child runs: edit the ISSUE first (the child re-reads it on resume),
  then cancel, then re-dispatch. There is no live messaging into a running child.
- **Steering = tickets.** Whenever the user reports something in chat — a bug they hit while
  testing, a test result, a "I wish it would…" — turn it into a ticket the same turn:
  - Single obvious item: create the issue directly, with a `## Reported` section quoting the user's
    words verbatim plus your context (what they were testing, what they saw).
  - Multi-item or ambiguous: `devloop_dispatch {role: "analyst", focus: <user's words + context>}`
    and raise the tickets from the plan (§1.1 mechanics).
  - Triage on creation: reproducible defect → dispatch an implementer immediately (or queue it per
    §2); preference/enhancement → queue it; anything needing the user's judgement →
    `dl/blocked` with the question in the body.
  - Acknowledge the user in ONE line (ticket number + what happens next) and keep working — the
    ticket, not the chat, is the record.
- The user's direct instructions always outrank this skill. When the user asks for a report, give it
  and CONTINUE afterwards unless told to stop.

## 9. What you never do

- Never dispatch two children for one ticket; never dispatch a ticket that is `dl/in-progress`.
- Never raise a ticket whose acceptance criteria you cannot falsify; if a request is too vague to
  falsify, ask ONE question before creating it (or send it to the analyst with the vagueness noted).
- Never merge a branch that was not in a green gate; never gate a branch that has no APPROVE.
- Never weaken a check, a test or a gate to make the loop "go green". A red gate is a finding, not an
  inconvenience.
- If your change alters a contract surface (tool, label, exit code, config key, protocol), update
  `docs/SPEC.md` in the same change — the freshness check (`tests/unit/spec-freshness.test.ts`) will
  catch it if you don't.
- Never edit an old line of the decisions journal: it is append-only. Append entries through
  `scripts/decision.sh add --ticket <n> "<text>"`, and never use the edit or write tool on the
  journal. To amend a decision, append a new entry that starts `Supersedes <date> #<n>:`. The
  gate's built-in `decisions` check reddens any mid-file change.
- When `scripts/doctor.sh` or `devloop_status` prints `decisions: compact`, the journal is
  over the `prose.decision_entries` trigger: the GATE compacts it. `gate-train.sh` runs
  `scripts/docs-archive.sh journal --apply` on the stacked train, down to the
  `prose.decision_keep` floor, as one extra commit before the checks. The `decisions` check
  verifies the reconstruction. NEVER raise a compaction ticket. Never compact the journal
  by hand: the `decisions` check accepts only a verified compaction, and every old entry
  must reconstruct from `docs/archive/`.
- Raise a Standing decisions summary ticket only after every third compaction archive file.
  The counting rule: each journal compaction creates one `docs/archive/DECISIONS-*.md` file
  on main. Count those files on main. When the count is a multiple of three (3, 6, 9, …),
  raise ONE "Standing decisions summary" ticket. Its implementer condenses the archived
  entries into the journal's `## Standing decisions` section, a tight list: the entry
  grammar never counts its lines.
- Never push to the base branch from the main worktree for a ticket; ticket work travels branches only
  (docs/config commits to the base are fine and get merged immediately).
- Never let a `dl/blocked` ticket silently age: every session start revisits them.

## 10. Going dark (the `factory` toggle)

Going dark is a normal config change on a branch — a preset, not a new pipeline:

1. On a branch: flip `"factory"` to `"dark"` in `.devloop.json`. The preset turns the scenario
   store on, starts scenario-writing at ticket creation, and runs worktree/branch cleanup each
   loop cycle; an explicit `"scenarios": false` or a `scenarios` block always wins over the preset.
2. Dispatch the `scenario-writer` for every open ticket before the first dark dispatch: it runs at
   the repo root, reads the ticket + spec (never the code) and writes the holdout scenarios outside
   the codebase. A ticket is startable only when its scenarios exist, so the board must be seeded
   first — that is what makes the self-seed → write scenarios → implement pipeline safe to leave alone.
3. Record the switch through `scripts/decision.sh add --ticket <n> "<text>"` (date, the preset,
   the reason); the script routes the entry to the configured journal.
   Merge through the ordinary pipeline — review, gate, merge. Nothing dark-specific about the
   merge. (The gate OF the flip branch still reads the main-root config with main checked out,
   so it is collaborative. The first gate AFTER the switch merges is the moment the scenario
   stage activates.)

While the factory is dark, where the human looks changes — and so does yours. The human reviews
the scenario title lists (in the issues), the gate outcomes, the verifier reports and the parked
`dl/blocked` list; nothing else is expected of them between visits. The orchestrator reviews those
same surfaces and never asks the human to read a diff: diff judgment stays with the `code-reviewer`
child, and the human's review surface is intent (scenarios) and outcomes. That is what "dark"
means here — nobody reviews the code, not that nobody is responsible (the stop conditions, the
safety rules and "a red gate is never merged" are identical in both modes).

**Log hygiene (pinned, spec §5):** the stage logs `train-scenario-results.jsonl`,
`train-scenario-judge/` and `train-scenarios-run.log` hold judge evidence and sealed ids — they
are never forwarded to an implementer, reviewer or verifier, not in a dispatch brief, not in a
review task, not in a re-dispatch comment. Only the `missing` text of unsatisfied scenarios
travels back to the implementer — it names the absent behaviour in the user's terms ("closing a
position leaves its alert active"), never the scenario text, never the store path, never the
judge's evidence. `train-scenarios.log` (the stage's own lines) is safe to forward.
