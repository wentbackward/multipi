#!/usr/bin/env bash
# tests/fixtures/serial-overlap-stress.sh — the #327 serial-overlap regression fixture.
#
# It pins the gate-train leg-(c) shape: one parallel check plus two serial checks, each
# stamping begin/end windows into its own log, and the part-03 pin that reads them
# (ts_begin/ts_end + iv_overlaps, mirrored below). Three modes:
#
#   default         N gate runs under L busy loops (defaults N=10, L=32). The pin must
#                   flag ZERO runs. Exit 0 on zero flags, 1 on any flag or a red gate.
#   --real-overlap  No gate run. Plant log windows that genuinely overlap: a serial
#                   check sharing the machine. The same read+pin path must flag them.
#                   Exit 0 when the pin reddens (it is not blind), 1 when it stays
#                   silent. Guards every future hardening against blinding the pin.
#   --old-stamps    The historical shape: date +%s%3N stamps. Reports flags per run.
#                   Informational — always exit 0. The inversion is load-dependent, so
#                   a clean run here proves nothing; a flagged run reproduces #327.
#
# Why the fixture stamps are monotonic (the #327 fix): date +%s%3N reads CLOCK_REALTIME
# through the vDSO, the kernel's fast user-space clock-read path. Under CPU pressure it
# returned causally impossible values: a later read landing up to ~893 ms behind an
# earlier one — 55 backward pairs in 5000 at ambient load, 52 in 2000 under 32 busy
# loops. The system clock never stepped: 0 steps in 500 s, realtime agreeing with
# monotonic within 10 ms throughout, single date invocations internally consistent.
# The gate's join was sound all along: its drain-wait precedes every serial launch, and
# monotonic stamps kept the true order in the very runs where wall stamps inverted.
# /proc/uptime is kernel-formatted and monotonic: 0 backward deltas in 4000 paired
# reads under identical fork and scheduling exposure. Its 10 ms resolution is ample for
# 2 s windows and the 30-110 ms serial gaps it measures. Margin-based hardening was
# rejected: the anomaly reaches ~900 ms, so a margin safe against it would mask real
# overlaps of the same size. See docs/DECISIONS.md (#327) for the full record.
#
# Usage: serial-overlap-stress.sh [--iters N] [--loops L] [--real-overlap]
#                                 [--old-stamps] [--keep]
# The gate runs against a throwaway project under $TMPDIR (fake-gh, scrubbed PATH,
# isolated MULTIPI_HOME — the smoke fixture's posture). --keep retains the scratch root
# and prints its path. Every process the harness starts is cleaned up on exit.
#
# Exit: 0 the mode's success condition holds; 1 a flag or red gate the mode fails on;
#       2 usage or a broken environment.
set -u
case "${BASH_SOURCE[0]}" in
  */*) _fx=${BASH_SOURCE[0]%/*} ;;
  *) _fx=. ;;
esac
fixtures_dir=$(cd -- "$_fx" && printf '%s' "$PWD")
plugin=$(cd -- "$fixtures_dir/../.." && printf '%s' "$PWD")

usage() {
  echo "usage: serial-overlap-stress.sh [--iters N] [--loops L] [--real-overlap] [--old-stamps] [--keep]" >&2
  exit 2
}
ITERS=10
LOOPS=32
MODE=default
KEEP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --iters) [ $# -ge 2 ] || usage; ITERS=$2; shift 2 ;;
    --loops) [ $# -ge 2 ] || usage; LOOPS=$2; shift 2 ;;
    --real-overlap) MODE=real-overlap; shift ;;
    --old-stamps) MODE=old-stamps; shift ;;
    --keep) KEEP=1; shift ;;
    *) usage ;;
  esac
done
# ITERS must be >=1: a zero-iteration run loops no body and prints PASS — vacuous
# green (ticket #340). LOOPS 0 is legitimate: no busy load on purpose.
[[ "$ITERS" =~ ^[1-9][0-9]*$ && "$LOOPS" =~ ^[0-9]+$ ]] || usage

# --- the environment: the smoke fixture's posture, standalone -----------------------
W=$(mktemp -d "${TMPDIR:-/tmp}/r327-stress.XXXXXX") || { echo "stress: cannot create the scratch root" >&2; exit 2; }
export MULTIPI_HOME="$W/home" MULTIPI_LOCK_DIR="$W/locks" MULTIPI_GH_SETTLE_SECONDS=0
export FAKE_GH_DIR="$W/gh" GIT_CONFIG_GLOBAL="$W/gitconfig"
mkdir -p "$W/bin" "$W/home" "$W/locks" || exit 2
# The policy shims never adjudicate the loop's own verification (ticket #151): scrub
# before the first git call, then prepend fake-gh (never on PATH during the scrub).
# shellcheck disable=SC1091 # the sourced library is its own checked input under the
# Makefile's pinned scripts/ CWD; this fixture reaches it through $plugin at run time.
. "$plugin/scripts/lib/common.sh"
PATH="$(dl_scrub_policy_shims "$PATH")" || exit 2
export PATH
ln -s "$plugin/tests/fake-gh" "$W/bin/gh"
export PATH="$W/bin:$PATH"
git config --global user.name tester
git config --global user.email tester@example.invalid
git config --global init.defaultBranch main

loop_pids=()
# shellcheck disable=SC2329 # invoked via the traps below (trap-by-name)
cleanup() {
  local p
  for p in ${loop_pids[@]+"${loop_pids[@]}"}; do kill "$p" 2>/dev/null; done
  wait 2>/dev/null
  if [ "$KEEP" = 1 ]; then
    echo "stress: kept the scratch root $W"
  else
    rm -rf "$W"
  fi
}
trap cleanup EXIT INT TERM

# The pin, mirrored from tests/smoke-parts/03-gate-chain.sh (leg (c)). Keep the two in
# step: a pin change there belongs here in the same change, and vice versa.
logs="$W/home/project/logs"
ts_begin() { awk -v k="$2" '$1 == "begin" && $2 == k { print $3; exit }' "$1"; }
ts_end() { awk -v k="$2" '$1 == "end" && $2 == k { print $3; exit }' "$1"; }
iv_overlaps() { [ "$1" -lt "$4" ] && [ "$3" -lt "$2" ]; }
# pin_flag LOGDIR — print the overlap the logs show, or nothing when the pin is clean.
pin_flag() {
  local d=$1 pb pe s1b s1e s2b s2e
  pb=$(ts_begin "$d/train-sp-par.log" p1); pe=$(ts_end "$d/train-sp-par.log" p1)
  s1b=$(ts_begin "$d/train-sp-ser1.log" s1); s1e=$(ts_end "$d/train-sp-ser1.log" s1)
  s2b=$(ts_begin "$d/train-sp-ser2.log" s2); s2e=$(ts_end "$d/train-sp-ser2.log" s2)
  local v
  for v in "$pb" "$pe" "$s1b" "$s1e" "$s2b" "$s2e"; do
    [[ "$v" =~ ^[0-9]+$ ]] || { echo "NONNUMERIC stamps par=[$pb,$pe] ser1=[$s1b,$s1e] ser2=[$s2b,$s2e]"; return 0; }
  done
  if iv_overlaps "$pb" "$pe" "$s1b" "$s1e"; then
    echo "OVERLAP par/ser1 par=[$pb,$pe] ser1=[$s1b,$s1e] gap=$((s1b - pe))ms"
  elif iv_overlaps "$pb" "$pe" "$s2b" "$s2e"; then
    echo "OVERLAP par/ser2 par=[$pb,$pe] ser2=[$s2b,$s2e] gap=$((s2b - pe))ms"
  elif iv_overlaps "$s1b" "$s1e" "$s2b" "$s2e"; then
    echo "OVERLAP ser1/ser2 ser1=[$s1b,$s1e] ser2=[$s2b,$s2e] gap=$((s2b - s1e))ms"
  fi
}

# --- the fixture project: leg (c)'s shape on its own branch --------------------------
git init -q --bare "$W/origin.git"
git clone -q "$W/origin.git" "$W/project" 2>/dev/null
cd "$W/project" || exit 2
echo "line one" >src.txt
git add . && git commit -q -m "chore: start" && git push -q origin main
git checkout -q -b feat/327-serial origin/main
if [ "$MODE" = old-stamps ]; then
  cat >tstamp.sh <<'EOF'
#!/usr/bin/env bash
# The historical #327 shape — kept ONLY to reproduce the defect on demand.
echo "begin $1 $(date +%s%3N)"
sleep "$2"
echo "end $1 $(date +%s%3N)"
EOF
else
  cat >tstamp.sh <<'EOF'
#!/usr/bin/env bash
# Monotonic stamps: CLOCK_BOOTTIME ms from /proc/uptime. See this fixture's header.
stamp() { awk '{ printf "%d", $1 * 1000; exit }' /proc/uptime; }
echo "begin $1 $(stamp)"
sleep "$2"
echo "end $1 $(stamp)"
EOF
fi
chmod +x tstamp.sh
cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "checks": [
    {"name": "sp-par", "command": "./tstamp.sh p1 2", "heavy": false},
    {"name": "sp-ser1", "command": "./tstamp.sh s1 2", "heavy": false, "serial": true},
    {"name": "sp-ser2", "command": "./tstamp.sh s2 2", "heavy": false, "serial": true}
  ],
  "heavy": {"slots": 2, "poll_seconds": 1}
}
EOF
git add -A && git commit -q -m "test: serial-overlap fixture (Refs #327)" && git push -q -u origin feat/327-serial

case "$MODE" in
real-overlap)
  # A serial check genuinely sharing the machine: ser1's window sits inside par's.
  # The stamp values are arbitrary integers — the pin reads intervals, not sources.
  mkdir -p "$logs"
  printf 'begin p1 1000\nend p1 3000\n' >"$logs/train-sp-par.log"
  printf 'begin s1 2500\nend s1 4500\n' >"$logs/train-sp-ser1.log"
  printf 'begin s2 4600\nend s2 6600\n' >"$logs/train-sp-ser2.log"
  flag=$(pin_flag "$logs")
  if [ -n "$flag" ]; then
    echo "REAL-OVERLAP FLAGGED: $flag"
    echo "the pin reddens a genuine overlap — not blind"
    exit 0
  fi
  echo "REAL-OVERLAP MISSED: the pin stayed silent on a genuine overlap" >&2
  exit 1
  ;;
esac

# --- the stress runs (default and old-stamps share this path) ------------------------
if [ "$LOOPS" -gt 0 ]; then
  echo "stress: starting $LOOPS busy loops"
  for ((l = 0; l < LOOPS; l++)); do
    ( while :; do :; done ) &
    loop_pids+=($!)
  done
fi
flags=0
runs=0
for ((n = 1; n <= ITERS; n++)); do
  rm -f "$logs/train-sp-par.log" "$logs/train-sp-ser1.log" "$logs/train-sp-ser2.log"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/327-serial 2>&1)
  rc=$?
  runs=$((runs + 1))
  if [ "$rc" != 0 ]; then
    flags=$((flags + 1))
    echo "RUN $n: GATE_RC=$rc (the fixture must gate green for the pin to mean anything)"
    echo "$out" | tail -3
    continue
  fi
  flag=$(pin_flag "$logs")
  if [ -n "$flag" ]; then
    flags=$((flags + 1))
    echo "RUN $n: FLAG $flag"
  else
    pb=$(ts_begin "$logs/train-sp-par.log" p1); pe=$(ts_end "$logs/train-sp-par.log" p1)
    s1b=$(ts_begin "$logs/train-sp-ser1.log" s1); s1e=$(ts_end "$logs/train-sp-ser1.log" s1)
    echo "RUN $n: clean gap(par->ser1)=$((s1b - pe))ms"
  fi
done
echo "SUMMARY: mode=$MODE flagged=$flags/$runs loops=$LOOPS"
case "$MODE" in
old-stamps)
  echo "old-stamps is informational: date-based stamps invert under load at will (#327)."
  exit 0
  ;;
esac
if [ "$flags" -eq 0 ]; then
  echo "PASS: zero false overlaps across $runs runs under $LOOPS busy loops"
  exit 0
fi
echo "FAIL: $flags/$runs runs flagged — the serial-overlap pin is racing again" >&2
exit 1