# shellcheck shell=bash
# tests/fixtures/serial-overlap-pin.sh — the #327 serial-overlap pin, shared.
#
# One copy of the log-window pin, sourced by BOTH consumers:
#   tests/fixtures/serial-overlap-stress.sh   (the standalone regression fixture)
#   tests/smoke-parts/03-gate-chain.sh        (leg (c), the serial-alone proof)
# Ticket #340: the two copies stood in step behind a comment alone. Drift would
# silently guard a stale shape, so the pin lives here and nowhere else.
#
# The pin reads the gate's per-check begin/end stamps and compares WINDOWS, so the
# stamp source is transparent to it: monotonic /proc/uptime millis (the #327 fix) or
# the historical date +%s%3N. Two windows overlap when a<s_end && c_start<b_end.
#
# Sourcing is side-effect free (the house rule, cf. scripts/lib/common.sh): the file
# only defines functions.
#
# Surface:
#   ts_begin LOG KEY     — the begin stamp for KEY in LOG, empty when absent
#   ts_end LOG KEY       — the end stamp for KEY in LOG, empty when absent
#   ts_all_numeric V...  — rc 0 when every arg is a non-empty decimal
#   iv_overlaps A B C D  — rc 0 when [A,B] and [C,D] overlap
#   pin_flag LOGDIR      — print the overlap the sp-*.log windows show, or nothing
#                          when the pin is clean; NONNUMERIC names unreadable stamps

ts_begin() { awk -v k="$2" '$1 == "begin" && $2 == k { print $3; exit }' "$1"; }
ts_end() { awk -v k="$2" '$1 == "end" && $2 == k { print $3; exit }' "$1"; }
ts_all_numeric() { # every arg a non-empty decimal
  local v
  for v in "$@"; do [[ "$v" =~ ^[0-9]+$ ]] || return 1; done
  return 0
}
iv_overlaps() { # [a,b] vs [c,d] overlap: a<d && c<b
  [ "$1" -lt "$4" ] && [ "$3" -lt "$2" ]
}
# pin_flag LOGDIR — print the overlap the logs show, or nothing when the pin is clean.
pin_flag() {
  local d=$1 pb pe s1b s1e s2b s2e
  pb=$(ts_begin "$d/train-sp-par.log" p1); pe=$(ts_end "$d/train-sp-par.log" p1)
  s1b=$(ts_begin "$d/train-sp-ser1.log" s1); s1e=$(ts_end "$d/train-sp-ser1.log" s1)
  s2b=$(ts_begin "$d/train-sp-ser2.log" s2); s2e=$(ts_end "$d/train-sp-ser2.log" s2)
  if ! ts_all_numeric "$pb" "$pe" "$s1b" "$s1e" "$s2b" "$s2e"; then
    echo "NONNUMERIC stamps par=[$pb,$pe] ser1=[$s1b,$s1e] ser2=[$s2b,$s2e]"
    return 0
  fi
  if iv_overlaps "$pb" "$pe" "$s1b" "$s1e"; then
    echo "OVERLAP par/ser1 par=[$pb,$pe] ser1=[$s1b,$s1e] gap=$((s1b - pe))ms"
  elif iv_overlaps "$pb" "$pe" "$s2b" "$s2e"; then
    echo "OVERLAP par/ser2 par=[$pb,$pe] ser2=[$s2b,$s2e] gap=$((s2b - pe))ms"
  elif iv_overlaps "$s1b" "$s1e" "$s2b" "$s2e"; then
    echo "OVERLAP ser1/ser2 ser1=[$s1b,$s1e] ser2=[$s2b,$s2e] gap=$((s2b - s1e))ms"
  fi
}