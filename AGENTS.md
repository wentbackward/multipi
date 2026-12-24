# AGENTS.md — multipi

multipi is an autonomous multi-agent development loop for the **pi** coding agent.
An orchestrator session coordinates the work. One-shot role children do the work:
implementer, code-reviewer and verifier, plus analyst, scenario-writer and
scenario-judge in dark-factory mode. GitHub issues are the tickets. Labels are
the state machine. Deterministic scripts and extension tools are the hands.

This repository is its own first installed instance: `.devloop.json` is
committed, the extension lives at `.pi/extensions/multipi-devloop/`, the roles
at `.pi/agents/` and the skills at `.pi/skills/`. `templates/` is the
installer's source for other projects; installed copies stay installer-owned.
Work open tickets through the `devloop` skill. Bootstrap another project with
the `devloop-setup` skill.

## Source of truth

`docs/SPEC.md` is the living spec and the rebuild source of truth. It describes
the whole current system. Coverage: architecture, the seven control-plane tools,
the label state machine, the config schema, the child protocol, permissions,
liveness, the dark factory and the guard. It is enough to rebuild the system
from scratch. A change that alters a contract surface updates the spec in the
same change. The freshness check (`tests/unit/spec-freshness.test.ts`) turns
drift into a red gate.

The four dated specs under `docs/superpowers/specs/` are history: the audit
trail of why the system became what it is. `docs/LEARNINGS.md` holds the
operational lessons. `docs/DECISIONS.md` is the append-only decision log.
Record every spec-silent choice with `scripts/decision.sh add`; never rewrite
the journal by hand.

## Working rules

- Work only inside your worktree, on the branch the dispatch brief names. Never
  push to the base branch, never force-push, never open or merge a PR.
- Read the ticket and its latest comment first. Then the cited spec sections
  and the code you touch.
- Look for evidence. Test your assumptions with the tools you have.
- For a large task, write a short TODO list. Do one step at a time.
  Save finished work to files as you go.
- When the work is final, check the real result with the tools: run it,
  read the file. Do not trust your memory of what you wrote.
- Tests first. Every behavioural criterion gets a named test that fails before
  the code exists. A criterion phrased as a grep is verified once, at review.
- Tests verify behaviour through public interfaces. Parse or execute config to
  check it; never grep it. Test economy: the minimum set guarding the likeliest
  regressions; a test that cannot fail for a real bug is a cost.
- Small Conventional Commits. Ticket work ends each message `Refs #<n>`.
- Shell: bash 4+, `set -u`, shellcheck-clean. TypeScript: erasable-only syntax,
  strict; Node 24 type stripping runs the tests, there is no build step.
  `npx tsc --noEmit` is the fast check.
- Tests run offline. `make check` needs no network and no real GitHub;
  `fake-gh` and `fake-pi` stand in for the services. A networked test is a
  design smell, not a flake.
- Script exit codes are pinned contracts: `docs/SPEC.md` and each script header.
  Change one only in both places, with a DECISIONS.md entry.
- Heavy jobs (full suite, e2e, long builds) run only through
  `scripts/heavy.sh`. The batch gate runs the full suite once per train.
- Dependency rule: these modules are pure-node and testable without pi.
  `config.ts`, `state.ts`, `brief.ts`, `stopgate.ts`, `formatter.ts`, `gate.ts`,
  `merge.ts`, `issues.ts`, `policy.ts`, `approvals.ts`, `liveness.ts`,
  `polish.ts`, `score.ts`, `modelselect.ts`, `stages.ts`, `stageprep.ts`,
  `plan.ts`, `vars.ts`, `sessionpaths.ts`, `vars-cli.ts`, `deps-cli.ts`, `looprules.ts`.
  The prose and decisions modules join them: `extension/src/prose.ts`,
  `prose-cli.ts`, `prose-gate.ts`, `decision.ts`, `decision-cli.ts`.
  Only `tools.ts`, `roles.ts` and `index.ts` import pi types.

## The loop state

Labels are the state, in order: `dl/in-progress`, `dl/in-review`,
`dl/approved`, `dl/gated`, `dl/merged`; plus `dl/blocked`. Keep them truthful.
Area labels `dl/area/<x>` declare a ticket's file areas; the critical areas
(extension, smoke, skills) serialize in-flight implementers. An approved branch
on a stale base is rebased onto origin/main before the gate. The gate
auto-resolves only the codified conflict classes; a semantic conflict refuses
with exit 3 and names the branch.

## Operator surface

`scripts/multipi` is the one-command console: its subcommands `status`, `board`,
`interrupt`, `watch` and `doctor` exec the matching standalone script and pass
its rc through. Each script also runs on its own. `scripts/doctor.sh` diagnoses
an installation; `scripts/install.sh <repo>` installs the loop into a project.
The rc tables, the wake-inbox protocol and every documented seam live in the
spec; `docs/SPEC.md` §13 is the authoritative seam inventory. Every `MULTIPI_*`
variable is a seam; never introduce an undocumented one.

The watchdog `scripts/multipi-watch.sh --daemon` wakes wedged, silent or
zero-progress-stalled sessions and nudges overdue blocked tickets. Its
conditions, the artifact set they watch, the dedupe windows and the rc table are
pinned in the spec's liveness section. Read them there before changing any of
them.

## Dark factory

`.devloop.json` presets the mode with `"factory"` (`"collaborative"` or
`"dark"`, default collaborative; an explicit option always wins). The
`"scenarios"` block switches the scenario store on in any mode; `false` is the
only off-switch. `cleanup.stale_days` (default 14) is the idle window of the
stale-worktree cleanup bucket.

The seams a one-shot child lives by:

- `MULTIPI_CHILD_ROLE` names the child's role. A guarded role also loads a
  guard-only extension that refuses any tool call naming a scenario-store path.
- `MULTIPI_SCENARIO_FILE`, `MULTIPI_SCENARIO_ID` and `MULTIPI_SCENARIO_TARGET`
  tell a judge which scenario to judge, its id, and where the system under test
  answers.
- `MULTIPI_LIST_LAG_RETRY_MS` bounds the one GitHub list-lag retry of ticket
  lookup.
- `MULTIPI_GATE_SCRUB_POLICY_SHIMS` (default 1) rebuilds the gate's PATH
  without interpreted git or gh shims, so the gate verifies itself unjudged.

Stage prepare commands carry the `MULTIPI_STAGE_*` and `MULTIPI_VAR_*` seams.
The spec §3, §5 and §7 list every seam, its owner and its defaults.

## Guard limits

The guard reads the command line, not what runs; best effort by design.
A script the agent writes, a path assembled at run time, and a
recursive search of an ancestor directory are not caught.
The default store location sits outside every worktree, the cheap first defence.
The strong escalation is an OS user without read access to the store:
a documented escalation, not v1.

Policy shims never accept an interpreted script as the real binary. The
`MULTIPI_SHIM_REAL_GH` and `MULTIPI_SHIM_REAL_GIT` targets fail closed when
set but unusable. A killed heavy-slot holder never wedges the queue: a dead or
ownerless lock is swept at every acquisition.

Log hygiene: judge evidence and sealed ids stay in the stage's logs. Only the
`missing` text of unsatisfied scenarios travels back to a role.

## Fork trap

`dl_load_config` (scripts/lib/common.sh) pins and exports `GH_REPO` to the
configured origin. This is the fork trap: a bare `gh` call in any loop script
resolves against the fork's tracker, not the parent. A caller-exported
`GH_REPO` always wins. The extension pins `--repo` the same way.

## Stop conditions and the absorb-or-block filter

Read `LOOP-RULES.md` at the repo root before any stop or escalation — the process rules.
Every escalation cites a rule ID from that file, or wears the tag "ruleless — genuine
uncertainty". The ruleless tag is itself the trigger to ask.

A finding, review verdict or open debt stops the loop ONLY IF continuing would fundamentally
impact the system design or change the spec in a meaningful way (rule 1, absorb-or-block).
Test, in order:

1. BLOCKING — the remedy changes a pinned contract, breaks an invariant, or rewrites a
   subsystem. Stop, package the trail, ask the operator.
2. ABSORBABLE — the system copes for a next sprint through an existing abstraction: a config
   knob or seam, a `docs/DECISIONS.md` deviation with a named owner, an owning ticket, a
   documented limitation. Proceed; record the debt with owner and failure scenario.
3. NEITHER — proceed with the cheapest reversible step; record the uncertainty in the loop
   notes.

Every absorbed debt names an owner and a failure scenario. Debt without an owner is a
phantom blocker and is forbidden. The filter refines the standing reasons; it does not
remove them. Stop and ask only for these:

1. A required credential or key is missing or rejected.
2. A spec contradiction where both readings change pinned contracts.
3. Anything unsafe or irreversible: real money, real orders, production data,
   deleted history, or contacting real services.