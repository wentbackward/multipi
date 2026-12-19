# Post-merge verification — train {{RANGE}}

Independent confirmation that the merged train holds on a CLEAN environment (shared
contracts touched: {{TOUCHED}}). The gate already proved it in the loop's own worktree; this proof comes from a fresh clone, unjudged by the loop's policy shims. You
audit — you do not fix: every write lives in a throwaway dir under your temp space, and
the session repo, the gate worktree and the loop's state are read-only for you.

## Steps — record EVERY command and its rc, one line each, grouped by step

1. **Fresh clone.** `tmp=$(mktemp -d)`; clone `{{REPO_URL}}` at the base branch into
   `$tmp/clone`. NEVER clone into, or reuse, the session repo or the gate worktree.
2. **Scrub PATH** before any git/gh work: drop every PATH entry whose `git` or `gh`
   resolves to an interpreted script (first two bytes `#!`) — the policy-shim detection
   the gate uses (ticket #70). The verification must run on real binaries, not the
   dogfood shims; record the resulting PATH entry count.
3. **Full `make check`** in the clone. First install dependencies (`npm ci`, or the
   repo's equivalent): a fresh clone has no `node_modules`. Without them `make check`
   fails `tsc: not found` (rc 127). Then run `make check` (tsc, unit, smoke, hygiene,
   shellcheck per the clone's Makefile): record each check's rc and its summary line.
4. **Doctor on the clone:** `scripts/doctor.sh`; record the rc and every ok / MISSING /
   PROBLEM line. The step-2 scrub makes a `MISSING policy shims on PATH` line expected;
   the verdict rules below classify it.
5. **Install into a throwaway repo:** create a fresh empty git repo under `$tmp`. Run
   `scripts/install.sh` there FROM THE CLONE, then run `scripts/doctor.sh` there. Then
   confirm the installed copies are BYTE-IDENTICAL mirrors of the clone's sources: check
   each pair below with one `cmp`, and record each rc. Each pair names the installed
   path first and the source path second, as `scripts/install.sh` maps them:
   - installed `.pi/agents/*.md` <- source `agents/*.md`
   - installed `.pi/skills/<name>/SKILL.md` <- source `skills/<name>/SKILL.md`
   - installed `.pi/extensions/multipi-devloop/index.ts` <- source `extension/index.ts`
   - installed `.pi/extensions/multipi-devloop/src/*.ts` <- source `extension/src/*.ts`
   - installed `.pi/templates/devloop.json` <- source `templates/devloop.json`
   - installed `scripts/verify-brief.template.md` <- source `templates/verify-brief.md`

   The last pair crosses directories on purpose. The installed target's `templates/` dir
   carries no copy of the brief: the installer ships it beside the scripts, never under
   `.pi/`.
6. **Train-specific exercise:** {{EXERCISE}}

## Verdict and cleanup

- Put the FULL report in your final message. The extension writes your final message to
  the report path. Never invent a key or path. A file you write yourself is orphaned
  evidence.
- Report every command you ran with its rc (the steps above are the minimum; auxiliary
  commands count too).
- Conclude with EXACTLY one line, before your final STATUS line:
  `VERIFICATION: PASS` or `VERIFICATION: FAIL — <which expectation broke, with evidence>`.
  PASS only if every check is green, both doctors are clean of train-caused defects,
  every mirror pair is byte-identical, and the exercise held.
- A step-mandated environmental state is not a defect. Step 2 scrubs the policy shims
  off PATH, so `scripts/doctor.sh` necessarily reports a `MISSING policy shims on PATH`
  line on a scrubbed PATH. Its rc counts that line. The line — and the rc it causes —
  are procedural; any state a step mandates is exempt from the PASS bar the same way.
- Prove a non-ok line is procedural before you exempt it: the control run. Under an
  identical scrub, clone the BASE commit and rerun the failing step. Identical rc and
  identical non-ok lines on the base show the line is procedural, not train-attributable.
  Any other non-ok line is a FAIL.
- Clean up: remove `$tmp` (every throwaway dir and repo inside it) and confirm the
  removal.
