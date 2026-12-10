# Spec — Variables in the dev loop config (2026-12-09)

**Status.** New. Work on it after the stages spec
(`2026-12-09-project-roles-and-stages.md`): it adds nothing to M1, and it applies to keys
that M2 and M3 of that spec introduce.

**Trigger.** One repository can hold several builds or products, each in its own folder.
The oneshot test repo is the first case: the same spec (`2048.PRD.md`) is built in
`models/<slug>/` for the model named in the file `ACTIVE_MODEL`, and each product has its own
files (`models/<slug>/docs/design/2048.md`). But a config path such as
`plan.design_direction` is ONE fixed path for the whole repository. The operator's question:
*"how can we override to have a separate plan direction file (or any separate files for that
matter) … by default it's for the repo, but can be overridden per build/product?"*

**Decision.** Variables in config path values. Not config files in sub-folders (see
Non-goals for the reason).

## Non-goals

- **No cascading config.** No `.devloop.json` in sub-folders and no merge of several config
  files. That design needs merge rules, a rule for which keys a sub-folder may override, and
  a trust rule (a sub-folder must not weaken the gate or the permission policy). A project
  that needs different *behaviour* per product (other checks, other stages) can already
  branch inside its own check and `prepare` commands, using the variables below.
- **No command execution.** A variable is a fixed text or the first line of a file. It is
  never the output of a shell command.
- **No variables in gate keys.** `checks`, `gate_setup`, `scenarios.*`, `policy.*`,
  `heavy.*`, `merge.*` and the directory keys (`worktree_dir`, `logs_dir`,
  `gate_worktree`) take no variables. (`notes_dir` left this list on 2026-12-10: see
  `2026-12-10-state-dir-variables.md`.) One gate train holds tickets of several scopes, and
  the safety keys must not depend on a value that a ticket carries.

## 1. Syntax

A placeholder is `{{name}}`, with `name` matching `[a-z][a-z0-9_]*`. Double braces are used
because a single-brace form collides with globs (`*.{html,css}`) and `${name}` collides with
the shell in `prepare`.

A placeholder is expanded only in the keys of §3. In every other key the text is literal.

## 2. Where values come from

### 2.1 Project variables: the `vars` block

New config key `vars` (object, default `{}`), read from the MAIN repo root.

| key | type | notes |
|---|---|---|
| `vars.<name>` | string | a fixed value |
| `vars.<name>` | `{ "file": "<repo path>" }` | the first line of that file, trimmed; the path is relative to the MAIN repo root and must stay inside it |

```json
"vars": {
  "sandbox": { "file": "ACTIVE_MODEL" },
  "tier": "small"
}
```

### 2.2 Built-in variable: `spec`

`{{spec}}` is the name of the spec file given to the analyst dispatch: the file's base name
up to its first dot, in lower case (`2048.PRD.md` → `2048`, `docs/SPEC.md` → `spec`). It
exists only for work that comes from a `spec` dispatch. For a `focus` dispatch it takes the
value stamped on the tickets the focus refers to, or is unset.

A project variable named `spec` is a config error (the built-in name is reserved).

### 2.3 Value grammar (fail closed)

Every value, project or built-in, must match `[A-Za-z0-9][A-Za-z0-9._-]*` and must not be
`.` or `..`. So a value is one path segment: it cannot hold `/`, a space or a shell
character. A value that does not match is **unset**, with a console warning that names the
variable and not the value.

## 3. Keys that expand variables

| key | expansion |
|---|---|
| `plan.design_direction` | in the path |
| `stages[].paths` | in each glob |
| `stages[].trusted_paths` | in each glob |
| `notes_dir` | in the path; the SESSION value, project variables only, no `{{spec}}` (spec `2026-12-10-state-dir-variables.md`) |
| `reports_dir` | in the path; the SESSION value, project variables only, no `{{spec}}` (spec `2026-12-10-state-dir-variables.md`) |
| `stages[].prepare` | NOT in the command text. Each variable is exported to the command as `MULTIPI_VAR_<NAME>` (upper case), next to the `MULTIPI_STAGE_*` seams. The command reads `"$MULTIPI_VAR_SANDBOX"` itself |

The list is closed. A later spec that adds a path key decides whether it joins this table.

**Unresolved placeholder.** When a key holds a placeholder whose variable is unset or
unknown, that key is treated as *misconfigured*, never as an empty string and never as the
literal text:

- `plan.design_direction`: the plan lint fails with "cannot resolve `{{name}}`".
- `stages[].paths` / `trusted_paths`: the stage dispatch is an error result that names the
  stage and the variable; a required stage stays unsatisfied (the gate refuses, as for any
  pending stage).
- `prepare`: an unset variable is simply not exported.

## 4. Resolve once, stamp on the ticket

Values can change during a run (`ACTIVE_MODEL` is edited when the operator starts the next
model). Open tickets must keep the values they were planned with.

1. **Resolve at plan time.** On an analyst dispatch the tool resolves every variable and
   puts the values in the analyst brief.
2. **The stamp.** Every ticket of the plan carries one line in its body, written verbatim
   from the brief:

   ```
   <!-- multipi:vars sandbox=inkling-2-mini-r2 spec=2048 -->
   ```

   Names in alphabetical order, `name=value`, single spaces. The plan lint
   (stages spec §4.2) fails a plan in which a ticket lacks the exact line. With no variable
   defined and no `spec`, there is no stamp and no lint rule.
3. **Read at use time.** Every later step for a ticket (implementer brief, stage
   applicability, `trusted_paths`, the `MULTIPI_VAR_*` exports, the design-direction path in
   briefs) takes its values from the ticket's stamp. The stamp is parsed with the value
   grammar of §2.3; a value that fails it is unset.
4. **No stamp.** A ticket without a stamp (raised by a human, or older than this feature)
   uses the current values of the project variables; `{{spec}}` is unset for it.
5. **The fingerprint** of a review stage (stages spec §3.1) includes the resolved values
   the stage used, so a changed stamp makes the stage run again.

A stamp is information, not authority: it selects among paths inside the repository. It
cannot change the checks, the policy or the role files, because no key that controls those
expands variables (Non-goals).

## 5. Surfaces

- **`DEVLOOP_CONFIG_KEYS`**: `vars`, `vars.<name>`, `vars.<name>.file`.
- **Pure-node module** `extension/src/vars.ts` (no pi imports): `resolveVars(cfg, {spec})`,
  `expand(text, values)`, `formatStamp(values)`, `parseStamp(issueBody)`.
- **`devloop_status`**: one line with the current values of the project variables.
- **Doctor**: lists the variables and their current values; fails on a `vars.<name>.file`
  that is missing or outside the repo, on a reserved or invalid name, and on a placeholder
  in a §3 key that names no known variable; warns on a placeholder in a key that does not
  expand variables (it is literal there).
- **Skill**: one sentence in §1.1: "copy the `multipi:vars` line from the brief into every
  ticket body, unchanged".
- **`docs/SPEC.md`**: §6 (the `vars` rows and a "Variables" paragraph), §7 (the brief
  carries the values), §13 (`MULTIPI_VAR_<NAME>`). Freshness check green. One
  `docs/DECISIONS.md` entry (variables chosen over cascading config, with the reason).

## 6. Acceptance criteria

All offline (`fake-pi`, `fake-gh`); `make check` green.

1. `expand` fills `{{name}}`; a single-brace glob `*.{html,css}` and a `${name}` are
   unchanged.
2. `vars.<name>` as a string and as `{file}` both resolve; the file form takes the first
   line, trimmed.
3. A `file` outside the repo root, a missing file, and a value with `/`, `..` or a space:
   the variable is unset, with a warning that does not print the value.
4. `{{spec}}` is `2048` for a dispatch with `spec: "2048.PRD.md"`.
5. `plan.design_direction: "models/{{sandbox}}/docs/design/{{spec}}.md"` reaches the analyst
   brief and the implementer brief as the resolved path.
6. An unset variable in `plan.design_direction`: the plan lint fails and names the variable.
7. The analyst brief holds the exact stamp line; a plan with one ticket that lacks it fails
   the lint.
8. After the stamp is on a ticket, a change of the `file` behind a variable does not change
   the paths used for that ticket.
9. A ticket with no stamp uses the current project values; a key that needs `{{spec}}` is
   then misconfigured for it (criterion 6 / §3 behaviour).
10. A stage's `paths` glob with `{{sandbox}}` matches only files of the stamped sandbox.
11. `prepare` receives `MULTIPI_VAR_SANDBOX` and `MULTIPI_VAR_SPEC`; the command text
    itself is not rewritten.
12. A changed stamp value changes the stage fingerprint.
13. With no `vars` block and no placeholder, every existing test passes unchanged.

## 7. Open question

**Lower case for `{{spec}}`.** Lower case fits file names (`2048.PRD.md` →
`docs/design/2048.md`, `ASTEROIDS.PRD.md` → `asteroids`). If a project needs the original
case, add `{{spec_raw}}` later; do not add it now.

## 8. First consumer (context, not part of this change)

```json
"vars": { "sandbox": { "file": "ACTIVE_MODEL" } },
"plan": { "design_direction": "models/{{sandbox}}/docs/design/{{spec}}.md" },
"stages": [
  { "name": "design", "role": "design-reviewer", "at": "review",
    "paths": ["models/{{sandbox}}/**/*.html", "models/{{sandbox}}/**/*.css"],
    "trusted_paths": ["scripts/capture-screens.mjs"],
    "prepare": "node \"$MULTIPI_STAGE_TRUSTED/scripts/capture-screens.mjs\" --sandbox \"models/$MULTIPI_VAR_SANDBOX\" --out \"$MULTIPI_STAGE_OUT\"" }
]
```
