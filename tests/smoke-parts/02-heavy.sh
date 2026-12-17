#!/usr/bin/env bash
# tests/smoke-parts/02-heavy.sh — heavy.sh: slot ports, rc passthrough, the emptied-PATH bootstrap, queueing and the dead-holder sweep.
# Migrated verbatim from the tests/smoke.sh monolith by #308; the legs are unchanged.
# The cwd must be the fixture project: the port pin reads the fixture config's heavy block.
# $plugin / $work / $smoke_real_git are set by smoke_part_init (smoke-lib.sh); the checker
# cannot see assignments across the source boundary — the SC2154 wiki's own remedy applies.
# shellcheck disable=SC2154
set -u
. "${BASH_SOURCE[0]%/*}/../smoke-lib.sh"
smoke_part_init "02-heavy"
smoke_seed_project

# --- heavy.sh -----------------------------------------------------------------
expect "heavy.sh exports the slot port (base + slot*step)" "9110" \
  "$(bash "$plugin/scripts/heavy.sh" bash -c 'echo $SMOKE_PORT' 2>/dev/null)"
expect "heavy.sh passes through a zero exit" "0" \
  "$(bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1; echo $?)"
expect "heavy.sh passes through a non-zero exit" "1" \
  "$(bash "$plugin/scripts/heavy.sh" false >/dev/null 2>&1; echo $?)"
# #76 bootstrap parity with gate-train (the #70/#76 pure-builtin form): a PATH that an
# upstream actor scrubbed or EMPTIED entirely carries no coreutils — the old
# dirname(1)-era bootstrap 127'd into a command-not-found cascade before the usage
# check ran. The usage path is builtin-reachable on ANY PATH (named error, rc 2).
heavy_abs_bash=$(command -v bash)
hout=$(env PATH= "$heavy_abs_bash" "$plugin/scripts/heavy.sh" 2>&1)
hrc=$?
expect "heavy.sh: an emptied PATH still reaches the named usage error (pure-builtin bootstrap)" "2" "$hrc"
echo "$hout" | grep -qF "usage: heavy.sh" && pass "heavy.sh: the usage line is printed under an empty PATH" ||
  fail "heavy.sh usage under an empty PATH: $hout"

# Three 6-second jobs on two slots: the third must wait for a slot to free. The first
# two START MARKERS are waited on before job 3 launches: under the split's parallel load
# a wall-clock stagger can reorder the jobs' ends, and the fixture must pin the slot
# contract (job 3 never overlaps two holders, and it reports the busy state), not the
# scheduler's order. The 6-second window keeps job 3's slot attempt inside the hold
# window even under heavy fork storms.
start=$(date +%s)
for n in 1 2; do
  bash "$plugin/scripts/heavy.sh" bash -c "echo start $n \$(date +%s) slot \$MULTIPI_SLOT; sleep 6; echo end $n \$(date +%s)" \
    >"$work/heavy-$n.out" 2>"$work/heavy-$n.err" &
  sleep 0.3
done
wait_for 30000 grep -q "^start 1 " "$work/heavy-1.out"
wait_for 30000 grep -q "^start 2 " "$work/heavy-2.out"
bash "$plugin/scripts/heavy.sh" bash -c "echo start 3 \$(date +%s) slot \$MULTIPI_SLOT; sleep 6; echo end 3 \$(date +%s)" \
  >"$work/heavy-3.out" 2>"$work/heavy-3.err" &
wait
cat "$work"/heavy-*.out
grep -q "all 2 slots busy" "$work/heavy-3.err" && pass "third heavy job reports that it waits" ||
  fail "third heavy job did not wait"
third_start=$(awk '/^start 3/ {print $3}' "$work/heavy-3.out")
first_end=$(awk '/^end 1/ {print $3}' "$work/heavy-1.out")
second_end=$(awk '/^end 2/ {print $3}' "$work/heavy-2.out")
if [ -n "$third_start" ] && [ -n "$first_end" ] && [ -n "$second_end" ]; then
  earliest_end=$([ "$first_end" -le "$second_end" ] && echo "$first_end" || echo "$second_end")
  [ "$third_start" -ge "$earliest_end" ] &&
    pass "third heavy job starts only after a slot frees" ||
    fail "third heavy job started at $third_start before the earliest of the first two ended at $earliest_end"
else
  fail "third heavy job starts only after a slot frees (markers missing: start=${third_start:-?} end1=${first_end:-?} end2=${second_end:-?})"
fi
echo "heavy: 3x6s jobs on 2 slots took $(($(date +%s) - start))s"

# --- heavy.sh: a dead holder's lock is FREE (ticket #68 secondary hygiene) ----------
# The incident's spin was killed mid-hold, leaving the slot lock on disk. (a) flock path:
# the kernel frees the flock when its last fd holder dies — a residual `slotN.lock` file
# occupies nothing, so a fresh job takes the slot at once. (b) mkdir path (no flock):
# a SIGKILLed holder skips its EXIT trap and leaves `slotN.d` with a dead pid — a WAITING
# instance must sweep it at acquisition, not poll forever on a ghost holder.
lockdir="$work/locks"
mkdir -p "$lockdir"
: >"$lockdir/slot1.lock"   # residual lock file of a dead (killed) holder
expect "heavy.sh takes a slot whose residual lock file was left by a dead holder" "0" \
  "$(bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1; echo $?)"
# #67 (review of #68 r1): a WORKING flock without --version (busybox-shaped) must take the
# FLOCK path — the old `flock --version` probe is a NAME check, not a capability check,
# and silently downgraded such a flock to the mkdir path. Emulate the profile: the
# fd-form `-n` acquisition works, everything else (`--version`, `-u`) fails.
rm -rf "$lockdir" && mkdir -p "$lockdir"   # fresh state: only this run's artifacts remain
bbflock="$work/bin-bbflock"
mkdir -p "$bbflock"
printf '#!/usr/bin/env bash\n[ "$1" = "-n" ] && exit 0\nexit 127\n' >"$bbflock/flock"
chmod +x "$bbflock/flock"
expect "heavy.sh (busybox-shaped flock: no --version, working -n) takes the FLOCK path" "0" \
  "$(PATH="$bbflock:$PATH" bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1; echo $?)"
[ -f "$lockdir/slot1.lock" ] && pass "the flock path's slot1.lock artifact was created" ||
  fail "no slot1.lock artifact — a working flock was downgraded to the mkdir path"
[ ! -d "$lockdir/slot1.d" ] && pass "no slot1.d: the mkdir path was not taken" ||
  fail "slot1.d exists — a working flock was downgraded to the mkdir path"
# Dead pid that is provably dead: spawn a process and reap it.
sleep 0.1 &
_reaped_pid=$!
wait "$_reaped_pid" 2>/dev/null
# No-flock environment for the mkdir path: a dead stub that answers `command -v` but
# fails a REAL non-blocking acquisition — heavy.sh's branch point is behavioural
# (have_flock performs an fd-form `-n` lock on a scratch file), so the stub emulates a
# flock-less (macOS-shaped) system honestly.
stubbin="$work/bin-noflock"
mkdir -p "$stubbin"
printf '#!/usr/bin/env bash\nexit 127\n' >"$stubbin/flock"
chmod +x "$stubbin/flock"
# Invocation with an ALREADY-AGED dead-owner dir: the sweep respects one poll tick of
# grace (#67) — a brand-new dir may belong to a holder between its mkdir and its pid
# write — so the plant is backdated; the pin stays on the dead-owner fact itself.
mkdir -p "$lockdir/slot1.d"
echo "$_reaped_pid" >"$lockdir/slot1.d/pid"
touch -t 202001010000.00 "$lockdir/slot1.d"
expect "heavy.sh (mkdir path) takes a slot whose owner pid is dead (swept at startup or acquisition)" "0" \
  "$(PATH="$stubbin:$PATH" bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1; echo $?)"
[ ! -d "$lockdir/slot1.d" ] && pass "the dead holder's slot dir is swept (startup or acquisition)" ||
  fail "dead holder's slot dir left in place: $lockdir/slot1.d"
# No pid file at all: a lock with no owner record must read as FREE, not alive.
# (The pre-fix fallback `kill -0 0` targets the CALLER'S own process group — it always
# answered "alive", so an ownerless dir was a permanent ghost.)
mkdir -p "$lockdir/slot1.d"
touch -t 202001010000.00 "$lockdir/slot1.d"
expect "heavy.sh (mkdir path) takes a slot whose holder left NO pid file (swept at startup or acquisition)" "0" \
  "$(PATH="$stubbin:$PATH" bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1; echo $?)"
[ ! -d "$lockdir/slot1.d" ] && pass "the ownerless slot dir is swept (startup or acquisition)" ||
  fail "ownerless slot dir left in place: $lockdir/slot1.d"
# A pid file containing 0: the old `^[0-9]+$` check admitted it, and `kill -0 0` answers
# for the CALLER'S own process group (always "alive") — exactly the fallback the function
# header forbids; the waiter spun on a ghost. Bounded: a regression must fail this pin
# fast, not hang the whole smoke on the spin.
mkdir -p "$lockdir/slot1.d"
echo 0 >"$lockdir/slot1.d/pid"
touch -t 202001010000.00 "$lockdir/slot1.d"   # backdated: the sweep grace tick (#67) must not slow the pin
# SLOTS=1: the ghosted slot is the ONLY slot, so acquisition (not a sibling slot) is what
# proves the pid-0 lock reads as FREE.
expect "heavy.sh (mkdir path) takes a slot whose pid file says 0" "0" \
  "$(MULTIPI_HEAVY_SLOTS=1 PATH="$stubbin:$PATH" timeout 30 bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1; echo $?)"
[ ! -d "$lockdir/slot1.d" ] && pass "the pid-0 slot dir is swept at acquisition" ||
  fail "pid-0 slot dir left in place: $lockdir/slot1.d"
# #67 (review of #68 r3): the ownerless=DEAD flip opened a sub-ms window — between a
# holder's mkdir and its pid write, a waiter's sweep saw the FRESH dir ownerless and
# could rm -rf it (two jobs, one slot). The sweep now respects ONE POLL TICK of grace:
# a fresh ownerless dir must SURVIVE the first tick and be swept once it has aged.
mkdir -p "$lockdir/slot1.d"
# BOUNDED (mirrors the pid-0 pin's rationale): an acquisition-regression spin would make the
# unbounded wait hang the whole smoke on the very class this pin exists to catch — 124 beats infinity.
MULTIPI_HEAVY_SLOTS=1 PATH="$stubbin:$PATH" timeout 30 bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1 &
_hgw=$!
# #84: the old fixed `sleep 0.3` + PRESENCE assert assumed the sweeper's first tick landed
# WITHIN the grace window — on a loaded box a slow spawn/first-tick delays that look past
# the 1 s grace and the pin flakes in both directions. Bounded-poll idiom (#82): poll for
# ABSENCE past the grace deadline instead (spawns + one busy tick + one aged sweep tick ≈ 3 s;
# 5 s mirrors the #82 bound). Load moves the arrival time, the poll absorbs it; a regression
# that stops the sweep exhausts the 5 s bound instead of hanging the suite.
# #86: the retired observation, named. The old presence assert directly observed the #67
# SURVIVAL property — a FRESH ownerless dir must ride out the first tick (sweeping it in the
# mkdir→pid-write window is the double-acquire the grace exists to prevent). The absence-poll
# below does NOT pin it: a deleted grace sweeps the fresh dir early, the job acquires early,
# rc 0, and all three asserts stay green — a grace regression would pass silently. The raced-
# window pin alternative is non-discriminating (the regressed window is sub-ms; DECISIONS
# 2026-11-18 #84, #86), so the one tick of coverage #84 surrendered is pinned directly
# below instead (ticket #88, the #86 review found NO test exercised the mtime grace at
# all): the fresh-dir not-sweepable pin drives slot_sweepable's extracted classifier —
# red against the pre-#67 classification (fresh ownerless read as dead → swept).
if wait_for 5000 [ ! -d "$lockdir/slot1.d" ]; then
  pass "the ownerless slot dir is swept once aged past its grace tick (sweep grace)"
else
  fail "the ownerless slot dir was neither swept nor freed within 5 s (stalled sweep or stalled tick loop?)"
fi
_hgw_rc=0; wait "$_hgw" || _hgw_rc=$?
expect "the aged ownerless dir is swept and the slot taken (grace, not a new ghost)" "0" "$_hgw_rc"
[ ! -d "$lockdir/slot1.d" ] && pass "the aged ownerless slot dir was swept" ||
  fail "the ownerless slot dir survived past its grace (a new permanent ghost?)"
# #88 (the #86 review tail): the FRESH direction, pinned directly. The pin above observes
# only the AGED direction (a deleted grace sweeps the fresh dir early, the job acquires
# early, rc 0 — still green: the note at the absence pin names this). Here the pin drives
# scripts/heavy.sh's ACTUAL classifier, extracted from the script rather than
# reimplemented (it must die if slot_sweepable's mtime contract changes): a FRESH
# (just-planted, mtime now) ownerless slotN.d is NOT sweepable at the fixture's 1 s poll,
# and its backdated twin is — the two edges of the one grace tick. Load-independent by
# construction: direct classification asserts, no tick to race, no fixed sleeps (#82).
_heavy_fns=$(sed -n -e '/^slot_holder_dead()/,/^}/p' -e '/^slot_sweepable()/,/^}/p' \
  "$plugin/scripts/heavy.sh")
_88_out=$(LOCKDIR="$lockdir" HEAVY_FNS="$_heavy_fns" bash -c '
  eval "$HEAVY_FNS"
  declare -F slot_holder_dead >/dev/null && declare -F slot_sweepable >/dev/null \
    || { echo fns-missing; exit 1; }   # an undefined function would return 127 and masquerade as not-sweepable
  echo declared
  poll_seconds=1                              # the fixture cadence (.devloop.json heavy.poll_seconds)
  # Phase-gate the planting (bounded spin, <= 0.6 s worst case): the classifier reads the
  # dir mtime truncated to WHOLE seconds, so a mkdir whose check crosses a second boundary
  # ages artificially and flips the classification (observed ~0.7% gate flake). Planting in
  # the early phase of the second keeps mkdir + check inside one second.
  while [ "$(date +%N)" -ge 400000000 ]; do :; done
  mkdir -p "$LOCKDIR/slot1.d"                 # fresh ownerless dir, mtime now
  slot_holder_dead "$LOCKDIR/slot1.d" \
    || { echo precond-not-dead; exit 1; }     # it is the MTIME gate that must keep it, not the pid logic
  slot_sweepable "$LOCKDIR/slot1.d" && echo FRESH-SWEEPABLE-BUG || echo fresh-not-sweepable
  touch -t 202001010000.00 "$LOCKDIR/slot1.d"  # the aged twin the aged-sweep pin plants
  slot_sweepable "$LOCKDIR/slot1.d" && echo aged-sweepable || echo AGED-NOT-SWEEPABLE-BUG
  rm -rf -- "$LOCKDIR/slot1.d"
')
echo "$_88_out" | grep -qx "fresh-not-sweepable" &&
  pass "a FRESH ownerless slot dir is NOT sweepable (the #67 survival direction, pinned directly)" ||
  fail "fresh ownerless slot dir classified sweepable (grace deleted?) or the #88 pin is broken: $_88_out"
echo "$_88_out" | grep -qx "aged-sweepable" &&
  pass "a backdated ownerless slot dir IS sweepable (the aged edge of the same grace tick)" ||
  fail "backdated ownerless slot dir not sweepable (the aged sweep would ghost?): $_88_out"
# WAITING instance: the only slot is held by a process that DIES while the waiter polls.
# Pre-fix the waiter's startup sweep already ran (holder was alive then) and it polled on
# the ghost forever; the fix sweeps the dead-owner dir at each acquisition attempt.
sleep 30 & _holder=$!
mkdir -p "$lockdir/slot1.d"
echo "$_holder" >"$lockdir/slot1.d/pid"
rm -f "$work/woke.flag"
MULTIPI_HEAVY_SLOTS=1 PATH="$stubbin:$PATH" bash "$plugin/scripts/heavy.sh" bash -c "sleep 2; echo woke >\"$work/woke.flag\"" &
_waiter=$!
sleep 1                          # the waiter is now polling on the (held) slot
kill -9 "$_holder" 2>/dev/null
wait "$_holder" 2>/dev/null      # reap: an unreaped zombie still answers kill -0 (looks alive)
deadline=$(( $(date +%s) + 15 ))
while [ ! -f "$work/woke.flag" ]; do
  [ "$(date +%s)" -ge "$deadline" ] && break
  sleep 0.5
done
[ -f "$work/woke.flag" ] && pass "a WAITING instance takes a slot whose holder dies mid-wait" || {
  fail "waiter never recovered from the dead holder (ghost slot)"
  kill "$_waiter" 2>/dev/null || true
}
wait "$_waiter" 2>/dev/null

smoke_part_done
