#!/usr/bin/env bash
# Gate a batch of ready branches with ONE full run of the project's checks (a merge train).
#
# Usage: gate-train.sh <branch> [<branch> ...]          (branches in merge order)
#
# In the gate worktree, stacks each <remote>/<branch> on the latest <remote>/<base> in order, keeping each
# branch's stacked head as train-<branch>. Each branch folds in as its NET DELTA — `git merge --squash`
# against the stack, committed as ONE commit (ticket #425): the merge machinery reads the history graph,
# never a commit replay, so a branch carrying a merge commit of the base stacks like any other, and the
# contradictory hunks a merge commit replayed onto its own parent's line produced are gone by
# construction. Then it runs every check
# of .devloop.json "checks" once on the top of the stack (ticket #288): the checks that are not marked
# `serial: true` run in PARALLEL, each keeping its own log file; heavy checks still take their slot through
# heavy.sh, so the machine-wide slot limit and memory cap apply; a `serial: true` check runs alone, after
# the parallel set drains; a check carrying `stall_minutes` is stopped when its log goes quiet for that
# long (the whole process group is killed, rc 124) without stopping the others. The report lines keep the
# config order and the same shape as the old sequential runner, and the result waits for every check.
# Whenever docs.prd is set a BUILT-IN check named `ledger`
# runs on the stacked train too (ticket #189, spec 2026-12-12-spec-ledger §5): the ledger parses and is
# present fail-closed, every train-ticket row is ticked, no base-ticked row is unticked on the train,
# no row is ticked whose ticket is neither in the train nor merged on the tracker, and the train-shape
# leg (ticket #215) catches the shapes git's line merge absorbs without any conflict — a row a branch
# deleted that the train carries again (resurrection), and one row duplicated on the train — measured
# over each branch's OWN stacked range; its output lands in
# $logs/train-ledger.log (the same per-check log pattern) and on the gate output, a red step joins the
# failing list, and docs.prd unset skips it with one line in BOTH places. Only an explicit `prose` block
# (never an absent one — #417) runs a BUILT-IN check named `prose` on the stacked train (ticket #206, spec
# 2026-12-13-plain-language §4.2): scripts/prose-lint.sh --diff <base> on the files of `prose.paths` the
# train changes (the selector is prose-gate.ts — off | on + files | err); a finding reddens the train
# (`prose` in the failing list, the finding lines in $logs/train-prose.log), the check runs DIRECTLY
# (never through heavy.sh), and an absent block or `prose: false` removes it entirely — no line, no log file.
# Files under `docs/archive/` are skipped from the lint set (ticket #213): the compaction
# archive holds verbatim old journal text, and the skip is that directory and nothing
# else. Whenever the
# config's `prose` block is not `false` a BUILT-IN check named `decisions` runs on the stacked train too
# (ticket #211, spec 2026-12-13-plain-language §7.1): the journal — the RESOLVED
# docs.decisions path (default docs/DECISIONS.md, ticket #274) — is append-only —
# green exactly when the train's change to it only adds lines at the end, red naming the first changed
# old line otherwise; `prose: false` removes it entirely like the prose step; its output lands in
# $logs/train-decisions.log and a red step joins the failing list. Whenever the config's
# `prose` block is not `false` and the resolved journal exists on the train, an in-gate
# journal compaction step runs BEFORE every check (ticket #280): when the stacked journal
# is OVER the `prose.decision_entries` trigger (default 100),
# `scripts/docs-archive.sh journal --apply` compacts it to the `prose.decision_keep` floor
# (default 40) as ONE extra commit on the stacked train, and the `decisions` step then
# verifies the reconstruction. A failed compaction reddens the train (`compact` joins the
# failing list); `prose: false` removes the step entirely — no line, no log file.
# The gate's own git work and every check run with
# the dogfood policy-shim dirs SCRUBBED from PATH (entries whose git or gh is an interpreted
# script, 2-byte `#!` magic — ticket #70, authority separation); the seam
# MULTIPI_GATE_SCRUB_POLICY_SHIMS controls it (default 1 = scrub; 0 restores the armed PATH).
# When the scenario store is on (dark-factory spec §5), the
# scenario stage (scenario-stage.sh) then runs on the train top: a red stage is TRAIN RED (no record), the
# stage's exit 2 propagates as the gate's exit 2, and a failed check prints `scenarios skipped` instead.
# Every terminal path also records the LAST-GATE ARTIFACT <state>/gate-last.txt (one line:
# `result=green|red ts=<ms> detail=<failing-checks|gate_setup|scenarios|-> logdir=<logs> branches=<csv>`) — the
# board's "last gate" source (ticket #103); the branches field (ticket #176) names the train's
# branches (the conflict branch INCLUDED — it is stacked when the record is written) so the
# stop-gate and the board can represent the TRAIN state; additive, it carries no new exit-code
# contract.
# A GREEN run also writes the PER-TRAIN ledger entry (ticket #251): <state>/trains/<ts>-<key>.txt —
# the train-green.txt rows plus the base oid in field 5. merge-train.sh accepts against the
# ledger, so another train's gate run can no longer destroy this train's mergeability.
# train-green.txt stays the global last-green record (board, stop-gate, dependency check)
# and the fallback acceptance for a train gated before the ledger existed.
#
# A `dl/maint-*` branch is the maintenance lane (ticket #283): a branch a loop SCRIPT
# wrote alone for a job no ticket carries — `scripts/maint-branch.sh` is its only
# writer. The gate refuses one whose commits on the base are not exactly ONE carrying
# the writer trailer `Maintenance-Branch: <branch>` (rc 2, before any stacking — a
# hand-made branch never joins a train). A genuine lane branch stacks and runs every
# check like any other, and merges with no ticket to label or close.
#
# Exit: 0 TRAIN GREEN (recorded for merge-train.sh), 1 TRAIN RED (includes gate_setup failure),
# 2 usage/config (includes a stage usage/config error and a dl/maint-* branch the writer
# did not write), 3 rebase conflict (the output names the branch:
# drop it from the train, rebase it after the others merge).
set -u
# Pure-bash bootstrap (no dirname, no pwd(1)): a PATH the scrub below empties entirely
# carries no coreutils, and the named dl_die must still be reachable (ticket #67).
# The cd runs in a SUBSHELL — the script's cwd must stay where the operator called it.
case "${BASH_SOURCE[0]}" in
  */*) _sd=${BASH_SOURCE[0]%/*} ;;
  *) _sd=. ;;
esac
scripts_dir=$(cd -- "$_sd" && printf '%s' "$PWD")
# shellcheck source=lib/common.sh
. "$scripts_dir/lib/common.sh"

[ $# -gt 0 ] || dl_die "usage: gate-train.sh <branch> [<branch> ...]"

# --- policy-shim PATH scrub (ticket #70, authority separation) ----------------------
# The dogfood policy shims protect the loop's SESSIONS; they must never veto the loop's
# own verification. Rebuild PATH dropping every entry whose git or gh is an INTERPRETED
# script (2-byte `#!` magic — dl_scrub_policy_shims, lib/common.sh) BEFORE any git work
# of the gate (config load, worktree setup, stacking, checks, stage). Seam
# MULTIPI_GATE_SCRUB_POLICY_SHIMS: default 1 (scrub); 0 restores the armed PATH for
# tests that exercise the armed posture.
if [ "${MULTIPI_GATE_SCRUB_POLICY_SHIMS:-1}" != 0 ]; then
  PATH=$(dl_scrub_policy_shims "$PATH")
  # Named error, not a downstream command-not-found cascade (review of #70 r1): the
  # bootstrap and the scrub are pure shell, so this is reachable even with PATH gone.
  [ -n "$PATH" ] || dl_die "policy-shim scrub emptied PATH (every entry carried an interpreted git or gh — nothing left to run)"
  export PATH
fi

# --- per-run temp directory (ticket #390) -------------------------------------------------
# Every temp file the gate creates lives under this ONE directory, and the traps remove
# it on EVERY terminal path — a normal exit, a dl_die, or a stop signal — so a killed
# run (the fixture's --gate-timeout bound, ticket #340; an operator Ctrl-C) leaves
# nothing behind in TMPDIR. Before this directory the gate's bare mktemp files survived
# a timeout kill at unlucky timings, and the next run's cleanup tripped over them.
# It sits AFTER the PATH scrub on purpose: a kill during the scrub finds no directory
# yet (nothing to leak), and a kill after it sees the stable scrubbed PATH — a kill
# mid-scrub would otherwise leave PATH half-assigned and the cleanup's rm unreachable
# (review of #390). The pid-derived name is assigned BEFORE the traps and the mkdir:
# a kill at ANY point after the traps are installed finds the variable set, so no
# birth window can strand the directory. (A mktemp capture lags the creation by one
# scheduling quantum — the very window this closes; a stale same-pid directory
# refuses by name instead — and the refused run's EXIT trap sweeps it too, safe
# because a live process cannot share this run's pid, so the directory has no
# live owner. The mkdir's success itself proves coreutils is present, rm
# included.) The traps answer every stop signal this script controls; SIGKILL cannot
# be trapped — the timeout's KILL backstop fires only when TERM went unanswered for
# the whole kill-after window, and no path below leaves TERM unanswered. The late
# traps (check execution) replace these and route through gate_stop_runners, which
# removes the same directory.
GT_TMP=""
# Invoked via the traps below (trap-by-name; shellcheck cannot trace it — the same
# disable gate_stop_runners carries further down).
# shellcheck disable=SC2329
gt_remove_run_temp() { [ -n "$GT_TMP" ] && rm -rf "$GT_TMP"; }
trap gt_remove_run_temp EXIT
trap 'gt_remove_run_temp; exit 143' INT TERM HUP
GT_TMP="${TMPDIR:-/tmp}/gate-train.$$"
mkdir -m 700 "$GT_TMP" || dl_die "cannot create the gate's temp directory $GT_TMP — remove a stale one and rerun"

dl_load_config required
count=$(cfg_len checks)
[ "$count" -gt 0 ] || dl_die "no \"checks\" in $DL_CONFIG"

# check_field INDEX FIELD DEFAULT: a field of checks[INDEX]; a plain string entry is its own command.
check_field() {
  local entry
  entry=$(cfg "checks.$1" "")
  case "$entry" in
    "{"*) cfg "checks.$1.$2" "$3" ;;
    *) if [ "$2" = command ]; then printf '%s\n' "$entry"; else printf '%s\n' "$3"; fi ;;
  esac
}

# --- duplicate check names (ticket #309): the config contract, refused at load ----------
# A check's name identifies its report line — and (pre-#309) its log: two checks sharing
# a name made the parallel runner write ONE log from two processes at the same time, so
# lines interleaved and the summary extraction read mixed output. The gate verdict could
# then be wrong in either direction. The contract (config.ts loadConfig refuses the same
# config): names are unique. Fail fast, before any stacking or check runs, naming every
# duplicate and the 1-based positions of its checks.
declare -A check_positions=()
declare -a check_names=()
for ((i = 0; i < count; i++)); do
  cname=$(check_field "$i" name "check-$((i + 1))")
  check_names[i]=$cname
  prev_pos=${check_positions["$cname"]-}
  if [ -n "$prev_pos" ]; then check_positions["$cname"]="$prev_pos, $((i + 1))"; else check_positions["$cname"]=$((i + 1)); fi
done
dups=""
for ((i = 0; i < count; i++)); do
  pos=${check_positions["${check_names[i]}"]}
  case "$pos" in *,*) ;; *) continue ;; esac
  [ "${pos%%,*}" = "$((i + 1))" ] || continue # emit each duplicate once, at its first position
  dups="${dups:+$dups; }duplicate check name \"${check_names[i]}\" at positions $pos"
done
[ -z "$dups" ] || dl_die "$dups — every check needs a unique name"

gate=$(dl_ensure_gate_worktree) || exit 2
logs=$(dl_logs_dir)
mkdir -p "$logs" "$DL_STATE" || dl_die "cannot create $logs"
train_file=$(dl_train_file)
rm -f "$train_file"
last_file="$DL_STATE/gate-last.txt"

# --- the spec ledger surface (ticket #189) -----------------------------------------------
# docs.prd SET arms the built-in `ledger` check and the ledger-row-union rebase rule;
# docs.prd unset ⇒ both dormant (the check skips with one line, never a silent no-op).
# The surface resolves through the ONE resolver (vars-cli path) from the MAIN worktree's
# config — the same single source ledger.sh, the doctor and the stage read. LEDGER_MODE:
# dormant | active (LEDGER_REL = the repo-relative ledger path) | error (the check
# reddens naming LEDGER_ERR — an undeterminable ledger is never a green light).
LEDGER_MODE=dormant
LEDGER_REL=""
LEDGER_ERR=""
LEDGER_UNION=""
LEDGER_SHAPE=""
if [ -n "$(cfg docs.prd "")" ]; then
  if ! ledger_src=$(dl_ext_src 2>/dev/null); then
    LEDGER_MODE=error
    LEDGER_ERR="the extension source (vars-cli.ts) was not found — the docs keys cannot resolve"
  elif ! command -v node >/dev/null 2>&1; then
    LEDGER_MODE=error
    LEDGER_ERR="node is not installed — the docs keys cannot resolve"
  else
    # stderr is a SEPARATE stream: the config parser's fallback warnings (console.warn)
    # must never pollute the resolved paths (the doctor's dec_err idiom, ticket #274 —
    # these two captures carried the 2>&1 pollution shape until ticket #292).
    led_err=$(mktemp "$GT_TMP/lederr.XXXXXX") || led_err=/dev/null
    lprd=$(cd "$DL_ROOT" && node "$ledger_src/vars-cli.ts" path docs.prd 2>"$led_err")
    lrc=$?
    if [ "$lrc" -ne 0 ]; then
      LEDGER_MODE=error
      LEDGER_ERR=$(dl_first_err "$led_err" | sed 's/^multipi: //')
      [ -n "$LEDGER_ERR" ] || LEDGER_ERR="the docs.prd path resolver failed (rc $lrc)"
    elif [ -z "$lprd" ]; then
      : # docs.prd configured but empty — the resolver's off: dormant
    else
      lled=$(cd "$DL_ROOT" && node "$ledger_src/vars-cli.ts" path docs.ledger 2>"$led_err")
      llrc=$?
      if [ "$llrc" -ne 0 ]; then
        LEDGER_MODE=error
        LEDGER_ERR=$(dl_first_err "$led_err" | sed 's/^multipi: //')
        [ -n "$LEDGER_ERR" ] || LEDGER_ERR="the docs.ledger path resolver failed (rc $llrc)"
      elif [ -z "$lled" ]; then
        LEDGER_MODE=error
        LEDGER_ERR="docs.ledger did not resolve although docs.prd is set"
      else
        case "$lled" in
          "$DL_ROOT"/*)
            LEDGER_MODE=active
            LEDGER_REL=${lled#"$DL_ROOT"/}
            [ -f "$ledger_src/ledger-union.ts" ] && LEDGER_UNION="$ledger_src/ledger-union.ts"
            # The train-shape leg (ticket #215): the same stale-source fail-closed posture
            # as the prose selector — a missing module reddens the check, never skips it.
            [ -f "$ledger_src/ledger-train.ts" ] && LEDGER_SHAPE="$ledger_src/ledger-train.ts"
            ;;
          *)
            LEDGER_MODE=error
            LEDGER_ERR="docs.ledger resolves outside the repository ($lled) — the ledger must ride a branch inside it"
            ;;
        esac
      fi
    fi
    if [ "$led_err" != /dev/null ]; then rm -f "$led_err"; fi
  fi
fi

# --- the decisions-journal surface (ticket #274) -----------------------------------------
# docs.decisions (default docs/DECISIONS.md) resolves through the ONE resolver (vars-cli
# path docs.decisions) from the MAIN worktree's config — the same single source the
# writer, the doctor and docs-archive read. DECISIONS_MODE: active (DECISIONS_REL = the
# repo-relative journal path, DECISIONS_ARCH = the archive dir beside it) | error (the
# decisions check reddens naming DECISIONS_ERR — an undeterminable journal path is never
# a green light — and no conflict rule covers the journal).
DECISIONS_MODE=active
DECISIONS_REL=""
DECISIONS_ERR=""
DECISIONS_ARCH=""
if ! command -v node >/dev/null 2>&1; then
  DECISIONS_MODE=error
  DECISIONS_ERR="node is not installed — the decisions journal path cannot resolve"
elif ! dec_src=$(dl_ext_src 2>/dev/null); then
  DECISIONS_MODE=error
  DECISIONS_ERR="the extension source (vars-cli.ts) was not found — the decisions journal path cannot resolve"
else
  # stderr is a SEPARATE stream: the config parser's fallback warnings (console.warn)
  # must never pollute the resolved path (the doctor's dec_err idiom).
  dec_err=$(mktemp "$GT_TMP/decerr.XXXXXX") || dec_err=/dev/null
  dec_abs=$(cd "$DL_ROOT" && node "$dec_src/vars-cli.ts" path docs.decisions 2>"$dec_err"); dec_rc=$?
  if [ "$dec_rc" -ne 0 ]; then
    DECISIONS_MODE=error
    DECISIONS_ERR=$(dl_first_err "$dec_err" | sed 's/^multipi: //')
    [ -n "$DECISIONS_ERR" ] || DECISIONS_ERR="the decisions journal path resolver failed (rc $dec_rc)"
  else
    case "$dec_abs" in
      "$DL_ROOT"/*)
        DECISIONS_MODE=active
        DECISIONS_REL=${dec_abs#"$DL_ROOT"/}
        dec_jdir=$(dirname "$DECISIONS_REL")
        [ "$dec_jdir" = "." ] && dec_jdir=""
        DECISIONS_ARCH="${dec_jdir:+$dec_jdir/}archive"
        ;;
      /*)
        DECISIONS_MODE=error
        DECISIONS_ERR="docs.decisions resolves outside the repository ($dec_abs) — the journal must ride a branch inside it"
        ;;
      *)
        DECISIONS_MODE=error
        DECISIONS_ERR="docs.decisions resolved to an unexpected form ($dec_abs)"
        ;;
    esac
  fi
  if [ "$dec_err" != /dev/null ]; then rm -f "$dec_err"; fi
fi
# An undeterminable journal path leaves the archive dir undeterminable too (ticket #294):
# fall back to the DEFAULT archive dir — the one location the loop can name without the
# resolver — so verbatim archive text is never linted (the train stays red via the
# decisions check, fail-closed). The skip stays pinned to THE directory: the same text at
# any other path still reddens the check (the #206 section's leg 6).
if [ "$DECISIONS_MODE" = error ] && [ -z "$DECISIONS_ARCH" ]; then
  DECISIONS_ARCH="docs/archive"
fi

# The train's branch names in stacking order (ticket #176): filled BEFORE each branch stacks,
# so a rebase-conflict record names the conflicting branch too — "the current/last train".
stacked=()
# gate_record RESULT DETAIL [BRANCHES] — write the last-gate artifact (ticket #103, extended by
# #176): the board and the stop-gate read it, nothing else consumes it. tmp+rename so a
# concurrent read never sees a torn line. BRANCHES: comma-separated names appended as the
# additive `branches=` field.
gate_record() {
  local ts br=""
  ts=$(date +%s%3N)
  [ $# -ge 3 ] && [ -n "$3" ] && br=" branches=$3"
  printf 'result=%s ts=%s detail=%s logdir=%s%s\n' "$1" "$ts" "$2" "$logs" "$br" >"$last_file.tmp.$$" && mv "$last_file.tmp.$$" "$last_file"
}
# stacked_csv — the stacked branches, comma-separated (the branches= field).
stacked_csv() {
  local IFS=,
  printf '%s' "${stacked[*]-}"
}
cd "$gate" || exit 2

git fetch -q --prune "$DL_REMOTE" || dl_die "git fetch $DL_REMOTE failed"
git rebase --abort >/dev/null 2>&1
git merge --abort >/dev/null 2>&1
git checkout -q --detach "$DL_REMOTE/$DL_BASE" || dl_die "cannot check out $DL_REMOTE/$DL_BASE"

base_ref="$DL_REMOTE/$DL_BASE"
records=""
# The record's per-branch facts (the train record's fields 2 and 3): the remote head at
# gate time and the stacked head. The compaction step (ticket #280) rewrites the TOP
# branch's stacked head when the gate adds a compaction commit on the stack.
stack_src=()
stack_gated=()

# --- codified conflict rules (ticket #134) -------------------------------------
# The stacking merge auto-resolves a conflict only when EVERY unmerged file is covered by
# a deterministic rule; a single uncovered file refuses exactly as before (exit 3,
# branch named). The rules:
#   the resolved docs.decisions path (default docs/DECISIONS.md, ticket #274) —
#     decisions-chronological-union: keep both additions, ordered by
#     the date line (`- YYYY-MM-DD …`), the lower train branch breaking ties; entries
#     already present in the shared context collapse (union, not concatenation) — and a
#     context entry that the upper side rewrote to a same-dated amendment is dropped
#     together with its stale twin (modify-vs-append, ticket #145 folded into #134):
#     the upper side's final line survives, a stale duplicate never does. ONLY in the
#     tail-append shape: if either side deviates from BASE above the base's last
#     dated-entry line (a mid-file divergence), the file is UNCOVERED and the whole
#     conflict refuses exactly as an uncovered file (ticket #154) — the re-emit sorts
#     the dated entries and pushes the non-entry remainder to the tail, reordering
#     body content (a section header landed at the tail of the 2026-11-30 feat/134
#     rebase) instead of refusing.
#   tests/smoke.sh and tests/smoke-parts/* — smoke-additive-both: an additive hunk on
#     either side survives (`git merge-file --union` keeps both, in file order, lower
#     branch first). The part directory joined in #326: two smoke-area branches each
#     adding parts collide on the shared manifest (the part files themselves stack
#     cleanly), and the union keeps both sides' lines.
#   the resolved docs.ledger path (when docs.prd is set) — ledger-row-union: the spec
#     ledger's rows compose — every row of both sides survives, a row one side ticked is
#     ticked, a row one side numbered keeps its number; anything else (row text changed
#     on both sides, two different numbers, a modify/delete inside the region) is a
#     semantic conflict and the whole conflict refuses with the branch named. The union
#     itself lives in extension/src/ledger-union.ts (pure node, unit-tested);
#     a delete/modify shape never reaches it (the missing-stage refusal above).
# Each resolution is logged `auto-resolved: <rule> on <file>` (the gate output) and
# the resolved file is kept beside the gate logs. An uncovered file, or one with no
# stage blob at all, refuses exactly as before. Only a missing BASE stage (add/add)
# resolves against an empty side; a missing ours/theirs stage is a deletion
# (delete/modify, modify/delete) and refuses exactly like an uncovered file — a
# codified rule never swallows a deletion.

RULE_DECISIONS="decisions-chronological-union"
RULE_SMOKE="smoke-additive-both"
RULE_LEDGER="ledger-row-union"

# conflict_rule FILE — echo the rule covering FILE, or nothing.
conflict_rule() {
  case "$1" in
    tests/smoke.sh | tests/smoke-parts/*) printf '%s\n' "$RULE_SMOKE" ;;
    *)
      if [ "$DECISIONS_MODE" = active ] && [ -n "$DECISIONS_REL" ] && [ "$1" = "$DECISIONS_REL" ]; then
        printf '%s\n' "$RULE_DECISIONS"
      elif [ "$LEDGER_MODE" = active ] && [ -n "$LEDGER_UNION" ] && [ "$1" = "$LEDGER_REL" ]; then
        printf '%s\n' "$RULE_LEDGER"
      fi
      ;;
  esac
}

# stage_blob FILE STAGE — the staged blob sha of an unmerged file (1 base, 2 ours, 3 theirs).
stage_blob() {
  git ls-files -u -- "$1" | awk -v s="$2" '$3 == s { print $2; exit }'
}

# enc_name — percent-encode the ref/path characters a filename needs escaped ('%'
# first, then '/' and '.'): injective — '%' never occurs in a valid git refname,
# so branches like feat/a/b and feat/a.b no longer collapse onto the same
# keep-beside-logs artifact (the old tr collapsed both to '_').
enc_name() {
  printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/\//%2F/g' -e 's/\./%2E/g'
}

# resolve_decisions BASE-TMP OURS-TMP THEIRS-TMP — the chronological union described
# above, with the modify-vs-append extension (ticket #145 folded into #134). Shared
# head lines print verbatim; then every entry of either tail sorted by date, branch
# rank (ours first) and position, deduped against each other AND against the head
# (an entry the context already carries is not re-appended); any non-entry tail line
# (the file is one line per entry — prose is the exception) rides after the entries,
# ours first then theirs, never dropped.
# THE AMENDMENT EXTENSION: a stale line is a dated ours-tail entry that base carried
# past the shared prefix and theirs no longer carries (ours kept it, theirs rewrote
# or deleted it); a novel line is a dated theirs-tail entry base never carried (the
# rewrite). A stale line is dropped — its amendment kept, the duplicate gone — only
# when the counts of stale and novel entries on its date line agree exactly and are
# non-zero: the amend keeps the entry's date (it rewords the decision line, not the
# decision day), so a same-day rewrite yields exactly one new line per old line. Any
# disagreement keeps the plain union for that date — conservative: an amendment line
# is never lost, and an ambiguous shape at worst leaves the stale line beside it
# instead of inventing a drop. Detection is over the three stage blobs (content
# level); no git diff is consulted.
DECISIONS_ENTRY_RE='^- [0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]'
resolve_decisions() {
  local -a a b c
  mapfile -t c <"$1"
  mapfile -t a <"$2"
  mapfile -t b <"$3"
  local n=${#a[@]} m=${#b[@]} clen=${#c[@]} p=0 i j
  while [ "$p" -lt "$n" ] && [ "$p" -lt "$m" ] && [ "${a[$p]}" = "${b[$p]}" ]; do
    p=$((p + 1))
  done
  # MID-FILE REFUSAL (ticket #154): the re-emit prints the shared head verbatim, then
  # the dated entries sorted by date line, then any non-entry tail lines LAST — that
  # preserves file order only when the divergence is TAIL-CLASS, i.e. neither side
  # deviates from BASE above the base's last dated-entry line. Measured against the
  # base (not the ours/theirs shared head, whose last entry index is always BELOW the
  # divergence index by construction — the literal head-relative test can never fire):
  # either side's common prefix with the base ending above that line puts body content
  # into the re-emitted region → UNCOVERED → refuse (caller exits 3, branch named).
  # A base with no dated-entry line (add/add, prose-only) has no reference line and
  # stays ruled; the boundary (prefix exactly AT the last entry line) is the
  # modify-vs-append amend shape the #145 fold handles, and stays ruled.
  if [ "$clen" -gt 0 ]; then
    local eb=-1 k p1=0 p2=0
    for ((k = 0; k < clen; k++)); do [[ "${c[k]}" =~ $DECISIONS_ENTRY_RE ]] && eb=$k; done
    if [ "$eb" -ge 0 ]; then
      while [ "$p1" -lt "$clen" ] && [ "$p1" -lt "$n" ] && [ "${c[$p1]}" = "${a[$p1]}" ]; do p1=$((p1 + 1)); done
      while [ "$p2" -lt "$clen" ] && [ "$p2" -lt "$m" ] && [ "${c[$p2]}" = "${b[$p2]}" ]; do p2=$((p2 + 1)); done
      { [ "$p1" -lt "$eb" ] || [ "$p2" -lt "$eb" ]; } && return 1
    fi
  fi
  for ((i = 0; i < p; i++)); do printf '%s\n' "${a[$i]}"; done
  local seen drop btmp ctmp d cs cn
  seen=$(mktemp "$GT_TMP/seen.XXXXXX"); drop=$(mktemp "$GT_TMP/drop.XXXXXX"); btmp=$(mktemp "$GT_TMP/btmp.XXXXXX"); ctmp=$(mktemp "$GT_TMP/ctmp.XXXXXX")
  # Seed the dedup map with the shared head: a tail entry the context ALREADY
  # carries in the prefix must not be re-appended (dedup against the context,
  # not only against the tails).
  { for ((i = 0; i < p; i++)); do printf '%s\n' "${a[i]}"; done } >"$seen"
  { for ((i = 0; i < m; i++)); do printf '%s\n' "${b[i]}"; done } >"$btmp"
  { for ((i = p; i < clen; i++)); do printf '%s\n' "${c[i]}"; done } >"$ctmp"
  # stale/novel as the block above describes; dates parallel the line arrays.
  local -a stale=() novel=() stale_dates=() novel_dates=()
  for ((i = p; i < n; i++)); do
    [[ "${a[$i]}" =~ $DECISIONS_ENTRY_RE ]] || continue
    grep -Fxq -- "${a[$i]}" "$ctmp" || continue
    grep -Fxq -- "${a[$i]}" "$btmp" && continue
    stale+=("${a[$i]}")
  done
  for ((i = p; i < m; i++)); do
    [[ "${b[$i]}" =~ $DECISIONS_ENTRY_RE ]] || continue
    grep -Fxq -- "${b[$i]}" "$1" && continue
    novel+=("${b[$i]}")
  done
  for ((i = 0; i < ${#stale[@]}; i++)); do
    stale_dates[i]=$(printf '%s' "${stale[i]}" | cut -c3-12)
  done
  for ((i = 0; i < ${#novel[@]}; i++)); do
    novel_dates[i]=$(printf '%s' "${novel[i]}" | cut -c3-12)
  done
  for ((i = 0; i < ${#stale[@]}; i++)); do
    d=${stale_dates[i]} cs=0 cn=0
    for ((j = 0; j < ${#stale[@]}; j++)); do
      [ "${stale_dates[j]}" = "$d" ] && cs=$((cs + 1))
    done
    for ((j = 0; j < ${#novel[@]}; j++)); do
      [ "${novel_dates[j]}" = "$d" ] && cn=$((cn + 1))
    done
    if [ "$cs" = "$cn" ] && [ "$cs" -ge 1 ]; then
      printf '%s\n' "${stale[i]}" >>"$drop"
    fi
  done
  {
    for ((i = p; i < n; i++)); do
      if [[ "${a[$i]}" =~ $DECISIONS_ENTRY_RE ]]; then
        printf '%s\t0\t%s\t%s\n' "$(printf '%s' "${a[$i]}" | cut -c3-12)" "$i" "${a[$i]}"
      fi
    done
    for ((i = p; i < m; i++)); do
      if [[ "${b[$i]}" =~ $DECISIONS_ENTRY_RE ]]; then
        printf '%s\t1\t%s\t%s\n' "$(printf '%s' "${b[$i]}" | cut -c3-12)" "$i" "${b[$i]}"
      fi
    done
  } | LC_ALL=C sort -t "$(printf '\t')" -k1,1 -k2,2n -k3,3n | awk -F'\t' '
    FILENAME == ARGV[1] { seen[$0] = 1; next }
    FILENAME == ARGV[2] { drop[$0] = 1; next }
    { line = $4; for (i = 5; i <= NF; i++) line = line "\t" $i; if (!(line in seen) && !(line in drop)) { seen[line] = 1; print line } }
  ' "$seen" "$drop" -
  rm -f "$seen" "$drop" "$btmp" "$ctmp"
  for ((i = p; i < n; i++)); do
    [[ "${a[$i]}" =~ $DECISIONS_ENTRY_RE ]] || printf '%s\n' "${a[$i]}"
  done
  for ((i = p; i < m; i++)); do
    [[ "${b[$i]}" =~ $DECISIONS_ENTRY_RE ]] || printf '%s\n' "${b[$i]}"
  done
}

# stack_refuse BRANCH — the exit-3 path (the original conflict contract, wording and
# record token kept): restore the stack base, record the red train naming the branch,
# announce, exit. A --squash merge leaves no MERGE_HEAD, so the reset IS the cancel.
stack_refuse() {
  local branch=$1
  git reset -q --hard
  git clean -qfd >/dev/null 2>&1 || true
  git checkout -q --detach "$DL_REMOTE/$DL_BASE"
  gate_record red "rebase-conflict-at-$branch" "$(stacked_csv)"
  echo "TRAIN rebase conflict at $branch"
  exit 3
}

# stack_branch BRANCH — fold BRANCH's NET DELTA into the current stack as ONE commit
# (ticket #425): `git merge --squash` computes the branch's tree-level delta against
# the stack through the merge machinery — the history graph, never a commit replay —
# so a branch carrying a merge commit of the base stacks like any other. The machinery
# stages a conflict exactly where the replay staged it, so the codified rules below
# and the exit-3 refusal keep their contract untouched. The staged delta becomes ONE
# commit and train-<branch> points at it. $logs holds the resolved-file artifacts.
stack_branch() {
  local branch=$1 rule file entry sb so st d unmerged unresolved refused refuse_why merge_out
  local -a covered=()
  merge_out=$(git merge --squash "$DL_REMOTE/$branch" 2>&1) || {
    unmerged=$(git diff --name-only --diff-filter=U)
    [ -n "$unmerged" ] || { printf '%s\n' "$merge_out"; stack_refuse "$branch"; }
    covered=()
    unresolved=""
    refused=""
    refuse_why=""
    while IFS= read -r file; do
      [ -n "$file" ] || continue
      rule=$(conflict_rule "$file")
      sb=$(stage_blob "$file" 1); so=$(stage_blob "$file" 2); st=$(stage_blob "$file" 3)
      # A missing STAGE 2 or STAGE 3 is a deletion shape (delete/modify,
      # modify/delete): refuse exactly like an uncovered file. Only a missing
      # STAGE 1 (add/add) proceeds — resolved against the empty base side.
      if [ -z "$rule" ] || [ -z "$so" ] || [ -z "$st" ]; then
        unresolved=$file
        break
      fi
      covered+=("$file|$rule|$sb|$so|$st")
    done <<<"$unmerged"
    [ -z "$unresolved" ] || stack_refuse "$branch"
    d=$logs/rebase-auto-$(enc_name "$branch").d
    mkdir -p "$d"
    for entry in "${covered[@]}"; do
      IFS='|' read -r file rule sb so st <<<"$entry"
      # Only the BASE stage can be missing here (add/add): that side is EMPTY —
      # resolve against it (the guard keeps a cat-file fatal out of the gate
      # output). Missing ours/theirs was already refused above.
      [ -n "$sb" ] && git cat-file blob "$sb" >"$d/base" || : >"$d/base"
      git cat-file blob "$so" >"$d/ours"
      git cat-file blob "$st" >"$d/theirs"
      case "$rule" in
        "$RULE_DECISIONS")
          resolve_decisions "$d/base" "$d/ours" "$d/theirs" >"$d/resolved" || {
            # Ticket #154: the divergence from the base sits above the file's last
            # dated-entry line — a mid-file shape the rule cannot re-emit in order:
            # UNCOVERED, refuse exactly like an uncovered file.
            refused=$file
            refuse_why="mid-file divergence — not a tail-append shape"
            break
          }
          ;;
        "$RULE_SMOKE") git merge-file -p --union "$d/ours" "$d/base" "$d/theirs" >"$d/resolved" ;;
        "$RULE_LEDGER")
          # The row union (extension/src/ledger-union.ts): rc 0 = composed (stdout),
          # rc 1 = semantic conflict (the reason on stderr — the refusal names it).
          if ! node "$LEDGER_UNION" "$d/base" "$d/ours" "$d/theirs" >"$d/resolved" 2>"$d/why"; then
            refused=$file
            refuse_why=$(head -n 1 "$d/why" 2>/dev/null)
            [ -n "$refuse_why" ] || refuse_why="the two sides changed a ledger row in ways the row union cannot compose"
            break
          fi
          ;;
      esac
      cp -f "$d/resolved" "$file"
      git add -- "$file"
      cp -f "$d/resolved" "$logs/rebase-auto-$(enc_name "$branch")-$(enc_name "$file").txt"
      printf 'auto-resolved: %s on %s\n' "$rule" "$file"
    done
    if [ -n "$refused" ]; then
      rm -rf "$d"
      printf 'auto-resolve refused: %s (%s)\n' "$refused" "$refuse_why"
      stack_refuse "$branch"
    fi
    rm -rf "$d"
  }
  if git diff --cached --quiet; then
    # The net delta is empty — the stack already carries the branch: no commit, and
    # any resolved conflict state is dropped with the reset.
    git reset -q --hard
    git clean -qfd >/dev/null 2>&1 || true
  else
    # Fail CLOSED (review #425): a failing commit (pre-commit hook, missing identity)
    # must refuse the train here — falling through would force train-<branch> onto the
    # PREVIOUS head, run checks on the dirty staged tree, and could record a green
    # train naming a gated head that lacks the branch.
    git commit -q -m "stack: $branch as one net-delta commit (gate step)" || stack_refuse "$branch"
  fi
  git branch -q -f "train-$branch" HEAD
}

# --- the maintenance lane's provenance (ticket #283) --------------------------------------
# A dl/maint-* branch is written only by scripts/maint-branch.sh: ONE commit on the
# base, carrying the trailer `Maintenance-Branch: <branch>`. Anything else wearing the
# name — a hand-made branch, a reused round — refuses the train before any stacking or
# check runs (rc 2, the usage family, like a branch that does not exist). The prefix
# mirrors MAINT_BRANCH_PREFIX in extension/src/maint.ts; the extension's stage check
# skips the same class, and the merge books no ticket for it.
check_maint_provenance() {
  local mb=$1 count trailer
  count=$(git rev-list --count "$DL_REMOTE/$DL_BASE..$DL_REMOTE/$mb")
  if [ "$count" != 1 ]; then
    dl_die "$mb wears the maintenance name dl/maint-* but was not written by scripts/maint-branch.sh — it carries $count commits on the base, not one"
  fi
  trailer=$(git log -1 --format='%(trailers:key=Maintenance-Branch,valueonly=true)' "$DL_REMOTE/$mb" 2>/dev/null)
  if [ "$trailer" != "$mb" ]; then
    dl_die "$mb wears the maintenance name dl/maint-* but was not written by scripts/maint-branch.sh — its commit carries no Maintenance-Branch trailer naming it"
  fi
}

for branch in "$@"; do
  git rev-parse -q --verify "$DL_REMOTE/$branch^{commit}" >/dev/null ||
    dl_die "$DL_REMOTE/$branch does not exist (push the branch first)"
  case "$branch" in
    dl/maint-*) check_maint_provenance "$branch" ;;
  esac
  source_head=$(git rev-parse "$DL_REMOTE/$branch")
  git checkout -q --detach "$base_ref"
  stacked+=("$branch")
  stack_branch "$branch"
  base_ref="train-$branch"
  stack_src+=("$source_head")
  stack_gated+=("$(git rev-parse HEAD)")
  echo "stacked $branch -> $(git rev-parse --short HEAD)"
done

setup=$(cfg gate_setup "")
if [ -n "$setup" ]; then
  if ! bash -c "$setup" >"$logs/train-setup.log" 2>&1; then
    gate_record red gate_setup "$(stacked_csv)"
    echo "gate_setup failed (log: $logs/train-setup.log)"
    echo "TRAIN RED"
    exit 1
  fi
fi

# --- the in-gate journal compaction step (ticket #280) ------------------------------------
# The gate's verdict accumulators live from here on: every step below (this one,
# ledger, prose, decisions) and every configured check folds its verdict into them.
all_green=yes
summary=""
failures=""
# The hysteresis's gate side. When the STACKED journal is OVER the trigger
# (prose.decision_entries, default 100), the gate compacts it with
# scripts/docs-archive.sh journal --apply — the move lands at the prose.decision_keep
# floor (default 40) — and commits the result as ONE extra commit on the stacked
# train, BEFORE any check runs. The built-in decisions step then verifies the
# reconstruction (the #212 contract, unchanged). The compaction commit rides the TOP
# of the stack: the train-<last> ref and the record's gated head follow it, so
# merge-train replays and merges it with the last branch — the compaction reaches
# main without a ticket, ever.
#
# The arms mirror the decisions step's: prose off (#417: an absent block or `prose: false`)
# removes the step entirely (no line, no log file); an undeterminable journal path leaves
# the train to the decisions check, which reddens fail-closed; a missing journal has
# nothing to compact. A MALFORMED trigger is a NOTE, never a failure: the over/under call
# is undeterminable, so the step suspends with one line and the train proceeds (a
# warning-riding config still gates — the #292/#294 posture). A FAILED compaction is the
# opposite: fail closed, `compact` joins the failing list.
#
# run_compact_step — the step body; its lines go to stdout (the caller tees them to
# the log AND the gate output). rc 0 = done, within the trigger, or suspended; rc 1 = red.
run_compact_step() {
  local knob n last
  knob=$(cfg prose.decision_entries 100)
  case $knob in
    "" | *[!0-9]* | 0 | 0*)
      echo "compact: prose.decision_entries \"$knob\" is not a positive integer — gate compaction suspended; fix the config"
      return 0
      ;;
  esac
  if [ ! -f "$DECISIONS_REL" ]; then
    echo "compact: no $DECISIONS_REL in the train — nothing to compact"
    return 0
  fi
  n=$(dl_journal_index "$DECISIONS_REL" | LC_ALL=C awk 'END{print NR}')
  if [ "$n" -le "$knob" ]; then
    echo "compact: $DECISIONS_REL has $n entries, within the trigger $knob — nothing to do"
    return 0
  fi
  echo "compact: $DECISIONS_REL has $n entries, over the trigger $knob — compacting to the keep floor"
  if ! "$scripts_dir/docs-archive.sh" journal --apply 2>&1; then
    echo "compact: the compaction failed (the carrier's refusal or a failed verification) — nothing committed"
    return 1
  fi
  if [ -z "$(git status --porcelain -- "$DECISIONS_REL" "$DECISIONS_ARCH")" ]; then
    echo "compact: the carrier moved nothing (the Standing decisions section clamps the span) — no commit"
    return 0
  fi
  git add -A -- "$DECISIONS_REL"
  [ -d "$DECISIONS_ARCH" ] && git add -A -- "$DECISIONS_ARCH"
  if ! git commit -q -m "docs: compact the decisions journal to the keep floor (gate step)"; then
    echo "compact: the compaction commit failed — the train is red"
    return 1
  fi
  # The commit rides the TOP of the stack: the record's gated head follows it (the
  # parent reads the move off HEAD itself — this function runs in a command
  # substitution, a subshell whose array writes cannot cross the boundary). The ref:
  # the commit already advanced the checked-out train ref; only a detached HEAD (a
  # gate_setup that left it so) needs the ref moved by hand.
  last=${stacked[$((${#stacked[@]} - 1))]}
  if [ "$(git symbolic-ref -q HEAD 2>/dev/null || true)" != "refs/heads/train-$last" ]; then
    git update-ref "refs/heads/train-$last" HEAD
  fi
  echo "compact: committed $(git rev-parse --short HEAD) — one compaction commit on train-$last"
  return 0
}

# prose off (#417: an absent block or `prose: false`) removes the step; the raw config
# read answers "" for an absent block, "false" for the explicit switch, the block's JSON
# otherwise — only a non-empty, non-false answer runs the step.
if [ -n "$(cfg prose '')" ] && [ "$(cfg prose '')" != false ] && [ "$DECISIONS_MODE" = active ]; then
  compact_pre=$(git rev-parse HEAD)
  compact_out=$(run_compact_step 2>&1)
  compact_rc=$?
  # A moved HEAD is the compaction commit: the TOP branch's gated head follows it.
  compact_post=$(git rev-parse HEAD)
  if [ "$compact_pre" != "$compact_post" ]; then
    stack_gated[${#stack_gated[@]} - 1]=$compact_post
  fi
  printf '%s\n' "$compact_out" >"$logs/train-compact.log"
  [ -n "$compact_out" ] && printf '%s\n' "$compact_out"
  echo "compact rc=$compact_rc (log: $logs/train-compact.log)"
  if [ "$compact_rc" -ne 0 ]; then
    all_green=""
    failures="${failures:+$failures,}compact"
  fi
fi

# --- the built-in ledger step (ticket #189) ---------------------------------------------
# A BUILT-IN check named `ledger` running on the stacked train whenever docs.prd is set
# (the surface resolved above): its output lands in $logs/train-ledger.log — the same
# per-check log pattern as a configured check — and on the gate output; a red step is a
# red check like any other (`ledger` in the failing list, TRAIN RED). docs.prd unset ⇒
# one skip line in BOTH places. The checks (spec 2026-12-12-spec-ledger §5), on the
# stacked train:
#   (a) the ledger parses (dl_ledger_parse) and presence is fail-closed: ABSENT on base
#       AND train ⇒ red naming the path; PRESENT on base, ABSENT on train ⇒ red naming
#       the path (a train that deletes the ledger never passes). Absence is never a
#       benign skip — the skip belongs to unset config only.
#   (b) every train ticket having a row has it ticked.
#   (c) no row [x] on base becomes [ ] on the train.
#   (d) no row ticked whose ticket is neither in the train nor merged (closed +
#       dl/merged on the tracker — queried lazily, fail-closed: an unanswered tracker
#       reddens naming the cause). Every failure names the row and the branch.
#   (e) the train-shape leg (ticket #215): git's line merge can absorb a ledger edit
#       away without any conflict — a row a branch deleted that the train carries again
#       (resurrection), or one row in two copies on the train (duplication). Measured
#       over each branch's OWN stacked range (never the cumulative base..train-top), by
#       ledger-train.ts; an unparsable range snapshot fails closed.

# in_list VALUE ITEMS... — membership (set -u safe with the +@ guard at the call site).
in_list() {
  local x=$1 y
  shift
  for y in "$@"; do
    [ "$y" = "$x" ] && return 0
  done
  return 1
}

# num_canon N — the canonical decimal of a ticket number (leading zeros stripped; the
# same shape stopgate.ts's ticketFromBranch and the ledger writer use).
num_canon() {
  printf '%s' "$1" | sed -E 's/^0+([0-9])/\1/'
}

# ledger_owner_branch -> the topmost train branch whose OWN stacked range touched the
# ledger (the branch a ledger failure names — the one most recently responsible for the
# ledger's current shape); nothing when no branch in the train touched it. Stacking commits each branch's
# net delta on the previous train head, so a branch's FULL range from the base also
# contains every branch below it: a topmost-first full-range scan always blamed the TOPMOST
# branch whenever ANY branch touched the ledger (review-189 MUST FIX — an innocent bystander
# was named for a lower branch's edit). The owner is decided per-branch range:
# train-<below>..train-<self>, base..train-<bottom> for the lowest, scanned topmost first.
ledger_owner_branch() {
  local b prev i
  i=$((${#stacked[@]} - 1))
  while [ "$i" -ge 0 ]; do
    b=${stacked[$i]}
    if [ "$i" -eq 0 ]; then
      prev="$DL_REMOTE/$DL_BASE"
    else
      prev="train-${stacked[$((i - 1))]}"
    fi
    if [ -n "$(git rev-list "$prev..train-$b" -- "$LEDGER_REL" 2>/dev/null | head -n 1)" ]; then
      printf '%s\n' "$b"
      return 0
    fi
    i=$((i - 1))
  done
  return 0
}

# run_ledger_step — the step body; its lines go to stdout (the caller tees them to the
# log AND the gate output). rc 0 = pass or skip, rc 1 = red.
run_ledger_step() {
  if [ "$LEDGER_MODE" = dormant ]; then
    echo "ledger skipped (docs.prd unset — the spec ledger is dormant)"
    return 0
  fi
  if [ "$LEDGER_MODE" = error ]; then
    echo "ledger: $LEDGER_ERR"
    return 1
  fi
  # (a) presence is fail-closed.
  if [ ! -f "$PWD/$LEDGER_REL" ]; then
    if git cat-file -e "$DL_REMOTE/$DL_BASE:$LEDGER_REL" 2>/dev/null; then
      echo "ledger: $LEDGER_REL is on the base ($DL_REMOTE/$DL_BASE) but the train deletes it — a train that deletes the ledger never passes (main would lose the ledger)"
    else
      echo "ledger: $LEDGER_REL is missing on both the base ($DL_REMOTE/$DL_BASE) and the train — docs.prd is set, the ledger must exist (scripts/ledger.sh seed)"
    fi
    return 1
  fi
  local parsed base_parsed="" has_base=no base_file="" rc2=0 bad=0 owner="" owner_done=no
  if ! parsed=$(dl_ledger_parse "$PWD/$LEDGER_REL" 2>&1); then
    echo "ledger: the train ledger does not parse"
    echo "$parsed"
    return 1
  fi
  if git cat-file -e "$DL_REMOTE/$DL_BASE:$LEDGER_REL" 2>/dev/null; then
    has_base=yes
    base_file=$(mktemp "$GT_TMP/ledgerbase.XXXXXX") || { echo "ledger: cannot create a temporary file"; return 1; }
    if ! git show "$DL_REMOTE/$DL_BASE:$LEDGER_REL" >"$base_file" 2>/dev/null; then
      rc2=1
    else
      base_parsed=$(dl_ledger_parse "$base_file" 2>&1) || rc2=1
    fi
    if [ "$rc2" -ne 0 ]; then
      rm -f "$base_file"
      echo "ledger: the base ledger does not parse — the train cannot be verified against it (fail-closed)"
      [ -n "$base_parsed" ] && echo "$base_parsed"
      return 1
    fi
  fi
  # The train's tickets (feat/<n>[-slug] heads — the stopgate grammar, canonically).
  local -a train_tickets=()
  local b nt
  for b in ${stacked[@]+"${stacked[@]}"}; do
    if [[ $b =~ ^feat/([0-9]+)(-.*)?$ ]]; then
      train_tickets+=("$(num_canon "${BASH_REMATCH[1]}")")
    fi
  done
  # (b) every train ticket having a row has it ticked.
  local kind state ticket text tbranch
  while IFS=$'\t' read -r kind state ticket text; do
    [ "$kind" = row ] || continue
    [ "$state" = ticketed ] || continue
    nt=$(num_canon "$ticket")
    if in_list "$nt" ${train_tickets[@]+"${train_tickets[@]}"}; then
      tbranch=""
      for b in ${stacked[@]+"${stacked[@]}"}; do
        [[ $b =~ ^feat/$nt(-.*)?$ ]] && { tbranch=$b; break; }
      done
      echo "ledger: row \"$text\" carries #$nt, a ticket of this train (${tbranch:-the train}) but is not ticked — every train ticket with a row must be ticked (scripts/ledger.sh tick $nt)"
      bad=1
    fi
  done <<<"$parsed"
  # (c) no row [x] on base becomes [ ] on the train. Keyed by requirement text AND by
  # ticket number when present (review-189 SHOULD FIX #1): a branch that REWORDS a
  # completed row and unticks it evades a text-only match — the number ties the two rows
  # together. Numbers compare canonically (num_canon, the (b) shape).
  if [ "$has_base" = yes ]; then
    local -A base_merged=() base_merged_num=()
    while IFS=$'\t' read -r kind state ticket text; do
      [ "$kind" = row ] && [ "$state" = merged ] || continue
      base_merged["$text"]=1
      # The parser's missing-ticket sentinel is `-`, never "" (review-189 nit: the old
      # `[ -z ]` guard was dead) — and a merged row always names its ticket (the parser
      # refuses a merged row without one), so `-` never enters this map: the number key
      # matches only real numbers.
      [ "$ticket" = "-" ] || base_merged_num["$(num_canon "$ticket")"]=1
    done <<<"$base_parsed"
    local hit=""
    while IFS=$'\t' read -r kind state ticket text; do
      [ "$kind" = row ] || continue
      [ "$state" = merged ] && continue
      hit=""
      [ -z "${base_merged["$text"]+set}" ] || hit=yes
      [ "$ticket" = "-" ] || [ -z "${base_merged_num["$(num_canon "$ticket")"]+set}" ] || hit=yes
      [ -n "$hit" ] || continue
      if [ "$owner_done" = no ]; then owner_done=yes; owner=$(ledger_owner_branch); fi
      echo "ledger: row \"$text\" is [x] on the base but [ ] on the train — a completed requirement was unticked (branch ${owner:-unknown})"
      bad=1
    done <<<"$parsed"
  fi
  # (d) no row ticked whose ticket is neither in the train nor merged.
  local -a stray_n=() stray_t=()
  while IFS=$'\t' read -r kind state ticket text; do
    [ "$kind" = row ] || continue
    [ "$state" = merged ] || continue
    nt=$(num_canon "$ticket")
    in_list "$nt" ${train_tickets[@]+"${train_tickets[@]}"} && continue
    in_list "$nt" ${stray_n[@]+"${stray_n[@]}"} && continue
    stray_n+=("$nt")
    stray_t+=("$text")
  done <<<"$parsed"
  if [ "${#stray_n[@]}" -gt 0 ]; then
    local rows="" qcause="" merged_nums="" answered=no errf merged_rc
    if ! command -v gh >/dev/null 2>&1; then
      qcause="gh is not on PATH"
    else
      errf=$(mktemp "$GT_TMP/gherr.XXXXXX") || errf=/dev/null
      if rows=$(gh issue list --state closed --limit 200 --json number,labels 2>"$errf"); then
        if [ -z "$rows" ]; then
          qcause="the tracker returned an empty body"
        elif dl_have_jq; then
          if merged_nums=$(printf '%s\n' "$rows" | jq -r 'if type == "array" then (.[] | select((.labels // []) | any(.name == "dl/merged")) | .number | tostring) else empty end' 2>/dev/null); then
            answered=yes
          else
            qcause="the closed-issue list does not parse"
          fi
        else
          # The truthful cause (review-189 round 3): the python3 probe below exits 0
          # or 1 by construction — 126/127 is the SHELL answering "no runnable
          # parser" (python3 absent, or present but not executable), which is NOT a
          # parse failure: the list may parse just fine, there is simply nothing to
          # parse it. Conflating the two lied about the cause while the fail-closed
          # verdict was already correct.
          merged_rc=0
          merged_nums=$(printf '%s\n' "$rows" | python3 -I -c '
import json, sys
try:
    rows = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if not isinstance(rows, list):
    sys.exit(1)
for r in rows:
    if isinstance(r, dict) and any(isinstance(l, dict) and l.get("name") == "dl/merged" for l in (r.get("labels") or [])):
        n = r.get("number")
        if isinstance(n, int):
            print(n)
' 2>/dev/null) || merged_rc=$?
          if [ "$merged_rc" -eq 0 ]; then
            answered=yes
          elif [ "$merged_rc" -eq 126 ] || [ "$merged_rc" -eq 127 ]; then
            qcause="no JSON parser (python3 is not runnable — the closed-issue list cannot be parsed)"
          else
            qcause="the closed-issue list does not parse"
          fi
        fi
      else
        # The tracker itself failed: its own error line IS the named cause (the
        # fail-closed verdict below still stands — the check cannot pass).
        qcause=$(head -n 1 "$errf" 2>/dev/null)
        [ -n "$qcause" ] || qcause="gh exited non-zero"
      fi
      [ "$errf" != /dev/null ] && rm -f "$errf"
    fi
    if [ "$answered" != yes ]; then
      if [ "$owner_done" = no ]; then owner_done=yes; owner=$(ledger_owner_branch); fi
      echo "ledger: the tracker did not answer the merged set — ${qcause:-unknown}; ${#stray_n[@]} ticked row(s) carry a ticket that is not a train ticket (${stray_n[*]}; branch ${owner:-unknown}) — fail-closed, the check cannot pass"
      bad=1
    else
      local i=0
      while [ "$i" -lt "${#stray_n[@]}" ]; do
        if ! printf '%s\n' "$merged_nums" | grep -qxF -- "${stray_n[$i]}"; then
          if [ "$owner_done" = no ]; then owner_done=yes; owner=$(ledger_owner_branch); fi
          echo "ledger: row \"${stray_t[$i]}\" is ticked for #${stray_n[$i]} — neither a ticket of this train nor merged (closed + dl/merged) on the tracker (branch ${owner:-unknown})"
          bad=1
        fi
        i=$((i + 1))
      done
    fi
  fi
  # (e) the train-shape leg (ticket #215): the per-branch stacked ranges answer what the
  # ROW-LEVEL legs cannot see — git's line merge can ABSORB a ledger edit away without any
  # conflict (the hunks never touch, the union never runs): one branch deletes a row, another
  # branch's move hunk re-adds it elsewhere and the train carries the deleted row; or opposing
  # moves leave TWO copies of one row. The chain is the stack itself: S_0 = the base ledger
  # (an empty snapshot when absent — nothing to delete from), S_i = the stacked head of the
  # i-th stacked branch, S_n = the train's own file; branch i's OWN range is S_{i-1}..S_i —
  # never the cumulative base..train-top, which hides a per-branch deletion whenever the
  # train ends up carrying the row again. The verdicts live in extension/src/ledger-train.ts
  # (one finding line per verdict on stdout; rc 0 clean · 1 findings · anything else cannot
  # run — which fails CLOSED, the ledger's posture).
  local -a shape_files=() shape_temps=()
  local shape_out shape_rc shape_i shape_tmp shape_ok
  if [ -z "$LEDGER_SHAPE" ]; then
    echo "ledger: the train-shape leg (ledger-train.ts) was not found — the installed extension source is stale (fail-closed)"
    bad=1
  else
    shape_ok=yes
    for ((shape_i = 0; shape_i < ${#stacked[@]}; shape_i++)); do
      shape_tmp=$(mktemp "$GT_TMP/shape.XXXXXX") || { shape_ok=no; break; }
      shape_temps+=("$shape_tmp")
      if [ "$shape_i" -eq 0 ]; then
        if [ "$has_base" = yes ]; then
          git show "$DL_REMOTE/$DL_BASE:$LEDGER_REL" >"$shape_tmp" 2>/dev/null || shape_ok=no
        fi
      else
        # A missing file at a stacked head is the deletion shape: the EMPTY snapshot reads
        # as "this branch removed every row" — exactly what a mid-train `git rm` did.
        git show "train-${stacked[$((shape_i - 1))]}:$LEDGER_REL" >"$shape_tmp" 2>/dev/null || :
      fi
      [ "$shape_ok" = yes ] || break
      shape_files+=("$shape_tmp")
    done
    shape_files+=("$PWD/$LEDGER_REL")
    if [ "$shape_ok" != yes ]; then
      for shape_tmp in ${shape_temps[@]+"${shape_temps[@]}"}; do rm -f "$shape_tmp"; done
      # This return skips the $base_file cleanup below — do it here (review-215).
      [ "$has_base" = yes ] && rm -f "$base_file"
      echo "ledger: cannot build the train-shape chain (a temporary file or the base ledger read failed)"
      return 1
    fi
    shape_out=$(node "$LEDGER_SHAPE" "${shape_files[@]}" -- "${stacked[@]}" 2>&1)
    shape_rc=$?
    for shape_tmp in ${shape_temps[@]+"${shape_temps[@]}"}; do rm -f "$shape_tmp"; done
    if [ "$shape_rc" -eq 1 ]; then
      printf '%s\n' "$shape_out"
      bad=1
    elif [ "$shape_rc" -ne 0 ]; then
      echo "ledger: the train-shape leg could not run (rc $shape_rc) — fail-closed"
      [ -n "$shape_out" ] && echo "$shape_out"
      bad=1
    fi
  fi
  [ "$has_base" = yes ] && rm -f "$base_file"
  if [ "$bad" -ne 0 ]; then
    return 1
  fi
  local nrows=0 nticked=0
  while IFS=$'\t' read -r kind state ticket text; do
    [ "$kind" = row ] || continue
    nrows=$((nrows + 1))
    [ "$state" = merged ] && nticked=$((nticked + 1))
  done <<<"$parsed"
  echo "ledger ok ($nrows row(s), $nticked ticked; train tickets: ${train_tickets[*]:-none})"
  return 0
}

# The built-in ledger step (ticket #189): detail lines to $logs/train-ledger.log AND the
# gate output; a red step joins the failing list like any configured check.
ledger_out=$(run_ledger_step 2>&1)
ledger_rc=$?
printf '%s\n' "$ledger_out" >"$logs/train-ledger.log"
[ -n "$ledger_out" ] && printf '%s\n' "$ledger_out"
echo "ledger rc=$ledger_rc (log: $logs/train-ledger.log)"
if [ "$ledger_rc" -ne 0 ]; then
  all_green=""
  failures="${failures:+$failures,}ledger"
fi

# --- the built-in prose step (ticket #206) ---------------------------------------------
# A BUILT-IN check named `prose` running on the stacked train only when the config
# carries an explicit `prose` block (plain-language spec §4.2; #417: an absent block
# is OFF too). The SELECTION is prose-gate.ts
# (the same single-source modules the ledger surface and the scenario probe read — the
# config at the cwd's MAIN root, the changed set against the base, the ONE glob dialect):
# `off` removes the check entirely (no line, no log file — an absent block or `prose: false`
# are the off-switches); `on` carries the prose.paths files the train changes; `err` is the
# undeterminable case and reddens naming the cause — the ledger's fail-closed posture.
# The LINT is prose-lint.sh --diff <base> over those files — the loop's own copy, run
# DIRECTLY (never through heavy.sh: the check is not heavy), one finding line per output
# in $logs/train-prose.log, `prose` joining the failing list exactly like a configured
# check. A train that changes no prose.paths file leaves the check green.
prose_mode=off
prose_err=""
prose_files=()
if ! command -v node >/dev/null 2>&1; then
  prose_mode=error
  prose_err="node is not installed — the prose check cannot resolve the config"
elif ! prose_src=$(dl_ext_src 2>/dev/null) || [ ! -f "$prose_src/prose-gate.ts" ]; then
  prose_mode=error
  prose_err="the prose gate selector (prose-gate.ts) was not found — the extension source is missing or stale"
else
  # The selector's stderr is CAPTURED, not dropped: a stale/corrupt installed selector
  # crashes node, and the `*` fallback below names that crash (ticket #206 review round 2).
  # The mktemp-else-/dev/null fallback is the errf idiom of the ledger step above.
  prose_sel_stderr=$(mktemp "$GT_TMP/prosesel.XXXXXX") || prose_sel_stderr=/dev/null
  prose_sel=$(node "$prose_src/prose-gate.ts" "$DL_REMOTE/$DL_BASE" 2>"$prose_sel_stderr")
  prose_selrc=$?
  prose_lines=()
  while IFS= read -r pline; do prose_lines+=("$pline"); done <<<"$prose_sel"
  case "${prose_lines[0]:-}" in
    off)
      prose_mode=off
      ;;
    on)
      prose_mode=on
      for ((pi = 1; pi < ${#prose_lines[@]}; pi++)); do
        [ -n "${prose_lines[$pi]}" ] && prose_files+=("${prose_lines[$pi]}")
      done
      ;;
    err)
      prose_mode=error
      prose_err=${prose_lines[1]:-the selector answered without a reason}
      ;;
    *)
      prose_mode=error
      # Flatten the captured stderr to one line and cap it at 400 chars — a node stack
      # trace can be long, and the failing-list line must stay readable. Empty stderr
      # (a silent non-answer) keeps the original generic wording verbatim.
      prose_crash=$(tr '\n' ' ' <"$prose_sel_stderr")
      prose_crash="${prose_crash%"${prose_crash##*[![:space:]]}"}"
      if [ "${#prose_crash}" -gt 400 ]; then
        prose_crash="${prose_crash:0:400} ..."
      fi
      if [ -n "$prose_crash" ]; then
        prose_err="the prose selector crashed (rc $prose_selrc): $prose_crash"
      else
        prose_err="the prose selector did not answer (rc $prose_selrc; empty or malformed output)"
      fi
      ;;
  esac
  [ "$prose_sel_stderr" != /dev/null ] && rm -f "$prose_sel_stderr"
fi

# The compaction-archive skip (ticket #213; derived archive dir, ticket #274):
# docs-archive.sh moves the OLDEST journal entries VERBATIM to the archive dir beside
# the journal (<journal-dir>/archive/, DECISIONS-*.md — docs/archive/ with the default
# path), and the old text carries over-limit sentences — they are the archive's content,
# never new prose.
# Every file under that directory is dropped from the lint set BEFORE the lint runs.
# The skip is pinned to the directory (the smoke's legs 5/6 of the #206 section):
# the same text at any other path still reddens the check. Under DECISIONS_MODE=error
# the journal — and with it the derived archive dir — is unknown: DECISIONS_ARCH falls
# back to the default dir at the resolution block above (ticket #294), and the skip holds.
prose_skipped=0
if [ "$prose_mode" = on ] && [ ${#prose_files[@]} -gt 0 ]; then
  prose_kept=()
  for prose_pf in "${prose_files[@]}"; do
    case $prose_pf in
      "$DECISIONS_ARCH"/*) prose_skipped=$((prose_skipped + 1)) ;;
      *) prose_kept+=("$prose_pf") ;;
    esac
  done
  prose_files=(${prose_kept[@]+"${prose_kept[@]}"})
fi

# run_prose_step — the step body; its lines go to stdout (the caller tees them to the
# log AND the gate output). rc 0 = pass, rc 1 = red.
run_prose_step() {
  if [ "$prose_mode" = error ]; then
    echo "prose: $prose_err"
    return 1
  fi
  local n=${#prose_files[@]} out rc=0
  if [ "$n" -eq 0 ]; then
    if [ "$prose_skipped" -gt 0 ]; then
      echo "prose ok ($prose_skipped $DECISIONS_ARCH/ file(s) skipped — the compaction archive holds verbatim old text)"
    else
      echo "prose ok (no prose.paths file changed in the train)"
    fi
    return 0
  fi
  out=$("$scripts_dir/prose-lint.sh" --diff "$DL_REMOTE/$DL_BASE" ${prose_files[@]+"${prose_files[@]}"} 2>&1) || rc=$?
  [ -n "$out" ] && printf '%s\n' "$out"
  case "$rc" in
    0)
      if [ "$prose_skipped" -gt 0 ]; then
        echo "prose ok ($n file(s) checked, no findings; $prose_skipped $DECISIONS_ARCH/ file(s) skipped)"
      else
        echo "prose ok ($n file(s) checked, no findings)"
      fi
      ;;
    1) echo "prose: $n file(s) checked — the findings above redden the train"; return 1 ;;
    2) echo "prose: the lint could not run (usage or config)"; return 1 ;;
    *) echo "prose: the lint died unexpectedly (rc $rc)"; return 1 ;;
  esac
  return 0
}

if [ "$prose_mode" != off ]; then
  prose_out=$(run_prose_step 2>&1)
  prose_rc=$?
  printf '%s\n' "$prose_out" >"$logs/train-prose.log"
  [ -n "$prose_out" ] && printf '%s\n' "$prose_out"
  echo "prose rc=$prose_rc (log: $logs/train-prose.log)"
  if [ "$prose_rc" -ne 0 ]; then
    all_green=""
    failures="${failures:+$failures,}prose"
  fi
fi

# --- the built-in decisions step (ticket #211) --------------------------------------
# A BUILT-IN check named `decisions` riding the SAME on/off as the prose check
# (plain-language spec §7.1): the journal — the RESOLVED docs.decisions path (ticket
# #274) — is append-only, and the check is green exactly when the train's change to it
# only adds lines at the end. A mid-file edit, a deletion or a reorder reddens it, naming
# the first changed old line — UNLESS the train carries a verified compaction (ticket
# #212): a red append verdict accepts when the train ADDS archive files under the
# directory beside the journal (decisions_compact_ok below; SPEC §14). The base blob comes
# from the gate's own base ref; the train side is the
# working-tree file (the train top, checked out here). The journal absent OR
# EMPTY on the base passes — there is no old line to preserve, so every line of the
# train is an append. `prose: false` removes
# the check entirely (no line, no log file), exactly like the prose step; the
# undeterminable case (the selector errored, or the journal path cannot resolve) reddens
# naming the same cause.
# The base blob's EXISTENCE is settled with `git cat-file -e` before the absent/
# empty green applies (review-211 round 2 finding 2): a present-but-unreadable
# journal is a crash, never an absent journal — fail-closed.
run_decisions_step() {
  if [ "$prose_mode" = error ]; then
    echo "decisions: $prose_err"
    return 1
  fi
  # The journal path resolved at the top (ticket #274): an undeterminable path reddens
  # fail-closed, exactly like an undeterminable selector.
  if [ "$DECISIONS_MODE" = error ]; then
    echo "decisions: $DECISIONS_ERR"
    return 1
  fi
  local base_file head_file="$DECISIONS_REL" out
  base_file=$(mktemp "$GT_TMP/decbase.XXXXXX") || { echo "decisions: the check could not build its temp file"; return 1; }
  if ! git cat-file -e "$DL_REMOTE/$DL_BASE:$DECISIONS_REL" 2>/dev/null; then
    # Absent on the base: there is no old line to preserve, so every train line
    # is an append.
    rm -f "$base_file"
    if [ -e "$head_file" ]; then
      echo "decisions ok ($DECISIONS_REL is new on the base — every line is an append)"
    else
      echo "decisions ok (no $DECISIONS_REL in the train)"
    fi
    return 0
  fi
  if ! git show "$DL_REMOTE/$DL_BASE:$DECISIONS_REL" >"$base_file" 2>/dev/null; then
    # The path EXISTS on the base but could not be read: undeterminable, not
    # absent. An object-store crash must never green the check (review-211
    # round 2 finding 2 — the fail-open posture the old folded condition carried).
    echo "decisions: $DECISIONS_REL exists on $DL_REMOTE/$DL_BASE but could not be read — the check is undeterminable (fail-closed)"
    rm -f "$base_file"
    return 1
  fi
  if [ ! -s "$base_file" ]; then
    # EMPTY on the base joins the absent case: the awk FNR==NR idiom below
    # misroutes every head line into b[] when the first file contributes no
    # record, reddening an append-only train with "1 r" (review-211 finding 1).
    # The guard keeps "green exactly when only appends" true in that state.
    rm -f "$base_file"
    if [ -e "$head_file" ]; then
      echo "decisions ok ($DECISIONS_REL is empty on the base — every line is an append)"
    else
      echo "decisions ok (no $DECISIONS_REL in the train)"
    fi
    return 0
  fi
  if [ ! -e "$head_file" ]; then
    rm -f "$base_file"
    echo "decisions: the train deleted $DECISIONS_REL — the journal is append-only (scripts/decision.sh)"
    return 1
  fi
  # The first changed old line: the first line where base and train-top differ, or the
  # first removed line when the train ended the file short. No output = the base reads
  # as a prefix of the train file: appends only, green. (A line-content equality, so a
  # bare trailing-newline difference is not a change — the journal is a line ledger.)
  out=$(awk 'FNR==NR { b[FNR]=$0; nb=FNR; next } { h[FNR]=$0; nh=FNR }
    END { n = (nb < nh) ? nb : nh
      for (i = 1; i <= n; i++) if (b[i] != h[i]) { print i " c"; exit }
      if (nb > nh) print (nh + 1) " r" }' "$base_file" "$head_file")
  awk_rc=$?
  if [ "$awk_rc" -ne 0 ]; then
    # The comparison itself failed (review-211 round 2 nit, the same fail-open
    # class): an empty `out` from a crashed awk must never read as "appends only".
    echo "decisions: the base/train comparison failed (awk rc $awk_rc) — undeterminable (fail-closed)"
    rm -f "$base_file"
    return 1
  fi
  # The compaction leg (ticket #212): a red append verdict can still be a TRUE
  # compaction — the removed old lines live on in the archive files the train adds.
  # Only a red verdict consults it; a green append-only train never does.
  compact_ok=""
  case "$out" in
    *" c" | *" r") decisions_compact_ok "$base_file" && compact_ok=yes ;;
  esac
  if [ -n "$compact_ok" ]; then
    rm -f "$base_file"
    echo "decisions ok (the train compacted $DECISIONS_REL — every base entry survives in the archive files the train adds, in order)"
    return 0
  fi
  case "$out" in
    *" c")
      rm -f "$base_file"
      echo "decisions: the train changed $DECISIONS_REL at old line ${out%% *} — the journal is append-only (scripts/decision.sh)"
      return 1 ;;
    *" r")
      rm -f "$base_file"
      echo "decisions: the train removed $DECISIONS_REL old line ${out%% *} — the journal is append-only (scripts/decision.sh)"
      return 1 ;;
  esac
  rm -f "$base_file"
  echo "decisions ok (the train only appends to $DECISIONS_REL)"
  return 0
}
# decisions_compact_ok BASE_FILE — the compaction leg of the decisions check (ticket
# #212; derived archive dir, ticket #274). Green exactly when the train ADDS at least
# one archive file under the directory beside the journal (DECISIONS-*.md) AND the
# entries of those archives — put back in filename-date order, the name
# breaking ties, a name the script did not mint sorting first — followed by the
# surviving entries of the train-top journal, carry every entry of the base journal IN
# ORDER (a prefix of the reconstruction). Entries appended at the tail of the same
# train ride along as extras: the append-only rule is their judge, not this
# reconstruction. A dropped or altered old entry breaks the prefix and stays red. No
# added archive is no compaction: the caller keeps leg one's verdict.
decisions_compact_ok() {
  local base_file=$1 head_file="$DECISIONS_REL" f date comb bfile rest rc
  local -a archives=()
  # The archive files the train ADDS: present on the train top, absent on the base.
  for f in "$DECISIONS_ARCH"/DECISIONS-*.md; do
    [ -e "$f" ] || continue
    git cat-file -e "$DL_REMOTE/$DL_BASE:$f" 2>/dev/null && continue
    archives+=("$f")
  done
  [ "${#archives[@]}" -gt 0 ] || return 1
  # Date order: the first date in the archive name is the sort key (undated or
  # hand-minted names read 0000-00-00 and sort first, deterministically).
  local sorted
  sorted=$(for f in "${archives[@]}"; do
    rest=${f#"$DECISIONS_ARCH"/DECISIONS-}
    date=${rest%%--*}
    case $date in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;; *) date=0000-00-00 ;; esac
    printf '%s\t%s\n' "$date" "$f"
  done | LC_ALL=C sort -t$'\t' -k1,1 -k2,2 | cut -f2-)
  comb=$(mktemp "$GT_TMP/comb.XXXXXX") || return 1
  bfile=$(mktemp "$GT_TMP/bfile.XXXXXX") || { rm -f "$comb"; return 1; }
  dl_journal_index "$base_file" | cut -f3- >"$bfile"
  {
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      dl_journal_index "$f" | cut -f3-
    done <<<"$sorted"
    if [ -e "$head_file" ]; then dl_journal_index "$head_file" | cut -f3-; fi
  } >"$comb"
  # The base entries are the reconstruction's prefix: every one of them, in order,
  # before anything the train appended. A base journal with no entry lines is no
  # compaction to verify (leg one already told the story) — red.
  awk 'FNR == NR { b[++na] = $0; next } { c[++nc] = $0 }
    END { if (na == 0) exit 1; for (i = 1; i <= na; i++) if (c[i] != b[i]) exit 1 }' "$bfile" "$comb"
  rc=$?
  rm -f "$comb" "$bfile"
  return "$rc"
}


if [ "$prose_mode" != off ]; then
  dec_out=$(run_decisions_step 2>&1)
  dec_rc=$?
  printf '%s\n' "$dec_out" >"$logs/train-decisions.log"
  [ -n "$dec_out" ] && printf '%s\n' "$dec_out"
  echo "decisions rc=$dec_rc (log: $logs/train-decisions.log)"
  if [ "$dec_rc" -ne 0 ]; then
    all_green=""
    failures="${failures:+$failures,}decisions"
  fi
fi

# --- check execution (ticket #288: the configured checks run in parallel) ---------------
# Every configured check runs on the stacked train top, each with its own log file.
# The non-serial checks launch together and run at the same time; a heavy check still
# takes its slot through heavy.sh, so the machine-wide heavy.slots limit holds. A
# check carrying `serial: true` is kept out of the parallel set: it runs alone, after
# the set drains, in config order. Every check finishes before the result is decided,
# and the report lines keep the config order and the old shape — the first failing
# check in config order is named first.
check_rc_dir=$(mktemp -d "$GT_TMP/rc.XXXXXX") || dl_die "cannot create the check rc directory"
# The runner pids still in flight (indexed by check position, cleared once waited).
# Every index starts bound: a serial check is never launched in the parallel phase,
# and `set -u` refuses an unbound ELEMENT reference even on a declared array.
declare -a check_pids=()
for ((i = 0; i < count; i++)); do check_pids[i]=""; done

# check_stall_secs INDEX — the stall bound of checks[INDEX] in whole seconds, or ""
# when the check carries no usable stall_minutes (absent, zero, negative, malformed).
# A fraction is allowed (0.05 = 3 s); the bound never drops below one second.
# The value may arrive in EXPONENTIAL notation: the JSON readers render a tiny bound
# exponentially (jq `1E-7`, python3 `1e-05`), so the parser accepts either case and
# sign — a valid bound is never dropped as malformed (ticket #309).
check_stall_secs() {
  awk -v m="$(check_field "$1" stall_minutes "")" 'BEGIN {
    if (m !~ /^[0-9]+([.][0-9]+)?([eE][-+]?[0-9]+)?$/) exit 1
    if (m + 0 <= 0) exit 1
    s = int(m * 60)
    print (s < 1 ? 1 : s)
  }'
}

# check_log_mtime LOG — the log's last-modification epoch seconds, "" when unreadable
# (the stall guard then treats the log as fresh: a stat failure never stops a check).
check_log_mtime() {
  local mt
  mt=$(stat -c %Y "$1" 2>/dev/null) || mt=$(stat -f %m "$1" 2>/dev/null) || true
  printf '%s' "$mt"
}

# check_log INDEX — the check's log path. The index folds in ahead of the sanitised name
# (ticket #309), so no two checks can ever share a log path: the duplicate-name refusal
# at config load is the contract, the index is the belt — a config that slips past the
# refusal (this script reads the config with its own jq/python3, not loadConfig) still
# gives every check its own log.
check_log() {
  local name
  name=$(check_field "$1" name "check-$(( $1 + 1 ))")
  printf '%s\n' "$logs/train-$1-${name//[^A-Za-z0-9_.-]/_}.log"
}

# check_runner INDEX — run checks[INDEX] to its end and record its rc in the rc dir.
# The check runs in its OWN process group (job control), so a stall kill reaches the
# whole tree — a heavy check's slot fd rides with it. The wrapper writes the check's
# rc when the check ends; the runner reads the rcfile's existence as the completion
# signal, so no process-state probing is needed. Launched in the background for a
# parallel check and for a serial one (waited on at once): the body is the same.
check_runner() {
  local i=$1
  local command heavy stall log rcfile inner mt idle
  command=$(check_field "$i" command "")
  heavy=$(check_field "$i" heavy true)
  stall=$(check_stall_secs "$i")
  log=$(check_log "$i")
  rcfile="$check_rc_dir/$i"
  set -m
  if [ "$heavy" = false ]; then
    { bash -c "$command"; printf '%s' "$?" >"$rcfile"; } >"$log" 2>&1 &
  else
    { "$scripts_dir/heavy.sh" bash -c "$command"; printf '%s' "$?" >"$rcfile"; } >"$log" 2>&1 &
  fi
  inner=$!
  set +m
  # A gate that is interrupted must not orphan its checks: they sit in their own
  # process groups, so a signal to the gate alone would miss them. The runner's
  # trap forwards the stop to the check's group, escalating TERM to KILL.
  stop_inner() {
    kill -TERM -- "-$inner" 2>/dev/null
    local n=0
    while [ "$n" -lt 5 ] && kill -0 "$inner" 2>/dev/null; do sleep 0.2; n=$((n + 1)); done
    kill -KILL -- "-$inner" 2>/dev/null
  }
  trap 'stop_inner; exit 143' TERM INT HUP
  if [ -z "$stall" ]; then
    wait "$inner"
    return 0
  fi
  # The stall guard: a log quiet for `stall` seconds stops the whole group. The
  # quiet window opens at launch, so a heavy check queued behind a busy slot
  # counts too — a check that cannot start is a check that cannot pass.
  while [ ! -e "$rcfile" ]; do
    sleep 1
    [ -e "$rcfile" ] && break
    mt=$(check_log_mtime "$log")
    [ -n "$mt" ] || continue
    idle=$(( $(date +%s) - mt ))
    [ "$idle" -ge "$stall" ] || continue
    stop_inner
    printf 'stalled: no output for %s minute(s) — the check was stopped (rc 124)\n' \
      "$(check_field "$i" stall_minutes "")" >>"$log"
    wait "$inner" 2>/dev/null
    # The rc is the runner's (124, the watchdog's stopped-child code) — unless the
    # check finished inside the kill race and the wrapper wrote its own rc first.
    [ -e "$rcfile" ] || printf '%s' 124 >"$rcfile"
    return 0
  done
  wait "$inner" 2>/dev/null
  return 0
}

# gate_stop_runners — the gate's own stop: remove the run's temp directory (ticket #390),
# TERM every runner in flight (each forwards to its check's group), give the escalation
# a moment, then KILL the runners left.
# Cleared entries keep a recycled pid out of every kill. Invoked via the traps below
# (shellcheck cannot trace trap-by-name).
# shellcheck disable=SC2329
gate_stop_runners() {
  trap - EXIT INT TERM HUP
  rm -rf "$GT_TMP"
  local p any=""
  for p in ${check_pids[@]+"${check_pids[@]}"}; do
    [ -n "$p" ] && any=yes
  done
  rm -rf "$check_rc_dir"
  [ -n "$any" ] || return 0
  for p in ${check_pids[@]+"${check_pids[@]}"}; do
    [ -n "$p" ] && kill -TERM "$p" 2>/dev/null
  done
  sleep 1.5
  for p in ${check_pids[@]+"${check_pids[@]}"}; do
    [ -n "$p" ] && kill -KILL "$p" 2>/dev/null
  done
}
trap gate_stop_runners EXIT
trap 'gate_stop_runners; exit 143' INT TERM HUP

# The parallel set: every non-serial check launches at once. Heavy checks queue inside
# heavy.sh, so the machine-wide slot limit holds without any gate-side coordination.
for ((i = 0; i < count; i++)); do
  if [ "$(check_field "$i" serial false)" = false ]; then
    check_runner "$i" &
    check_pids[i]=$!
  fi
done
for ((i = 0; i < count; i++)); do
  [ -n "${check_pids[i]}" ] || continue
  wait "${check_pids[i]}"
  check_pids[i]=""
done
# The serial set: each runs alone, after the parallel set has drained, in config order.
# Membership comes from the config field, not from the pid array (cleared entries mark
# "waited", not "serial").
for ((i = 0; i < count; i++)); do
  [ "$(check_field "$i" serial false)" = false ] && continue
  check_runner "$i" &
  check_pids[i]=$!
  wait "${check_pids[i]}"
  check_pids[i]=""
done

# The report: config order, the old line shape, the old summary extraction. A check
# whose runner died without recording an rc is red (fail-closed).
for ((i = 0; i < count; i++)); do
  name=$(check_field "$i" name "check-$((i + 1))")
  log=$(check_log "$i")
  rcfile="$check_rc_dir/$i"
  if [ -e "$rcfile" ]; then
    rc=$(cat "$rcfile")
    [[ "$rc" =~ ^[0-9]+$ ]] || rc=1
  else
    rc=1
  fi
  echo "$name rc=$rc (log: $log)"
  [ "$rc" -eq 0 ] || {
    all_green=""
    case ",$failures," in
      *",$name,"*) ;; # already listed — the built-in ledger step and a configured check can share the name
      *) failures="${failures:+$failures,}$name" ;;
    esac
  }
  pattern=$(check_field "$i" summary "")
  if [ -n "$pattern" ]; then
    summary+="$(grep -E -- "$pattern" "$log" | tail -n 3)"$'\n'
  else
    summary+="$(tail -n 2 "$log")"$'\n'
  fi
done
printf '%s' "$summary" | sed '/^$/d'

# --- scenario stage (dark-factory spec §5) ---------------------------------------
# The on/off call uses the SAME pure module (config.ts: loadConfig + scenariosOn) the
# stage and the doctor use, so all three agree: loadConfig resolves the config from the
# MAIN worktree's .devloop.json, i.e. the same single main-root config the stage and the
# doctor read — NOT whatever is checked out at the train top here. When the call cannot
# be made (no node, no modules, an incomplete module candidate), the stage is skipped:
# the gate degrades to its pre-stage behaviour and the doctor reports the defect — an
# undeterminable store is not a green light for anything.
scen_src=""
for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
  # The same three modules the stage itself requires: an incomplete candidate must read
  # as "the call cannot be made" (degrade), never as runnable.
  if [ -f "$cand/config.ts" ] && [ -f "$cand/scenarios.ts" ] && [ -f "$cand/scenario-run.ts" ]; then
    scen_src=$cand
    break
  fi
done
scen_on=off
if [ -n "$scen_src" ] && command -v node >/dev/null 2>&1; then
  detected=$(
    SCEN_SRC=$scen_src node --input-type=module -e '
const { loadConfig, scenariosOn } = await import(process.env.SCEN_SRC + "/config.ts");
const cfg = loadConfig(process.cwd());
process.stdout.write(cfg && scenariosOn(cfg) ? "on" : "off");
' 2>/dev/null
  )
  [ "$detected" = "on" ] && scen_on=on
fi
if [ "$scen_on" = on ] && [ -n "$all_green" ]; then
  # The stage runs on the train top and inherits the gate's stdout; its own lines land in
  # train-scenarios.log. The stage never prints the TRAIN word — this gate owns it. A red
  # stage is a red train WITHOUT the record; the stage's exit 2 (usage/config) propagates
  # as the gate's exit 2, like the gate's own config errors.
  "$scripts_dir/scenario-stage.sh"
  scen_rc=$?
  if [ "$scen_rc" -ne 0 ]; then
    git checkout -q --detach "$DL_REMOTE/$DL_BASE"
    [ "$scen_rc" -eq 2 ] && exit 2
    gate_record red scenarios "$(stacked_csv)"
    echo "TRAIN RED"
    exit 1
  fi
elif [ "$scen_on" = on ]; then
  echo "scenarios skipped"
fi

git checkout -q --detach "$DL_REMOTE/$DL_BASE"
if [ -n "$all_green" ]; then
  # The record rows: the stacking loop's per-branch facts. The TOP branch's gated
  # head carries the gate's compaction commit when the gate added one — the merge
  # replays train-<branch> ranges against this head and verifies it (#251, #280).
  records=""
  for ((ri = 0; ri < ${#stacked[@]}; ri++)); do
    records+="${stacked[ri]} ${stack_src[ri]} ${stack_gated[ri]} pending"$'\n'
  done
  printf '%s' "$records" >"$train_file"
  # Per-train green ledger (ticket #251): one entry per green train, keyed by the base oid
  # and the ordered branch list; the ts-prefixed name lets the merge pick the newest entry
  # when a re-gate supersedes one. Another train's run never touches this directory.
  trains_dir=$(dl_trains_dir)
  mkdir -p "$trains_dir"
  # The BASE, not a train branch: the stacking loop leaves base_ref pointing at the LAST
  # train branch (the train-<branch> ref stack_branch writes) — reading it here would
  # key the entry on the stacked train's tip. The worktree is detached at the base right above.
  base_oid=$(git rev-parse "$DL_REMOTE/$DL_BASE")
  entry="$trains_dir/$(date +%s%3N)-$(dl_train_sig "$base_oid" "$(stacked_csv)").txt"
  awk -v b="$base_oid" 'NF {print $0, b}' <<<"$records" >"$entry.tmp.$$" && mv "$entry.tmp.$$" "$entry"
  gate_record green - "$(stacked_csv)"
  echo "TRAIN GREEN"
  exit 0
fi
gate_record red "$failures" "$(stacked_csv)"
echo "TRAIN RED"
exit 1
