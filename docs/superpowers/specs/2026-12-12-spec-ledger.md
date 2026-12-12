# Spec — The spec ledger, slicing as you go, and merged dependencies (2026-12-12)

**Status.** New. It changes the plan loop (`docs/SPEC.md` §8 "The plan loop"), the
orchestrator's restart (skill §0), the gate's rebase rules (§14), the dependency rule
(`docs/SPEC.md` "Ticket dependencies", ticket #182) and the config schema (§6).

**Trigger.** multipi was ported from the Claude dev-loop
(`claude-dev-loop/skills/dev-loop/SKILL.md` §1a). That design kept intent and state apart:
the PRD says what is wanted, a planned list in git says what is not built yet, and each
merge moves its entry to "built" in the same branch. The port lost this. Today:

1. Nothing in git says which requirement is done. Progress lives in GitHub labels, in
   `<state>/dispatch.json` and in the plan file, which is in `<state>/notes` (not in git).
   No merge updates the plan file.
2. On restart, the loop rebuilds only the work in flight. When no ticket is open, the
   analyst reads the spec again and must guess from the code what is built.
3. The analyst plans the WHOLE spec at the start. The original design sliced the next part
   of the gap only when the ready tickets ran low.
4. In the oneshot test repo the PRD must not change (an edited PRD makes the results of
   different models incomparable). So "mark the spec done" cannot happen in the PRD.
5. `devloop_dispatch` starts an implementer even when a ticket it depends on is open. Only
   the stop gate and `devloop_status` look at dependencies, and they count a CLOSED ticket
   as done, also one closed by hand without a merge.

**Decision.** One ledger file in git lists every requirement of the PRD with its state. Each
merge updates its own row in the same squash commit, so the file is always true on main. The
loop reads the ledger first on restart, and slices the gap into tickets a part at a time. A
dependency is done only when its ticket is MERGED.

## Non-goals

- **The PRD never changes.** The loop never edits a `docs.prd` file. Enhancements go into
  the ledger, not the PRD.
- **No prose "Features" docs.** The original design kept current-state docs per aspect. In
  this repository `docs/SPEC.md` already has that role, with its own freshness check. The
  ledger is a list of requirements and states, not a description of behaviour.
- **Holds and overrule stay.** Declared holds (#164, #184) and `devloop_overrule` (#185) are
  not changed here. Review whether the loop still needs them after this spec has shipped.
- **No new polish setting.** `review.max_followup_depth` exists. Oneshot sets it to `0` in
  its own `.devloop.json`.

## 1. Configuration

| key | type | default | notes |
|---|---|---|---|
| `docs.prd` | path \| path[] | unset | the PRD or spec files: the intent. Read-only to the loop. Expands variables. |
| `docs.ledger` | path | `docs/PROGRESS.md` when `docs.prd` is set | the ledger file. Expands variables (oneshot: `models/{{sandbox}}/docs/PROGRESS.md`). |

- `docs.ledger` joins the closed list of keys that expand variables (`docs/SPEC.md` §6
  "Variables"). Its value comes from the ticket's `multipi:vars` stamp, as for
  `plan.design_direction`. An unresolved placeholder is misconfigured: the plan lint and the
  gate's ledger check fail and name the variable.
- **Off by default.** With no `docs.prd`, nothing in this spec runs except §6 (merged
  dependencies), which is always on.

## 2. The ledger file

One file per product. Markdown, one line per requirement, so a change is one line and git
merges parallel changes line by line.

```markdown
# Progress — MINEWORLD.PRD.md
<!-- multipi:ledger prd=MINEWORLD.PRD.md -->

## World generation
- [x] Terrain is generated from a seed — #12
- [ ] Caves appear below layer 10 — #13
- [ ] Ores are placed by depth

## Inventory
- [ ] Items stack to 64 — #14
- [ ] (new) Sort the inventory by type

## Out of scope
- Multiplayer — PRD §9 "Future"
```

- **Sections** are the `##`/`###` headings of the PRD, in PRD order, with the same text. Every
  PRD heading is in the ledger, or in `## Out of scope` with a reason.
- **Row states** (the only three):
  - `- [ ] <requirement>` — the gap: wanted, not ticketed yet.
  - `- [ ] <requirement> — #<n>` — ticketed, not merged.
  - `- [x] <requirement> — #<n>` — merged.
- **Enhancements** are rows that start with `(new)`. They come from the user's steer, the
  verifier's anomalies and the reviewer's out-of-scope findings. They are the gap like any
  other row.
- A section is done when all its rows are `[x]`. `devloop_status` and the board show it as
  done; nothing else marks it.
- The parser is one function in `ledger.ts` (pure-node) and one in `scripts/lib/common.sh`
  for the gate check. They must agree (a unit test pins them on the same fixtures, as for
  `depsFromBody` / `dl_deps_from_text`).

## 3. Who writes the ledger

The merge step (`merge-train.sh`) verifies that the merged tree equals the gated tree. So the
merge step can never edit the ledger. Every ledger change rides a branch through the gate.

- **Seed and new tickets: `scripts/ledger.sh`.** A deterministic script, no model time.
  - `ledger.sh seed <plan-file>` — on the first slice: writes the whole ledger from the
    analyst's plan (§4) on a branch `dl/ledger-<slug>-<round>` from the base, with its PR
    notes file. The orchestrator puts this branch FIRST in the next gate train.
  - `ledger.sh tickets <plan-file>` — on each later slice: adds ` — #<n>` to the rows the
    new tickets cover, on the same kind of branch.
  - `ledger.sh add "<text>" --under "<section>"` — queues an enhancement row in
    `<state>/ledger-pending.json`. The next `seed`/`tickets` branch writes it.
  - Exit codes (pinned in the script header and `docs/SPEC.md` §12): 0 branch written,
    1 nothing to write, 2 usage or config, 3 the ledger on the base does not parse (named
    line).
- **Tick: the implementer.** The implementer brief tells the child to tick its own row
  (`[ ]` → `[x]`) in its last commit: `scripts/ledger.sh tick <n>`. It changes nothing else
  in the ledger. A ticket with no row (a bug ticket, a ticket from before this spec) has
  nothing to tick.
- **Nobody else.** The reviewer, the verifier and the scenario writer never change the
  ledger. The orchestrator changes it only through `ledger.sh`.

## 4. Slicing as you go

The analyst no longer turns the whole PRD into tickets.

- **First slice** (no ledger on the base): the analyst writes the plan file as today, plus a
  `## Ledger` section: every PRD heading with its requirement rows (the full gap). The
  `## Tickets` of the plan cover only the FIRST slice: at most `2 × heavy.slots` tickets,
  the ones with no unmet dependency first.
- **Next slice**: when the open tickets ready to start are fewer than the free implementer
  slots, and the ledger has gap rows (no ticket), the stop gate drives
  `devloop_dispatch {role: "analyst", spec}`. The analyst brief names the ledger; the plan
  takes the next gap rows, at most `2 × heavy.slots` tickets. The plan has no
  `## Ledger` section.
- **The plan lint changes** (`plan.ts`):
  - The `## Coverage` rule moves to the ledger. On the first slice the lint checks that
    `## Ledger` names every PRD heading (as `## Coverage` does today). On every slice it
    checks that each ticket names the ledger rows it covers (`Ledger:` line, row text
    verbatim) and that each named row is a gap row.
  - A ticket's `Depends on` may name an earlier ticket of the plan OR an open ticket `#n`.
- The plan review stages (ticket review, plan review) review the slice. The plan review also
  checks that the slice is a sensible next step of the ledger.
- `focus` dispatches are unchanged. A focus plan may add `(new)` rows through `ledger.sh add`.

## 5. Gate and rebase

- **Ledger check** (a built-in gate step when `docs.prd` is set; in the train log as
  `ledger`): on the stacked train, (a) the ledger parses; (b) every ticket of the train with
  a row has it ticked; (c) no row that is `[x]` on the base is `[ ]` in the train; (d) no row
  is ticked whose ticket is neither in the train nor merged. A failure names the row and the
  branch. It is a red check like any other.
- **Rebase rule** `ledger-row-union` (next to `decisions-chronological-union` and
  `smoke-additive-both` in `gate-train.sh`): when both sides change the ledger, the result
  has every row of both sides; a row that one side ticked is ticked; a row that one side
  gave a ticket number keeps it. Anything else (a row text changed on both sides) is a
  semantic conflict: exit 3 with the named branch. Logged
  `auto-resolved: ledger-row-union on <file>`.

## 6. Dependencies: done means merged

- **Merged** = the issue is closed AND carries `dl/merged`.
- `devloop_merge` sets `dl/merged` and closes each issue it merged (today the tool tells the
  orchestrator to do it by hand). A failure to label is reported in the result and does
  not undo the merge; the next `devloop_status` retries it.
- **One rule, four places:** `devloop_dispatch` (new), the stop gate, `devloop_status` and
  the watcher's "now resumable" check (`multipi-watch.sh`) all count a dependency as done
  only when it is merged. A ticket closed by hand without `dl/merged` keeps its dependents
  held; the operator adds the label if the work is really done.
- **`devloop_dispatch` refuses** an implementer for a ticket with an unmerged dependency:
  error result `deps-unmerged`, naming each dependency and its state (`open`,
  `closed, not merged`). The refusal is local-first where it can be (the dispatch state
  knows merged trains), then the tracker. When the tracker cannot answer, the dispatch is
  refused (fail-closed), with the reason.
- The two sources of dependencies (body line and "blocked by" edges, #182) are unchanged.

## 7. Restart

Skill §0 gains a first step: when `docs.prd` is set, read the ledger on the base. It says
what is built, what is ticketed and what is the gap. The labels, `dispatch.json` and
`HANDOFF.md` then describe only the work in flight. Phase 0 (self-seeding) runs when the
ledger does not exist on the base; a next slice runs per §4.

`devloop_status` shows a `## Ledger` section: per PRD section `done` or `n/m merged`, the
count of gap rows, and the ledger path.

## 8. Contract changes (update `docs/SPEC.md` and `docs/DECISIONS.md` in the same change)

- Config keys `docs.prd`, `docs.ledger` (§6 table, the expanding-keys list).
- Script `scripts/ledger.sh` and its exit table (§12).
- Dispatch refusal `deps-unmerged` (§3 tool table).
- Gate check `ledger` and rebase rule `ledger-row-union` (§14).
- The dependency rule: done = merged (the "Ticket dependencies" section).
- The plan file format (`## Ledger`, `Ledger:` lines) and the plan lint (§8).
- `install.sh` ships `ledger.sh`; `doctor.sh` checks that the ledger parses and that each
  `docs.prd` file exists.

## 9. Suggested tickets (for the analyst)

1. Merged dependencies: `devloop_merge` labels and closes; one "merged" rule in the four
   places; the `deps-unmerged` refusal. (No dependency — can start first.)
2. Ledger format and parser (`ledger.ts` + the shell parser, pinned on the same fixtures);
   config keys `docs.prd` / `docs.ledger` with variables.
3. `scripts/ledger.sh` (`seed`, `tickets`, `tick`, `add`). Depends on 2.
4. Gate ledger check and the `ledger-row-union` rebase rule. Depends on 2.
5. Plan loop: `## Ledger` on the first slice, `Ledger:` lines, the slice cap, the next-slice
   drive in the stop gate. Depends on 2 and 3.
6. Implementer brief tick step; restart step in the skill; `devloop_status` ledger section;
   the board. Depends on 3 and 5.
7. Seed this repository's own ledger from `docs/SPEC.md`, and set
   `docs.ledger` in the oneshot repo's `.devloop.json`. Depends on 1–6.
