#!/usr/bin/env bash
# tests/smoke-parts/12-gate-ledger-prose-decision.sh — the gate ledger check, prose-lint.sh and decision.sh.
# Migrated verbatim from the tests/smoke.sh monolith by #308; the legs are unchanged.
# The decision.sh section runs in the project fixture and needs its journal: the monolith carried docs/DECISIONS.md as accumulated state (the #212 restore commit, monolith line 2391); the legs are content-agnostic (prefix, grammar, refusal), so the journal is seeded explicitly.
# $plugin / $work / $smoke_real_git are set by smoke_part_init (smoke-lib.sh); the checker
# cannot see assignments across the source boundary — the SC2154 wiki's own remedy applies.
# shellcheck disable=SC2154
set -u
. "${BASH_SOURCE[0]%/*}/../smoke-lib.sh"
smoke_part_init "12-gate-ledger-prose-decision"
smoke_seed_project
# The journal the decision.sh section expects (see the part header).
mkdir -p docs
printf '# Decisions\n- 2026-01-01 — base entry\n' >docs/DECISIONS.md
git add docs/DECISIONS.md && git commit -q -m "docs: seed the decisions fixture (Refs #308)" && git push -q origin main

# --- the gate ledger check + ledger-row-union (ticket #189) ------------------------------
# A self-contained fixture (its own origin, tracker and state dir — isolated from every
# other section): docs.prd SET, so every gate run carries the built-in `ledger` step. The
# legs drive the whole contract: the green path (a truthful ledger is rc 0 — an always-red
# implementation fails here), checks (b)/(c)/(d), the (c) evasion guard (a REWORDED base-[x]
# row unticked — keyed by ticket number, review-189), the stacked-train attribution (the branch
# OWNING the ledger edit is named — the lower one, never the topmost stacked bystander,
# review-189), the parse failure, the unset-config skip
# (the skip line in BOTH the gate output and $logs/train-ledger.log, located through the
# logdir= field of gate-last.txt), the both-sides-absent red, the deletion red, the
# unresolvable-placeholder red (rc 1 — the gate's exit table is unchanged, NOT a config
# exit 2), the tracker-down fail-closed red (and its no-parser sibling — an answered
# tracker with no runnable parser reddens NAMING THE PARSER, not the parse,
# review-189 round 3), the dup-name leg (a configured check named
# `ledger` alongside a red built-in step lists the failure once), the three rebase-rule
# gate legs (tick-vs-numbering auto-resolves to a GREEN train; divergent text and the
# mixed shape refuse with exit 3 and the branch named), and the move-versus-delete
# resurrection guard pinned through the SHIPPED CLI on its reproduction shapes — the
# stacked-train wrapper around the pure shape is git's line merge, which ABSORBS it (both
# sides agree on the deletion at the original position; the moved copy is uncontested), so
# the union is never invoked and the guard is pinned where it lives (review-189 round 3).
# The train-shape legs (ticket #215) close the loop the CLI note describes: the two-branch
# resurrection and duplication trains git's line merge absorbs — red naming the accountable
# branch (the per-branch own-range attribution), green on the legitimate append+move shape.
# The tracker is reachable for every leg (MULTIPI_GATE_SCRUB_POLICY_SHIMS=0 keeps the
# fake-gh on PATH — the gate's own scrub would otherwise drop it as an interpreted
# script); issue 11 — the base ledger's pre-ticked row — is planted MERGED (closed +
# dl/merged), the shape main's ledger always has.
GL="$work/gateledgh"
GP="$work/gateled-proj"
GLSTATE="$work/home/gateled-proj"
GLLOGS="$GLSTATE/logs"
GLGATE="$GLSTATE/worktrees/gateled-proj/gate"
mkdir -p "$GL"
git init -q --bare "$work/gateled-origin.git"
git clone -q "$work/gateled-origin.git" "$GP" 2>/dev/null
cd "$GP" || exit 1
cat >check.sh <<'EOF'
#!/usr/bin/env bash
! grep -q BROKEN src.txt && echo "3 passed"
EOF
chmod +x check.sh
echo "line one" >src.txt
mkdir -p docs
printf '# PRD\n\n## Core\n' >docs/PRD.md
cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "docs": {"prd": "docs/PRD.md"},
  "checks": [
    {"name": "unit", "command": "./check.sh", "summary": "passed|failed"},
    {"name": "lint", "command": "test -x check.sh", "heavy": false}
  ],
  "prose": {}
}
EOF
git add . && git commit -q -m "chore: gate-ledger fixture" && git push -q origin main
GLDORMANT="$work/gateled-dormant.json"
printf '{"base_branch":"main","checks":[{"name":"unit","command":"./check.sh","heavy":false},{"name":"lint","command":"test -x check.sh","heavy":false}]}' >"$GLDORMANT"
GLPH="$work/gateled-placeholder.json"
printf '{"base_branch":"main","docs":{"prd":"docs/PRD.md","ledger":"docs/{{sandbox}}/PROGRESS.md"},"checks":[{"name":"unit","command":"./check.sh","heavy":false},{"name":"lint","command":"test -x check.sh","heavy":false}]}' >"$GLPH"
# The fixture tracker: issue 11 closed + dl/merged (the base ledger's pre-ticked row).
mkdir -p "$GL/issues-closed" "$GL/labels"
printf 'Delta feature\nshipped and merged\n' >"$GL/issues-closed/11"
printf 'dl/merged\n' >"$GL/labels/11"

glg() { # glg [CFG] BRANCHES... — gate-train on the fixture (scrub off: fake-gh reachable)
  local cfg=${1:-}
  shift
  local envs=(FAKE_GH_DIR="$GL" MULTIPI_GATE_SCRUB_POLICY_SHIMS=0)
  [ -n "$cfg" ] && envs+=(MULTIPI_CONFIG="$cfg")
  (cd "$GP" && env "${envs[@]+"${envs[@]}"}" bash "$plugin/scripts/gate-train.sh" "$@") 2>&1
}
glbranch() { # glbranch NAME — a fresh branch off the fixture main
  git -C "$GP" checkout -q -B "$1" origin/main
}

# --- the both-sides-absent red (BEFORE the ledger exists on the fixture main) -----------
glbranch feat/50-zeta
echo "a line" >>"$GP/src.txt"
git -C "$GP" commit -q -am "feat: unrelated work (Refs #50)" && git -C "$GP" push -q -u origin feat/50-zeta
out=$(glg "" feat/50-zeta); rc=$?
expect "gate-ledger: docs.prd set with no ledger on base or train is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "TRAIN RED" && pass "gate-ledger: the both-absent train announces red" || fail "no TRAIN RED: $out"
echo "$out" | grep -qF "docs/PROGRESS.md" &&
  pass "gate-ledger: the both-absent red names the missing ledger path" ||
  fail "the both-absent red does not name the ledger path: $out"
grep -qF "detail=ledger" "$GLSTATE/gate-last.txt" &&
  pass "gate-ledger: the both-absent failure lists ledger in gate-last.txt" ||
  fail "gate-last.txt lacks detail=ledger: $(cat "$GLSTATE/gate-last.txt" 2>/dev/null)"

# --- the ledger lands on the fixture main ------------------------------------------------
# (back to main first — the both-absent leg left the working tree on its branch)
git -C "$GP" checkout -q main
cat >"$GP/docs/PROGRESS.md" <<'EOF'
# Progress — docs/PRD.md
<!-- multipi:ledger prd=docs/PRD.md -->

## Core
- [x] Delta feature is done — #11
- [ ] Alpha feature — #12
- [ ] Tick target — #61
- [ ] Diverge target — #70
- [ ] Mixed target — #80

## Out of scope
- Nothing
EOF
git -C "$GP" add docs/PROGRESS.md && git -C "$GP" commit -q -m "chore: seed the fixture ledger (Refs #189)" && git -C "$GP" push -q origin main

# --- the green path: a truthful ledger is rc 0 (an always-red implementation fails here) --
glbranch feat/12-alpha
sed -i 's/^- \[ \] Alpha feature — #12$/- [x] Alpha feature — #12/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: tick the alpha row (Refs #12)" && git -C "$GP" push -q -u origin feat/12-alpha
out=$(glg "" feat/12-alpha); rc=$?
expect "gate-ledger: a truthful ledger is TRAIN GREEN" "0" "$rc"
echo "$out" | grep -qF "ledger ok" && pass "gate-ledger: the green step reports ok" || fail "no ledger ok line: $out"
echo "$out" | grep -qF "TRAIN GREEN" && pass "gate-ledger: the green train announces green" || fail "no TRAIN GREEN: $out"
echo "$out" | grep -q "^ledger rc=0" && pass "gate-ledger: the step reports rc=0 on its own line" || fail "no ledger rc line: $out"

# --- a warning-riding config: the resolver's stderr rides a SEPARATE stream (ticket #292) --
# The two ledger-resolver captures in gate-train.sh carried the 2>&1 pollution shape
# #274 fixed elsewhere. A config-fallback warning (prose.decision_entries "009" — a
# fallback-able bad value) lands on the resolver's stderr and used to ride into the
# captured path. docs.ledger then "resolved outside the repository" and a truthful
# train reddened. The doctor's dec_err idiom keeps stdout — the path — alone.
GLWARN="$work/gateled-warn.json"
printf '{"base_branch":"main","docs":{"prd":"docs/PRD.md","ledger":"docs/PROGRESS.md"},"checks":[{"name":"unit","command":"./check.sh","summary":"passed|failed"},{"name":"lint","command":"test -x check.sh","heavy":false}],"prose":{"decision_entries":"009"}}' >"$GLWARN"
glbranch feat/292-warn
echo "a line" >>"$GP/src.txt"
git -C "$GP" commit -q -am "feat: unrelated work under a warning config (Refs #292)" && git -C "$GP" push -q -u origin feat/292-warn
out=$(glg "$GLWARN" feat/292-warn); rc=$?
expect "gate-ledger: a warning-riding config still gates a ledger-bearing train green" "0" "$rc"
echo "$out" | grep -qF "ledger ok" &&
  pass "gate-ledger: the resolved ledger path stays clean when the resolver's stderr warns" ||
  fail "no ledger ok line under the warning config: $out"
echo "$out" | grep -qF "resolves outside the repository" &&
  fail "gate-ledger: the resolver's stderr warning polluted the captured ledger path" ||
  pass "gate-ledger: no pollution-shaped verdict under the warning config"

# --- (b): a train ticket whose row is NOT ticked reddens the train ------------------------
glbranch feat/13-beta
python3 - "$GP/docs/PROGRESS.md" <<'PYEOF'
import sys
p = sys.argv[1]
t = open(p).read()
t = t.replace("## Out of scope", "- [ ] Gamma feature — #13\n\n## Out of scope", 1)
open(p, "w").write(t)
PYEOF
git -C "$GP" commit -q -am "feat: add the gamma row, unticked (Refs #13)" && git -C "$GP" push -q -u origin feat/13-beta
out=$(glg "" feat/13-beta); rc=$?
expect "gate-ledger: an unticked train-ticket row is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "Gamma feature" &&
  pass "gate-ledger: the (b) failure names the row" || fail "the (b) failure does not name the row: $out"
echo "$out" | grep -qF "feat/13-beta" &&
  pass "gate-ledger: the (b) failure names the branch" || fail "the (b) failure does not name the branch: $out"
echo "$out" | grep -q "^ledger rc=1" && pass "gate-ledger: the (b) step reports rc=1" || fail "no ledger rc=1 line: $out"

# --- (c): a row [x] on the base that is [ ] on the train reddens the train ----------------
glbranch feat/14-gamma
sed -i 's/^- \[x\] Delta feature is done — #11$/- [ ] Delta feature is done — #11/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: untick delta — a regression (Refs #14)" && git -C "$GP" push -q -u origin feat/14-gamma
out=$(glg "" feat/14-gamma); rc=$?
expect "gate-ledger: an unticked base row is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "Delta feature" &&
  pass "gate-ledger: the (c) failure names the row" || fail "the (c) failure does not name the row: $out"
echo "$out" | grep -qF "feat/14-gamma" &&
  pass "gate-ledger: the (c) failure names the branch" || fail "the (c) failure does not name the branch: $out"

# --- (c) evasion guard: a REWORDED base-[x] row that is unticked reddens too --------------
# (review-189 SHOULD FIX #1: keyed by requirement TEXT alone, a branch that rewords a
# completed row AND unticks it evades every check — (c) misses the new text, (d) skips an
# unticked row, (b) only sees train tickets. The ticket NUMBER ties the two rows together.)
glbranch feat/15-sigma
sed -i 's/^- \[x\] Delta feature is done — #11$/- [ ] Delta feature, reopened and reworded — #11/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: reword and untick delta (Refs #15)" && git -C "$GP" push -q -u origin feat/15-sigma
out=$(glg "" feat/15-sigma); rc=$?
expect "gate-ledger: a reworded AND unticked base row is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "Delta feature, reopened and reworded" &&
  pass "gate-ledger: the (c) number-keyed failure names the train row" ||
  fail "the (c) reword failure does not name the row: $out"
echo "$out" | grep -qF "feat/15-sigma" &&
  pass "gate-ledger: the (c) reword failure names the branch" ||
  fail "the (c) reword failure does not name the branch: $out"

# --- attribution: a STACKED train blames the branch that OWNS the ledger edit -------------
# (review-189 MUST FIX: stacking replays each branch onto the previous train head, so a
# branch's FULL range from the base contains every branch below it — a topmost-first
# full-range scan always blamed the TOPMOST branch whenever any branch touched the ledger.
# The lower branch edits the ledger, the upper branch does not; the (c) red must name the
# LOWER one, the branch most recently responsible for the ledger's shape.)
glbranch feat/16-theta
sed -i 's/^- \[x\] Delta feature is done — #11$/- [ ] Delta feature is done — #11/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: untick delta — a regression (Refs #16)" && git -C "$GP" push -q -u origin feat/16-theta
glbranch feat/17-iota
echo "a line" >>"$GP/src.txt"
git -C "$GP" commit -q -am "feat: unrelated work (Refs #17)" && git -C "$GP" push -q -u origin feat/17-iota
out=$(glg "" feat/16-theta feat/17-iota); rc=$?
expect "gate-ledger: an untick by a lower stacked branch is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "Delta feature is done" &&
  pass "gate-ledger: the attribution failure names the row" ||
  fail "the attribution failure does not name the row: $out"
echo "$out" | grep -qF "(branch feat/16-theta)" &&
  pass "gate-ledger: the stacked-train red names the branch that owns the ledger edit" ||
  fail "the stacked-train red does not name the owning (lower) branch: $out"
echo "$out" | grep -qF "(branch feat/17-iota)" &&
  fail "gate-ledger: the stacked-train red blames the innocent topmost branch" ||
  pass "gate-ledger: the innocent upper branch is not blamed"

# --- (d): a ticked row whose ticket is neither in the train nor merged reddens ------------
glbranch feat/30-delta
python3 - "$GP/docs/PROGRESS.md" <<'PYEOF'
import sys
p = sys.argv[1]
t = open(p).read()
t = t.replace("## Out of scope", "- [x] Epsilon feature — #42\n\n## Out of scope", 1)
open(p, "w").write(t)
PYEOF
git -C "$GP" commit -q -am "feat: add a ticked stranger (Refs #30)" && git -C "$GP" push -q -u origin feat/30-delta
out=$(glg "" feat/30-delta); rc=$?
expect "gate-ledger: a ticked row outside train and merged is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "Epsilon feature" &&
  pass "gate-ledger: the (d) failure names the row" || fail "the (d) failure does not name the row: $out"
echo "$out" | grep -qF "feat/30-delta" &&
  pass "gate-ledger: the (d) failure names the branch" || fail "the (d) failure does not name the branch: $out"

# --- (d) fail-closed: the tracker cannot answer ⇒ red naming the CAUSE --------------------
out=$(cd "$GP" && env FAKE_GH_DIR="$GL" MULTIPI_GATE_SCRUB_POLICY_SHIMS=0 FAKE_GH_FAIL_ISSUE_LIST=1 \
  bash "$plugin/scripts/gate-train.sh" feat/30-delta 2>&1); rc=$?
expect "gate-ledger: an unanswered tracker is TRAIN RED" "1" "$rc"
echo "$out" | grep -qiF "tracker" &&
  pass "gate-ledger: the tracker-down red names the cause" || fail "the tracker-down red does not name the cause: $out"
echo "$out" | grep -qF "simulated transient failure" &&
  pass "gate-ledger: the tracker-down red carries the tracker's own error line" ||
  fail "the tracker-down red does not carry the tracker error: $out"

# --- (d) no-parser honesty: the tracker answered but no JSON parser is runnable -----------
# (review-189 SHOULD FIX round 3: with dl_have_jq false AND python3 absent the named cause
# read "the closed-issue list does not parse" — the real cause was the missing parser
# (rc 127); the verdict was already the correct fail-closed red, the cause line lied.)
# With ZERO parsers the gate dies EARLIER at its config check (fail-closed, rc 2 — the
# checks list cannot be read), so the (d) shape is exercised end-to-end with a python3
# stand-in that serves the gate's config reads and answers 127 — the command-not-found
# shape — for the tracker-answer parse. The discriminator: the (d) block's merged-set
# query is the ONLY python3 call in the gate flow whose -c script mentions dl/merged
# (json_get/json_len never do); if the (d) script ever changes shape the stand-in
# misfires LOUDLY (the gate would answer the merged set and go green — the rc pin fails).
# MULTIPI_NO_JQ=1 forces the python3 path in dl_have_jq's consumers.
GLNPDIR="$work/gateled-noparser"
mkdir -p "$GLNPDIR"
GLREALPY=$(command -v python3)
[ -n "$GLREALPY" ] || { echo "smoke: no python3 on PATH; cannot test the no-parser case"; exit 1; }
cat >"$GLNPDIR/python3" <<EOF
#!/bin/sh
case "\$3" in
  *dl/merged*) exit 127 ;;
esac
exec "$GLREALPY" "\$@"
EOF
chmod +x "$GLNPDIR/python3"
out=$(cd "$GP" && env PATH="$GLNPDIR:$PATH" MULTIPI_NO_JQ=1 FAKE_GH_DIR="$GL" MULTIPI_GATE_SCRUB_POLICY_SHIMS=0 \
  bash "$plugin/scripts/gate-train.sh" feat/30-delta 2>&1); rc=$?
expect "gate-ledger: an answered tracker with no runnable parser is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "no JSON parser" &&
  pass "gate-ledger: the no-parser red names the missing parser" ||
  fail "the no-parser red does not name the parser: $out"
echo "$out" | grep -qF "does not parse" &&
  fail "gate-ledger: the no-parser cause must not read 'does not parse'" ||
  pass "gate-ledger: the no-parser cause is truthful (not the parse failure)"

# --- (a): an unparseable train ledger reddens, the parser line named ----------------------
glbranch feat/40-epsilon
printf 'just prose\n' >>"$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "chore: corrupt the fixture ledger (Refs #40)" && git -C "$GP" push -q -u origin feat/40-epsilon
out=$(glg "" feat/40-epsilon); rc=$?
expect "gate-ledger: an unparseable train ledger is TRAIN RED" "1" "$rc"
echo "$out" | grep -qE "ledger: line [0-9]+" &&
  pass "gate-ledger: the parse failure names the offending line" || fail "no line named: $out"

# --- the skip: docs.prd unset ⇒ a line in BOTH the gate output and train-ledger.log -------
out=$(glg "$GLDORMANT" feat/12-alpha); rc=$?
expect "gate-ledger: the dormant config still greens the train" "0" "$rc"
echo "$out" | grep -qF "ledger skipped" &&
  pass "gate-ledger: the skip line reaches the gate output" || fail "no skip line in the gate output: $out"
GLLAST_LOGDIR=$(sed -n 's/.*logdir=\([^ ]*\).*/\1/p' "$GLSTATE/gate-last.txt" | head -n 1)
[ -n "$GLLAST_LOGDIR" ] && [ -f "$GLLAST_LOGDIR/train-ledger.log" ] &&
  grep -qF "ledger skipped" "$GLLAST_LOGDIR/train-ledger.log" &&
  pass "gate-ledger: the skip line also lands in train-ledger.log (via gate-last.txt logdir=)" ||
  fail "the skip line is not in the ledger log (logdir='$GLLAST_LOGDIR')"

# --- the deletion red: a train that deletes the ledger never passes -----------------------
glbranch feat/51-eta
git -C "$GP" rm -q docs/PROGRESS.md
git -C "$GP" commit -q -m "chore: delete the ledger — never passes (Refs #51)" && git -C "$GP" push -q -u origin feat/51-eta
out=$(glg "" feat/51-eta); rc=$?
expect "gate-ledger: a train deleting the ledger is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "docs/PROGRESS.md" &&
  pass "gate-ledger: the deletion red names the ledger path" || fail "the deletion red does not name the path: $out"
echo "$out" | grep -qiF "deletes" &&
  pass "gate-ledger: the deletion red says the train deletes it" || fail "the deletion red is unclear: $out"

# --- the placeholder red: an unresolvable {{var}} is a RED CHECK, not a config exit 2 -----
glbranch feat/52-theta
echo "another line" >>"$GP/src.txt"
git -C "$GP" commit -q -am "feat: unrelated work (Refs #52)" && git -C "$GP" push -q -u origin feat/52-theta
out=$(glg "$GLPH" feat/52-theta); rc=$?
expect "gate-ledger: an unresolvable placeholder is the gate's rc 1 (NOT a config exit 2)" "1" "$rc"
echo "$out" | grep -qF "{{sandbox}}" &&
  pass "gate-ledger: the placeholder red names the variable" || fail "the placeholder red does not name the variable: $out"
grep -qF "detail=ledger" "$GLSTATE/gate-last.txt" &&
  pass "gate-ledger: the placeholder failure lists ledger in gate-last.txt" ||
  fail "gate-last.txt lacks detail=ledger: $(cat "$GLSTATE/gate-last.txt" 2>/dev/null)"

# --- the nit: a configured check NAMED `ledger` does not double-list the failure ----------
# (review-189 nit: the built-in step and a configured check can share the name; the
# failing-checks list names it once.) The built-in ledger is ALSO red here (an unticked
# base row) — two red sources, one name, one list entry.
glbranch feat/16-tau
sed -i 's/^- \[x\] Delta feature is done — #11$/- [ ] Delta feature is done — #11/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: untick delta for the dup-name leg (Refs #16)" && git -C "$GP" push -q -u origin feat/16-tau
GLEDUP="$work/gateled-dupname.json"
printf '{"base_branch":"main","docs":{"prd":"docs/PRD.md"},"checks":[{"name":"ledger","command":"exit 1","heavy":false}]}' >"$GLEDUP"
out=$(glg "$GLEDUP" feat/16-tau); rc=$?
expect "gate-ledger: a red ledger plus a configured check named ledger is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "Delta feature" &&
  pass "gate-ledger: the built-in ledger red still names its row alongside the dup name" ||
  fail "the built-in ledger row is missing from the output: $out"
gl_detail=$(sed -n 's/.*detail=\([^ ]*\).*/\1/p' "$GLSTATE/gate-last.txt" | head -n 1)
expect "gate-ledger: the failing-checks list names ledger exactly ONCE" "ledger" "$gl_detail"

# --- the rebase rule: tick-vs-numbering auto-resolves, and the train goes GREEN -----------
glbranch feat/61-kappa
sed -i 's/^- \[ \] Tick target — #61$/- [x] Tick target — #61/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: tick the tick target (Refs #61)" && git -C "$GP" push -q -u origin feat/61-kappa
glbranch feat/62-lambda
sed -i 's/^- \[ \] Tick target — #61$/- [ ] Tick target — #62/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: renumber the tick target (Refs #62)" && git -C "$GP" push -q -u origin feat/62-lambda
out=$(glg "" feat/61-kappa feat/62-lambda); rc=$?
expect "gate-ledger: a tick-vs-numbering collision auto-resolves" "0" "$rc"
echo "$out" | grep -qF "auto-resolved: ledger-row-union on docs/PROGRESS.md" &&
  pass "gate-ledger: the ledger auto-resolution is logged with rule and file" ||
  fail "no auto-resolved line for the ledger: $out"
echo "$out" | grep -qF "TRAIN GREEN" &&
  pass "gate-ledger: the resolved train goes GREEN (the union satisfies checks b-d)" ||
  fail "the resolved train is not green: $out"
grep -qF -- '- [x] Tick target — #62' "$GLLOGS/rebase-auto-feat%2F62-lambda-docs%2FPROGRESS%2Emd.txt" &&
  pass "gate-ledger: the keep-beside-logs artifact carries the composed row" ||
  fail "the resolved artifact lacks the composed row"
git -C "$GLGATE" show "train-feat/62-lambda:docs/PROGRESS.md" | grep -qF -- '- [x] Tick target — #62' &&
  pass "gate-ledger: the train head carries the tick AND the new number" ||
  fail "the train head lacks the composed row"

# --- the rebase rule: divergent rewording refuses with exit 3, the branch named -----------
glbranch feat/70-mu
sed -i 's/^- \[ \] Diverge target — #70$/- [ ] Diverge target reworded by mu — #70/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: reword mu (Refs #70)" && git -C "$GP" push -q -u origin feat/70-mu
glbranch feat/71-nu
sed -i 's/^- \[ \] Diverge target — #70$/- [ ] Diverge target reworded by nu — #70/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: reword nu (Refs #71)" && git -C "$GP" push -q -u origin feat/71-nu
out=$(glg "" feat/70-mu feat/71-nu); rc=$?
expect "gate-ledger: a divergent-text collision refuses with exit 3" "3" "$rc"
echo "$out" | tail -n 1 | grep -qF "TRAIN rebase conflict at feat/71-nu" &&
  pass "gate-ledger: the divergent refusal names the branch" ||
  fail "the divergent refusal does not name the branch: $(echo "$out" | tail -n 1)"
echo "$out" | grep -qF "auto-resolve refused: docs/PROGRESS.md" &&
  pass "gate-ledger: the divergent refusal names the ledger file" ||
  fail "the divergent refusal does not name the file: $out"
echo "$out" | grep -q "auto-resolved: ledger-row-union" &&
  fail "the divergent collision must NOT auto-resolve" ||
  pass "gate-ledger: the divergent collision is never auto-resolved"

# --- the rebase rule: the MIXED shape (reword vs tick) also refuses, exit 3 ---------------
glbranch feat/80-xi
sed -i 's/^- \[ \] Mixed target — #80$/- [ ] Mixed target reworded — #80/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: reword xi (Refs #80)" && git -C "$GP" push -q -u origin feat/80-xi
glbranch feat/81-omicron
sed -i 's/^- \[ \] Mixed target — #80$/- [x] Mixed target — #80/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: tick the mixed target (Refs #81)" && git -C "$GP" push -q -u origin feat/81-omicron
out=$(glg "" feat/80-xi feat/81-omicron); rc=$?
expect "gate-ledger: the mixed-shape collision refuses with exit 3" "3" "$rc"
echo "$out" | tail -n 1 | grep -qF "TRAIN rebase conflict at feat/81-omicron" &&
  pass "gate-ledger: the mixed refusal names the branch" ||
  fail "the mixed refusal does not name the branch: $(echo "$out" | tail -n 1)"
echo "$out" | grep -q "auto-resolved: ledger-row-union" &&
  fail "the mixed collision must NOT auto-resolve" ||
  pass "gate-ledger: the mixed collision is never auto-resolved"

# --- the rebase rule: a row MOVED on one side and DELETED on the other refuses -------------
# (review-189 MUST FIX round 3: one side MOVES the row, the other DELETES it — the moving
# side's copy surfaces as a pure INSERTION (a gap flush, a compose region's free line, or a
# foreign slice rider) while the deleting side's file never carries the row again: the
# deleted row came back with status ok, the gate certified the train GREEN and the ledger
# lied on main. The guard reads removal from the FILES (a region-local drop is a MOVE
# artifact when the owning side carries the row elsewhere in its own file) and insertion
# from the walk; the intersection refuses, named.)
#
# This leg drives the SHIPPED CLI — the exact artifact the gate invokes on the stage blobs
# (base = main's ledger, ours/theirs = the two branch versions) — because the stacked-train
# wrapper around these shapes is GIT'S LINE MERGE, not the union: a pure move+delete pair
# merges CLEANLY at the gate (both sides agree on the deletion at the original position;
# the moved copy is uncontested), the union is never invoked, and the resurrection would
# sail through as TRAIN GREEN regardless of the guard (verified: the two-branch fixture
# train goes green pre-fix). The gate-reachable conflict shapes (adjacent moves) are
# already refused by the pre-existing modify/delete classification. The CLI leg pins the
# guard on the reproduction shapes themselves, in the integration environment, through the
# same invocation the gate uses.
GLUNION="$plugin/extension/src/ledger-union.ts"
GLB="$work/gateled-resurrect-base"
GLO="$work/gateled-resurrect-ours"
GLT="$work/gateled-resurrect-theirs"
git -C "$GP" show origin/main:docs/PROGRESS.md >"$GLB"
# direction 1: ours MOVES the tick row to the top of the section, theirs DELETES it
sed -e '/^- \[ \] Tick target — #61$/d' -e 's/^## Core$/## Core\n- [ ] Tick target — #61/' "$GLB" >"$GLO"
cp "$GLB" "$GLT"
sed -i '/^- \[ \] Tick target — #61$/d' "$GLT"
out=$(node "$GLUNION" "$GLB" "$GLO" "$GLT" 2>&1 >/dev/null); rc=$?
expect "gate-ledger: the union CLI refuses the moved-then-deleted row (our side moves) with rc 1" "1" "$rc"
echo "$out" | grep -qF "Tick target" && echo "$out" | grep -qF "resurfaces as an insertion" &&
  pass "gate-ledger: the move-versus-delete refusal names the row and the ambiguity" ||
  fail "the move-versus-delete refusal does not name the row/ambiguity: $out"
# direction 2: the mirrored shape (our side DELETES, their side MOVES to the top) — the
# guard is direction-independent, and the resurrection is refused whichever side moves
cp "$GLB" "$GLO"
sed -i '/^- \[ \] Tick target — #61$/d' "$GLO"
sed -e '/^- \[ \] Tick target — #61$/d' -e 's/^## Core$/## Core\n- [ ] Tick target — #61/' "$GLB" >"$GLT"
out=$(node "$GLUNION" "$GLB" "$GLO" "$GLT" 2>&1 >/dev/null); rc=$?
expect "gate-ledger: the union CLI refuses the mirrored shape (their side moves) with rc 1" "1" "$rc"
echo "$out" | grep -qF "Tick target" &&
  pass "gate-ledger: the mirrored refusal names the row" ||
  fail "the mirrored refusal does not name the row: $out"
rm -f "$GLB" "$GLO" "$GLT"

# --- the train-shape leg (ticket #215): resurrection and duplication on the REAL gate ------
# The shapes git's line merge ABSORBS without any conflict (the #189 round-3 residual risk:
# "detecting deletion-loss after a clean merge is a new gate check"). Shape 1: one branch
# deletes a ledger row, another branch's MOVE hunk re-adds the same row elsewhere — the
# hunks never touch, the union resolver never runs, and the train carries the deleted row.
# Shape 2: opposing moves on cleanly-merging hunks yield TWO copies of one row. Every
# row-level check reads the rows THAT EXIST and stays vacuous on both. Pre-fix evidence:
# both two-branch trains below certify TRAIN GREEN on origin/main's gate (verified during
# the ticket's development — the same shapes on the same fixture); post-fix they redden,
# the resurrection naming the DELETING branch (the per-branch own-range attribution — never
# the cumulative base..train-top comparison, which hides the deletion when the train ends
# up carrying the row again), the duplication naming the branch that raised the count. The
# green companion (append + number-carrying move) stays green — the leg never false-reds
# the legitimate ledger shapes.
TICKROW='- [ ] Tick target — #61'
MIXEDROW='- [ ] Mixed target — #80'

# shape 1 — RESURRECTION: feat/90-res-a deletes the tick row, feat/90-res-b moves it to the
# top of the section; git absorbs the pair (the agreed deletion at the original position,
# the uncontested moved copy) and the train carries the deleted row.
glbranch feat/90-res-a
sed -i "/^- \[ \] Tick target — #61$/d" "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: delete the tick row (Refs #90)" && git -C "$GP" push -q -u origin feat/90-res-a
glbranch feat/90-res-b
sed -i -e "/^- \[ \] Tick target — #61$/d" -e "s/^## Core$/## Core\n$TICKROW/" "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: move the tick row to the top (Refs #90)" && git -C "$GP" push -q -u origin feat/90-res-b
out=$(glg "" feat/90-res-a feat/90-res-b); rc=$?
expect "gate-ledger: a resurrected row is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "resurrection" &&
  pass "gate-ledger: the train-shape leg names the resurrection shape" ||
  fail "the resurrection red does not name the shape: $out"
echo "$out" | grep -qF '"Tick target" (#61)' &&
  pass "gate-ledger: the resurrection red names the row" ||
  fail "the resurrection red does not name the row: $out"
echo "$out" | grep -qF "feat/90-res-a" &&
  pass "gate-ledger: the resurrection red names the DELETING branch" ||
  fail "the resurrection red does not name the deleting branch: $out"
echo "$out" | grep -qF "(branch feat/90-res-b)" &&
  fail "gate-ledger: the resurrection red blames the moving (innocent-hunk) branch" ||
  pass "gate-ledger: the mover is not blamed as the deleting branch"

# shape 2 — DUPLICATION: feat/91-dup-a moves the tick row before Out of scope, feat/91-dup-b
# moves it to the top; the opposing moves merge cleanly and the train carries TWO copies.
glbranch feat/91-dup-a
sed -i -e "/^- \[ \] Tick target — #61$/d" -e "s/^## Out of scope$/$TICKROW\n## Out of scope/" "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: move the tick row down (Refs #91)" && git -C "$GP" push -q -u origin feat/91-dup-a
glbranch feat/91-dup-b
sed -i -e "/^- \[ \] Tick target — #61$/d" -e "s/^## Core$/## Core\n$TICKROW/" "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: move the tick row up (Refs #91)" && git -C "$GP" push -q -u origin feat/91-dup-b
out=$(glg "" feat/91-dup-a feat/91-dup-b); rc=$?
expect "gate-ledger: a duplicated row is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "duplicated requirement" &&
  pass "gate-ledger: the train-shape leg names the duplication shape" ||
  fail "the duplication red does not name the shape: $out"
echo "$out" | grep -qF '"Tick target" (#61) appears 2 times' &&
  pass "gate-ledger: the duplication red names the row and the count" ||
  fail "the duplication red does not name the row/count: $out"
echo "$out" | grep -qF "feat/91-dup-b" &&
  pass "gate-ledger: the duplication red names the branch that raised the count" ||
  fail "the duplication red does not name the duplicating branch: $out"

# the green companion: an appended ticked row (the (b) contract) plus a number-carrying
# move of the Mixed row — the legitimate compaction shape stays GREEN through the leg.
glbranch feat/92-green
sed -i -e "s/^## Out of scope$/- [x] Zeta feature is done — #92\n\n## Out of scope/" \
  -e "/^- \[ \] Mixed target — #80$/d" -e "s/^## Core$/## Core\n$MIXEDROW/" "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: append zeta and move mixed (Refs #92)" && git -C "$GP" push -q -u origin feat/92-green
out=$(glg "" feat/92-green); rc=$?
expect "gate-ledger: the append-plus-move companion is TRAIN GREEN" "0" "$rc"
echo "$out" | grep -qF "ledger ok" &&
  pass "gate-ledger: the companion's ledger step reports ok (the leg ran, not skipped)" ||
  fail "no ledger ok line on the companion: $out"
git -C "$GP" checkout -q main

# --- the chain-build failure path leaks no temp file (review-215 SHOULD FIX) ------------
# The shape-chain builder calls mktemp once per stacked branch, before any verdict runs.
# A mktemp failure there used to `return 1` past the `$base_file` cleanup further down:
# one temp file leaked per red run.

# The fixture mktemp stand-in arms on CONTENT, not on a call ordinal (review-215
# follow-up): the leg writes an arm file just before invoking the gate, and the stand-in
# fails the first mktemp call that finds a handed-out temp already holding
# $MKTEMP_SHIM_SIG — the ledger's signature row, a snapshot's mark — while the MOST
# RECENT handout sits unused (empty) or consumed-and-removed (gone). Under the current
# gate that is the chain builder's first call: the base-file temp holds the signature,
# and leg (d)'s stderr temp was queried and removed before the chain loop starts. There
# is no ordinal to shift. A mktemp call added before the base snapshot cannot redirect
# the injection. If a future geometry ever defeats the arming, the `.fired` assertion
# below fails loudly instead of passing vacuously.
# The stand-in is scoped to this one gate run through PATH. The leg pins the contract:
# the run stays RED and names the cause, no temp file survives it, and the injection
# demonstrably fired. Pre-fix evidence: the base-file temp remained afterwards;
# post-fix: none remains.
GKM="$work/gatemktemp"
mkdir -p "$GKM"
cat >"$GKM/mktemp" <<'EOF'
#!/usr/bin/env bash
# Fixture mktemp stand-in — NOT a loop script, a test fixture for the leg below.
# Hands out $MKTEMP_SHIM_DIR/tmp.<n>. The arm file in $MKTEMP_SHIM_DIR arms it; the leg
# touches it just before invoking the gate. While armed and unfired, the stand-in fails
# the first call that finds a handed-out temp already holding $MKTEMP_SHIM_SIG (the
# ledger's signature row) while the MOST RECENT handout is empty (unused) or gone
# (consumed and removed): the chain builder's first mktemp, reached after the base
# snapshot and leg (d)'s removed stderr temp. No call ordinals. Fires at most once;
# .fired records the shot. Unarmed or fired, it is a plain mktemp.
d="$MKTEMP_SHIM_DIR"
n=$(cat "$d/.count" 2>/dev/null) || n=
case "$n" in ''|*[!0-9]*) n=0 ;; esac
n=$((n + 1))
printf '%s' "$n" >"$d/.count"
if [ -f "$d/arm" ] && [ ! -f "$d/.fired" ]; then
  sig_seen=no; i=1
  while [ "$i" -lt "$n" ]; do
    p="$d/tmp.$i"
    if [ -f "$p" ] && grep -qF -- "$MKTEMP_SHIM_SIG" "$p" 2>/dev/null; then
      sig_seen=yes
    fi
    i=$((i + 1))
  done
  prev="$d/tmp.$((n - 1))"
  if [ "$sig_seen" = yes ] && { [ ! -e "$prev" ] || [ ! -s "$prev" ]; }; then
    : >"$d/.fired"
    printf 'mktemp: injected failure (test fixture)\n' >&2
    exit 1
  fi
fi
f="$d/tmp.$n"
: >"$f"
printf '%s\n' "$f"
EOF
chmod +x "$GKM/mktemp"
glbranch feat/93-tmpfail
echo "a line" >>"$GP/src.txt"
git -C "$GP" commit -q -am "chore: fixture work for the chain-failure leg (Refs #215)"
git -C "$GP" push -q -u origin feat/93-tmpfail
rm -f "$GKM"/tmp.* "$GKM/.count" "$GKM/.fired" "$GKM/arm"
touch "$GKM/arm" # the leg arms the stand-in immediately before the gate invocation
out=$(cd "$GP" && env FAKE_GH_DIR="$GL" MULTIPI_GATE_SCRUB_POLICY_SHIMS=0 \
  MKTEMP_SHIM_DIR="$GKM" MKTEMP_SHIM_SIG='Delta feature is done — #11' \
  PATH="$GKM:$PATH" \
  bash "$plugin/scripts/gate-train.sh" feat/93-tmpfail) 2>&1
rc=$?
[ -f "$GKM/.fired" ] &&
  pass "gate-ledger: the content-armed injection fired on the chain build" ||
  fail "the injected mktemp failure never fired — the arming missed the chain builder: $out"
expect "gate-ledger: a failed chain build is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "cannot build the train-shape chain" &&
  pass "gate-ledger: the chain-build failure names its cause" ||
  fail "the chain-build red does not name the cause: $out"
residue=$(find "$GKM" -maxdepth 1 -name 'tmp.*' | wc -l | tr -d '[:space:]')
expect "gate-ledger: the chain-build failure leaves no temp residue" "0" "$residue"
git -C "$GP" checkout -q main

# --- prose-lint.sh: the STE-lite prose lint CLI (ticket #204) -------------------
# The engine is extension/src/prose.ts; the CLI drives it through node (the repo's
# one-shot pattern). Pinned here — through the SHIPPED CLI, the artifact the gate
# will invoke: the rc contract (0 clean · 1 findings · 2 usage or config), the output
# shape `<file>:<line>: <rule>: <quote>`, the --diff NEW-TEXT-ONLY contract (a bad
# sentence untouched against the base stays silent; a reworded one surfaces at its
# own line) and the `prose: false` off-switch. fake-gh plays no part; the config is
# the fixture repo's own .devloop.json (backed up and restored, the polish-tail rule).
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP prose-lint section (node not found; the engine cannot run)"
else
  BADLINE='Old bad sentence with enough filler words to push the count well past the buffered sentence limit that the linter enforces yes ok indeed it keeps going and going far beyond the buffer indeed.'
  printf 'First line is clean prose here.\n%s\n' "$BADLINE" >prose-fixture.md
  git add prose-fixture.md && git commit -q -m "test: the prose lint fixture (Refs #204)"
  cp .devloop.json "$work/.smoke-prose-backup"
  printf '{"prose": {}}' >.devloop.json # the explicit opt-in (#417): prose ON, 25/6 caps with the #414 buffer
  # Whole-file lint: the bad sentence is line 2 — long-sentence (over the buffered limit).
  out=$(bash "$plugin/scripts/prose-lint.sh" prose-fixture.md 2>&1); rc=$?
  expect "prose-lint exits 1 on findings" "1" "$rc"
  echo "$out" | grep -q "^prose-fixture.md:2: long-sentence: " &&
    pass "the long-sentence finding names file, line and rule" ||
    fail "the long-sentence finding is missing from the output: $out"
  # Clean text: rc 0, silent.
  printf 'Short clean prose here. Another short clean sentence.\n' >prose-clean.md
  out=$(bash "$plugin/scripts/prose-lint.sh" prose-clean.md 2>&1); rc=$?
  expect "prose-lint exits 0 on clean text" "0" "$rc"
  [ -z "$out" ] && pass "the clean run is silent" || fail "the clean run printed: $out"
  # Usage: no files is a named usage error (rc 2).
  out=$(bash "$plugin/scripts/prose-lint.sh" 2>&1); rc=$?
  expect "prose-lint with no args is a usage error" "2" "$rc"
  echo "$out" | grep -qF "usage: prose-lint.sh" && pass "the usage line is printed" ||
    fail "no usage line: $out"
  # The off-switch: `prose: false` checks nothing, says nothing.
  printf '{"prose": false}' >.devloop.json
  out=$(bash "$plugin/scripts/prose-lint.sh" prose-fixture.md 2>&1); rc=$?
  expect "prose false is the off-switch (rc 0 on the bad file)" "0" "$rc"
  [ -z "$out" ] && pass "the off-switch is silent" || fail "the off-switch printed: $out"
  mv "$work/.smoke-prose-backup" .devloop.json
  # --diff: NEW text only. The base holds the bad sentence; a clean line is appended
  # and committed — the bad text is untouched against the base, so it stays silent.
  PLBASE=$(git rev-parse HEAD)
  printf 'A brand new clean sentence appended at the end.\n' >>prose-fixture.md
  git add prose-fixture.md && git commit -q -m "test: append a clean line (Refs #204)"
  out=$(bash "$plugin/scripts/prose-lint.sh" --diff "$PLBASE" prose-fixture.md 2>&1); rc=$?
  expect "diff mode: untouched bad text stays rc 0" "0" "$rc"
  [ -z "$out" ] && pass "diff mode is silent on untouched text" ||
    fail "diff mode spoke about untouched text: $out"
  # A reworded bad sentence counts as changed (any of its lines changed) — rc 1 at
  # the sentence's own line, measured against the commit before the reword.
  sed -i 's/Old bad sentence with/Old bad sentence now with/' prose-fixture.md
  git add prose-fixture.md && git commit -q -m "test: reword the fixture line (Refs #204)"
  out=$(bash "$plugin/scripts/prose-lint.sh" --diff "$(git rev-parse HEAD~1)" prose-fixture.md 2>&1); rc=$?
  expect "diff mode: a reworded bad sentence is rc 1" "1" "$rc"
  echo "$out" | grep -q "^prose-fixture.md:2: long-sentence: " &&
    pass "diff mode names the changed sentence at its own line" ||
    fail "diff mode output: $out"
  # Nothing changed against the tip: rc 0.
  out=$(bash "$plugin/scripts/prose-lint.sh" --diff HEAD prose-fixture.md 2>&1); rc=$?
  expect "diff mode: no change against the base is rc 0" "0" "$rc"
fi

git -C "$GP" checkout -q main
cd "$work/project" || exit 1

# --- decision.sh: the append-only journal writer (ticket #211) ---------------------
# Pinned through the SHIPPED script (the artifact the prompts name): the rc contract
# (0 appended · 1 refused · 2 usage or config), the seam-dated entry at the end of
# docs/DECISIONS.md with the old bytes kept a prefix, the byte-unchanged journal on a
# refusal, and the configured decision_words budget. fake-gh plays no part; the config
# is the fixture repo's own .devloop.json (backed up and restored, the polish-tail
# rule); the journal is restored afterwards (the appended entries are uncommitted).
# Every leg pins MULTIPI_CHILD off: an ad-hoc run from a stamped session must not
# turn the rc-0 legs into the #281 child refusal. The child legs (main-checkout
# refusal, worktree append) live in tests/unit/decision.test.ts.
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP the decision.sh section (node not found; the engine cannot run)"
else
  DSHAPE="$plugin/scripts/decision.sh"
  DEC_JOURNAL=docs/DECISIONS.md
  cp .devloop.json "$work/.smoke-decision-backup"
  cp "$DEC_JOURNAL" "$work/.smoke-dec-before"

  # Append: the seam date, the entry at the end, the old bytes a prefix, rc 0.
  before_size=$(wc -c <"$work/.smoke-dec-before")
  out=$(MULTIPI_DECISION_NOW=2030-01-01 env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 "Pick the simplest option." 2>&1); rc=$?
  echo "$out"
  expect "decision.sh appends with the seam date" "0" "$rc"
  tail -n 1 "$DEC_JOURNAL" | grep -qxF -- '- 2030-01-01 — #99 Pick the simplest option.' &&
    pass "the appended entry carries the seam date and the journal grammar" ||
    fail "the appended entry is wrong: $(tail -n 1 "$DEC_JOURNAL")"
  head -c "$before_size" "$DEC_JOURNAL" | cmp -s - "$work/.smoke-dec-before" &&
    pass "the old journal bytes stay a prefix after the append" ||
    fail "the append touched the old bytes"
  cp "$DEC_JOURNAL" "$work/.smoke-dec-snap"

  # Refusal: an over-limit sentence — rc 1, the finding printed, the journal byte-unchanged.
  out=$(MULTIPI_DECISION_NOW=2030-01-02 env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 "The buffered engine flags any sentence over thirty words and this entry carries one to prove the prose lint still refuses a bad entry after the banned list left the engine." 2>&1); rc=$?
  echo "$out"
  expect "decision.sh refuses an over-limit entry with rc 1" "1" "$rc"
  echo "$out" | grep -qF "long-sentence" &&
    pass "the refusal prints the prose finding" ||
    fail "no finding printed: $out"
  cmp -s "$DEC_JOURNAL" "$work/.smoke-dec-snap" &&
    pass "the journal is byte-unchanged after the refusal" ||
    fail "the refusal touched the journal"

  # Usage: the rc-2 shapes leave the journal untouched.
  usage_shapes=(
    "add"
    "add --ticket"
    "add --ticket abc Pick the simplest option."
    "remove --ticket 99 Pick the simplest option."
  )
  for shape in "${usage_shapes[@]}"; do
    # shellcheck disable=SC2086 # the shape is intentionally word-split into arguments
    out=$(MULTIPI_DECISION_NOW='' env -u MULTIPI_CHILD bash "$DSHAPE" $shape 2>&1); rc=$?
    expect "decision.sh usage error: $shape" "2" "$rc"
    cmp -s "$DEC_JOURNAL" "$work/.smoke-dec-snap" || fail "the usage error touched the journal: $shape"
  done
  # Empty text and a multi-line text are usage errors too.
  out=$(MULTIPI_DECISION_NOW='' env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 "" 2>&1); rc=$?
  expect "decision.sh refuses empty text with rc 2" "2" "$rc"
  out=$(MULTIPI_DECISION_NOW='' env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 $'two\nlines' 2>&1); rc=$?
  expect "decision.sh refuses a multi-line text with rc 2" "2" "$rc"
  # A malformed seam date is a usage error, not a silent default: a bad date would
  # poison the journal's order.
  out=$(MULTIPI_DECISION_NOW=yesterday env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 "Pick the simplest option." 2>&1); rc=$?
  expect "decision.sh refuses a malformed seam date with rc 2" "2" "$rc"
  cmp -s "$DEC_JOURNAL" "$work/.smoke-dec-snap" &&
    pass "every usage error leaves the journal untouched" ||
    fail "a usage error touched the journal"

  # The configured budget: decision_words 5 refuses a longer entry, accepts a shorter.
  printf '{"prose": {"decision_words": 5}}' >.devloop.json
  out=$(MULTIPI_DECISION_NOW=2030-01-03 env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 "alpha beta gamma delta epsilon" 2>&1); rc=$?
  echo "$out"
  expect "the configured decision_words budget refuses with rc 1" "1" "$rc"
  echo "$out" | grep -qF "over the prose.decision_words budget" &&
    pass "the refusal names the budget" ||
    fail "the refusal does not name the budget: $out"
  cmp -s "$DEC_JOURNAL" "$work/.smoke-dec-snap" &&
    pass "the journal is byte-unchanged after the budget refusal" ||
    fail "the budget refusal touched the journal"
  out=$(MULTIPI_DECISION_NOW=2030-01-03 env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 "alpha beta" 2>&1); rc=$?
  expect "an entry under the budget appends" "0" "$rc"

  # Restore the fixture: the config back, the journal back to its committed state.
  mv "$work/.smoke-decision-backup" .devloop.json
  git checkout -q -- "$DEC_JOURNAL"
  rm -f "$work/.smoke-dec-before" "$work/.smoke-dec-snap"
fi
smoke_part_done
