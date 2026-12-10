# Spec — Project roles, stages and the plan loop (2026-12-09)

**Trigger.** A project that uses the loop needs a role the loop does
not ship: a design reviewer that looks at screenshots of the built product, with a pinned
vision model, and that can send a ticket back to the implementer. The operator's question:
*"what changes do you recommend to devloop so we can inject more roles into it?"*

A second finding came from the review of this spec. The analyst writes the plan in one shot.
Nothing checks the plan before the tickets exist. A weak plan costs every ticket after it. The
look of a product is also decided nowhere: each implementer invents its own.

**Current state (verified in the code, 2026-12-09).**

- `discoverRoles` (`extension/src/roles.ts`) already loads the project's `.pi/agents/*.md`,
  and a project file overrides a bundled one. A role may pin `model:` in its frontmatter.
- But `devloop_dispatch` accepts a closed set of five role names (SPEC §3). A project role
  loads and can never be dispatched.
- Each role has its own brief function in `extension/src/brief.ts`. There is no brief for an
  unknown role.
- The pipeline order lives in the skill text. The stop gate (`extension/src/stopgate.ts`)
  knows the implementer and the code-reviewer only.
- `GUARDED_ROLES` (`extension/src/guard.ts`) is a fixed list of three names. A new role would
  be unguarded.
- The analyst runs once. Its plan goes to `gh issue create` with no check and no review.
- pi's `read` tool sends an image to the model only when the model accepts image input. For
  any other model it drops the image and leaves a text note (read in the pi source,
  `packages/coding-agent/src/core/tools/read.ts`; not yet confirmed in a `-p --mode json` run).

So a project can add a role file, but nothing calls it and nothing enforces it. And a plan is
accepted as written.

**Goal.**

1. A project adds a role and places it in the pipeline with two committed files: one role
   file and one `.devloop.json` block. No change to the loop's code, skill or scripts is
   needed in that project.
2. A required stage is enforced by the tools, not by the orchestrator's goodwill.
3. A plan is checked by the machine and reviewed by a second role, in a bounded loop, before
   any ticket is raised: every ticket is reviewed alone, then the plan is reviewed as a whole.
   No ticket goes to an implementer before it is accepted. No human is in that loop.
4. The look of the product is decided once, in the plan, by the loop itself; guidance in the
   spec wins where it exists. Every visual ticket builds on that decision, and the product is
   built so that the look can be changed later in one place.

## Delivery order

Three milestones. Each one is shippable alone. The analyst plans them in this order; a ticket
of a later milestone depends on the earlier milestone.

| Milestone | Content | Sections |
|---|---|---|
| M1 | Project roles are dispatchable; model override | §1 |
| M2 | `review` stages and their enforcement | §2, §3 |
| M3 | The plan loop and the design direction | §4 |

§5 (skill, doctor, templates, living spec) applies to each milestone for its own surfaces.

## Non-goals

- No arbitrary code hooks. A stage is a role child plus one optional shell command.
- No change to the scenario store, its stage, or the gate's exit contract.
- No new lifecycle label. A ticket stays `dl/in-review` while its stages run.
- No seventh tool. `devloop_dispatch` gains one optional parameter.
- No parallel stage fan-out rules beyond the existing slot and capacity rules.
- No `post-merge` hook point in this version. The train verifier already covers that place.
- No human step in the plan loop, and no human approval of the look. The loop is a dark
  factory: it stops only for the existing stop conditions.

## 1. Project roles are dispatchable (M1)

1. `devloop_dispatch.role` accepts any role name that `discoverRoles` returns (bundled or
   project). An unknown name is an error result that lists the known names. The tool schema
   must stay valid for every provider grammar (the #99 probe): a plain string validated in the
   handler, not a per-session enum.
2. Role files are read from the **MAIN repo root at the base branch**, never from a ticket
   worktree. A gated branch must not be able to redefine the role that reviews it (the same
   rule as `checks`, SPEC §6).
3. New optional frontmatter keys, with fail-closed defaults:

   | key | values | default | meaning |
   |---|---|---|---|
   | `contract` | `status` \| `verdict` \| `score` | `status` | the terminal line (see below) |
   | `cwd` | `root` \| `worktree` | `root` | where the child runs; `worktree` needs a `ticket` |
   | `inputs` | `image` | (unset) | the role wants to see images; the dispatch selects the model (item 7) |

   Terminal lines by contract:

   - `status` — `STATUS: DONE` or `STATUS: BLOCKED — <reason>`.
   - `verdict` — `VERDICT: APPROVE` or `VERDICT: CHANGES [REQUIRED]`. The model decides.
   - `score` — one JSON line, the last line:
     `{"scores":{"<item>":<0..1>,…},"findings":[{"where":"…","problem":"…","fix":"…"},…]}`.
     The TOOL decides: the round is `APPROVE` when every item of the stage's `rubric` has a
     score at or above the stage's `threshold`; otherwise `CHANGES`. An item with no score
     counts as 0. An invalid line is a failed round (the scenario-judge rule). This keeps the
     core invariant: the model reports, the machine decides.

   The five bundled roles keep their pinned contracts and dispositions; the keys do not
   change them.
4. **Generic brief.** `assembleRoleBrief` in `brief.ts` (pure-node) builds the brief for a
   role with no dedicated assembler: the ticket (number, title, body), branch, base, worktree,
   the `task` / `spec` / `focus` text, the stage inputs and rubric (§2), and the role's
   terminal-line contract stated verbatim. The role file's body stays the system prompt.
5. **Guard.** Every role that is not `analyst`, `scenario-writer` or `scenario-judge` is a
   guarded role. `GUARDED_ROLES` becomes a rule ("all but the three store roles"), so a
   project role can never read the scenario store. There is no opt-out in this version.
6. **Model override.** New config keys `roles.<name>.model` (string) and
   `roles.<name>.thinking` (string, passed as `--thinking`; `child.ts` already supports it).
   The config wins over the role's frontmatter `model:`, which wins over the parent session's
   model. Both keys apply to bundled roles too. A project can thus pin a judge model, or give
   the reviewer a different model family from the implementer, without a fork of a role file.
7. **Image input: select, probe, fall back.** For a role with `inputs: image` the tool
   selects the model in this order:

   1. The role's resolved model (item 6), when pi's model registry
      (`ctx.modelRegistry`, which reads pi's `models.json`) says it accepts image input.
   2. Otherwise the first available registry model that accepts image input, in registry
      order.
   3. Otherwise the role's resolved model, in **text mode**.

   A candidate of step 1 or 2 must answer a **probe**: one short headless `pi` run with that
   model, bounded at 30 seconds, cached per model for the session. A candidate that does not
   answer is skipped, and the selection continues.

   **Text mode** is the graceful fallback. The child runs with the model the loop uses today.
   The brief says so in plain words: "you cannot see images; judge from the source files and
   from the text files in the stage inputs; do not score what you cannot check". Rubric items
   that the stage lists in `needs_image` (§2) are not scored and do not count; the machine
   checks of `prepare` still run and still fail a round. The record, `devloop_status` and the
   board mark the result `text mode — no vision model`, so a weaker review is never silent.

## 2. Stages (M2)
## 2. Stages (M2)

A stage places a role at a fixed point of the pipeline. New config key `stages` (array,
default `[]`), read from the MAIN repo root.

| key | type | default | notes |
|---|---|---|---|
| `stages[].name` | string | — | `[a-z0-9-]+`, unique; an invalid or duplicate entry is dropped with a console warning |
| `stages[].role` | string | — | a discovered role name |
| `stages[].at` | `"ticket"` \| `"plan"` \| `"review"` | — | the hook point (§2.1) |
| `stages[].required` | boolean | `true` | a required stage blocks (§3, §4.3) |
| `stages[].paths` | string[] | (unset) | `review` only: globs; the stage applies only when the branch changes a match. Unset = every ticket |
| `stages[].labels` | string[] | (unset) | `review` only: the stage applies only to a ticket that carries one of these labels. Unset = every ticket |
| `stages[].rubric` | string[] | (unset) | the items a `score` role must score; required when the role's contract is `score` |
| `stages[].threshold` | number | `0.7` | the pass mark for each rubric item, 0..1 |
| `stages[].needs_image` | string[] | (unset) | rubric items that only an image can prove; skipped in text mode (§1 item 7) |
| `stages[].prepare` | string | (unset) | `review` only: shell command the TOOL runs before the child (§2.2) |
| `stages[].prepare_seconds` | number | `300` | cap for `prepare` |
| `stages[].prepare_heavy` | boolean | `false` | route `prepare` through `heavy.sh` |
| `stages[].trusted_paths` | string[] | (unset) | `review` only: globs of files `prepare` must take from the base, not from the branch (§2.2) |
| `stages[].max_rounds` | number | `3` | CHANGES rounds before the stage gives up (§3.4, §4.3) |

### 2.1 Hook points

- **`review`** — per ticket, after the code-reviewer's `VERDICT: APPROVE` and before
  `dl/approved`. The role's contract must be `verdict` or `score`. `CHANGES` re-dispatches
  the same implementer through the existing review loop: the stage report is stored as
  `stage-<name>-<n>`, and the #172 mission brief treats an outstanding stage result exactly
  like an outstanding review verdict (findings cited with commits). A `score` round gives the
  implementer the `findings` list and the failed rubric items; each finding names the place,
  the problem and the fix, so an implementer that cannot see images can still act.
- **`ticket`** — per planned ticket, after the analyst's plan passes the plan lint. Defined
  in §4 (M3).
- **`plan`** — on the whole plan, after every planned ticket is accepted and before the
  orchestrator raises issues. Defined in §4 (M3).

### 2.2 Dispatch and `prepare`

`devloop_dispatch` gains `stage?: string`. With `stage` set, the role is taken from the stage
(a `role` argument that differs is an error), and the tool:

1. Computes the stage fingerprint (§3.1). An empty fingerprint means the stage is not
   applicable; so does a `labels` miss. Not applicable → records `skipped` and returns that;
   no child is spawned. A stored `APPROVE` with the same fingerprint → returns `already
   approved`; no child is spawned.
2. Runs `prepare`, if set, in the child's cwd, in its own process group, bounded by
   `prepare_seconds` (TERM → KILL of the group, as for children). Environment seams (new,
   documented in SPEC §13):

   | seam | value |
   |---|---|
   | `MULTIPI_STAGE_NAME` | the stage name |
   | `MULTIPI_STAGE_TICKET` | the ticket number |
   | `MULTIPI_STAGE_BASE` | the base branch |
   | `MULTIPI_STAGE_OUT` | a fresh directory `<logs_dir>/stage-<name>-<ticket>/` |
   | `MULTIPI_STAGE_TRUSTED` | a fresh directory that holds the `trusted_paths` files as they are on the base (`git archive` of the base sha); unset when `trusted_paths` is unset |

   **Trust rule.** The command string comes from the base config. A script that the command
   runs must also come from the base, or the branch could change what the judge sees. The
   project therefore lists such scripts in `trusted_paths` and calls them through
   `$MULTIPI_STAGE_TRUSTED`. The doctor warns when `prepare` is set and `trusted_paths` is not.
3. A `prepare` that fails or times out is a **failed round**: no child is spawned, and the
   log tail is the must-fix finding ("the stage could not prepare its inputs"). `prepare` is
   also the place for machine checks that need no model (contrast, overflow, console errors):
   a non-zero exit sends the ticket back with the log, at no model cost.
4. Spawns the role child. The brief lists `MULTIPI_STAGE_OUT` and every file in it as the
   stage inputs, the rubric, and the path of the design direction file when it exists on the
   base (§4.4). Fire-and-poll, late-report ledger and the silence watchdog apply unchanged.

A stage child takes no implementer slot. State key: `stage-<name>-<ticket>` (`ticket` and
`plan` stages: inside the plan record, §4.3), next to the existing `review-<n>` entries, with the result, the round
number, the **commit sha that was judged** and the **fingerprint**.

## 3. Enforcement of `review` stages (M2)

### 3.1 The fingerprint

A record must survive a rebase that does not change the judged work, or every merged train
would force every stage to run again. A record is therefore bound to content, not to a sha.

- Take the files that differ between `merge-base(base, head)` and `head`.
- With `paths` set, keep only the files that match a glob.
- The fingerprint is the sha256 of the sorted lines `<path> <blob id at head>`. A deleted file
  has the blob id `-`.
- No file left → the fingerprint is empty → the stage is `skipped`.

A rebase keeps the fingerprint when the base did not change the same files. When it did, the
fingerprint changes and the stage runs again; that is correct.

A required `review` stage is **satisfied** for a branch when its stored record is `APPROVE`
with the branch's current fingerprint, or when the stage is `skipped`.

After a fix round the code review runs again. Each stage runs again only when its fingerprint
changed.

### 3.2 The rules

1. **`devloop_gate` refuses** a train that holds a branch with an unsatisfied required stage:
   new local refusal `stage-pending`, naming the branch and the stages. It precedes any
   remote call and any check run. This is the hard enforcement.
2. **Stop gate.** `classify` gains a clause: a ticket whose code review is APPROVE and whose
   required stages are not all satisfied is "awaiting stage `<name>`". The continuation text
   tells the orchestrator which `devloop_dispatch {stage}` calls to make.
3. **`devloop_status`** shows, per in-review ticket, each applicable stage and its state
   (`pending`, `running`, `approve`, `changes (round n/max)`, `skipped`).
4. **Budget.** At `max_rounds` CHANGES rounds, a required stage sets `dl/blocked` with a
   comment that holds the last findings. It is never accepted silently. A non-required stage
   parks its findings as a ticket comment (the polish-tail path) and the ticket proceeds.

## 4. The plan loop and the design direction (M3)

Today: spec → analyst → tickets. New: spec → analyst → **plan lint** → **ticket review**
(each ticket alone) → **plan review** (the whole plan) → tickets. Every failure sends the
analyst back with the findings. The loop is bounded and has no human in it. It is ON by
default for every analyst dispatch (`spec` or `focus`); `plan.review: false` turns the two
review steps off and keeps the lint.

### 4.1 Plan format additions

The analyst's plan (the brief in `brief.ts`, the role file `agents/analyst.md`) gains:

- `## Coverage` — one line per `##` and `###` heading of the spec file:
  `<heading> → <ticket title>[, <ticket title>…]` or `<heading> → out of scope: <reason>`.
- Per ticket, a line `Visual: yes|no` (does the ticket change what a user sees).
- `## Design direction` — required when `plan.design_direction` is set (§4.4).

### 4.2 Plan lint (the machine)

New pure-node module `extension/src/plan.ts`: `parsePlan` and `lintPlan`. The tool runs the
lint when an analyst child settles with `STATUS: DONE`. On a `focus` dispatch there is no
spec file, so the coverage classes (4 for `## Coverage`, 5 and 6) do not apply. The lint
fails on:

1. A ticket with no acceptance criterion, no `Size:` line or no `Visual:` line.
2. A duplicate ticket title.
3. A `Depends on` that names no earlier ticket of the plan.
4. A missing `## Out of scope` or `## Coverage` section.
5. A spec heading that the coverage section does not list, or a coverage line that names a
   ticket title that does not exist.
6. A ticket that no coverage line names (scope with no source in the spec).
7. The design rules of §4.4, when `plan.design_direction` is set.

A red lint makes the dispatch result `plan-invalid` with the error list. The analyst is then
re-dispatched with the errors as `focus` and its previous plan as input. The lint costs no
model time, so it always runs first.

### 4.3 Ticket review and plan review (the second opinion)

The loop ships one new bundled role, `plan-reviewer` (`agents/plan-reviewer.md`): read-only
tools, repo root, no slot, `contract: score`. It reads the spec and the code; it never
rewrites a ticket. A project pins its model with `roles.plan-reviewer.model`; a model of
another family than the analyst's finds more.

Two built-in stages use it. A project stage of the same name replaces a built-in one, and a
project may add more `ticket` or `plan` stages.

| stage | at | input | rubric |
|---|---|---|---|
| `ticket-review` | `ticket` | ONE ticket of the plan, the spec path, the plan's design direction | `grounded` (a spec line supports it), `falsifiable` (each criterion can fail a test), `self-contained` (an implementer needs no other ticket's text), `vertical-slice`, `right-size` |
| `plan-review` | `plan` | the whole plan, the spec path | `complete` (nothing the spec asks is missing), `consistent` (no two tickets contradict or overlap), `ordered` (dependencies are real and sufficient), `minimal` (nothing the spec does not ask) |

**Order of one round.**

1. Lint (§4.2). Red → the analyst goes back.
2. `ticket` stages: one child per ticket that has no `APPROVE` for its current text. At most
   `heavy.slots` children run at one time. One `devloop_dispatch {stage}` call covers all
   pending tickets; its result is a table of tickets and results.
3. Any ticket `CHANGES` → the analyst goes back with the findings of those tickets as
   `focus`. It must keep the text of an accepted ticket unless a finding needs a change.
4. All tickets accepted → `plan` stages run on the whole plan. `CHANGES` → the analyst goes
   back with the findings.
5. All green → the plan is `approved`.

A ticket record is bound to the sha256 of the ticket's text. A ticket that the analyst did
not change keeps its `APPROVE`; only new or changed tickets are reviewed again. A plan-stage
record is bound to the sha256 of the plan file, so each new plan gets a whole-plan review.

**The plan record** (state key `plan`): the sha256 of the spec file (or of the `focus`
text), the sha256 of the plan file, the per-ticket records, the plan-stage records, the
round count and the state `drafted` or `approved`.

**Enforcement.** `devloop_dispatch {role: "implementer"}` refuses with `plan-pending` while
the plan record is `drafted`. The stop gate names the next call (the analyst re-dispatch, the
ticket stage or the plan stage). The orchestrator raises issues only from an `approved` plan,
with the ticket text verbatim.

**Restart from any point.** The loop cannot know that a plan was abandoned, so it does not
ask. `devloop_status` reconciles the plan record like any other state:

- The plan file exists and matches the recorded sha → the loop continues from the recorded
  step. Accepted tickets stay accepted.
- The plan file is missing or differs, or the spec file differs from the recorded sha → the
  record is removed and logged (`plan record dropped: <reason>`). The loop then seeds itself
  again from the spec (skill §0 step 6).
- A new analyst dispatch always replaces the record.

**Budget.** New config key `plan.max_rounds` (number, default `3`) counts the analyst rounds
of one plan record: lint failures, ticket findings and plan findings together. At the limit
the loop takes the existing `STATUS: BLOCKED` analyst path: it tells the user and stops for a
decision. A non-required project stage never blocks; its last findings go as a comment on
the first ticket.

### 4.4 Design direction

New config key `plan.design_direction` (string, a repo path, default unset). Unset = no
design rules. Set (for example `docs/design/DIRECTION.md`):

1. The plan must hold `## Design direction`: the look in a few lines, the design tokens
   (named colours, type sizes, spacing) and what a reference screen must show. **The analyst
   decides.** Where the spec gives guidance or specifics (a palette, a brand, a reference),
   the analyst follows them and cites the spec line; for the rest it chooses and gives a
   one-line reason. No human is asked.
2. When any ticket is `Visual: yes`, the FIRST ticket of the plan is the design foundation.
   Its acceptance criteria:
   - the direction text is committed to the configured path, verbatim from the plan;
   - ONE token file holds every colour, type size and spacing value;
   - a reference page shows the tokens in use;
   - a project check fails on a literal colour value outside the token file (the analyst
     writes the check in the project's language; it joins the project's `checks`).
3. Every other `Visual: yes` ticket depends on the foundation, directly or through its
   dependencies.
4. The lint (§4.2 item 7) checks rules 1 to 3.
5. Once the file exists on the base, the implementer brief and every stage brief name it:
   "follow the design direction at `<path>`; take every colour, size and spacing value from
   the token file; write no literal value". A design stage can then compare a screen with
   the reference page, which is more reliable than an absolute rating.

**Changeable later.** Rule 2 is plain engineering practice, not a style choice: the look
lives in one file, so a later change of colours or type is one ticket on that file. A change
of the direction is a normal ticket on the direction file and the token file; the fingerprint
rule (§3.1) then runs the design stage again on the tickets it touches.

The foundation ticket goes through the same review stages as any ticket. It is the single
place where the look is judged before other work builds on it.

## 5. Skill, doctor, templates, living spec

- **Skill** (`skills/devloop/SKILL.md`): §1.1 runs the plan loop (lint result, `ticket`
  stages, `plan` stages, analyst re-dispatch) before any `gh issue create`; §0 resumes or
  re-seeds from the reconciled plan record; §4 runs `review` stages after
  APPROVE. The text is generic ("for each configured stage"); it names no project role.
- **Doctor** (`scripts/doctor.sh`): lists the stages; fails on a stage whose role does not
  exist, a stage whose role contract is `status`, a `score` role with no `rubric`, an invalid
  `at`, and a `roles.<name>.model` for an unknown role. Warns on `prepare` without
  `trusted_paths`, and on an `inputs: image` role when pi's `models.json` lists no model
  with image input ("this role will run in text mode").
- **Templates**: a commented `stages` and `plan` example in the `.devloop.json` template.
- **`docs/SPEC.md`**: §3 (dispatch parameters, the `stage-pending`, `plan-pending`,
  and `plan-invalid` results; the model selection for `inputs: image`), §5 (the stage step inside
  `dl/in-review`; the plan loop before ticket creation), §6 (config table +
  `DEVLOOP_CONFIG_KEYS`), §7 (terminal contracts by `contract` key), §8 (project roles, the
  bundled `plan-reviewer`, the guard rule), §13 (the five seams). The freshness check must stay green. One
  `docs/DECISIONS.md` entry per milestone.

## 6. Acceptance criteria

All offline, with `fake-pi` and `fake-gh`; `make check` green. With `stages` and `roles`
absent, M1 and M2 change no behaviour: every existing test passes unchanged. M3 changes the
analyst path on purpose (the plan loop is on by default); tests of that path are updated in
the same change.

### M1

1. A project role file with no stage can be dispatched by name; an unknown name is an error
   result that lists the known roles.
2. A role file changed only on a ticket branch does not change the role that runs.
3. A project role child cannot read the scenario store (guard smoke).
4. `roles.<name>.model` reaches the child's `--model`; precedence config > frontmatter >
   parent. `roles.<name>.thinking` reaches `--thinking`.
5. A role with `inputs: image`: a resolved model with image input is used; without one, the
   first registry model with image input that answers the probe is used; with none, the
   child runs on the resolved model in text mode, the brief says so, `needs_image` items do
   not count, and the record and the status say `text mode`. A candidate that fails the
   probe is skipped.
6. A `score` report: every rubric item at or above the threshold → `APPROVE`; one item below,
   one item missing, or an invalid line → not `APPROVE`.

### M2

7. A required `review` stage with no record: `devloop_gate` refuses with `stage-pending` and
   runs no check.
8. The same stage with APPROVE at the current fingerprint: the gate proceeds. A new commit
   that changes a `paths` file: the gate refuses again.
9. A rebase onto a base that changed no `paths` file of the branch keeps the stage satisfied;
   a second stage dispatch spawns no child.
10. `paths` that match no changed file: the stage records `skipped`, no child is spawned, and
    the gate proceeds.
11. A `CHANGES` stage result re-dispatches the implementer with the stage findings as the
    mission (#172 path).
12. A failing or timed-out `prepare` spawns no child, leaves no process behind, and counts as
    a failed round.
13. A `trusted_paths` file changed on the branch: `$MULTIPI_STAGE_TRUSTED` holds the base
    version.
14. `max_rounds` reached: required → `dl/blocked` with the findings; non-required → findings
    parked as a comment, ticket proceeds.
15. The stop gate does not concede while a required stage is pending on an approved review.

### M3

16. `lintPlan` fails on each of the seven classes of §4.2, each with a message that names the
    ticket or the heading; a correct plan is green.
17. A lint-red analyst report gives `plan-invalid`; the re-dispatch brief holds the errors.
18. A lint-green plan: one `plan-reviewer` child runs per ticket; no `plan` stage child
    runs before every ticket is accepted.
19. A ticket `CHANGES` re-dispatches the analyst with that ticket's findings. In the next
    round an unchanged accepted ticket spawns no child; a changed ticket does.
20. A plan-stage `CHANGES` re-dispatches the analyst; the new plan runs the lint, the changed
    tickets and the plan stage again.
21. While the plan record is `drafted`, an implementer dispatch is refused with
    `plan-pending`; after approval it proceeds.
22. Restart: with a `drafted` record and an intact plan file, `devloop_status` reports the
    next step and keeps the accepted tickets. With the plan file removed, or the spec file
    changed, the record is dropped with a logged reason and an implementer dispatch is not
    refused.
23. `plan.max_rounds` reached: the loop takes the analyst BLOCKED path; no ticket is raised.
24. `plan.review: false`: the lint still runs; no `plan-reviewer` child is spawned.
25. With `plan.design_direction` set: a plan with a `Visual: yes` ticket and no foundation
    ticket in first place is lint-red; so is a visual ticket that does not depend on it; so
    is a foundation ticket without the token-file and literal-value criteria.
26. With the direction file on the base, the implementer brief and a stage brief name its
    path and the no-literal-value rule; with no file, neither does.

## 7. Open questions

1. **Images in a headless run.** Confirm with one real `pi -p --mode json` run that a vision
   model receives a PNG through `read`. The source says yes. If the run says no, M2 needs an
   explicit image-input path for stage inputs.
2. **Cost of ticket review.** One child per ticket is the most reliable form for a small
   model, and the per-ticket record keeps later rounds cheap. If the first round is too slow
   on large plans, review tickets in small groups.

### 7.1 Example configuration (context, not part of this change)

A project with a web front end could add:

```json
"roles": {
  "design-reviewer": { "model": "<a vision model>" },
  "plan-reviewer":   { "model": "<a model of another family than the analyst>" }
},
"plan": { "design_direction": "docs/design/DIRECTION.md" },
"stages": [
  { "name": "design", "role": "design-reviewer", "at": "review",
    "paths": ["src/**/*.html", "src/**/*.css", "src/**/tokens.*"],
    "trusted_paths": ["scripts/capture-screens.mjs", "scripts/design-checks.mjs"],
    "prepare": "node \"$MULTIPI_STAGE_TRUSTED/scripts/capture-screens.mjs\" --out \"$MULTIPI_STAGE_OUT\" && node \"$MULTIPI_STAGE_TRUSTED/scripts/design-checks.mjs\" \"$MULTIPI_STAGE_OUT\"",
    "rubric": ["matches-direction", "hierarchy", "spacing", "contrast", "responsive", "polish"],
    "needs_image": ["hierarchy", "spacing", "polish"],
    "threshold": 0.7 }
]
```

The `design-reviewer` role file is the project's own: `contract: score`, `cwd: worktree`,
`inputs: image`. The `plan-reviewer` role and its two stages are bundled.
