# Changelog

Notes for projects running a multipi install. Newest last.

## 0.2.0 (2026-12-22)

### The engineering standard lands in the role briefs and the AGENTS.md template (#137)

The loop is now pedantic about *correctness and evidence*, not form: the code-reviewer
grades findings by likelihood x impact (must-fix = a plausible failure with real impact;
nits never block), the implementer writes behaviour-only tests with economy and verifies
grep-style criteria once in the report, and the analyst prefers behavioural acceptance
criteria. `templates/AGENTS.md` carries the full standard.

**If your project runs this loop, after updating the extension:**

1. Merge the "Engineering standard" section from the updated `templates/AGENTS.md` into
   your own project `AGENTS.md` (setup does not overwrite it).
2. Raise one cleanup ticket: "remove source-shape tests; keep or replace only those that
   guard real behaviour".

### Wakes now arrive — the in-session wake inbox replaces the TTY paste (#163)

The watchdog's wake channel was broken at the kernel level: it wrote to the session's pts
*slave*, which is output-direction — the text rendered on the terminal's screen but never
entered the session's input queue. Every autonomous wake (tool-timeout, wedge, zero-progress
stall, report-landed, blocked-ticket nudge, operator interrupt) was therefore a
false-positive delivery. TIOCSTI injection is `EIO` on Linux ≥ 2.6.39 kernels; there is no
honest paste from a detached daemon.

The channel is now a **wake inbox**: `<state>/wake-inbox/<seq>-<kind>.json` intents that any
live orchestrator session's extension delivers via `pi.sendUserMessage`
(`deliverAs: "steer"` — pi rejects a mid-stream send without a delivery mode) and moves to
`consumed/` — consumed = delivered, structurally. The daemon sweeps
expired intents (`MULTIPI_WAKE_INBOX_TTL_MS`, default 24h) and escalates one unconsumed
past `MULTIPI_WAKE_INBOX_GRACE_MS` (default 120s) with a stalled heartbeat as
`WAKE-DEAD session=<pid>` + the kill-and-resume hint; `multipi-board.sh` renders
past-grace pendings as rc 2. `multipi-interrupt.sh` now *queues* (rc 0 = intent queued);
the `MULTIPI_INTERRUPT_TTY` seam is gone with the paste mechanism. Watch-log tokens
`*-NO-TTY` became `*-NO-TARGET` (rc 6 = no live session to target — a target is now a
process, not a terminal, so the #153 targeting no longer filters on TTYs).

### Project roles can be dispatched; a model per role (project roles and stages spec, M1)

A project can now add its own role: commit `.pi/agents/<name>.md` and call
`devloop_dispatch {role: "<name>", …}`. Before, such a name was accepted and then ran the
*implementer* pipeline. Role files are read from the **base branch**, so a ticket branch
cannot change the role that reviews it — and an uncommitted role file is not a role yet.

New optional frontmatter keys for project roles: `contract` (`status` | `verdict` |
`score`), `cwd` (`root` | `worktree`) and `inputs: image`. Every project role is guarded
from the scenario store; there is no opt-out.

New config block `roles`: `roles.<name>.model` and `roles.<name>.thinking`, for bundled and
project roles. Precedence: config > role file > the orchestrator's model. Use it to give the
reviewer a different model family from the implementer.

A role with `inputs: image` gets a vision model from pi's model registry (probed first).
With none, it runs on its usual model in **text mode**, and the receipt and the status say
so. `scripts/doctor.sh` lists the roles and fails on a `roles.<name>` that names no role.

Action for installs: re-run `scripts/install.sh <repo>`. No config change is needed.

### Review stages: extra judges per ticket, enforced at the gate (project roles and stages spec, M2)

A project can place a role after the code review with a `stages` entry
(`{"name", "role", "at": "review", …}`) — for example a design review of screenshots. Run it
with `devloop_dispatch {stage: "<name>", ticket: <n>}`.

- A stage approval is bound to the **content** it judged (the files the branch changes,
  optionally limited by `paths`), not to a commit. A rebase that does not touch those files
  keeps the approval; a new change to them needs a new run.
- `devloop_gate` **refuses** a train with `stage-pending` while a required stage is not
  satisfied. The stop gate and `devloop_status` name the stage and the next call.
- `prepare` runs a shell command before the judge (capture screenshots, run machine checks).
  Scripts it calls should be listed in `trusted_paths` and called through
  `$MULTIPI_STAGE_TRUSTED`: that copy comes from the base branch, so the branch under review
  cannot change what the judge sees.
- A `score` role reports numbers for the stage's `rubric`; the tool decides with `threshold`.
- After `max_rounds` rounds of changes a required stage sets `dl/blocked`; a non-required
  stage leaves its findings as a comment.

New seams for `prepare`: `MULTIPI_STAGE_NAME`, `MULTIPI_STAGE_TICKET`, `MULTIPI_STAGE_BASE`,
`MULTIPI_STAGE_OUT`, `MULTIPI_STAGE_TRUSTED`. With no `stages` key nothing changes.

### The plan loop: every planned ticket is reviewed before it is raised (spec 2026-12-09, M3)

The analyst's plan is now checked before any ticket exists. The tool lints the plan (format,
dependencies, coverage of every spec heading), then a new bundled role, `plan-reviewer`,
scores each planned ticket alone and then the plan as a whole. A failure sends the analyst
back with the findings, up to `plan.max_rounds` (default 3). While a plan is not approved,
the tool refuses to start an implementer (`plan-pending`). `devloop_status` shows a `## Plan`
section with the next step. The loop restarts from any point: an unchanged plan continues,
a changed or deleted plan starts fresh.

New config block `plan`: `review` (default `true`), `max_rounds` (default `3`),
`design_direction` (a repo path; when set, the analyst decides the look and feel, plans a
"Design foundation" ticket first, and all design values live in one token file so the design
can be changed later).

**If your project runs this loop, after updating the extension:**

1. Run `scripts/install.sh <repo>` so the new role file `plan-reviewer.md` and the updated
   `analyst.md` are installed. `scripts/doctor.sh` reports a missing `plan-reviewer`.
2. To keep the old behaviour (no review of the plan), set `"plan": {"review": false}`.
3. For a product with a user interface, set `"plan": {"design_direction": "docs/design-direction.md"}`.

### Variables in the config: one repository, several products (spec 2026-12-09-config-variables)

A path in `.devloop.json` can now hold a placeholder `{{name}}`. New config block `vars`:
a value is a fixed text or the first line of a repo file. The built-in `{{spec}}` is the name
of the spec file (`2048.PRD.md` → `2048`). Placeholders work in `plan.design_direction`,
`stages[].paths` and `stages[].trusted_paths`. A stage's `prepare` command gets the values as
`MULTIPI_VAR_<NAME>`. The values are resolved when the analyst is dispatched and stamped on
every ticket (`<!-- multipi:vars … -->`), so an open ticket keeps its values when the file
behind a variable changes.

```json
"vars": { "sandbox": { "file": "ACTIVE_MODEL" } },
"plan": { "design_direction": "models/{{sandbox}}/docs/design/{{spec}}.md" }
```

A config with no `vars` block and no placeholder behaves as before. `scripts/doctor.sh`
lists the variables and reports a missing file, an invalid name and an unknown placeholder.

### Notes and reports folders for each product (spec 2026-12-10-state-dir-variables)

`notes_dir` and the new key `reports_dir` can hold a `{{name}}` placeholder of a project
variable, so each product (or model run) in one repository has its own notes and reports:

```json
"notes_dir": "~/.multipi/oneshot/notes/{{sandbox}}",
"reports_dir": "~/.multipi/oneshot/reports/{{sandbox}}"
```

The value is fixed for each orchestrator session (recorded in `orchestrator-state.json`).
If the variable changes during a session, the loop dispatches no new child: end the session
and start a new one. A ticket stamped for another value is refused. A variable with no value
stops the session start. `{{spec}}` is not available in these keys. Still one loop for each
repository: the state files do not move.

`scripts/paths.sh reports-dir` is new. A config with no placeholder in `notes_dir` and no
`reports_dir` behaves as before.

### The plan loop stops on no progress, not on a tight round count (#181)

- Default `plan.max_rounds` is now `15` (was `3`). It is a backstop. An explicit value still wins.
- New stop: three plan rounds in a row that owe the same lint errors, or CHANGES on tickets
  whose text the analyst did not change, stop the loop at any round. The STOP text
  names what repeated. A ticket that is rewritten and gets CHANGES again is not a repeat:
  many review turns on one ticket are normal.
- The plan lint accepts `- ## Heading → …` in Coverage, fails a ticket title that holds `,` or
  `;`, and shows the nearest Coverage line in a "does not list it" error.

**If your project runs this loop:** to keep the old cap, set `"plan": {"max_rounds": 3}`.

### The STATUS line is a claim; the work decides

- The tool reads the LAST whole STATUS line of a report, not the last line. Text after it
  (for example a `## Questions` section) no longer makes a finished run a failed one. A
  STATUS line in a code block, a quote, a sentence or a template does not count.
- New child state `no-status`: the child ended normally but its report has no valid marker.
  `crashed` now means that the process died. Handle `no-status` like `crashed`: read the
  report, then dispatch again.
- For `no-status` the tool looks at the work. An analyst that changed the plan file is
  `done`, and the round is recorded. An implementer that pushed its branch and wrote its
  notes file in the run is `done`, and its PR is opened.
- Reverted: "a new plan never starts on an old plan file". The loop no longer moves a plan
  file into `<state>/archive/`. In a real run this rule moved a corrected plan away three
  times in a row. If you have files in `<state>/archive/*/notes/`, they are your old plans.

### Ticket dependencies: a tolerant reader and GitHub's native edges (#182)

- `Depends on: #12, #13` (with a colon) is now read as a dependency. Before, only
  `Depends on #12` was read, and tickets with the colon form showed as startable.
- The stop-gate and `devloop_status` also read GitHub's native "blocked by" edges. A ticket
  is held when the edges or the body line name a ticket that is not done.
- New script: `scripts/ticket-deps.sh <ticket>...` sets the native edges from the body line.
  The orchestrator runs it after it raises tickets. For tickets that exist already, run it
  one time with their numbers.
- The implementer's report file now ends with the line of the PR that the loop opened
  (`PR: opened PR for <branch>: <title>`). The expected-minutes key of the analyst is
  corrected (`nalyst` → `analyst`; the value is the same, 15).
- The board and the blocked-ticket nudge now find the blocking question in the whole ticket
  thread. A later comment with no question does not hide it (#183).
- The stop gate no longer repeats an instruction without end (#184). Each nudge line starts
  with `[n/3]`. After 3 nudges for the same tickets the loop is quiet until those tickets
  change. The message says what to do when the instruction cannot be done.
- A hold in `loop-holds.json` can carry `"until": "closed"`. It then stops every nudge for
  its tickets (review, stage, gate, merge), and ends only when the blocker ticket is closed.
- The gate nudge names an approved ticket only when its dependencies are closed, approved or
  gated.
- New tool `devloop_overrule {ticket, stage?, reason}` (#185): the orchestrator can set aside
  a `CHANGES REQUIRED` verdict of the code review or of one review stage, when the findings
  give no path forward or are not critical. The reason goes on the ticket as a comment; the
  status shows `overruled`. It cannot overrule the batch gate. After the update, run
  `scripts/install.sh <repo>` so that the installed skill has the rule.

### The sanctioned carrier for feature-branch force-push (#199)

The standing rebase instruction ("re-push the rebased branch with force-with-lease") was
structurally infeasible under the armed policy: the ref-history-rewrite class is denied
unconditionally, and the trusted-program exemption that lifts it needs a process ancestry
proof to an installed loop script — which an implementer shell never has. Every rebase
round stalled the train on a manual operator push.

- New script `scripts/push-rebased.sh <remote> <branch> <expected-remote-oid>`: the
  sanctioned carrier. It publishes a rebased FEATURE branch under a lease pinned to the
  exact expected pre-image (`--force-with-lease=<ref>:<oid>`, fully-qualified refspec),
  refuses the base branch before any push or any ref-mutating git call, and writes one
  audit line per push attempt
  to `<logs_dir>/push-rebased-audit.jsonl`. Exit: 0 pushed · 2 usage/config · 3 base
  refused · anything else git's own (a stale lease lands here).
- The standing rebase instruction in the devloop skill now names the carrier; a bare
  `git push --force-with-lease` stays denied under the armed policy.
- **If your project runs this loop:** re-run `scripts/install.sh <repo>` so the installed
  scripts gain the carrier.

### The implementer capacity splits from the heavy-job limit (#287)

`heavy.slots` sized two limits at once: the in-flight implementers and the machine-wide heavy test jobs. The two costs differ. An implementer is a pi child; a heavy job loads the machine. The new `implementers.max` (default `heavy.slots`) is the implementer capacity. `devloop_dispatch`, the stop gate, the board census, the plan-loop ticket review and the ledger slice cap (2 ×) read it. `heavy.slots` is now only the heavy-job limit of `heavy.sh` and the gate.

- **If your project runs this loop:** nothing changes by default — `implementers.max` follows `heavy.slots` until you set it. To run more implementers than heavy jobs, set `implementers.max` above `heavy.slots` in `.devloop.json`.

### The doctor gains a repair pass (#282)

`scripts/doctor.sh --fix` lists the repairs for the loop state outside git, one line each,
and changes nothing. `--fix --apply` performs them. The repairs: stale labels on closed
tickets; interrupted/crashed dispatch entries for closed tickets; HANDOFF.md rows for closed
tickets; detached scratch worktrees with provably safe heads. A live orchestrator session
holding the state is refused, and the session itself is exempt — skill §0 now runs the apply
once at session start. When the tracker is unreachable, the tracker repairs skip and the
worktree repair still runs. The exit codes are in the spec §12 table.

**If your project runs this loop:** no action is required. `--fix` is opt-in, and skill §0
runs it once at session start.

### Duplicate check names are refused at load; check logs cannot collide (#309)

Two checks sharing one name wrote one log at the same time. The parallel runner made the
collision observable: lines interleaved, the summary extraction read mixed output, and the
gate verdict could go wrong in either direction. Now the config loader and the gate both
refuse duplicate names at load (rc 2), naming each duplicate and the positions of its
checks. As a belt, each check's log name folds the check index in
(`train-<index>-<name>.log`), so no two checks can share a log path. The stall guard's
parser also accepts exponential notation. The JSON readers render a tiny `stall_minutes`
exponentially (jq `1E-7`, python3 `1e-05`) — the old parser dropped such a bound as malformed.

- **If your project runs this loop:** nothing changes unless your config carries duplicate
  check names. Those configs were silently at risk. They are now refused with a named error.
  Re-run `scripts/install.sh <repo>` so the installed scripts gain the fix.

### The plan loop converges: a binary verdict and findings replace the opaque score (#442, #444, #445, #446, #447)

The plan loop no longer spins. Two causes of endless rounds are now gone: an ambiguous
review rubric, and an opaque 0-1 score gated per item by a threshold that lived only in
config.

- **The built-in plan review ends in a binary verdict plus findings (#444).** APPROVE or
  CHANGES REQUIRED, each finding naming a real defect. The per-ticket score and its
  threshold gate are removed. A project-defined `score` stage is unaffected: the generic
  score contract stays for custom roles and stages.
- **Review criteria are canonical Simplified Technical English (#442).** One definition
  serves all three rendering sites, so a finding cites a real gap, not an ambiguous cell.
- **The structural lint checks coverage in both directions (#446).** Ledger mode now flags
  a claimed-but-absent row and a gap row with no covering ticket. A dropped row is caught
  the round it happens.
- **A plan larger than one response builds across rounds (#445).** The analyst authors the
  committed plan file directly and appends to it. The #435 FOUNDATION/TICKETS chaining is
  removed as over-engineered. One child runs per round.

Findings can now settle, so the no-progress stop (#181) fires instead of burning rounds to
`plan.max_rounds`.

- **If your project runs this loop:** re-run `scripts/install.sh <repo>` to pick up the new
  `plan-reviewer.md`, `analyst.md` and extension. No config change is needed. `plan.review`,
  `plan.max_rounds` and a custom `score` stage all behave as before.

## 0.3.0 (2026-12-24)

### The permissions experience: measured, predictable, armable, grantable (#453–#458)

The permission model is now discoverable and operable end to end. Two policy
layers judge every privileged command. The system now measures, predicts and
documents those judgments.

- **Measured verdict table.** Probed both layers over 14 command shapes.
  One mint per asking layer. An annotated tag create needs two mints.
  The table is embedded in the design spec and the permissions skill.
  A 16-test regression pin guards verdicts and rule ids.
- **Prediction.** `scripts/policy.sh explain` renders a labelled prediction
  section. Block messages aggregate the rule ids of both layers. One
  classifier (`scripts/policy-shims/lib/classify.sh`) serves hook, shim and
  explain. Predictions drift-pin to the measured verdicts.
- **The permissions skill** (`skills/permissions/SKILL.md`): the taxonomy of
  named ids and raw patterns, the mint protocol, recipes, the measured table.
  Block messages print the exact id to mint.
- **Guided arming.** `templates/permissions.json` ships with the installer.
  `scripts/policy.sh seed [--force]` lays it down as one reviewed step.
  Arming stays opt-in. `scripts/doctor.sh` hints at it when the policy is
  inactive.
- **Minter ergonomics.** `scripts/multipi-approve` mints several rule ids in
  one invocation. Rule-id help lists both id forms. Rollback names the failed
  rule. Empty rule ids fail at parse time.

### Escalation rules: the absorb-or-block filter (#452)

`LOOP-RULES.md` at the repo root holds the process rules with rule ids. Every
escalation cites a rule, or wears the "ruleless — genuine uncertainty" tag.
The absorb-or-block filter in `AGENTS.md` tests each finding in order:
BLOCKING, ABSORBABLE, NEITHER. Absorbed debt names an owner and a failure
scenario.

**If your project runs this loop, after updating the extension:**

1. Arming is opt-in. Run `scripts/policy.sh seed` to lay down the template
   policy. Review the generated `permissions.json` diff, then commit it.
2. Adopt the process rules. Merge the root `LOOP-RULES.md` into your project's
   rules. `templates/LOOP-RULES.md` is the installer source.
3. Read `skills/permissions/SKILL.md` before any ask-class action. The skill
   installs with the loop and mirrors to `.pi/skills/`.

## 0.3.1 (2026-12-25)

### The permission model becomes an advisor: the token machinery is removed (#468)

The permission model is now an advisor, not a wall. The agent is a trusted
partner inside the sandbox. The classifier reports a verdict. The agent honours
it by judgment. Nothing mechanically blocks a command.

- **The token machinery is gone whole.** The `multipi-approve` minter CLI, the
  HMAC ask-tokens and the token store, the consumption path that spent them,
  the `git`/`gh` enforcement shims, the policy audit-log writer, the approvals
  module and the policy-hook driver are all removed. The 2026-11-09
  separation-of-duties spec is paused: its per-role OS users and secure audit
  log were never built, so mechanical enforcement had no ground to stand on.
- **One operator-edited policy file.** Three rule classes — allow, deny, ask —
  live in `permissions.json`. A deny survives a chat "yes"; only a settings
  change lifts it. An ask asks the operator in chat. Their "yes" permits that
  one instance.
- **The deterministic advisor.** `extension/src/policy.ts` evaluates the command
  string: deny > ask > allow. An unusable policy fails closed.
  `scripts/policy.sh explain` renders the verdict, the rule id and the reason.
  The exit code never blocks — a report, not an action. The structural grammar
  (`scripts/policy-shims/lib/classify.sh`) feeds the PREDICTIONS section.
- **`policy.posture` is the only live policy key.** The retired keys
  (`policy.repos`, `policy.secondaries`, `policy.token_ttl_minutes`) parse as
  inert data in existing configs and are never read.
- **The chat is the audit trail.** The policy audit log is removed. An ask and
  the operator's answer live in the conversation.
- **The former §7 incident rules are a recorded absorbed deviation.**
  Foreign-repo mutation, inference-is-not-a-source and the repo allowlist
  depended on the removed target-resolution machinery. The sandbox boundary and
  operator trust guard that accident class. A corrupt policy still fails closed.
  The record lives in `docs/DECISIONS.md`.

**If your project runs this loop:**

1. Re-run `scripts/install.sh <repo>` to pick up the new extension, the
   permissions skill and the new seed. Arming stays opt-in; the installer never
   writes your `permissions.json`.
2. Delete the stale `scripts/policy-shims/git` and `scripts/policy-shims/gh`
   wrappers if your install carries them. The verdict-brain they consulted is
   gone. The gate scrubs a stale shim dir from PATH meanwhile.
3. The seed is the only example now: `docs/permission-example.json` is removed.
   Compare your `permissions.json` with `.pi/templates/permissions.json`.
