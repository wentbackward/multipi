# Spec — Plain language for the text the loop writes (2026-12-13)

**Status.** New. It adds a prose lint, a style block for every role, report budgets, rules for
the decisions journal (§7) and a
`prose` config block. It changes the plan lint (`docs/SPEC.md` §8), the gate checks (§14),
the role prompts (§8) and `devloop_status` (§3).

**Trigger.** Over time the text in the repository gets longer and harder to read. Models
copy the style of the text they read, so long text makes the next text longer. Measured on
2026-12-13 (code spans and fences removed; a sentence ends at `.`, `!`, `?`, a blank line or
a list item):

| File | Words per sentence (average) | Sentences over 25 words |
|---|---|---|
| `docs/DECISIONS.md` | 40.3 | 68% |
| `AGENTS.md` | 34.8 | 51% |
| `docs/SPEC.md` | 25.3 | 36% |
| `.pi/agents/implementer.md` | 15.2 | 14% |
| `docs/superpowers/specs/2026-12-12-spec-ledger.md` | 14.0 | 8% |

The last child reports were 510 words (implementer #188) and 865 words (review #188). Every
session reads `AGENTS.md` (3978 words) first.

**Decision.** Use "STE-lite": the measurable rules of ASD-STE100 Simplified Technical
English. Every role is told the rules. A deterministic lint checks them on NEW text only.
Reports get a word budget. `AGENTS.md` is rewritten one time.

## Non-goals

- **No dictionary check.** STE has a dictionary of about 900 approved words. Technical names
  are allowed in any case, so a word check gives too many false alarms. The lint does not
  check words against a dictionary.
- **No rewrite of old text by the lint.** The lint checks added and changed lines only. Old
  text passes until a ticket changes it.
- **No rewrite of old entries in `docs/DECISIONS.md`.** They are history. §7 changes how new
  entries are written and how the file is compacted.
- **No folder of decision files.** One file per decision was considered (§7 "Why one file").
- **No model in the lint.** The lint is pure code. No model judges style.

## 1. The rules (STE-lite)

1. A sentence has at most `prose.max_sentence_words` words (default 25).
2. A paragraph has at most `prose.max_paragraph_sentences` sentences (default 6).
3. One idea per sentence. Use the active voice. (Told to the roles; not checked.)
4. Explain a rare word or a new term the first time. (Told; not checked.)
5. Words in `prose.banned` are not allowed (default list below). The match is a whole word or
   phrase, case ignored.

Default `prose.banned`: `basically`, `essentially`, `actually`, `very`, `really`,
`in order to`, `it is important to note`, `it should be noted`, `note that`, `utilize`,
`leverage`, `robust`, `seamless`, `comprehensive`, `holistic`, `going forward`.

**What the lint counts.** Text in code fences, inline code, URLs, headings and table
separator rows is removed first. Inline code counts as one word. A list item is its own
paragraph. A table cell is its own paragraph.

## 2. Configuration

| key | type | default | notes |
|---|---|---|---|
| `prose` | object \| `false` | on, with the defaults | `false` turns every part of this spec off |
| `prose.max_sentence_words` | number | `25` | rule 1 |
| `prose.max_paragraph_sentences` | number | `6` | rule 2 |
| `prose.banned` | string[] | the list in §1 | rule 5; replaces the default list |
| `prose.paths` | glob[] | `["*.md", "docs/**/*.md"]` | the files the gate check reads; expands variables |
| `prose.report_words` | object | `{"implementer": 400, "code-reviewer": 600, "verifier": 600, "analyst": 800}` | per-role report budgets (§5); a role not named has no budget |

An invalid value falls back to its default with a console warning, as for the other keys.

## 3. The lint (`prose.ts`, pure-node)

- One function: `lintProse(text, rules) → findings[]`. Each finding has the line, the rule
  and a short quote (at most 60 characters).
- One CLI: `scripts/prose-lint.sh [--diff <base>] <file>...`. With `--diff` it checks only
  the lines the working tree adds or changes against `<base>`; a sentence counts as changed
  when any of its lines changed. Exit: 0 clean · 1 findings (printed one per line,
  `<file>:<line>: <rule>: <quote>`) · 2 usage or config.
- Unit tests pin every rule and every removal in §1 on fixtures.

## 4. Where the lint runs

1. **Plan lint** (`plan.ts`): every ticket block of the plan. A finding is a plan-lint error
   that names the ticket. So the tickets the loop raises are plain.
2. **Gate** (a built-in check `prose` when `prose` is on): `prose-lint.sh --diff <base>` on
   the stacked train, for the files in `prose.paths` that the train changes. A finding is a
   red check that names the file and the line. It is not heavy.
3. **Not in commits or PR bodies.** The PR body comes from the notes file, and the notes file
   is checked by the gate only when it is in `prose.paths` (it is not, by default).
4. **Dispatch** (`devloop_dispatch` of an implementer): the ticket body. The plan lint sees
   only the tickets of a plan. Tickets from the user's steer, from verifier anomalies and
   from a person do not pass through it, but every ticket passes through dispatch. A finding
   is a WARNING in the dispatch result (the count and the first 5 findings). The dispatch is
   NOT refused: the tickets opened before the lint existed must still run.
5. **Doctor** (`doctor.sh`): one information line, `info prose: …`. It names each file in
   `prose.paths` with its share of sentences over the limit, and the count of open tickets
   with findings. It is not a PROBLEM and it does not change the ready count: long text does
   not stop the loop. It shows the trend, so the operator can raise a one-time cleanup
   ticket for a file that stays bad.

**Evidence (2026-12-13).** The operator asked an agent to explain ticket #199 in plain
language. The plain version was much clearer than the ticket.

## 5. The style block and report budgets

- **One style block** in `templates/style.md`. It states the rules of §1 in at most 12 lines,
  and it is written in STE. Every role brief includes it (the brief builder adds it; the
  role files do not copy it). The block names the role's report budget, when the role has
  one.
- **Report budgets.** The tool counts the words of a child report, without code fences.
  Over budget:
  - `devloop_status` and the late-report ledger show only the contract lines (`STATUS:`,
    `VERDICT:`, `VERIFICATION:`), the section headings, and the report path, with the note
    `report over budget: <n>/<budget> words`.
  - The full report stays in its file. Nothing is lost; only the orchestrator's context is
    protected.
  - No re-dispatch for a long report: a re-run costs a whole child run.
- The board and `devloop_status` count over-budget reports per role, so a drift shows.

## 6. The `AGENTS.md` rewrite

One ticket rewrites `AGENTS.md` in STE-lite, with these rules:

- It keeps every rule a session needs to work in this repository.
- Detail that `docs/SPEC.md` already holds becomes a one-line pointer to the SPEC section.
  The seams list is the main example: SPEC §13 holds it.
- Target: under 1200 words. The prose lint passes on the whole file, not only the diff.
- The template `templates/AGENTS.md` gets the same treatment.
- `tests/unit/spec-freshness.test.ts` stays green. It checks that `AGENTS.md` names
  `docs/SPEC.md`, so the rewrite keeps that pointer.

## 7. The decisions journal

**Findings (2026-12-13).**

- `docs/DECISIONS.md` has 222 entries, one line each. The first 30 entries average 71 words.
  The last 30 average 355 words. The longest has 829 words.
- No damaging rewrite of a DECISIONS file reached main in any repository the loop runs.
- In the `oneshot` orchestrator sessions, the edit tool failed 3 times on `docs/DECISIONS.md`
  ("Could not find the exact text"). Each failure was a change to an OLD entry, or work on a
  merge conflict (`<<<<<<< HEAD`). No append failed. One session rewrote the whole file
  after a failed edit.
- In 94 other calls, the model changed the file with `sed` or `python`, not with the edit
  tool.
- Child sessions run with `--no-session`, so their tool calls are not on record.

**Conclusion.** The failing action is "change old text", not the file layout. Remove that
action, and keep one file.

### 7.1 Rules

1. **Append only, through a script.** `scripts/decision.sh add --ticket <n> "<text>"`
   appends one entry at the end of the file: `- YYYY-MM-DD — #<n> <text>`. The date is
   today (seam `MULTIPI_DECISION_NOW` for tests, documented in §13). The script refuses an
   entry over `prose.decision_words` words (default 150) or with a prose-lint finding, and
   prints the findings. Exit: 0 appended · 1 refused (findings printed) · 2 usage or config.
2. **Never change an old entry.** To change a decision, append a new entry that starts with
   `Supersedes <date> #<n>:`. The role prompts say this, and say: never use the edit or write
   tool on `docs/DECISIONS.md`.
3. **The gate checks it.** A built-in check `decisions` passes when the train's change to
   `docs/DECISIONS.md` only adds lines at the end, or is a verified compaction (7.2). Else it
   is red and names the first changed old line.
4. **Compaction through a verified script.** See 7.2. Only a compaction ticket changes old
   lines.

The rebase rule `decisions-chronological-union` stays. With append-only entries it is the
only conflict class.

### 7.2 Compaction

- **Port** `docs-archive.sh journal` from the Claude dev-loop
  (`claude-dev-loop/scripts/docs-archive.sh`), adapted to one-line entries (`- YYYY-MM-DD`)
  in place of `##` headings. A dry run by default; `--apply` writes. It moves the oldest
  entries, verbatim, to `docs/archive/DECISIONS-<first date>--<last date>.md`. It keeps the
  preamble and the `## Standing decisions` section. It verifies, byte for byte, that the
  live file plus the archive equals the original before it writes anything.
- **Standing decisions.** A section `## Standing decisions` near the top of the file: one
  line per decision still in force, in STE-lite, each naming the date and ticket of its
  entry. The compaction ticket writes it. Only the reasons that `docs/SPEC.md` does not
  state go here; SPEC holds the "what".
- **Trigger.** `doctor.sh` and `devloop_status` report `decisions: compact` when the
  entries after the Standing decisions section are more than `prose.decision_entries`
  (default 60). The skill tells the orchestrator to raise one compaction ticket then. The
  first compaction of this repository is one of the tickets below.
- The gate's `decisions` check accepts a compaction when the archive files the train adds,
  put back in order, plus the new live entries equal the old file's entries.

### 7.3 Why one file

One file per decision was considered. It removes merge conflicts, and a model only ever
creates files. It was not chosen:

- The findings show that appends do not fail. The union rule already handles their
  conflicts.
- It needs more new code: a folder, an index generator, a migration of 222 entries, and new
  gate and rebase rules.
- The Claude dev-loop keeps one file. The two loops stay the same.
- A small model reads one file more reliably than it finds and opens many.

Change to one file per decision if edit failures or conflicts continue after these rules.
Then only `decision.sh` changes; the role prompts do not.

### 7.4 Configuration

| key | type | default | notes |
|---|---|---|---|
| `prose.decision_words` | number | `150` | the longest entry `decision.sh` accepts |
| `prose.decision_entries` | number | `60` | entries after Standing decisions before `decisions: compact` |

## 8. Contract changes (update `docs/SPEC.md` and `docs/DECISIONS.md` in the same change)

- Config block `prose` (§6 table), with `decision_words` and `decision_entries`.
- Scripts `scripts/prose-lint.sh`, `scripts/decision.sh` and `scripts/docs-archive.sh`, and
  their exit tables (§12). `install.sh` ships them.
- Seam `MULTIPI_DECISION_NOW` (§13).
- Gate checks `prose` and `decisions` (§14). Plan-lint rule (§8).
- `devloop_status` report display and the `decisions: compact` line (§3).
- The dispatch result's prose warning (§3) and the doctor `info prose` line.

## 9. Suggested tickets (for the analyst)

1. `prose.ts`, `scripts/prose-lint.sh`, the `prose` config block. (No dependency.)
2. Plan-lint rule. Depends on 1.
3. Gate check `prose` (diff mode). Depends on 1.
4. `templates/style.md` and the brief builder includes it. (No dependency.)
5. Report budgets in `devloop_status`, the late-report ledger and the board. Depends on 1.
6. Rewrite `AGENTS.md` and `templates/AGENTS.md`. Depends on 1 (it uses the lint).
7. `scripts/decision.sh`, the role-prompt rule, and the gate check `decisions` (append
   part). Depends on 1.
8. Port `docs-archive.sh journal`, the `decisions: compact` trigger, and the compaction part
   of the `decisions` check. Depends on 7.
9. First compaction of this repository's `docs/DECISIONS.md`. Depends on 8.
10. The dispatch prose warning. Depends on 1.
11. The doctor `info prose` line. Depends on 1.
