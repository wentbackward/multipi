#!/usr/bin/env bash
# tests/smoke-parts/11-ledger.sh — the spec ledger writers (ledger.sh) and their exit-code matrix.
# Migrated verbatim from the tests/smoke.sh monolith by #308; the legs are unchanged.
# Self-contained: its own bare origin, clone, tracker and state dir. No project seed.
# $plugin / $work / $smoke_real_git are set by smoke_part_init (smoke-lib.sh); the checker
# cannot see assignments across the source boundary — the SC2154 wiki's own remedy applies.
# shellcheck disable=SC2154
set -u
. "${BASH_SOURCE[0]%/*}/../smoke-lib.sh"
smoke_part_init "11-ledger"
# --- the spec ledger writers (ticket #188: scripts/ledger.sh) ----------------------
# seed/tickets/tick/add on a self-contained fixture: its own bare origin, clone, tracker
# and state dir (<MULTIPI_HOME>/ledger-proj — isolated from every other section's state).
# The legs drive EVERY pinned exit code, including rc 3 on a corrupt base ledger with the
# line number named and rc 2 on bad usage. The seed grammar is the plan's `## Ledger`
# section: entry heads carry the PRD's own ##/### markers (tolerated as the coverage
# parser tolerates them); `<heading> → out of scope: <reason>` entries map to plain
# bullets under the ledger's `## Out of scope` (ticket #192). The plan tickets' `Ledger:`
# lines number the seeded rows (` — #<n>`, title→issue resolution shared with `tickets`,
# ticket #192): the planned titles exist in the tracker BEFORE the first run, because the
# skill flow raises the tickets first and a title matching no open issue is rc 2.
LG="$work/ledgergh"
LP="$work/ledger-proj"
mkdir -p "$LG"
git init -q --bare "$work/ledger-origin.git"
git clone -q "$work/ledger-origin.git" "$LP" 2>/dev/null
cd "$LP" || exit 1
mkdir -p docs
printf '# MINEWORLD PRD\n\n## World generation\n\n## Inventory\n\n### Water\n\n## Multiplayer\n' >docs/PRD.md
printf '{"base_branch":"main","docs":{"prd":"docs/PRD.md"}}\n' >.devloop.json
git add . && git commit -q -m "chore: ledger fixture" && git push -q origin main
# The two planned tickets exist BEFORE the first seed/tickets run (#192): both subcommands
# refuse a planned ticket title that matches no open issue (rc 2, before any branch write).
n1=$(FAKE_GH_DIR="$LG" gh issue create "Build caves" "the gap" | sed 's|.*/issues/||')
n2=$(FAKE_GH_DIR="$LG" gh issue create "Carve lakes" "the gap" | sed 's|.*/issues/||')
DORMANT="$work/ledger-dormant-cfg.json"
printf '{"base_branch":"main"}\n' >"$DORMANT"
led() { # led [CFG] ARGS... — ledger.sh in the fixture (cfg "" = none; stderr merged)
  local cfg=${1:-}
  shift
  local env_args=(FAKE_GH_DIR="$LG")
  [ -n "$cfg" ] && env_args+=(MULTIPI_CONFIG="$cfg")
  (cd "$LP" && env "${env_args[@]+"${env_args[@]}"}" bash "$plugin/scripts/ledger.sh" "$@") 2>&1
}
ledx() { # ledx ENVASSIGNMENT ARGS... — ledger.sh with ONE extra env assignment (stderr merged)
  local envassign=$1
  shift
  (cd "$LP" && env FAKE_GH_DIR="$LG" "$envassign" bash "$plugin/scripts/ledger.sh" "$@") 2>&1
}
lheads() { git -C "$LP" ls-remote --heads origin | awk '{print $2}' | sed 's|^refs/heads/||' | sort; }
ledge() { git -C "$LP" fetch -q origin && git -C "$LP" show "origin/$1:docs/PROGRESS.md"; }
jlen() { python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$1"; }

# The plans. The happy plan: two sections + one ### subsection + one out-of-scope entry;
# two tickets naming ledger rows (one ticket names several — repeated `Ledger:` lines).
cat >"$work/ledger-plan.md" <<'EOF'
# Plan — the first slice

## Ledger

## World generation
- [ ] Terrain is generated from a seed
- [ ] Caves appear below layer 10

### Water
- [ ] Lakes form in low terrain

## Inventory
- [ ] Items stack to 64

## Multiplayer → out of scope: PRD §9 Future

## Ticket: Build caves
Why: the gap.
Acceptance criteria:
- [ ] caves exist below layer 10
Depends on: none
Size: S
Visual: no
Ledger: Caves appear below layer 10

## Ticket: Carve lakes
Why: the gap.
Acceptance criteria:
- [ ] lakes form
Depends on: none
Size: S
Visual: no
Ledger: Lakes form in low terrain
Ledger: Ores are placed by depth
Ledger: Items stack to 64
EOF
sed 's/^Ledger: Lakes form in low terrain$/Ledger: No such row anywhere/' "$work/ledger-plan.md" >"$work/ledger-plan-bad.md"
printf '# Plan — no ledger\n\n## Ticket: Build caves\nWhy: x.\nAcceptance criteria:\n- [ ] a\nDepends on: none\nSize: S\nVisual: no\n' >"$work/ledger-plan-noled.md"

# --- usage: every bad-argument shape is rc 2 ---------------------------------------
out=$(led); rc=$?
expect "ledger: no subcommand is rc 2" "2" "$rc"
out=$(led "" bogus); rc=$?
expect "ledger: an unknown subcommand is rc 2" "2" "$rc"
out=$(led "" seed); rc=$?
expect "ledger: seed without a plan file is rc 2" "2" "$rc"
out=$(led "" tick x); rc=$?
expect "ledger: tick with a non-number is rc 2" "2" "$rc"
out=$(led "" add "some text"); rc=$?
expect "ledger: add without --under is rc 2" "2" "$rc"
out=$(led "" add "some text" --under "S" extra); rc=$?
expect "ledger: add with a trailing argument is rc 2" "2" "$rc"

# --- docs.prd unset: rc 2 on seed/tickets/tick, NEVER on add -----------------------
out=$(led "$DORMANT" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: seed with docs.prd unset is rc 2" "2" "$rc"
out=$(led "$DORMANT" tickets "$work/ledger-plan.md"); rc=$?
expect "ledger: tickets with docs.prd unset is rc 2" "2" "$rc"
out=$(led "$DORMANT" tick 1); rc=$?
expect "ledger: tick with docs.prd unset is rc 2" "2" "$rc"

# --- seed config errors ------------------------------------------------------------
out=$(led "" seed "$work/ledger-nope.md"); rc=$?
expect "ledger: seed with a missing plan file is rc 2" "2" "$rc"
out=$(led "" seed "$work/ledger-plan-noled.md"); rc=$?
expect "ledger: a seed plan with no ## Ledger section is rc 2" "2" "$rc"

# --- seed #1: the branch on origin with exactly the seeded ledger + the notes file ---
# #192: the rows the plan's tickets name are seeded NUMBERED (` — #<n>`), and the plan's
# out-of-scope entry maps to a plain bullet under the ledger's `## Out of scope`.
out=$(led "" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: seed writes the branch (rc 0)" "0" "$rc"
echo "$(lheads)" | grep -qxF "dl/ledger-prd-md-1" &&
  pass "ledger: the seeded branch exists on origin as dl/ledger-prd-md-1" || fail "no -1 branch on origin: $(lheads)"
SEED1=$(cat <<EOF
# Progress — docs/PRD.md
<!-- multipi:ledger prd=docs/PRD.md -->

## World generation
- [ ] Terrain is generated from a seed
- [ ] Caves appear below layer 10 — #$n1

### Water
- [ ] Lakes form in low terrain — #$n2

## Inventory
- [ ] Items stack to 64 — #$n2

## Out of scope
- Multiplayer — PRD §9 Future
EOF
)
expect "ledger: the branch carries exactly the seeded ledger (numbered rows, oos bullet, plan order)" "$SEED1" "$(ledge dl/ledger-prd-md-1)"
SEEDGED="$(ledge dl/ledger-prd-md-1)"
[ "$(printf '%s\n' "$SEEDGED" | grep -c 'Multiplayer')" = 1 ] &&
  pass "ledger: the out-of-scope heading appears in no other section" ||
  fail "the out-of-scope heading appears elsewhere: $SEEDGED"
NOTE="$work/home/ledger-proj/notes/pr-dl_ledger-prd-md-1.md"
[ -f "$NOTE" ] && [ -n "$(head -n1 "$NOTE")" ] &&
  pass "ledger: the seed writes the branch's PR notes file" || fail "no notes file at $NOTE"

# --- seed round derivation ----------------------------------------------------------
out=$(led "" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: a second seed derives the next round (rc 0)" "0" "$rc"
echo "$(lheads)" | grep -qF "dl/ledger-prd-md-2" &&
  pass "ledger: the second branch is dl/ledger-prd-md-2 on origin" || fail "no -2 branch: $(lheads)"
# The post-merge leftover: merge.delete_branch removed the branches from origin, the local
# branches survive (a temp-worktree run leaves them behind) — the next round must count
# BOTH sides and land past the local maximum.
git -C "$LP" push -q origin :dl/ledger-prd-md-1 :dl/ledger-prd-md-2
out=$(led "" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: a residual LOCAL branch forces the next round past it (rc 0)" "0" "$rc"
echo "$(lheads)" | grep -qxF "dl/ledger-prd-md-3" &&
  pass "ledger: the third branch is dl/ledger-prd-md-3 on origin (local -1/-2 counted)" || fail "no -3 branch: $(lheads)"

# --- add: the pending queue, the refusals, and the ride on the next seed ------------
PENDING="$work/home/ledger-proj/ledger-pending.json"
out=$(led "" add "Sort the inventory by type" --under "Inventory"); rc=$?
expect "ledger: add queues a row (rc 0)" "0" "$rc"
[ -f "$PENDING" ] && grep -qF "Sort the inventory by type" "$PENDING" &&
  pass "ledger: the pending file holds the queued row" || fail "no pending row in $PENDING"
out=$(led "" add "Sort the inventory by type" --under "Inventory"); rc=$?
expect "ledger: a retried add is a no-op (rc 0)" "0" "$rc"
echo "$out" | grep -qF "already queued" &&
  pass "ledger: the retried add says already queued" || fail "no already-queued note: $out"
expect "ledger: the retried add did not duplicate the queue" "1" "$(jlen "$PENDING")"
out=$(led "" add "Deep cave ambience" --under "Fresh Caveats"); rc=$?
expect "ledger: add before any seed queues a section absent everywhere (rc 0)" "0" "$rc"
PENDING_BEFORE=$(cat "$PENDING")
out=$(led "" add "Sneaky" --under "Out of scope"); rc=$?
expect "ledger: add refuses --under \"Out of scope\" with rc 2" "2" "$rc"
expect "ledger: the refused add left the pending file untouched" "$PENDING_BEFORE" "$(cat "$PENDING")"
out=$(led "" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: seed with pending rows rides them (rc 0)" "0" "$rc"
SEED2=$(cat <<EOF
# Progress — docs/PRD.md
<!-- multipi:ledger prd=docs/PRD.md -->

## World generation
- [ ] Terrain is generated from a seed
- [ ] Caves appear below layer 10 — #$n1

### Water
- [ ] Lakes form in low terrain — #$n2

## Inventory
- [ ] Items stack to 64 — #$n2
- [ ] (new) Sort the inventory by type

## Fresh Caveats
- [ ] (new) Deep cave ambience

## Out of scope
- Multiplayer — PRD §9 Future
EOF
)
expect "ledger: the named section carries the (new) row, the absent section is appended, the oos bullet stays last" "$SEED2" "$(ledge dl/ledger-prd-md-4)"
expect "ledger: the seed cleared the pending file" "0" "$(jlen "$PENDING")"

# --- the ledger lands on main; seed on an identical base is rc 1 --------------------
git -C "$LP" merge -q --ff-only dl/ledger-prd-md-1 && git -C "$LP" push -q origin main
SNAP=$(lheads)
out=$(led "" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: seed yielding a ledger byte-identical to the base is rc 1" "1" "$rc"
expect "ledger: the rc-1 seed wrote no branch" "$SNAP" "$(lheads)"
# Rebuild the base for the tickets phase (#192 numbering moved earlier): the two rows the
# plan numbers go back to gaps, one already-ticked decoy and one numbered gap decoy stay —
# tickets must leave both untouched.
sed -i -e "s|^- \[ \] Caves appear below layer 10 — #$n1\$|- [ ] Caves appear below layer 10|" docs/PROGRESS.md
sed -i -e "s|^- \[ \] Lakes form in low terrain — #$n2\$|- [ ] Lakes form in low terrain|" docs/PROGRESS.md
sed -i -e "s|^- \[ \] Items stack to 64 — #$n2\$|- [x] Items stack to 64 — #7|" docs/PROGRESS.md
sed -i -e '/^- \[ \] Caves appear below layer 10$/a - [ ] Ores are placed by depth — #9' docs/PROGRESS.md
git add -A && git commit -q -m "chore: ledger fixture — numbered and ticked rows" && git push -q origin main

# --- tickets: rc 2 on a value matching no row, BEFORE any branch is written ---------
BEFORE=$(lheads)
out=$(led "" tickets "$work/ledger-plan-bad.md"); rc=$?
expect "ledger: a Ledger value matching no base row is rc 2" "2" "$rc"
echo "$out" | grep -qF "No such row anywhere" &&
  pass "ledger: the rc 2 names the offending value" || fail "the value is not named: $out"
expect "ledger: the rc-2 tickets run wrote no branch" "$BEFORE" "$(lheads)"

# --- tickets: the happy shape --------------------------------------------------------
# (the planned issues n1/n2 were created in the fixture setup — #192 resolves titles first)
out=$(led "" tickets "$work/ledger-plan.md"); rc=$?
expect "ledger: tickets numbers the rows (rc 0)" "0" "$rc"
TICKETED=$(cat <<EOF
# Progress — docs/PRD.md
<!-- multipi:ledger prd=docs/PRD.md -->

## World generation
- [ ] Terrain is generated from a seed
- [ ] Caves appear below layer 10 — #$n1
- [ ] Ores are placed by depth — #9

### Water
- [ ] Lakes form in low terrain — #$n2

## Inventory
- [x] Items stack to 64 — #7

## Out of scope
- Multiplayer — PRD §9 Future
EOF
)
expect "ledger: only the named gap rows gained — #<n>; numbered/ticked rows untouched" "$TICKETED" "$(ledge dl/ledger-prd-md-5)"
git -C "$LP" merge -q --ff-only dl/ledger-prd-md-5 && git -C "$LP" push -q origin main

# --- tickets rc 1: every named row is already numbered or ticked --------------------
BEFORE=$(lheads)
out=$(led "" tickets "$work/ledger-plan.md"); rc=$?
expect "ledger: tickets where every named row is numbered/ticked is rc 1" "1" "$rc"
expect "ledger: the rc-1 tickets run wrote no branch" "$BEFORE" "$(lheads)"

# --- tickets: the open-issue-list ceiling is LOUD, never silent (review round 1) -------
# MULTIPI_LEDGER_ISSUE_LIMIT caps the one open-issue query (the fix for the silent
# `--limit 500` ceiling): a list that REACHES the ceiling warns — an issue past it can
# never be matched, so the numbering gap must not hide — a list below it stays quiet, and
# a malformed value falls back to the silent default. Every run here is rc 1 (all named
# rows are already numbered), so the legs mutate nothing.
BEFORE=$(lheads)
out=$(led "" tickets "$work/ledger-plan.md"); rc=$?
expect "ledger: tickets below the issue-list ceiling is rc 1" "1" "$rc"
echo "$out" | grep -qF "ceiling" &&
  fail "ledger: a below-ceiling issue list must not warn of a ceiling: $out" ||
  pass "ledger: a below-ceiling issue list carries no ceiling warning"
out=$(ledx MULTIPI_LEDGER_ISSUE_LIMIT=1 tickets "$work/ledger-plan.md"); rc=$?
expect "ledger: tickets at the issue-list ceiling is rc 1 (nothing written, the gap stays visible)" "1" "$rc"
echo "$out" | grep -qF "ceiling" &&
  pass "ledger: an issue list AT the ceiling warns loudly, naming the seam" ||
  fail "no ceiling warning at the cap: $out"
echo "$out" | grep -qF "MULTIPI_LEDGER_ISSUE_LIMIT" &&
  pass "ledger: the ceiling warning names MULTIPI_LEDGER_ISSUE_LIMIT" ||
  fail "the ceiling warning does not name the seam: $out"
out=$(ledx MULTIPI_LEDGER_ISSUE_LIMIT=abc tickets "$work/ledger-plan.md"); rc=$?
expect "ledger: a malformed issue-list limit is rc 1 (the default applies)" "1" "$rc"
echo "$out" | grep -qF "ceiling" &&
  fail "ledger: a malformed limit must fall back silently: $out" ||
  pass "ledger: the malformed limit fell back to the silent default (no ceiling warning)"
expect "ledger: the ceiling legs wrote no branch" "$BEFORE" "$(lheads)"

# --- #192: the unmatched planned title is rc 2 on seed AND tickets, before any write ----
# The skill flow raises the tickets before the seed branch is written, so a planned ticket
# title matching no open issue means its rows would stay unnumbered forever. Both
# subcommands refuse with rc 2 naming the title; no branch rides a refusal (validation
# precedes any branch write — the ls-remote shape shows no new ledger branch).
UNRAISED="$work/ledger-plan-unraised.md"
sed 's/^## Ticket: Carve lakes$/## Ticket: Dig shafts/' "$work/ledger-plan.md" >"$UNRAISED"
BEFORE=$(lheads)
out=$(led "" seed "$UNRAISED"); rc=$?
expect "ledger: a seed plan whose ticket title matches no open issue is rc 2" "2" "$rc"
echo "$out" | grep -qF "Dig shafts" &&
  pass "ledger: the rc-2 seed names the planned ticket title" || fail "the title is not named: $out"
expect "ledger: the rc-2 seed wrote no branch (ls-remote: no new ledger branch)" "$BEFORE" "$(lheads)"
BEFORE=$(lheads)
out=$(led "" tickets "$UNRAISED"); rc=$?
expect "ledger: a tickets plan whose ticket title matches no open issue is rc 2" "2" "$rc"
echo "$out" | grep -qF "Dig shafts" &&
  pass "ledger: the rc-2 tickets names the planned ticket title" || fail "the title is not named: $out"
expect "ledger: the rc-2 tickets wrote no branch" "$BEFORE" "$(lheads)"

# --- #245: the die paths sweep their mktemp scratch (the EXIT-trap sweep) --------------
# cmd_seed/cmd_tickets create three mktemp scratch files BEFORE title/value validation.
# Every rc-2 refusal below therefore runs with the temps alive, and the suite drives
# these legs on every run (review-192: the leak scaled with test frequency). The trap
# sweep closes the leak path: drive a forced rc-2 run with a private TMPDIR, then
# assert no multipi-ledger.* scratch survives it.
LTMPSOAK="$work/ledger-tmpsoak"
mkdir -p "$LTMPSOAK"
out=$(ledx TMPDIR="$LTMPSOAK" seed "$UNRAISED"); rc=$?
expect "ledger: the temp-sweep leg drives the rc-2 title refusal" "2" "$rc"
expect "ledger: a die path leaves no multipi-ledger scratch in TMPDIR (the EXIT-trap sweep)" "" "$(ls -A "$LTMPSOAK")"

# --- #192: `Ledger: none` never triggers the match failure -----------------------------
# "Quiet helper" carries `Ledger: none` and matches no open issue: the seed writes the
# plan's one row numbered by the OTHER ticket, and the none ticket raises no error.
n3=$(FAKE_GH_DIR="$LG" gh issue create "Shiny builder" "the gap" | sed 's|.*/issues/||')
cat >"$work/ledger-plan-none.md" <<'EOF'
# Plan — the Ledger: none ticket

## Ledger

## Core
- [ ] Shiny new row

## Ticket: Shiny builder
Why: the gap.
Ledger: Shiny new row

## Ticket: Quiet helper
Why: no PRD requirement.
Ledger: none

## Out of scope
- sync
EOF
out=$(led "" seed "$work/ledger-plan-none.md"); rc=$?
expect "ledger: a Ledger: none ticket in a seedable plan seeds without error (rc 0)" "0" "$rc"
echo "$out" | grep -qF "Quiet helper" &&
  fail "ledger: the none ticket raised an error: $out" ||
  pass "ledger: the none ticket (title matching no issue) raised no error"
NONESED=$(cat <<EOF
# Progress — docs/PRD.md
<!-- multipi:ledger prd=docs/PRD.md -->

## Core
- [ ] Shiny new row — #$n3
EOF
)
expect "ledger: the none ticket seeds without numbering and without error" "$NONESED" "$(ledge dl/ledger-prd-md-6)"

# --- #192: ONE grammar on both parser sides — the plan.test.ts fixture strings ----------
# The excerpt below is quoted identically in tests/unit/plan.test.ts (the #192 shared-
# grammar test): one row, several rows via repeated lines, `Ledger: none`, a row absent
# from the ledger, and the two near-miss shapes (a checkbox prefix, trailing whitespace).
# The lint accepts exactly the rows seeded here — Terrain (trimmed), Caves, Lakes, Items.
# Ores is named by no ticket and stays a gap. The refused near-misses number nothing.
# "Quiet helper" matches no open issue here either: `Ledger: none` never triggers rc 2.
FAKE_GH_DIR="$LG" gh issue create "Stock shelves" "the gap" >/dev/null
FAKE_GH_DIR="$LG" gh issue create "Polish gems" "the gap" >/dev/null
n6=$(FAKE_GH_DIR="$LG" gh issue create "Set the weather" "the gap" | sed 's|.*/issues/||')
cat >"$work/ledger-plan-grammar.md" <<'EOF'
# Plan — the shared Ledger: grammar excerpt

## Ledger

## World generation
- [ ] Terrain is generated from a seed
- [ ] Caves appear below layer 10
- [ ] Ores are placed by depth

### Water
- [ ] Lakes form in low terrain

## Inventory
- [ ] Items stack to 64

## Ticket: Build caves

Why: it is needed.

- [ ] it works
Ledger: Caves appear below layer 10
Depends on: none
Size: S
Visual: no

## Ticket: Carve lakes

Why: it is needed.

- [ ] it works
Ledger: Lakes form in low terrain
Ledger: Items stack to 64
Depends on: none
Size: S
Visual: no

## Ticket: Quiet helper

Why: it is needed.

- [ ] it works
Ledger: none
Depends on: none
Size: S
Visual: no

## Ticket: Stock shelves

Why: it is needed.

- [ ] it works
Ledger: No such row anywhere
Depends on: none
Size: S
Visual: no

## Ticket: Polish gems

Why: it is needed.

- [ ] it works
Ledger: - [ ] Caves appear below layer 10
Depends on: none
Size: S
Visual: no

## Ticket: Set the weather

Why: it is needed.

- [ ] it works
Ledger: Terrain is generated from a seed   
Depends on: none
Size: S
Visual: no

## Out of scope
- sync
EOF
out=$(led "" seed "$work/ledger-plan-grammar.md"); rc=$?
expect "ledger: the shared-grammar plan seeds (rc 0)" "0" "$rc"
GRAMMARSED=$(cat <<EOF
# Progress — docs/PRD.md
<!-- multipi:ledger prd=docs/PRD.md -->

## World generation
- [ ] Terrain is generated from a seed — #$n6
- [ ] Caves appear below layer 10 — #$n1
- [ ] Ores are placed by depth

### Water
- [ ] Lakes form in low terrain — #$n2

## Inventory
- [ ] Items stack to 64 — #$n2
EOF
)
expect "ledger: the lint-accepted rows are exactly the rows seed numbered (grammar parity)" "$GRAMMARSED" "$(ledge dl/ledger-prd-md-7)"

# --- add against an existing base ledger: the section check fires --------------------
out=$(led "" add "Late enhancement" --under "Nonexistent Section"); rc=$?
expect "ledger: --under naming a section absent from an existing base ledger is rc 2" "2" "$rc"
out=$(led "" add "Late enhancement" --under "World generation"); rc=$?
expect "ledger: --under naming a section of the base ledger queues (rc 0)" "0" "$rc"

# --- add honors no docs.prd requirement: it queues normally with it unset ------------
out=$(led "$DORMANT" add "Queued before any seed" --under "Whenever"); rc=$?
expect "ledger: add with docs.prd unset queues normally (rc 0)" "0" "$rc"

# --- tick: the implementer's flip, the working tree and nothing else -----------------
LEDGER="$LP/docs/PROGRESS.md"
head_sha=$(git -C "$LP" rev-parse HEAD)
out=$(led "" tick "$n1"); rc=$?
expect "ledger: tick flips the rows carrying — #$n1 (rc 0)" "0" "$rc"
grep -q "^- \[x\] Caves appear below layer 10 — #$n1\$" "$LEDGER" &&
  pass "ledger: the ticked row is [x] with its ticket" || fail "tick did not flip the row"
grep -q '^- \[ \] Terrain is generated from a seed$' "$LEDGER" &&
  grep -q "^- \[ \] Lakes form in low terrain — #$n2\$" "$LEDGER" &&
  pass "ledger: tick left the other rows alone" || fail "tick touched other rows"
git -C "$LP" rev-parse HEAD | grep -qF "$head_sha" &&
  [ "$(git -C "$LP" status --porcelain)" = " M docs/PROGRESS.md" ] &&
  pass "ledger: tick edits the working tree only (no commit, no branch)" ||
  fail "tick changed more than the working tree: $(git -C "$LP" status --porcelain)"
ck_before=$(cksum "$LEDGER")
out=$(led "" tick 999); rc=$?
ck_after=$(cksum "$LEDGER")
expect "ledger: tick with no row for the number is rc 1" "1" "$rc"
expect "ledger: the rc-1 tick changed nothing" "$ck_before" "$ck_after"
out=$(led "" tick "$n1"); rc=$?
expect "ledger: tick again after the flip is rc 1 (nothing left to write)" "1" "$rc"
printf 'just prose\n' >>"$LEDGER"
out=$(led "" tick "$n2"); rc=$?
expect "ledger: tick on a corrupt working-tree ledger is rc 3" "3" "$rc"
echo "$out" | grep -qE "ledger: line [0-9]+" &&
  pass "ledger: the rc-3 tick names the offending line" || fail "no line named: $out"
git -C "$LP" checkout -- docs/PROGRESS.md

# --- #192: the merged first slice ends numbered AND ticked on origin/main --------------
# The seed branch (-7, the shared-grammar plan) carries the covered rows as
# `- [ ] <requirement> — #<n>`. A follow-up branch ticks one covered row (the working-tree
# tick) and merges: origin/main ends with `- [x] <requirement> — #<n>`. Without the
# numbering path the row would stay `- [ ]` forever, the section would never complete, and
# the next-slice analyst would re-plan merged work.
git -C "$LP" merge -q --ff-only dl/ledger-prd-md-7 && git -C "$LP" push -q origin main
git -C "$LP" checkout -q -b feat/192-tick-first-slice
out=$(led "" tick "$n1"); rc=$?
expect "ledger: the follow-up branch ticks the seeded row (rc 0)" "0" "$rc"
git -C "$LP" commit -qam "chore(ledger): tick the first-slice row (Refs #192)" &&
  git -C "$LP" push -q origin feat/192-tick-first-slice
git -C "$LP" checkout -q main && git -C "$LP" merge -q --ff-only feat/192-tick-first-slice &&
  git -C "$LP" push -q origin main
git -C "$LP" fetch -q origin
git -C "$LP" show origin/main:docs/PROGRESS.md | grep -q "^- \[x\] Caves appear below layer 10 — #$n1\$" &&
  pass "ledger: the merged first slice leaves the row numbered AND ticked on origin/main" ||
  fail "origin/main lacks the numbered+ticked row: $(git -C "$LP" show origin/main:docs/PROGRESS.md)"

# --- #245: the empty-reason oos bullet shape — the regression pin -----------------------
# `## <heading> → out of scope:` with an empty reason seeds as the bare `- <heading>`
# bullet under the final `## Out of scope` — no trailing marker (the #192 shape). No
# leg guarded the rendering, so review-192 parked the shape unpinned. This leg drives
# the public seed path and pins the bullet: a refactor that changes the shape (a stray
# em-dash, a trailing space, a dropped bullet) reddens it.
cat >"$work/ledger-plan-oosempty.md" <<'EOF'
# Plan — the empty-reason out-of-scope entry

## Ledger

## Core
- [ ] Ship a sound cue

## Sound design → out of scope:
EOF
out=$(led "" seed "$work/ledger-plan-oosempty.md"); rc=$?
expect "ledger: a seed plan with an empty-reason oos entry seeds (rc 0)" "0" "$rc"
OOSLED="$(ledge dl/ledger-prd-md-8)"
printf '%s\n' "$OOSLED" | sed -n '/^## Out of scope$/,$p' | grep -qxF -e "- Sound design" &&
  pass "ledger: the empty-reason oos bullet is the bare heading (- <heading>, no trailing marker)" ||
  fail "the empty-reason oos bullet is not the bare heading: $(printf '%s\n' "$OOSLED" | grep -n 'Sound design' || echo '<none>')"

# --- seed rc 3: the corrupt ledger on the BASE, the line named -----------------------
printf 'just prose\n' >>"$LP/docs/PROGRESS.md"
git -C "$LP" add -A && git -C "$LP" commit -q -m "chore: corrupt the ledger (fixture)" && git -C "$LP" push -q origin main
out=$(led "" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: seed on a corrupt base ledger is rc 3" "3" "$rc"
echo "$out" | grep -qE "ledger: line [0-9]+" &&
  pass "ledger: the rc-3 seed names the offending line" || fail "no line named: $out"

smoke_part_done
