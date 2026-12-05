#!/usr/bin/env bash
# multipi-interrupt.sh — the operator's force-send (spec 2026-11-15 §3): queue a plain
# message into the project's wake inbox for the live orchestrator session. Usage:
#
#   scripts/multipi-interrupt.sh [--dry-run] "message"
#
# PINNED CONTRACT (test-pinned by the smoke):
#   0  intent queued (a live session consumes it on its next liveness tick) — or a
#      --dry-run verified it would be
#   4  bad usage (no/empty message, extra arguments, unknown flag)
#   5  no sidecar (or an unreadable one) / state not active|idle (nothing to queue into)
#   6  no live session to target (the kill-and-resume fallback is printed) — or the
#      intent write itself failed
#
# Mechanism (ticket #163): sidecar → state check → resolve the live target pid (the
# sessions registry's newest live session, else the sidecar pid when still alive) → write
# one intent to <state>/wake-inbox/<seq>-<kind>.json (the same channel the watchdog's
# wakes use; lv_write_intent). The retired channel (a paste into the session's pts) was
# output-direction: the bytes rendered on screen and the session's input queue never
# received them. Any live orchestrator session's extension consumes the inbox via
# pi.sendUserMessage — consumed = delivered, structurally.
#
# Every queue AND dry-run is appended to <state>/interrupts.log (timestamp, target pid,
# message, dry-run flag — one line per event, flattened and capped, the log's contract).
#
# Documented seams (both shared with multipi-watch.sh; see lib/liveness.sh):
#   MULTIPI_WATCH_NOW_MS  the issuing clock (canonical decimal epoch-ms) — intent
#                         timestamps and the dry-run's ledger use it, so tests drive the
#                         channel without sleeping.
set -u
scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$scripts_dir/lib/common.sh"
# shellcheck source=lib/liveness.sh
. "$scripts_dir/lib/liveness.sh"
LV_DAEMON_STAMP=$(lv_code_stamp "$scripts_dir/multipi-interrupt.sh")

die_usage() {
  echo "usage: scripts/multipi-interrupt.sh [--dry-run] \"message\"" >&2
  exit 4
}

dry=0
[ $# -gt 0 ] || die_usage
if [ "$1" = "--dry-run" ]; then
  dry=1
  shift
fi
[ $# -eq 1 ] || die_usage
msg=$1
[ -n "$msg" ] || die_usage

dl_load_config
[ -n "${DL_ROOT:-}" ] || { echo "multipi-interrupt: not inside a git repository" >&2; exit 4; }
sc=$(lv_sidecar)
lv_valid "$sc" || { echo "multipi-interrupt: no usable sidecar at ${sc} (the session may never have started liveness)" >&2; exit 5; }

state=$(lv_field "$sc" state)
case "$state" in active | idle) : ;; *)
  echo "multipi-interrupt: state is '${state}' — nothing to queue into (only active|idle)" >&2
  exit 5 ;;
esac
pid=$(lv_num "$sc" pid)
target=$(lv_pick_session_pid "$pid")
if [ -z "$target" ]; then
  lv_no_target_fallback "$pid"
  exit 6
fi

if [ "$dry" = 1 ]; then
  lv_interrupt_log 1 "$target" "$msg"
  echo "dry-run: would queue an interrupt intent for pid ${target}"
  exit 0
fi

seq=$(lv_write_intent interrupt "$msg") || {
  lv_no_target_fallback "$pid"
  exit 6
}
lv_interrupt_log 0 "$target" "$msg"
echo "queued interrupt intent ${seq} for pid ${target} (a live session consumes it on its next liveness tick)"
exit 0
