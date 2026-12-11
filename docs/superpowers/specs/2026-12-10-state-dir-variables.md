# Spec — Variables in the notes and reports folders (2026-12-10)

**Status.** New. It extends `2026-12-09-config-variables.md` (the "variables spec") and
changes one of its non-goals.

**Trigger.** In the oneshot test repo, the analyst for model `inkling-2-mini-r3` planned
`MINEWORLD.PRD.md`. Its plan path, `<state>/notes/tickets-mineworld-prd-md.md`, already
held a plan from an earlier model's run. The analyst read that old plan and reported: *"the
plan reuses the same structure as the stale prior draft in the notes directory"*. Each model
must solve the spec from nothing, so this result is not valid.

The cause has three parts:

1. `notes_dir` and the reports folder are ONE folder for each project. All builds and
   products in the repository share them.
2. The plan file name holds only the spec name (`tickets-<spec>.md`), so a second plan for
   the same spec goes to the same file as the first.
3. The variables spec does not let these folders use variables. Its Non-goals list
   `notes_dir` with the other directory keys.

**Decision.** `notes_dir` and a new key `reports_dir` expand variables. Their value is fixed
for each orchestrator session. Also, a new plan never starts on top of an old plan file.

## Non-goals

- **No change to the gate keys.** `checks`, `gate_setup`, `scenarios.*`, `policy.*`,
  `heavy.*`, `merge.*`, `worktree_dir`, `logs_dir` and `gate_worktree` still take no
  variables.
- **No change to the state files.** `dispatch.json`, `stages.json`, `plan.json`,
  `orchestrator-state.json`, `wake-inbox/` and `archive/` stay at the root of the state
  folder.
- **No per-ticket value for these folders.** The folders use the session value (§2), never
  the value on a ticket's stamp.

## 1. Why the old non-goal does not apply here

The variables spec kept variables out of the directory keys because "one gate train holds
tickets of several scopes, and the safety keys must not depend on a value that a ticket
carries".

- Notes and reports are not safety keys. They hold plans, PR notes, the handoff file and
  child reports. They do not control checks, the policy or the role files.
- A ticket's stamp does not supply the value here. The value comes from the session (§2), and
  the gate train stays one train.

## 2. The keys

| key | type | default | expands variables |
|---|---|---|---|
| `notes_dir` | path | `<state_dir>/notes` | yes (new) |
| `reports_dir` | path (new key) | `<state_dir>/reports` | yes |

Both keys resolve as `notes_dir` does today (absolute, `~/`, or relative). A placeholder
uses the grammar of the variables spec §1 and §2.3. Only project variables apply. `{{spec}}`
is NOT available in these keys: one session plans and builds several specs, so its value is
not fixed for a session.

Example for oneshot:

```json
"notes_dir": "~/.multipi/oneshot/notes/{{sandbox}}",
"reports_dir": "~/.multipi/oneshot/reports/{{sandbox}}"
```

**Unresolved placeholder: fail closed.** If a variable in either key has no value, the
session does not start. The error names the key and the variable. The loop never uses an
empty segment or the literal text.

## 3. Resolve once for each session

1. **At session start**, the extension resolves `notes_dir` and `reports_dir` from the
   current project values. It writes the absolute paths and the values it used into
   `orchestrator-state.json`, in a new `paths` object:

   ```json
   "paths": { "notes": "/home/u/.multipi/oneshot/notes/inkling-2-mini-r3",
              "reports": "/home/u/.multipi/oneshot/reports/inkling-2-mini-r3",
              "vars": { "sandbox": "inkling-2-mini-r3" } }
   ```

2. **During the session**, every reader and writer uses these recorded paths. It does not
   resolve them again.
3. **A changed value during a session.** At each tick, the extension compares the current
   project values with the recorded values. If one is different, it stops the dispatch of
   new children. `devloop_status` and the watcher then report one line: "variable
   `<name>` changed during the session (was `<old>`, now `<new>`): end the session and start
   a new one". Children that already run finish into the recorded folders.
4. **A ticket from another scope.** The loop does not dispatch a child for a ticket when
   both of these are true:
   - its stamp gives a value for a variable that `notes_dir` or `reports_dir` names;
   - that value is not the session value.

   The result is an error that names the ticket, the variable and the two values. A ticket
   with no stamp is not refused.

## 4. One resolver

The TypeScript code and the shell scripts must never resolve these folders in two different
ways.

- **TypeScript** gets the paths from the session record (§3), through
  `ctx.paths.notesDir` and a new `ctx.paths.reportsDir`.
- **Shell** gets them from `scripts/paths.sh notes-dir` and a new `scripts/paths.sh
  reports-dir`, which do this:
  1. If `orchestrator-state.json` holds a `paths` object, print the recorded path.
  2. If not (no session), call the pure-node resolver:
     `node extension/src/vars-cli.ts paths`. This is a new small entry point over
     `vars.ts` and `config.ts`.
- `dl_notes_dir` in `scripts/lib/common.sh` calls the same logic as `paths.sh`. It does not
  read `notes_dir` itself.

### 4.1 Readers and writers that must change

Each of these writes the `<state>/reports` path in full today. All of them must use the
resolver:

- `extension/src/tools.ts`: the report file path (`reportFilePath`), and the "reports:" line of
  the plan-review dispatch.
- `extension/src/stopgate.ts`: the review-report ledger (`reports/review-<n>.md`).
- `scripts/multipi-watch.sh`: `report_scan` and the progress check (reports dir and files).
- `scripts/lib/liveness.sh`: every path into the reports folder.

## 5. A new plan never starts on an old plan file

> **REVERTED on 2026-12-11.** In a real run this rule moved a corrected plan into the
> archive three times in a row (see `docs/DECISIONS.md`, 2026-12-11). The loop never moves a
> plan file now. The separate `notes_dir` folder for each sandbox already prevents the leak.
> The text below is history.

This guard is separate from the variables. It applies to every project, with or without a
`vars` block.

1. **Round 1 of a plan (a new plan).** Before the analyst dispatch, if a file exists at the
   plan path, the tool moves it to `<state>/archive/<UTC time>/notes/<file name>`. The
   dispatch receipt names the archived path.
2. **Rounds 2 and later of the plan loop.** The plan file stays in place: the analyst must
   fix the previous plan (stages spec §4.3).
3. **The analyst brief** for round 1 states: "The plan file does not exist yet. Do not read
   other plan files in the notes folder; plan from the spec only."

## 6. Surfaces

- **`DEVLOOP_CONFIG_KEYS`**: add `reports_dir`.
- **Variables spec §3 table**: add `notes_dir` and `reports_dir` (session value, project
  variables only). Remove `notes_dir` from its Non-goals list.
- **`devloop_status`**: show the recorded `notes` and `reports` paths and the session values.
- **Doctor**:
  - Fail on a placeholder in `notes_dir` or `reports_dir` that names no known variable.
  - Fail on `{{spec}}` in either key.
  - Show the resolved paths.
- **`docs/SPEC.md`**: §6 (the `reports_dir` row; `notes_dir` expands variables), the state
  folder layout (reports can move), §13 (the new `paths.sh` sub-commands). Keep the
  freshness check green.
- **`docs/DECISIONS.md`**: one entry. It records why the non-goal changed (§1), and why the
  value is for each session and not for each ticket.

## 7. Acceptance criteria

All offline (`fake-pi`, `fake-gh`); `make check` green.

1. `notes_dir: "<dir>/notes/{{sandbox}}"` with `ACTIVE_MODEL` = `a`: plan files, PR notes
   and `HANDOFF.md` are written under `<dir>/notes/a/`.
2. `reports_dir: "<dir>/reports/{{sandbox}}"`: child reports are written under
   `<dir>/reports/a/`. The stop gate reads the review verdicts there, and the watcher sees
   the progress there.
3. `scripts/paths.sh notes-dir` and `reports-dir` print the same paths as the extension,
   with a session and without one.
4. If `ACTIVE_MODEL` changes from `a` to `b` during a session, no new child is dispatched,
   and status names the variable and both values. The files that are already written stay
   under `a`.
5. A ticket stamped `sandbox=b` in a session for `a` is refused, with an error that names
   the ticket, the variable and both values.
6. An unset variable in `notes_dir` or `reports_dir` stops the session start, with an
   error that names the key and the variable.
7. `{{spec}}` in `notes_dir` or `reports_dir` is a doctor failure and a session-start
   error.
8. (REVERTED on 2026-12-11, see §5.) A round-1 analyst dispatch moves an existing plan file into `archive/`. The new analyst
   starts without it.
9. A round-2 analyst dispatch keeps the plan file in place.
10. With no placeholder in `notes_dir` and no `reports_dir`, every existing test passes
    unchanged, except the tests of §5 (which apply to every project).

## 8. First consumer (context, not part of this change)

The oneshot `.devloop.json` adds the two keys of §2. Its `scripts/fresh-run.sh` then
archives `reports/*` only for the session that starts; the notes of other models stay in
their own folders.
