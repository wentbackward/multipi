#!/usr/bin/env bash
# tests/smoke-runner.sh — the smoke suite's parallel runner (ticket #308).
#
# Usage: bash tests/smoke-runner.sh [PARTS_DIR]     (default: tests/smoke-parts)
#
# The suite runs as parts: PARTS_DIR/*.sh, one subsystem each, executed in lexicographic
# (numeric-prefix) order. Every part is a heavy job, so each runs through scripts/heavy.sh
# on a RUNNER-PRIVATE outer pool (MULTIPI_LOCK_DIR=$pool/outer and MULTIPI_HEAVY_SLOTS=
# part count, set on the wrapper only). Those knobs never reach the part body: the wrapper
# strips MULTIPI_HEAVY_SLOTS, MULTIPI_SLOT and MULTIPI_LOCK_DIR, and smoke_part_init gives
# the part its OWN pool ($work/locks) at the CONFIG slot count — the pool world the
# monolith's single suite gave it — and a part nested inside a heavy call can never
# deadlock the pool it holds.
#
# Every part gets its own scratch root, its own counters and its own process group; the
# runner's traps forward INT/TERM/HUP to the whole tree (the #288 gate pattern).
#
# Report shape (pinned): the part legs — one PASS/FAIL line each — in part order; a part
# that is red dumps its full log under markers; then the summary line
#   smoke: N passed, M failed
# exactly (the gate's summary regex keys off it). Exit 0 only when EVERY part is green.
#
# Parity (pinned, #308): PARTS_DIR/manifest maps each part name to its expected leg count
# (green-run count). The runner reddens when a part's reported legs differ from the
# manifest — a leg lost or added without a manifest update — and when a manifest entry has
# no part file. A part that dies before writing its result trailer is red (fail-closed):
# a check that cannot report a result is not a check that passed. Its emitted legs still count
# in the summary (#326): a malformed or missing trailer reddens and names the part, and the
# summary counts the part's PASS/FAIL log lines, so the counts agree with the legs shown.
set -u
case "${BASH_SOURCE[0]}" in
  */*) _rl=${BASH_SOURCE[0]%/*} ;;
  *) _rl=. ;;
esac
plugin=$(cd -- "$_rl/.." && printf '%s' "$PWD")
. "$plugin/tests/smoke-scratch.sh"
# The runner's own scratch root: part logs, rc files, the private slot pool. Swept and
# trapped by the same policy as every part's (#224).
smoke_scratch_init || exit 1
run_root="$SMOKE_WORK"

parts_dir=${1:-$plugin/tests/smoke-parts}
[ -d "$parts_dir" ] || { echo "smoke: parts directory not found: $parts_dir" >&2; exit 1; }
manifest="$parts_dir/manifest"

# Discovery: lexicographic order over the *.sh files = the numeric-prefix order.
part_names=()
for f in "$parts_dir"/*.sh; do
  [ -e "$f" ] || continue
  part_names+=("$(basename "$f" .sh)")
done
[ ${#part_names[@]} -gt 0 ] || { echo "smoke: no parts found in $parts_dir" >&2; exit 1; }
n=${#part_names[@]}

pool="$run_root/heavy-pool"
mkdir -p "$pool" || { echo "smoke: cannot create the slot pool $pool" >&2; exit 1; }

# runner_stop — the runner's own stop: TERM every part's group, escalate to KILL.
# Waited entries are cleared, so a recycled pid never meets a kill (the #288 gate form).
# The runner's OWN scratch root goes the same way the parts' roots do (#224): the report
# is printed before EXIT fires, so removing the root loses nothing. The rm runs on EVERY
# path — including the no-parts-in-flight early return.
# shellcheck disable=SC2329 # invoked via the traps below (trap-by-name)
runner_stop() {
  trap - EXIT INT TERM HUP
  local p any=""
  for p in ${part_pids[@]+"${part_pids[@]}"}; do
    [ -n "$p" ] && any=yes
  done
  if [ -n "$any" ]; then
    for p in ${part_pids[@]+"${part_pids[@]}"}; do
      [ -n "$p" ] && kill -TERM -- "-$p" 2>/dev/null
    done
    sleep 1.5
    for p in ${part_pids[@]+"${part_pids[@]}"}; do
      [ -n "$p" ] && kill -KILL -- "-$p" 2>/dev/null
    done
  fi
  smoke_scratch_rm "${SMOKE_WORK:-}"
}
# The pids in flight, indexed by part position ("" = waited). Bind every index: `set -u`
# refuses an unbound ELEMENT reference, and a part is always launched below.
part_pids=()
for ((i = 0; i < n; i++)); do part_pids[i]=""; done
trap runner_stop EXIT
trap 'runner_stop; exit 143' INT TERM HUP

# Launch: each part in its OWN process group (job control), wrapped in heavy.sh on the
# private OUTER pool sized to the part count — every part takes its slot at once. The
# wrapper strips every runner knob from the part's environment: MULTIPI_HEAVY_SLOTS, then
# MULTIPI_SLOT (heavy.sh's outer slot number — not the part's), then MULTIPI_LOCK_DIR (the
# outer pool dir). smoke_part_init then builds the part's OWN pool ($work/locks) at the
# CONFIG slot count. The part's INTERNAL heavy.sh calls draw from that pool, so a part's
# fixtures see the same pool world the monolith gave them, and a nested heavy call can
# never deadlock the pool it holds. The wrapper records the part's exit code in the rc
# file; its existence is the completion signal.
set -m
for ((i = 0; i < n; i++)); do
  name=${part_names[i]}
  {
    # TWO pools, two levels. OUTER: the part is one heavy job on the runner-private pool
    # (n slots, every part takes a slot at once). INNER: the part's own heavy.sh calls
    # draw from the pool smoke_part_init builds ($work/locks) at the CONFIG slot count.
    # Every runner knob is STRIPPED for the part (MULTIPI_HEAVY_SLOTS, MULTIPI_SLOT,
    # MULTIPI_LOCK_DIR) — the runner's slot world must never leak into a part's fixtures
    # (trial run 2: a 2-slot queueing fixture ran on 12 slots and its legs reddened).
    MULTIPI_LOCK_DIR="$pool/outer" MULTIPI_HEAVY_SLOTS="$n" \
      bash "$plugin/scripts/heavy.sh" \
      env -u MULTIPI_HEAVY_SLOTS -u MULTIPI_SLOT -u MULTIPI_LOCK_DIR \
      bash "$parts_dir/$name.sh" \
      >"$run_root/log-$name" 2>&1
    printf '%s' "$?" >"$run_root/rc-$name"
  } &
  part_pids[i]=$!
done
set +m

# Wait for the whole set (the rc files, not the wait statuses, carry the verdicts).
for ((i = 0; i < n; i++)); do
  wait "${part_pids[i]}" 2>/dev/null || true
  part_pids[i]=""
done

overall=0
total_passed=0
total_failed=0

# log_legs LOG — echo "<passed> <failed>" counted from the emitter's own PASS/FAIL marker
# lines (#326). When the result trailer is unusable, the log lines are the only leg count
# there is; the report prints those same lines, so the summary agrees with what the reader
# sees. Counting only: the part is already red and named before this runs.
log_legs() {
  local log=$1 p=0 f=0 line
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "PASS "*) p=$((p + 1)) ;;
      "FAIL "*) f=$((f + 1)) ;;
    esac
  done <"$log"
  printf '%s %s\n' "$p" "$f"
}

# The report: part order. Legs first (one line each), then the part's own verdict, then —
# for a red part — its full log under markers (the monolith's inline command output had
# nowhere to go; a red part needs its context to be diagnosable).
for ((i = 0; i < n; i++)); do
  name=${part_names[i]}
  log="$run_root/log-$name"
  rcfile="$run_root/rc-$name"
  red=""
  if [ ! -e "$rcfile" ]; then
    red="died before it reported — no result trailer was written"
    overall=1
  else
    rc=$(cat "$rcfile" 2>/dev/null)
    [[ "$rc" =~ ^[0-9]+$ ]] || rc=1
    trailer=$(grep '^# SMOKE_PART_RESULT ' "$log" 2>/dev/null | tail -1)
    if [ -z "$trailer" ]; then
      red="produced no result trailer (exit $rc)"
      overall=1
      # #326: the trailer is unusable — count the legs the part did emit, so the summary
      # matches the leg lines the report shows. The red naming stays as it is.
      read -r l_passed l_failed <<<"$(log_legs "$log")"
      total_passed=$((total_passed + l_passed))
      total_failed=$((total_failed + l_failed))
    else
      t_name=$(printf '%s' "$trailer" | sed -n 's/.* name=\([^ ]*\).*/\1/p')
      t_passed=$(printf '%s' "$trailer" | sed -n 's/.* passed=\([0-9]*\).*/\1/p')
      t_failed=$(printf '%s' "$trailer" | sed -n 's/.* failed=\([0-9]*\).*/\1/p')
      t_rc=$(printf '%s' "$trailer" | sed -n 's/.* rc=\([0-9]*\).*/\1/p')
      if [ -z "$t_name" ] || [ -z "$t_passed" ] || [ -z "$t_failed" ] || [ -z "$t_rc" ]; then
        red="its result trailer is malformed: $trailer"
        overall=1
        # #326: the trailer is unusable — the emitted legs are the only count available.
        read -r l_passed l_failed <<<"$(log_legs "$log")"
        total_passed=$((total_passed + l_passed))
        total_failed=$((total_failed + l_failed))
      else
        legs=$((t_passed + t_failed))
        expected=$(awk -v want="$name" '$1 == want {print $2; exit}' "$manifest" 2>/dev/null)
        if [ "$t_name" != "$name" ]; then
          red="its trailer names '$t_name', not '$name'"
          overall=1
        elif [ "$t_rc" != "$rc" ]; then
          red="its trailer reports rc $t_rc but the part exited $rc"
          overall=1
        elif [ -z "$expected" ]; then
          red="ran $legs leg(s) but the manifest carries no entry for it"
          overall=1
        elif [ "$legs" -ne "$expected" ]; then
          red="ran $legs leg(s); the manifest expects $expected — a leg was lost or added without a manifest update"
          overall=1
        fi
        if [ "$rc" -eq 0 ] && [ "$t_failed" -eq 0 ]; then
          : # green
        else
          red="${red:+$red; }the part is red"
          overall=1
        fi
        total_passed=$((total_passed + t_passed))
        total_failed=$((total_failed + t_failed))
      fi
    fi
  fi
  grep -E '^(PASS|FAIL) ' "$log" 2>/dev/null || true
  if [ -n "$red" ]; then
    echo "smoke: FAIL part $name: $red"
    echo "----- part $name: full log -----"
    cat "$log" 2>/dev/null || true
    echo "----- end part $name -----"
  fi
done

# Manifest orphans: an entry with no part file is a leg's home gone missing.
if [ -f "$manifest" ]; then
  while read -r m_name m_count; do
    [ -n "$m_name" ] || continue
    case "$m_name" in \#*) continue ;; esac
    case "$m_count" in
      "" | *[!0-9]*)
        echo "smoke: FAIL manifest entry '$m_name' has a malformed leg count ('${m_count:-empty}')"
        overall=1
        continue
        ;;
    esac
    [ -f "$parts_dir/$m_name.sh" ] || {
      echo "smoke: FAIL manifest entry '$m_name' has no part file in $parts_dir"
      overall=1
    }
  done <"$manifest"
fi

echo "smoke: $total_passed passed, $total_failed failed"
exit "$overall"