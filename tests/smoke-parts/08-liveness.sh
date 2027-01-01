#!/usr/bin/env bash
# tests/smoke-parts/08-liveness.sh — the liveness operator scripts, the wake-inbox readers, the stall sections and the concurrent-run isolation.
# Migrated verbatim from the tests/smoke.sh monolith by #308; the legs are unchanged.
# $plugin / $work / $smoke_real_git are set by smoke_part_init (smoke-lib.sh); the checker
# cannot see assignments across the source boundary — the SC2154 wiki's own remedy applies.
# shellcheck disable=SC2154
set -u
. "${BASH_SOURCE[0]%/*}/../smoke-lib.sh"
smoke_part_init "08-liveness"
smoke_seed_project

# --- liveness operator scripts (spec 2026-11-15: status / interrupt / watch) -------
lvhome="$work/lv/home"
lvstate="$lvhome/project"
LVSC="$lvstate/orchestrator-state.json"
sleep 3600 & LVPID=$!
sleep 0.2 & DPID=$!; wait "$DPID" 2>/dev/null || true   # a known-DEAD pid
printf 'MemTotal:       16777216 kB\nMemAvailable:     1048576 kB\nBuffers:               0 kB\nSwapTotal:        2097152 kB\nSwapFree:          524288 kB\n' >"$work/lv-meminfo"
# mkstate STATE HB_AGO_MS SEQ STARTED_AGO_MS [PID] — a fabricated sidecar (LV_NOW pins the clock, else wall)
mkstate() {
  local state=$1 hbag=$2 seq=$3 sag=$4 pid=${5:-$LVPID} now tool=null
  now=$(if [ -n "${LV_NOW:-}" ]; then printf '%s' "$LV_NOW"; else date +%s%3N; fi)
  mkdir -p "$lvstate"
  [ "$seq" -gt 0 ] && tool="{\"name\":\"devloop_gate\",\"startedAt\":$((now - sag)),\"seq\":$seq}"
  printf '{"schema":1,"sessionId":"smoke","pid":%s,"state":"%s","tool":%s,"lastEventAt":%s,"lastTickAt":%s,"lastWakeSeq":-1}\n' \
    "$pid" "$state" "$tool" "$((now - hbag))" "$((now - hbag))" >"$LVSC"
}
lvget() { # lvget FIELD — one dotted field of the sidecar
  if [ -z "${MULTIPI_NO_JQ:-}" ] && command -v jq >/dev/null 2>&1; then jq -r ".$1" "$LVSC" 2>/dev/null
  else python3 -I -c 'import json,sys
v=json.load(open(sys.argv[2]))
for k in sys.argv[1].split("."):
    v=v[int(k)] if isinstance(v,list) else v[k]
print(v if isinstance(v,str) else json.dumps(v))' "$1" "$LVSC" 2>/dev/null; fi
}
lvstatus() { # lvstatus [ENV_KV ...] — run in the fixture repo; sets LV_RC and LV_LINE
  local line rc
  line=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" "$@" bash "$plugin/scripts/multipi-status.sh" 2>&1); rc=$?
  LV_RC=$rc; LV_LINE=$line
}

# (a) status: the pinned rc matrix + the OOM addendum (meminfo figures, the journalctl hint)
LV_LINE=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-status.sh" --bogus 2>&1); LV_RC=$?
expect "status rc 4: bad usage (an argument)" "4" "$LV_RC"
mkdir -p "$lvstate"; printf 'not-json{' >"$LVSC"
lvstatus
expect "status rc 4: a present-but-unreadable sidecar" "4" "$LV_RC"
mkstate active 1000 1 30000
lvstatus MULTIPI_STATUS_MEMINFO="$work/lv-meminfo"
expect "status rc 0: live (tool in flight, fresh heartbeat, pid alive)" "0" "$LV_RC"
echo "$LV_LINE" | grep -qF "LIVE" && pass "status rc 0 line says LIVE" || fail "status rc 0 line: $LV_LINE"
echo "$LV_LINE" | grep -qF "ram=1.0G swapfree=512M" && \
  pass "status line carries the fabricated meminfo figures (MULTIPI_STATUS_MEMINFO)" || \
  fail "status line lacks the meminfo figures: $LV_LINE"
mkstate idle 1000 0 0
lvstatus MULTIPI_STATUS_MEMINFO="$work/lv-meminfo"
expect "status rc 1: alive but idle" "1" "$LV_RC"
echo "$LV_LINE" | grep -qF "IDLE" && pass "status rc 1 line says IDLE" || fail "status rc 1 line: $LV_LINE"
mkstate active 200000 0 0
lvstatus
expect "status rc 2: a 200 s-old heartbeat (default bound 120 s) is a suspected WEDGE" "2" "$LV_RC"
echo "$LV_LINE" | grep -qiF "wedge" && pass "status rc 2 line names the WEDGE" || fail "status rc 2 line: $LV_LINE"
mkstate idle 200000 0 0
lvstatus MULTIPI_STATUS_STALE_MS=999999
expect "status honours MULTIPI_STATUS_STALE_MS (200 s heartbeat under a 1000 s bound is not stale)" "1" "$LV_RC"
# #78 (the #76 canonical-form class, first sibling gate): a LEADING-ZERO bound passes the
# all-digit gate, then bash honours "09" as 9 ms — a fresh sidecar flips to WEDGE (rc 2)
# and the operator's typo never surfaces. Spec §1a pins the stance: malformed ⇒ rc 4.
# A leading zero IS malformed: refuse it; never silently honour bash's reading.
mkstate active 1000 0 0
lvstatus MULTIPI_STATUS_STALE_MS=09
expect "status rc 4: a leading-zero MULTIPI_STATUS_STALE_MS is refused (pre-fix '09' was honoured as 9 ms and this FRESH sidecar reported WEDGE)" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "MULTIPI_STATUS_STALE_MS" && pass "status rc 4 names the offending seam" || fail "status rc 4 line: $LV_LINE"
mkstate active 200000 0 0
lvstatus MULTIPI_STATUS_STALE_MS=09
expect "status rc 4: the stale-sidecar case is a refusal too (never a silent state claim)" "4" "$LV_RC"
# #80 (the #78 review tail): the refusal OVER-NAMEDED the leading-zero class — a decimal
# or a negative value gets blamed for a leading-zero typo that isn't there. The line must
# stay accurate for EVERY refused shape: neutral "canonical decimal integer ms", the seam
# name kept (the pins above key off it), no leading-zero blame for a non-leading-zero shape.
mkstate active 1000 0 0
lvstatus MULTIPI_STATUS_STALE_MS=1.5
expect "status rc 4: a decimal MULTIPI_STATUS_STALE_MS is refused" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "MULTIPI_STATUS_STALE_MS must be a canonical decimal integer ms" && \
  pass "status rc 4 (1.5): the refusal is shape-neutral (canonical decimal integer ms)" || \
  fail "status rc 4 (1.5) line: $LV_LINE"
echo "$LV_LINE" | grep -qF "no leading zeros" && fail "status rc 4 (1.5) blames a leading-zero typo a decimal is not" \
  || pass "status rc 4 (1.5): no leading-zero blame for a decimal"
lvstatus MULTIPI_STATUS_STALE_MS=-1
expect "status rc 4: a negative MULTIPI_STATUS_STALE_MS is refused" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "no leading zeros" && fail "status rc 4 (-1) blames a leading-zero typo a negative is not" \
  || pass "status rc 4 (-1): no leading-zero blame for a negative"
mkstate active 200000 0 0
lvstatus MULTIPI_STATUS_STALE_MS=0
expect "status honours the CANONICAL zero (the arm is 0[0-9]* — bare '0' stays legal)" "2" "$LV_RC"
mkstate ended 1000 0 0
lvstatus
expect "status rc 3: state ended is dead" "3" "$LV_RC"
mkstate active 1000 1 1000 "$DPID"
lvstatus
expect "status rc 3: the sidecar pid is gone" "3" "$LV_RC"
echo "$LV_LINE" | grep -qF 'journalctl --since <start> | grep oom-kill' && \
  pass "status rc 3 (vanished pid) names the oom-kill journal check (the confirmed root cause)" || \
  fail "status rc 3 line lacks the oom hint: $LV_LINE"
rm -f "$LVSC"
# The pattern rides the ENVIRONMENT, never an argv (#395): lvstatus hands its args to
# `env`, and an argv-carried pattern sits in the wrapper's cmdline. pgrep -f scans
# EVERY process's cmdline machine-wide, so a loaded box — or a sibling run's wrapper,
# or a shell writing a script that carries the pattern — can hand the probe a match
# that is the harness itself (reproduced: rc 1 instead of rc 3 under burners). Environ
# is not cmdline: the probe then sees only real carriers of the pattern.
export MULTIPI_STATUS_PI_PAT='zz-zzygote-no-such-process'
lvstatus
unset MULTIPI_STATUS_PI_PAT
expect "status rc 3: no sidecar and no matching process" "3" "$LV_RC"
bash -c 'exec -a fake-pi-coding-agent sleep 20' & FPID=$!
sleep 0.3
lvstatus
expect "status rc 1: no sidecar but a matching pi process runs" "1" "$LV_RC"
echo "$LV_LINE" | grep -qiF "no liveness sidecar" && pass "status rc 1 (no sidecar) makes no liveness claim" || fail "status no-sidecar line: $LV_LINE"
kill "$FPID" 2>/dev/null || true

LV_NOW=1000000000000
wl="$lvstate/watch.log"
lvwatch() { # lvwatch [ENV_KV ...] — one-shot in the fixture repo; sets LV_RC/LV_LINE
  local line rc
  line=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" MULTIPI_WATCH_NOW_MS="$LV_NOW" "$@" bash "$plugin/scripts/multipi-watch.sh" 2>&1); rc=$?
  LV_RC=$rc; LV_LINE=$line
}
lvfresh() { rm -f "$wl"; rm -rf "$lvstate/wake-inbox"; }
# --- the wake-inbox readers (ticket #163): the pending dir REPLACES the old TTY file
# sink as the observable — every wake assertion now reads the intent the daemon wrote.
wk_get() { # wk_get FILE FIELD — one scalar field of an intent file
  if [ -z "${MULTIPI_NO_JQ:-}" ] && command -v jq >/dev/null 2>&1; then
    jq -r ".$2" "$1" 2>/dev/null
  else
    python3 -I -c 'import json,sys
v=json.load(open(sys.argv[2])).get(sys.argv[1])
print(v if isinstance(v,str) else json.dumps(v))' "$2" "$1" 2>/dev/null
  fi
}
wklist() { # wklist — the pending intent paths, oldest-first (createAt asc: the consumer's order)
  local d="$lvstate/wake-inbox" f
  [ -d "$d" ] || return 0
  for f in "$d"/*.json; do
    [ -e "$f" ] || continue
    printf '%s\t%s\n' "$(wk_get "$f" createAt)" "$f"
  done | sort -t$'\t' -k1,1n | cut -f2-
}
wk_n() { # wk_n — the pending intent count
  local n=0
  while IFS= read -r _; do n=$((n + 1)); done < <(wklist)
  echo "$n"
}
wk_first_msg() { # wk_first_msg — the oldest pending intent's message ("" when none)
  local f
  f=$(wklist | sed -n 1p)
  [ -n "$f" ] && wk_get "$f" message
}
wk_msgs() { # wk_msgs — every pending message, oldest-first, one per line
  local f
  while IFS= read -r f; do
    [ -n "$f" ] && wk_get "$f" message
  done < <(wklist)
}
# wk_seqnorm (stdin -> stdout): every embedded [seq=…] replaced by the placeholder
# [seq=<seq>]. The intent seq is dynamic (clock.pid.n), so the exact-message legs pin
# the TEMPLATE around the seq instead of its value (#243: every daemon-composed wake
# carries its own seq; a message whose bracket is missing or malformed fails these
# legs — the expectation carries the placeholder, the substitution cannot produce it).
wk_seqnorm() {
  sed -E 's/\[seq=[^]]*\]/[seq=<seq>]/'
}
wk_kind_n() { # wk_kind_n KIND — the pending intents of one kind
  local n=0 f k
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    k=$(wk_get "$f" kind)
    [ "$k" = "$1" ] && n=$((n + 1))
  done < <(wklist)
  echo "$n"
}

# (b) interrupt: the pinned rc table + the inbox queue (ticket #163). The pty-listener
# fixtures that pinned the pts-paste channel are DELETED with it — a write to the pty
# SLAVE is output-direction (it renders on screen; the session's input queue never sees
# it), so the intent FILE is the delivery proof now: what a live session's extension
# consumes, asserted on the file, never on a screen.
lvintr() { # lvintr [DRY] MSG [ENV_KV ...] — run in the fixture repo; sets LV_RC/LV_LINE
  local dry=$1 msg=$2; shift 2
  local line rc
  local -a args=("$msg")
  [ "$dry" = 1 ] && args=(--dry-run "${args[@]}")
  line=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" "$@" bash "$plugin/scripts/multipi-interrupt.sh" "${args[@]}" 2>&1); rc=$?
  LV_RC=$rc; LV_LINE=$line
}
lvintr_raw() { # lvintr_raw ARGS... — exact argv (no message assembly); sets LV_RC/LV_LINE
  local line rc
  line=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-interrupt.sh" "$@" 2>&1); rc=$?
  LV_RC=$rc; LV_LINE=$line
}
rm -f "$lvstate/interrupts.log"
lvintr_raw ""
expect "interrupt rc 4: an empty message is refused" "4" "$LV_RC"
lvintr_raw
expect "interrupt rc 4: no message at all" "4" "$LV_RC"
lvintr_raw "a" "b"
expect "interrupt rc 4: two messages" "4" "$LV_RC"
rm -f "$LVSC"
lvintr 0 "msg"
expect "interrupt rc 5: no sidecar" "5" "$LV_RC"
mkstate ended 1000 0 0
lvintr 0 "msg"
expect "interrupt rc 5: state ended (nothing to queue into)" "5" "$LV_RC"
# The live-target queue: a dry-run verifies without writing; the real queue writes ONE
# intent ({kind: interrupt}, the message verbatim) — the observable a consuming session acts on.
rm -rf "$lvstate/wake-inbox"
mkstate active 1000 0 0
lvintr 1 "hello from interrupt"
expect "interrupt rc 0: a dry-run verifies it would queue" "0" "$LV_RC"
expect "interrupts.log: the dry-run is logged with dry=1" "1" "$(grep -cF 'dry=1' "$lvstate/interrupts.log" 2>/dev/null)"
expect "interrupt: the dry-run wrote NO intent" "0" "$(wk_n)"
lvintr 0 "hello from interrupt"
expect "interrupt rc 0: a real queue" "0" "$LV_RC"
expect "interrupt: exactly ONE intent queued" "1" "$(wk_n)"
INTFILE=$(wklist | sed -n 1p)
expect "interrupt: the intent carries the message verbatim" "hello from interrupt" "$(wk_get "$INTFILE" message)"
expect "interrupt: the intent's kind is interrupt" "interrupt" "$(wk_get "$INTFILE" kind)"
expect "interrupts.log: the real queue is logged with dry=0" "1" "$(grep -cF 'dry=0' "$lvstate/interrupts.log" 2>/dev/null)"
echo "$LV_LINE" | grep -qF "queued interrupt intent" && pass "interrupt: the queue announces the intent" || fail "queue announce: $LV_LINE"
# One line per event: a multiline + oversize message must stay ONE log line
# (flattened to spaces, capped at 4096 chars — the log's contract, pinned).
LV_BEFORE_LINES=$(wc -l <"$lvstate/interrupts.log")
LV_OVERRUN=$(printf 'x%.0s' $(seq 1 6000))
lvintr 1 "$(printf 'alpha\nbeta\tgamma\r\n%s' "$LV_OVERRUN")"
LV_AFTER_LINES=$(wc -l <"$lvstate/interrupts.log")
[ "$LV_AFTER_LINES" = "$((LV_BEFORE_LINES + 1))" ] && pass "interrupts.log: a multiline/oversize message appends exactly ONE line" || \
  fail "interrupts.log line growth: before=$LV_BEFORE_LINES after=$LV_AFTER_LINES"
tail -n1 "$lvstate/interrupts.log" | grep -qF "alpha beta gamma" && pass "interrupts.log: the message is flattened to a single line" || \
  fail "interrupts.log not flattened: $(tail -n1 "$lvstate/interrupts.log" | head -c 120)"
LV_MSGLEN=$(tail -n1 "$lvstate/interrupts.log" | sed 's/^.*msg=//' | wc -c)
[ "$LV_MSGLEN" -le 4097 ] && pass "interrupts.log: the message is capped at 4096 chars" || \
  fail "interrupts.log message too long: ${LV_MSGLEN} bytes"
# rc 6: NO LIVE SESSION TO TARGET — the sidecar's pid is dead and the registry names
# nothing live; the kill-and-resume fallback is printed and NO intent is written (the
# queue retries only when a live session exists — the pre-#163 channel pasted into a
# dead terminal's screen instead).
mkstate active 1000 0 0 "$DPID"
lvintr 0 "msg"
expect "interrupt rc 6: no live session to target" "6" "$LV_RC"
echo "$LV_LINE" | grep -qF "kill $DPID" && pass "interrupt rc 6 prints the kill-and-resume fallback (the pid named)" || fail "rc 6 fallback text: $LV_LINE"
expect "interrupt: the refused queue wrote NO intent" "1" "$(wk_n)"
rm -rf "$lvstate/wake-inbox"

# (c) watch one-shot: wake choice, BOTH dedupe axes, the wedge, the healthy no-op
# (all driven by the documented clock seam MULTIPI_WATCH_NOW_MS)
# Seam-name hygiene (round-3 fold 1): every MULTIPI_* token the script (and its pinned
# header) cites must be a REAL seam — the header once cited a phantom MULTIPI_TOOL_MS
# that operators and tests key off.
expect "watch script: every MULTIPI_* token cited is a real seam (no phantom names)" \
  "$(printf '%s\n' MULTIPI_BOARD_CHILD_BOUND_MIN MULTIPI_STATUS_STALE_MS MULTIPI_WAKE_INBOX_GRACE_MS MULTIPI_WAKE_INBOX_TTL_MS MULTIPI_WATCH_BLOCKED_MS MULTIPI_WATCH_NOW_MS MULTIPI_WATCH_STALL_TICKS MULTIPI_WATCH_TOOL_MS MULTIPI_WATCH_UPGRADE_CAP_MS MULTIPI_WATCH_UPGRADE_STEP_MS | sort -u)" \
  "$(grep -oE 'MULTIPI_[A-Z0-9_]+' "$plugin/scripts/multipi-watch.sh" | sort -u)"
lvfresh
mkstate idle 1000 0 0
lvwatch
expect "watch rc 0: a healthy sidecar is a no-op" "0" "$LV_RC"
expect "watch log: the healthy no-op is recorded" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
[ "$(wk_n)" -gt 0 ] && fail "a healthy watch wrote a wake" || pass "a healthy watch wrote no wake"
lvfresh
mkstate active 1000 1 780000   # tool in flight 13 min — BEFORE the 45-min bound
LV_WAKE_OUT=$(lvwatch); rc=$LV_RC
expect "watch rc 0: a 13-min tool is woken (not left to the 45-min bound)" "0" "$LV_RC"
expect "watch: the exact WAKE line (the tool named, 13 min)" \
  "WAKE [seq=<seq>] (multipi-watch): devloop_gate has been in flight 13min. If it is wedged, say so and abort/retry; otherwise continue." \
  "$(wk_first_msg | wk_seqnorm)"
expect "watch log: the WAKE is recorded at the seam's clock" "1" "$(grep -c '^1000000000000 WAKE' "$wl" 2>/dev/null)"
TOOLINT=$(wklist | sed -n 1p)
expect "watch log: the intent is ledgered INBOX with its own seq (kind=tool)" "1" "$(grep -cF "INBOX kind=tool seq=$(wk_get "$TOOLINT" seq)" "$wl" 2>/dev/null)"
expect "watch: the sidecar's lastWakeSeq watermark moved to the woken seq" "1" "$(lvget lastWakeSeq)"
if [ "$(grep -c '^1000000000000 WAKE' "$wl" 2>/dev/null)" != "1" ] || [ "$(lvget lastWakeSeq)" != "1" ]; then
  ( echo "DIAG lvwatch-rc=$LV_RC out=$LV_WAKE_OUT"; echo "DIAG dir:"; ls -la "$lvstate" 2>&1; echo "DIAG wl-content:"; head -5 "$wl" 2>&1; echo "DIAG sidecar:"; cat "$LVSC" 2>&1; echo "DIAG DL_STATE probe:"; cd "$work/project" && env MULTIPI_HOME="$lvhome" bash -c ". '$plugin/scripts/lib/common.sh' && dl_load_config && echo DL_STATE=\$DL_STATE" 2>&1; ) >"$work/lv-diag.txt" 2>&1 || true
fi
lvwatch
expect "watch rc 0: re-checking the same tool.seq is a no-op" "0" "$LV_RC"
expect "watch dedupe: no second wake for the same seq" "1" "$(wk_n)"
expect "watch dedupe: the per-seq suppression is recorded with its reason" "1" "$(grep -cF ' SUPPRESSED:seq' "$wl" 2>/dev/null)"
mkstate active 1000 2 780000   # a NEW seq, but the last wake is < 3600 s (wall) old
lvwatch
expect "watch rc 0: a fresh seq inside the 3600 s wall window is still a no-op" "0" "$LV_RC"
expect "watch dedupe: the wall-clock axis suppresses it with its reason" "1" "$(grep -cF ' SUPPRESSED:recent' "$wl" 2>/dev/null)"
# Degraded bump (round-3 fold 3): a python3-less box (dead stub first on PATH — the
# established stub-idiom) must still deliver the wake with rc 0 and log the lost seq
# axis as BUMP-FAILED instead of dropping it silently. JSON parsing stays on jq.
LVPNOSTUB="$work/lv-nopy/bin"
mkdir -p "$LVPNOSTUB"
printf '#!/bin/sh\nexit 99\n' >"$LVPNOSTUB/python3"; chmod +x "$LVPNOSTUB/python3"
lvfresh
mkstate active 1000 4 780000
lvwatch PATH="$LVPNOSTUB:$PATH"
expect "watch rc 0: a failed lastWakeSeq bump does not fail the wake" "0" "$LV_RC"
expect "watch degraded bump: the wake intent still landed in the inbox" "1" "$(wk_kind_n tool)"
expect "watch log: the failed bump is logged as BUMP-FAILED (the degradation is visible)" "1" "$(grep -c ' BUMP-FAILED' "$wl" 2>/dev/null)"
expect "watch degraded bump: the watermark stayed put (the wall axis caps the damage)" "-1" "$(lvget lastWakeSeq)"
lvfresh
mkstate active 61000 0 0   # heartbeat 61 s old vs a 10 s stale bound (wedge threshold = 5x = 50 s)
lvwatch MULTIPI_STATUS_STALE_MS=10000
expect "watch rc 0: a 61 s-silent orchestrator (bound 10 s) gets the WEDGE wake" "0" "$LV_RC"
expect "watch: the exact WEDGE line (1 min, the recovery steps, the pid)" \
  "WEDGE SUSPECTED [seq=<seq>] (multipi-watch): no orchestrator heartbeat for 1min. Check scripts/multipi-status.sh; if dead, kill $LVPID and resume in a fresh session (step 0)." \
  "$(wk_first_msg | wk_seqnorm)"
lvfresh
mkstate active 61000 3 780000   # BOTH conditions true
lvwatch MULTIPI_STATUS_STALE_MS=10000
expect "watch: when both fire, the WEDGE (the stronger wake) is chosen" \
  "1" "$(wk_kind_n wedge)"
# #76 (the #67 canonical-form class, one consumer further in): a LEADING-ZERO seam value
# (08/09) passes int_or's all-digits gate but bash reads it as INVALID OCTAL — 09 died
# mid-check in $((stale * 5)) ("value too great for base"), 08 silently compared as the
# wrong number in the test builtin. The documented read: non-canonical decimal is
# GARBAGE → the documented DEFAULT, never bash's coincidental octal (09 as 9 ms would
# wedge a 61 s heartbeat; 08 read as a small number would wake a 1 min tool).
lvfresh
mkstate active 1000 5 60000   # tool in flight 1 min — healthy against the 12 min default
lvwatch MULTIPI_WATCH_TOOL_MS=08
expect "watch rc 0: MULTIPI_WATCH_TOOL_MS=08 does not corrupt the check (invalid octal)" "0" "$LV_RC"
expect "watch: 08 reads as the documented default (720000 ms) — the 1 min tool is HEALTHY" \
  "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
[ "$(wk_n)" -gt 0 ] && fail "a leading-zero tool bound woke anyway (08 was read as a tiny number)" \
  || pass "watch: a leading-zero tool bound fell back to the default (no wake)"
lvfresh
mkstate active 61000 0 0   # heartbeat 61 s old — healthy against the 10 min wedge threshold
lvwatch MULTIPI_STATUS_STALE_MS=09
expect "watch rc 0: MULTIPI_STATUS_STALE_MS=09 does not crash bash arithmetic (invalid octal)" "0" "$LV_RC"
expect "watch: 09 reads as the documented default (120000 ms) — the 61 s heartbeat is HEALTHY" \
  "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
[ "$(wk_n)" -gt 0 ] && fail "a leading-zero stale bound wedged anyway (09 was honoured as octal 9 ms)" \
  || pass "watch: a leading-zero stale bound fell back to the default (no wedge)"
# #78 (the #76 canonical-form class, second sibling gate): MULTIPI_WATCH_NOW_MS shares the
# hazard — "08" passes the all-digit gate, then $((now - hb)) crashes ("value too great
# for base") or reads as epoch 8 ms: EVERY heartbeat looks fresh, so a 200 s-silent
# orchestrator logs HEALTHY with the rc 0 success line hiding the corrupt clock. The
# issuing clock is the STRICT seam (spec §4: a wrong clock silently skews every
# comparison): a leading zero IS malformed → rc 4, never a silent corrupt clock.
lvfresh
mkstate active 200000 0 0
lvwatch MULTIPI_WATCH_NOW_MS=08
expect "watch rc 4: a leading-zero MULTIPI_WATCH_NOW_MS is refused (pre-fix '08' read as epoch 8 ms made the 200 s heartbeat look fresh)" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "MULTIPI_WATCH_NOW_MS" && pass "watch rc 4 names the offending seam" || fail "watch rc 4 line: $LV_LINE"
lvfresh
mkstate active 200000 0 0
lvwatch MULTIPI_WATCH_NOW_MS=09
expect "watch rc 4: MULTIPI_WATCH_NOW_MS=09 (invalid octal) is refused too — no mid-check arithmetic crash" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "value too great for base" && fail "the arithmetic crash noise leaked into the output" \
  || pass "watch rc 4 prints no 'value too great for base' crash noise"
lvfresh
mkstate active 200000 0 0
lvwatch MULTIPI_WATCH_NOW_MS=abc
expect "watch rc 4: a non-numeric MULTIPI_WATCH_NOW_MS is refused, not silently ignored (the seam's old exit ran inside \$() and never killed the check)" "4" "$LV_RC"
# #80 (the #78 review tail): the same over-named refusal — a decimal or a negative clock
# must get the shape-neutral line, seam name kept, no leading-zero blame.
lvwatch MULTIPI_WATCH_NOW_MS=1.5
expect "watch rc 4: a decimal MULTIPI_WATCH_NOW_MS is refused" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "MULTIPI_WATCH_NOW_MS must be a canonical decimal integer ms" && \
  pass "watch rc 4 (1.5): the refusal is shape-neutral (canonical decimal integer ms)" || \
  fail "watch rc 4 (1.5) line: $LV_LINE"
echo "$LV_LINE" | grep -qF "no leading zeros" && fail "watch rc 4 (1.5) blames a leading-zero typo a decimal is not" \
  || pass "watch rc 4 (1.5): no leading-zero blame for a decimal"
lvwatch MULTIPI_WATCH_NOW_MS=-1
expect "watch rc 4: a negative MULTIPI_WATCH_NOW_MS is refused" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "no leading zeros" && fail "watch rc 4 (-1) blames a leading-zero typo a negative is not" \
  || pass "watch rc 4 (-1): no leading-zero blame for a negative"
lvfresh
mkstate active 1000 0 0
lvwatch
expect "watch rc 0: after the refusals, a plain healthy check is a clean no-op (nothing poisoned)" "0" "$LV_RC"
rm -f "$LVSC"
lvwatch
expect "watch rc 5: no sidecar (the daemon self-idles)" "5" "$LV_RC"
lvfresh

# (c-z) zero-progress stall wake (ticket #157): the failure class the heartbeat and the
# tool-bound conditions both miss — the session is BUSY (a fresh heartbeat every tick) and
# no single tool is in flight long (each spin dies instantly), yet no loop-state artifact
# has moved. K consecutive such ticks (MULTIPI_WATCH_STALL_TICKS, canonical decimal,
# default 6, 0 = disabled, malformed ⇒ the silent default) wake the session once on the
# shared 3600 s wall axis; ANY triad miss resets the streak (an artifact mtime move — a
# child report landing among them — an over-bound child, a non-fresh heartbeat). The triad
# evaluates on ACTIVE ticks only — the sidecar's state is the authoritative busy/idle signal
# ("active" = a tool in flight): an idle session with an unchanged artifact set is the
# ordinary no-op (a HEALTHY line, never a stall), and an idle tick mid-spin FREEZES the
# streak (an intermittent idle sample must not reset an in-progress spin). The streak
# state is <state>/watch-stall.json (last observed artifact mtime + count, atomic;
# missing/corrupt ⇒ the baseline restarts).
stall_art() { # stall_art — create the loop-state artifacts, their mtimes pinned to NOW_ART (s)
  local f
  rm -rf "$lvstate/reports"
  rm -f "$lvstate/dispatch.json" "$lvstate/gate-last.txt" "$lvstate/train-green.txt"
  mkdir -p "$lvstate/reports"
  printf '{}' >"$lvstate/dispatch.json"
  printf 'result=green ts=%s detail= logdir=\n' "$LV_NOW" >"$lvstate/gate-last.txt"
  printf 'feat/x 1111111 2222222\n' >"$lvstate/train-green.txt"
  printf '# r1\n' >"$lvstate/reports/r1.md"
  NOW_ART=$((LV_NOW / 1000))
  for f in "$lvstate/dispatch.json" "$lvstate/gate-last.txt" "$lvstate/train-green.txt" "$lvstate/reports" "$lvstate/reports/r1.md"; do
    touch -d "@$NOW_ART" "$f"
  done
}
stallget() { # stallget FIELD — one field of the streak state file ("" when missing)
  if [ -z "${MULTIPI_NO_JQ:-}" ] && command -v jq >/dev/null 2>&1; then jq -r ".${1} // empty" "$lvstate/watch-stall.json" 2>/dev/null
  else python3 -I -c 'import json,sys
try:
    v=json.load(open(sys.argv[2])).get(sys.argv[1])
except Exception:
    v=""
print(v)' "$1" "$lvstate/watch-stall.json" 2>/dev/null; fi
}
# (c-z0) the stallguard (ticket #395): a named, bounded verdict channel for every
# synthetic stall tick below. A tick is SYNTHETIC — LV_NOW is frozen for its whole
# life — so a re-drive is the SAME tick, not a new one. The guard snapshots the four
# observables a tick can write (the watch log, the streak state, the sidecar, the
# wake inbox), drives the tick, and verifies the tick's OWN contract: the one-shot rc
# and its ledger line inside the log's growth. A miss is the load-transient class (a
# spawn or a read inside the tick deviated): roll the observables back and re-drive
# ONCE. A persistent miss fails NAMED with the label and the growth — never an opaque
# zero handed to the legs behind it. The happy path adds no leg.
sg_log_len() { [ -f "$wl" ] && wc -c <"$wl" || printf 0; }
sg_snap_take() { # snapshot the tick's four observables (an absent file gets a marker)
  rm -rf "$sg_snaps"; mkdir -p "$sg_snaps/inbox"
  if [ -f "$wl" ]; then cp -p "$wl" "$sg_snaps/log"; else : >"$sg_snaps/log.absent"; fi
  if [ -f "$lvstate/watch-stall.json" ]; then cp -p "$lvstate/watch-stall.json" "$sg_snaps/stall"; else : >"$sg_snaps/stall.absent"; fi
  if [ -f "$LVSC" ]; then cp -p "$LVSC" "$sg_snaps/sidecar"; else : >"$sg_snaps/sidecar.absent"; fi
  if [ -d "$lvstate/wake-inbox" ]; then cp -rp "$lvstate/wake-inbox/." "$sg_snaps/inbox/"; else : >"$sg_snaps/inbox.absent"; fi
  SG_LEN0=$(sg_log_len)
}
sg_snap_restore() { # put the four observables back to the pre-tick snapshot
  if [ -e "$sg_snaps/log.absent" ]; then rm -f "$wl"; else cp -p "$sg_snaps/log" "$wl"; fi
  if [ -e "$sg_snaps/stall.absent" ]; then rm -f "$lvstate/watch-stall.json"; else cp -p "$sg_snaps/stall" "$lvstate/watch-stall.json"; fi
  if [ -e "$sg_snaps/sidecar.absent" ]; then rm -f "$LVSC"; else cp -p "$sg_snaps/sidecar" "$LVSC"; fi
  rm -rf "$lvstate/wake-inbox"
  if [ ! -e "$sg_snaps/inbox.absent" ]; then mkdir -p "$lvstate/wake-inbox"; cp -rp "$sg_snaps/inbox/." "$lvstate/wake-inbox/"; fi
  # The publisher's abandoned tmp (ticket #398): a drive killed between write and rename
  # leaves <final>.tmp.<pid>.<stamp> beside the streak state. It sits outside the four
  # observables, so no leg sees it. Every deviating drive rolls back through here — the
  # one sweep point that covers them. An unmatched glob stays literal; rm -f forgives it.
  rm -f "$lvstate"/watch-stall.json.tmp.*
}
sg_growth() { # sg_growth — the watch log's bytes since the snapshot: the tick's own ledger
  tail -c "+$((SG_LEN0 + 1))" "$wl" 2>/dev/null
}
sg_landed() { # sg_landed EXPECT_RC EXPECT_LINE — did the LAST drive land the tick's contract?
  [ "$LV_RC" = "$1" ] || return 1
  sg_growth | grep -qF -- "$2"
}
stallguard() { # stallguard LABEL EXPECT_RC EXPECT_LINE CMD [ARG...] — drive + verify + ONE retry
  local label=$1 erc=$2 eline=$3 first_rc
  shift 3
  SG_DIAG=""
  sg_snap_take
  "$@"; first_rc=$LV_RC
  sg_landed "$erc" "$eline" && return 0
  sg_snap_restore            # roll the observables back; LV_NOW has not moved
  "$@"                       # the re-drive: the SAME synthetic tick
  if sg_landed "$erc" "$eline"; then
    echo "stallguard: tick '$label' deviated once (first drive rc $first_rc), the retry landed"
    return 0
  fi
  SG_DIAG="stall tick '$label': expected rc $erc and ledger '$eline'; drive 1 rc $first_rc, drive 2 rc $LV_RC; growth: $(sg_growth | head -c 160 | tr '\n' ';')"
  return 1
}
stalltick() { # stalltick LABEL EXPECT_RC EXPECT_LINE CMD [ARG...] — stallguard + the named leg
  stallguard "$@" || fail "$SG_DIAG"
}
# (c-z0b) the fixture-expiry tripwire (ticket #398): the section's two fixture sleeps are
# its only wall-clock-bound objects — LV_NOW synthesis freezes everything else. An
# expired fixture pid reddens the wake legs opaquely: target resolution reads the
# sidecar pid, the wake message the child pid. That is the class #395 removed, so the
# tripwire runs at BOTH section ends. A start expiry names itself before the first tick.
# A mid-section expiry reddens whatever legs it touches, and the END call names it
# before the section closes. The bound is generous — an hour of sleep against a run of
# minutes — and the naming is what makes the negligible class diagnosable.
stall_fixture_tripwire() { # stall_fixture_tripwire WHERE PID... — name every expired fixture pid at one section end
  local where=$1; shift
  local p
  for p in "$@"; do
    kill -0 "$p" 2>/dev/null && continue
    fail "stall section ($where): a fixture child expired (pid=$p) — the run outlived its fixture; the legs keyed to this pid read opaquely"
  done
}
# The tripwire's own pin: a SIMULATED mid-section expiry — an already-dead pid presented
# at the "mid" end — must produce the NAMED verdict, not silence. The call redirects to a
# file, never a command substitution: the substitution would run the tripwire in a
# SUBSHELL, where its counter increments die with it. The counter dance keeps the
# deliberate FAIL out of the suite's totals. Regression guarded: the tripwire decaying
# into a silent pass would restore the opaque-red class at the section's end.
sleep 0.1 & sg_expired=$!; wait "$sg_expired" 2>/dev/null || true   # a known-DEAD pid, the DPID idiom above
sg_fb=$failed; failed=0
stall_fixture_tripwire "mid" "$sg_expired" >"$work/tripwire-pin.out" 2>&1
sg_faf=$failed; failed=$sg_fb
if [ "$sg_faf" = 1 ] && grep -qF "expired (pid=$sg_expired)" "$work/tripwire-pin.out"; then
  pass "tripwire: a simulated mid-section expiry produces the named expiry verdict (the end call cannot decay to silence)"
else
  fail "tripwire: the simulated mid-section expiry produced no named verdict (failed-delta=$sg_faf out='$(cat "$work/tripwire-pin.out" 2>/dev/null)')"
fi
rm -f "$work/tripwire-pin.out"
# (c-z0) the stallguard's own pins (ticket #395): the guarded ticks below drive a
# SYNTHETIC watch tick — its clock is frozen (LV_NOW) — so a re-drive is the same tick.
# A drive whose ledger growth misses the tick's contract is the load-transient class
# (a spawn or a read inside the tick deviated): the guard must roll its observables
# back, re-drive ONCE, and fail NAMED if the deviation persists. These two pins guard
# that verdict channel itself; each names the regression it prevents.
sg_snaps="$work/sg-snaps"   # the guard's scratch — swept with the part's root (#224)
SG_DIAG=""                  # the guard's verdict channel (bound here: set -u)
sg_stub_silent() { # a deviating tick: an ordinary rc, NO ledger line at all
  LV_RC=0; LV_LINE="stub: deviate — no ledger line"
  return 0
}
sg_stub_deviates_once() { # drive 1 deviates (junk line, rc 5); drive 2 lands the contract
  local n=0
  [ -f "$sg_snaps/stub-n" ] && n=$(cat "$sg_snaps/stub-n")
  n=$((n + 1)); printf '%s' "$n" >"$sg_snaps/stub-n"
  if [ "$n" = 1 ]; then
    printf '946684800000 JUNK stub deviate\n' >>"$wl"
    LV_RC=5; LV_LINE="stub: deviate"
    return 0
  fi
  printf '1000060000000 STALL n=1\n' >>"$wl"
  printf '{"schema":1,"artifactMs":1000000000000,"streak":1}\n' >"$lvstate/watch-stall.json"
  LV_RC=0; LV_LINE="stub: landed"
  return 0
}
lvfresh; rm -f "$lvstate/watch-stall.json"
stallguard "guard-probe-silent" 0 " STALL n=1" sg_stub_silent; SG_RC=$?
if [ "$SG_RC" = 1 ] && printf '%s' "$SG_DIAG" | grep -qF "guard-probe-silent" \
  && printf '%s' "$SG_DIAG" | grep -qF "' STALL n=1'"; then
  pass "stallguard: a persistently deviating tick fails NAMED after one retry (the transient class gets a verdict, not an opaque zero)"
else
  fail "stallguard: the deviating tick's named verdict is missing (rc=$SG_RC diag='$SG_DIAG')"
fi
lvfresh; rm -f "$lvstate/watch-stall.json"
stallguard "guard-probe-absorb" 0 " STALL n=1" sg_stub_deviates_once; SG_RC=$?
if [ "$SG_RC" = 0 ] && [ "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)" = 1 ] && [ "$(stallget streak)" = 1 ]; then
  pass "stallguard: a once-deviating tick is absorbed — exactly one tick's ledger lines survive the rollback"
else
  fail "stallguard: the absorbed retry left a dirty ledger (rc=$SG_RC n1-lines=$(grep -cF ' STALL n=1' "$wl" 2>/dev/null) streak=$(stallget streak))"
fi
lvfresh; rm -f "$lvstate/watch-stall.json"; rm -rf "$sg_snaps"
sleep 3600 & STPID=$!
sleep 0.2
# The fixture children must outlive every stall tick: the section runs for minutes on a
# loaded box, and the wall clock is the one thing LV_NOW synthesis cannot freeze. The
# bound is generous — an hour of sleep against a run of minutes. The tripwire (defined
# with the guard helpers above) names an expiry at this end; the section's END call
# names a mid-section expiry too (ticket #398).
stall_fixture_tripwire "start" "$LVPID" "$STPID"
LV_NOW=1000000000000
lvfresh; rm -f "$lvstate/watch-stall.json"
# The artifact baseline is set by the FIRST tick: a loop with state, but nothing moving.
stall_art
# A young in-flight child (1 min at the baseline; in bound for the whole section, 480 min).
printf '{"1":{"pid":%s,"role":"implementer","worktree":"/wt","startedAt":%s,"status":"running"}}\n' "$STPID" "$LV_NOW" >"$lvstate/dispatch.json"
touch -d "@$NOW_ART" "$lvstate/dispatch.json"
mkstate active 1000 0 0
stalltick "K3-baseline" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall rc 0: the first tick establishes the artifact baseline (a healthy no-op)" "0" "$LV_RC"
expect "stall log: the baseline tick logs HEALTHY (the streak is zero)" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
expect "stall state: the baseline tick persists the artifact mtime and a zero streak" \
  "1000000000000 0" "$(printf '%s %s' "$(stallget artifactMs)" "$(stallget streak)")"
# No-move ticks: the streak accrues — no wake before K.
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "K3-n1" 0 " STALL n=1" lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall log: a no-move tick accrues streak 1 (below K — no wake)" "1" "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)"
[ "$(wk_n)" -gt 0 ] && fail "a wake fired below K ticks" || pass "stall: no wake below K ticks"
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "K3-n2" 0 " STALL n=2" lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall log: streak 2 accrues (still below K=3)" "1" "$(grep -cF ' STALL n=2' "$wl" 2>/dev/null)"
# K consecutive ticks: the stall is due — the exact wake line (ticks, last artifact move,
# children in flight; the singular "1 child" form pinned here).
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "K3-wake" 0 " WAKE stall ticks=3 kids=1" lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall rc 0: K consecutive no-move ticks wake the session" "0" "$LV_RC"
expect "stall: the exact wake line (3 ticks, artifact move 3m ago, a young child in flight)" \
  "ZERO-PROGRESS STALL [seq=<seq>] (multipi-watch): no loop state progress for 3 ticks — last artifact move 3m ago, 1 child in flight. If nothing is advancing, say so and break the stall (abort/retry or re-dispatch)." \
  "$(wk_first_msg | wk_seqnorm)"
expect "stall log: the delivered wake is ledgered as a WAKE line (the wall axis sees it)" \
  "1" "$(grep -cF ' WAKE stall ticks=3 kids=1' "$wl" 2>/dev/null)"
expect "stall: the wake does NOT bump the tool-seq axis (lastWakeSeq stays -1)" "-1" "$(lvget lastWakeSeq)"
# An artifact mtime move (dispatch.json touched — the child-report-landing shape) resets
# the streak: the accumulation restarts instead of continuing at n=4.
LV_NOW=$((LV_NOW + 60000))
touch -d "@$((LV_NOW / 1000))" "$lvstate/dispatch.json"
mkstate active 1000 0 0
stalltick "K3-reset" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall log: the reset tick is HEALTHY again (the streak does not continue at n=4)" "2" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
expect "stall: no second wake line (the reset restarted the accumulation)" "1" "$(wk_n)"
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "rst-n1" 0 " STALL n=1" lvwatch MULTIPI_WATCH_STALL_TICKS=3
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "rst-n2" 0 " STALL n=2" lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall log: the restarted streak shows n=1 twice (it restarted, it did not continue)" "2" "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)"
expect "stall log: the restarted streak shows n=2 twice" "2" "$(grep -cF ' STALL n=2' "$wl" 2>/dev/null)"
# Third tick of the restarted streak: due AGAIN — but the 3600 s wall axis still holds
# (the last wake was 4 ticks * 60 s = 240 s ago).
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "rst-skip" 0 " STALL-SKIP recent ticks=3" lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall log: a due repeat inside the 3600 s wall window is suppressed with its reason" \
  "1" "$(grep -cF ' STALL-SKIP recent ticks=3' "$wl" 2>/dev/null)"
expect "stall dedupe: the wall window held (still exactly one wake line)" "1" "$(wk_n)"
# Past the wall window: the still-progress-less streak wakes again — it reads 4, not 1:
# a suppression is NOT a reset.
LV_NOW=$((LV_NOW + 3600000)); mkstate active 1000 0 0
stalltick "rst-wake" 0 " WAKE stall ticks=4 kids=1" lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall: after the window the wake repeats (streak 4 — the count survived the suppression)" \
  "ZERO-PROGRESS STALL [seq=<seq>] (multipi-watch): no loop state progress for 4 ticks — last artifact move 1h3m ago, 1 child in flight. If nothing is advancing, say so and break the stall (abort/retry or re-dispatch)." \
  "$(wk_msgs | wk_seqnorm | tail -1)"
# An over-bound in-flight child blocks the triad (clause b): no accrual, no wake — a
# legitimately slow child never starts a streak.
LV_NOW=$((LV_NOW + 60000))
printf '{"2":{"pid":%s,"role":"implementer","worktree":"/wt","startedAt":%s,"status":"running"}}\n' "$STPID" "$((LV_NOW - 7200000))" >"$lvstate/dispatch.json"
touch -d "@$((LV_NOW / 1000))" "$lvstate/dispatch.json"
WK_PENDING=$(wk_n)          # the inbox accumulates: "no new wake" = the count stays flat
mkstate active 1000 0 0
stalltick "over-1" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=2 MULTIPI_BOARD_CHILD_BOUND_MIN=1
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "over-2" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=2 MULTIPI_BOARD_CHILD_BOUND_MIN=1
expect "stall: a child past its bound (2 h against a 1 min bound) queued no new wake" "$WK_PENDING" "$(wk_n)"
expect "stall: a second blocked tick accrues nothing (the STALL ledger did not grow)" "4" "$(grep -cF ' STALL n=' "$wl" 2>/dev/null)"
expect "stall state: a triad miss writes a zero streak (the artifact baseline still advanced)" "0" "$(stallget streak)"
# A non-fresh heartbeat is a triad miss: a WEDGE tick breaks the streak (dead/idle
# sessions are the existing conditions' business, not this one's).
lvfresh; rm -f "$lvstate/watch-stall.json"
stall_art   # no children in this cycle ({} dispatch)
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "wed-base" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall: a clean baseline again (HEALTHY after the log and state were cleared)" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "wed-n1" 0 " STALL n=1" lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall log: one no-move tick accrues streak 1" "1" "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 60000 0 0   # heartbeat 60 s stale — past the 5 x 10 s wedge bound
stalltick "wed-wedge" 0 " WEDGE hb-age=60000" lvwatch MULTIPI_STATUS_STALE_MS=10000 MULTIPI_WATCH_STALL_TICKS=2
expect "stall: the wedge tick is the WEDGE's business (the stronger wake wins the tick)" "1" "$(wk_kind_n wedge)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "wed-n1b" 0 " STALL n=1" lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall log: after a wedge tick the streak restarts at n=1 (a non-fresh heartbeat is a miss)" "2" "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)"
expect "stall log: and never reached n=2 in this log (it would continue if un-reset)" "0" "$(grep -cF ' STALL n=2' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "wed-skip" 0 " STALL-SKIP recent ticks=2" lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall log: the due repeat is suppressed by the shared wall axis (the WEDGE line started the window)" \
  "1" "$(grep -cF ' STALL-SKIP recent ticks=2' "$wl" 2>/dev/null)"
# A stall that cannot be delivered: no live session target → the existing rc 6 row, and
# the window does NOT start — the next tick retries into a live target.
lvfresh; rm -f "$lvstate/watch-stall.json"
stall_art
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "nt-base" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=2            # baseline
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "nt-n1" 0 " STALL n=1" lvwatch MULTIPI_WATCH_STALL_TICKS=2            # n=1
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0 "$DPID"          # a dead pid: no live session to target
stalltick "nt-undelivered" 6 " STALL-NO-TARGET ticks=2" lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall rc 6: a due stall with no live session target (the kill-and-resume fallback is printed)" "6" "$LV_RC"
expect "stall log: the undelivered stall is logged (the window does NOT start)" \
  "1" "$(grep -cF ' STALL-NO-TARGET ticks=2' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "nt-delivered" 0 " WAKE stall ticks=3 kids=0" lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall: the retry delivers once a target returns (streak 3 — no restart)" \
  "ZERO-PROGRESS STALL [seq=<seq>] (multipi-watch): no loop state progress for 3 ticks — last artifact move 4m ago, 0 children in flight. If nothing is advancing, say so and break the stall (abort/retry or re-dispatch)." \
  "$(wk_first_msg | wk_seqnorm)"
# The #133 interaction: the triad evaluates only on ACTIVE ticks. The sidecar's state is
# the authoritative busy/idle signal ("active" = a tool in flight; the report no-op
# fixtures are idle). An idle session with an unchanged artifact set is the ordinary no-op
# (a HEALTHY line — the acked-report tick must stay visible as healthy), never a stall,
# and an idle tick mid-spin freezes the streak (intermittent idle samples must not reset
# an in-progress spin).
LV_NOW=$((LV_NOW + 60000))
mkstate idle 1000 0 0
stalltick "idle-1" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=6
expect "stall: an idle tick with an unchanged artifact set is the ordinary no-op (#133's acked-report shape — HEALTHY, no accrual)" "2" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
expect "stall state: an idle tick neither advances nor resets the streak (keeps 3)" "3" "$(stallget streak)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "act-n4" 0 " STALL n=4" lvwatch MULTIPI_WATCH_STALL_TICKS=6
expect "stall: the next active tick continues the frozen streak (n=4 — not a fresh baseline)" "1" "$(grep -cF ' STALL n=4' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000))
mkstate idle 1000 0 0
stalltick "idle-2" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=6
expect "stall: an idle tick mid-spin freezes the streak (HEALTHY — a healthy no-op stays visible)" "3" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
expect "stall state: the frozen streak survived the idle tick (4)" "4" "$(stallget streak)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "act-n5" 0 " STALL n=5" lvwatch MULTIPI_WATCH_STALL_TICKS=6
expect "stall: the next active tick continues past the freeze (n=5)" "1" "$(grep -cF ' STALL n=5' "$wl" 2>/dev/null)"
# Seam posture: 0 disables the wake (the streak still accrues); a malformed value falls
# back to the default 6 SILENTLY (the runtime-threshold posture — no rc 4, unlike status).
lvfresh; rm -f "$lvstate/watch-stall.json"
stall_art
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "k0-base" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=0            # baseline
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "k0-n1" 0 " STALL n=1" lvwatch MULTIPI_WATCH_STALL_TICKS=0            # n=1
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "k0-n2" 0 " STALL n=2" lvwatch MULTIPI_WATCH_STALL_TICKS=0            # n=2
[ "$(wk_n)" -gt 0 ] && fail "K=0 fired the wake (0 disables it)" || pass "stall: K=0 disables the wake"
expect "stall log: with K=0 the streak accrues but never fires" "2" "$(grep -cF ' STALL n=' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "kmal-n3" 0 " STALL n=3" lvwatch MULTIPI_WATCH_STALL_TICKS=abc
expect "stall rc 0: a malformed MULTIPI_WATCH_STALL_TICKS is not refused (silent default 6)" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "a malformed K fired the wake (tick 4 against the default 6)" || pass "stall: a malformed K accrues far below the default (no wake at tick 4)"
expect "stall log: the malformed K accrues at the default pace (streak 3)" "1" "$(grep -cF ' STALL n=3' "$wl" 2>/dev/null)"
# A missing or corrupt streak state soft-reads as fresh: the baseline restarts, no crash.
rm -f "$lvstate/watch-stall.json"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "missing-state" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall: a missing streak file restarts the baseline (HEALTHY, rc 0)" "2" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
printf 'not a streak state{\n' >"$lvstate/watch-stall.json"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
stalltick "corrupt-state" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall: a corrupt streak file soft-reads as fresh (HEALTHY, rc 0)" "3" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
# The same-class latent crash in the SAFETY-wake tail (the pre-#163 channel's unbound-var
# rc-1 crash): an undeliverable wake must be the honest rc 6 with the fallback printed.
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 9 780000 "$DPID"   # a 13-min tool: the WAKE is due — dead target
stalltick "safewake-nodir" 6 " NOTARGET" lvwatch
expect "wake rc 6: a safety wake with no live session target is the honest rc 6 (not a crash)" "6" "$LV_RC"
expect "wake log: the safety no-target is ledgered (NOTARGET)" "1" "$(grep -cF ' NOTARGET' "$wl" 2>/dev/null)"
# The #166 phantom child: a pid:0 dispatch entry (spawn hiccup, hand-edited state, a
# crashed-spawn record) must never count as a live child. `kill -0 0` tests the CALLER'S
# own process group and answers "alive", so pre-fix the phantom classified ALIVE forever:
# the stall triad's clause (b) — every in-flight child within its bound — was blocked
# indefinitely (the phantom can never be "done"), and the board rendered a child that does
# not exist. lv_pid_alive (the single bash probe, mirroring the extension's isAlive in
# extension/src/state.ts) now refuses pid <= 0 WITHOUT probing; every reader classifies
# such an entry terminal — exactly like a dead-pid running entry.
# (1) The probe itself: a non-positive / non-canonical pid is DEAD, never probed (a
# regression here misclassifies at EVERY reader at once: watch children, triad, board,
# status, the daemon pidfile sweep).
( . "$plugin/scripts/lib/liveness.sh"
  out=""
  for bad in 0 00 -1 abc; do
    if lv_pid_alive "$bad"; then out="$out alive:$bad"; else out="$out dead:$bad"; fi
  done
  echo "${out# }" ) >"$work/lv166probe" 2>/dev/null
expect "lv_pid_alive: pid <= 0 (and non-canonical) reads DEAD, never probed — kill -0 0 is the caller's own process group" \
  "dead:0 dead:00 dead:-1 dead:abc" "$(cat "$work/lv166probe")"
# (2) The watcher: a stale pid:0 entry past the child bound is terminal — the triad hits
# and accrues (pre-fix the over-bound phantom missed clause (b) every tick), and the wake
# counts it as NOT in flight (kids=0).
lvfresh; rm -f "$lvstate/watch-stall.json"
stall_art
printf '{"9":{"pid":0,"role":"implementer","worktree":"/wt","startedAt":%s,"status":"running"}}\n' \
  "$((LV_NOW - 7200000))" >"$lvstate/dispatch.json"   # 2h old: past ANY bound
touch -d "@$((LV_NOW / 1000))" "$lvstate/dispatch.json"
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "ph-base" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=2 MULTIPI_BOARD_CHILD_BOUND_MIN=1   # baseline
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "ph-n1" 0 " STALL n=1" lvwatch MULTIPI_WATCH_STALL_TICKS=2 MULTIPI_BOARD_CHILD_BOUND_MIN=1   # n=1
expect "stall log: a pid:0 entry past its bound is not an in-flight child — the triad hits (STALL n=1, the phantom never blocked clause b)" \
  "1" "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "ph-wake" 0 " WAKE stall ticks=2 kids=0" lvwatch MULTIPI_WATCH_STALL_TICKS=2 MULTIPI_BOARD_CHILD_BOUND_MIN=1   # n=2 → the wake
expect "stall: the wake's child count excludes the pid:0 phantom (0 children in flight)" \
  "ZERO-PROGRESS STALL [seq=<seq>] (multipi-watch): no loop state progress for 2 ticks — last artifact move 3m ago, 0 children in flight. If nothing is advancing, say so and break the stall (abort/retry or re-dispatch)." \
  "$(wk_first_msg | wk_seqnorm)"
expect "stall log: the delivered wake ledger the phantom as terminal (kids=0)" "1" "$(grep -cF ' WAKE stall ticks=2 kids=0' "$wl" 2>/dev/null)"
# The tripwire's other end (ticket #398): a fixture that expired mid-section reddened the
# wake legs with no verdict anywhere. The end call names it before the fixtures die.
stall_fixture_tripwire "end" "$LVPID" "$STPID"
# Cleanup: leave the state exactly as this section found it (later sections key off it).
kill "$STPID" 2>/dev/null || true
rm -f "$lvstate/watch-stall.json" "$lvstate/dispatch.json" "$lvstate/gate-last.txt" "$lvstate/train-green.txt"
rm -rf "$lvstate/reports"
lvfresh
# --- end (c-z) zero-progress stall section ---

# (c-z2) gate-leg logs join the artifact set (ticket #249): a synchronous gate run writes
# logs/train-<leg>.log leg by leg — during a 7-10 min gate window those were the ONLY
# moving artifacts, the triad could not see them, and EVERY train's gate window false-fired
# the stall wake against a loop that was verifiably working. A fresh train-*.log mtime
# between ticks resets the streak like any other artifact move; a quiet logs/ dir changes
# nothing (a genuine stall still fires); only the train-*.log pattern counts (an unrelated
# write under logs/ never masks a real stall).
lvfresh; rm -f "$lvstate/watch-stall.json"
stall_art
mkdir -p "$lvstate/logs"
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "249-base" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=3            # baseline (a logs dir exists, still quiet)
expect "stall(#249): the baseline tick with a quiet logs dir is HEALTHY" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
# The gate's shape: between ticks a leg log lands with a fresh mtime — the streak resets
# (pre-fix the triad saw no artifact move and accrued STALL n=1 against a working gate).
LV_NOW=$((LV_NOW + 60000))
printf 'unit leg output\n' >"$lvstate/logs/train-0-unit.log"
touch -d "@$((LV_NOW / 1000))" "$lvstate/logs/train-0-unit.log"
mkstate active 1000 0 0
stalltick "249-logwrite" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall(#249): a fresh gate leg log write resets the streak (the #249 false-fire shape)" "0" "$(stallget streak)"
expect "stall(#249): the log-write tick logs no STALL accrual (a working gate is not a stall)" "0" "$(grep -cF ' STALL n=' "$wl" 2>/dev/null)"
# A quiet logs dir suppresses nothing: the gate goes silent for K ticks and the genuine
# stall still fires (the fix widens the evidence, it never exempts the window).
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "249-n1" 0 " STALL n=1" lvwatch MULTIPI_WATCH_STALL_TICKS=3            # n=1
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "249-n2" 0 " STALL n=2" lvwatch MULTIPI_WATCH_STALL_TICKS=3            # n=2
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "249-wake" 0 " WAKE stall ticks=3 kids=0" lvwatch MULTIPI_WATCH_STALL_TICKS=3            # n=3 → due (the train log is 3 min old)
expect "stall(#249): a quiet logs dir does not suppress the genuine stall (K ticks, the wake fires)" "1" "$(wk_n)"
# The seq provenance (#243) brackets the kind label with [seq=<ms>.<frac>.<counter>].
# Pin its presence AND numeric shape: a missing or malformed bracket fails this leg —
# the stall surface's second guard of #243's refuse-unprovenanced-wake contract.
expect "stall(#249): the wake line reads 3 ticks — the log-write reset restarted the count" \
  "ZERO-PROGRESS STALL [seq=<digits>.<digits>.<digits>] (multipi-watch): no loop state progress for 3 ticks — last artifact move 3m ago, 0 children in flight. If nothing is advancing, say so and break the stall (abort/retry or re-dispatch)." \
  "$(wk_first_msg | sed -E 's/\[seq=[0-9]+\.[0-9]+\.[0-9]+\]/[seq=<digits>.<digits>.<digits>]/')"
# The boundary: ONLY the train-*.log pattern joins the set. A fresh unrelated file under
# logs/ (a judge log, a stray) does NOT reset the streak — widening to all of logs/ would
# let unrelated writes mask a real zero-progress spin.
lvfresh; rm -f "$lvstate/watch-stall.json"
stall_art
mkdir -p "$lvstate/logs"
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
stalltick "249b-base" 0 " HEALTHY" lvwatch MULTIPI_WATCH_STALL_TICKS=3            # baseline
LV_NOW=$((LV_NOW + 60000))
touch -d "@$((LV_NOW / 1000))" "$lvstate/logs/judge.log"
mkstate active 1000 0 0
stalltick "249b-n1" 0 " STALL n=1" lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall(#249): an unrelated (non train-*.log) write does NOT reset the streak" "1" "$(stallget streak)"
expect "stall(#249): the no-move tick after the unrelated write still accrues (STALL n=1)" "1" "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)"
# Cleanup: leave the state exactly as this section found it.
rm -rf "$lvstate/logs"
rm -f "$lvstate/watch-stall.json" "$lvstate/dispatch.json" "$lvstate/gate-last.txt" "$lvstate/train-green.txt"
rm -rf "$lvstate/reports"
lvfresh
# --- end (c-z2) gate-leg logs section ---

# (c-r) report-landing wake (ticket #133, fire-and-poll): a child entry that turned
# terminal (done/crashed/interrupted) with an UNCOLLECTED report injects exactly one wake
# per report; a second tick injects none (the per-report ledger in the watch log, the same
# pattern as the BLOCKED n= axis); a report already acked by the extension's seen ledger
# (the orchestrator collected it) never wakes. The rc table is untouched (0/6).
LV_NOW=1000000000000
plant_report_entry() { # plant_report_entry KEY ROLE STATUS — one terminal, uncollected entry
  printf '{"%s":{"pid":1,"role":"%s","branch":"feat/9-x","worktree":"/wt","startedAt":999900000000,"status":"%s","endedAt":999999000000,"report":"STATUS: DONE"}}\n' "$1" "$2" "$3" >"$lvstate/dispatch.json"
  rm -f "$lvstate/reconcile-seen.json"
}
lvfresh
mkstate idle 1000 0 0
plant_report_entry 42 implementer "done"
lvwatch
expect "watch rc 0: an uncollected terminal report wakes the session" "0" "$LV_RC"
expect "watch: the exact REPORT LANDED line (numeric key, role, status, the collect instruction)" \
  "REPORT LANDED [seq=<seq>] (multipi-watch): #42 implementer -> done (landed 16m ago) — run devloop_status to collect it (act in this turn)." \
  "$(wk_first_msg | wk_seqnorm)"
expect "watch log: the delivered report wake is ledgered per key+generation" "1" "$(grep -cF 'REPORT n=42 t=999999000000' "$wl" 2>/dev/null)"
lvwatch
expect "watch dedupe: the second tick injects NOTHING for the same report" "1" "$(wk_n)"
expect "watch dedupe: the suppressed repeat is logged with its reason" "1" "$(grep -cF 'REPORT-SKIP n=42 seen' "$wl" 2>/dev/null)"
# The ack ledger (reconcile-seen.json) is the extension's cursor: an acked generation never wakes.
printf '{"42":999999000000}\n' >"$lvstate/reconcile-seen.json"
lvfresh
mkstate idle 1000 0 0
lvwatch
expect "watch: an acked (collected) report is a healthy no-op" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
[ "$(wk_n)" -gt 0 ] && fail "an acked report woke anyway" || pass "watch: the acked report woke nothing"
# (c-r gen, ticket #252 AC2): the dedupe axis is per GENERATION, not per key. A genuinely
# new generation — a later round's endedAt on the same key — wakes exactly once. The pin
# guards the mirror regression: a key-only dedupe would swallow a new round's report.
lvfresh
mkstate idle 1000 0 0
plant_report_entry 51 implementer "done"
lvwatch
expect "gen(#252): the first round's landing wakes once" "1" "$(wk_kind_n report)"
expect "gen(#252): the marker carries the generation" "1" "$(grep -cF 'REPORT n=51 t=999999000000' "$wl" 2>/dev/null)"
# The next round on the SAME key: the entry rewritten by the dispatch, a NEW endedAt.
printf '{"51":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999900000,"status":"done","endedAt":999999940000,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
lvwatch
expect "gen(#252): the NEW generation wakes exactly once (per-generation dedupe, not per-key)" "2" "$(wk_kind_n report)"
expect "gen(#252): the new marker carries the NEW generation" "1" "$(grep -cF 'REPORT n=51 t=999999940000' "$wl" 2>/dev/null)"
lvwatch
expect "gen(#252): a third tick queues nothing more" "2" "$(wk_n)"
# (c-r overwrite, ticket #252 AC3): the report FILE is replaced between rounds — the same
# filename, new content — and the entry is rewritten by the next dispatch. The OLD
# generation cannot wake after the NEW round is dispatched: a running entry is no report,
# and the old generation is gone from the state. The NEW generation's landing wakes once.
lvfresh
mkdir -p "$lvstate/reports"
printf 'round one content\n' >"$lvstate/reports/243.md"
printf '{"243":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999900000000,"status":"done","endedAt":999999000000,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
rm -f "$lvstate/reconcile-seen.json"
mkstate idle 1000 0 0
# The next round is dispatched BEFORE any watch tick sees the old generation.
printf 'round two content\n' >"$lvstate/reports/243.md"
printf '{"243":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999950000,"status":"running"}}\n' >"$lvstate/dispatch.json"
lvwatch
expect "overwrite(#252): the OLD generation cannot wake after the NEW round is dispatched" "0" "$(wk_kind_n report)"
expect "overwrite(#252): no REPORT marker for the old generation is ledgered" "0" "$(grep -c 'REPORT n=243 ' "$wl" 2>/dev/null)"
# Round two lands: the NEW generation's own wake — once, on the NEW generation's marker.
printf '{"243":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999950000,"status":"done","endedAt":999999990000,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
lvwatch
expect "overwrite(#252): the NEW generation's landing wakes once" "1" "$(wk_kind_n report)"
expect "overwrite(#252): the marker carries the NEW generation" "1" "$(grep -cF 'REPORT n=243 t=999999990000' "$wl" 2>/dev/null)"
lvwatch
expect "overwrite(#252): a repeat tick queues nothing more" "1" "$(wk_n)"
# Leave the section as the next leg expects: no dispatch state, no ledger, no reports.
rm -rf "$lvstate/reports"
rm -f "$lvstate/dispatch.json" "$lvstate/reconcile-seen.json"
lvfresh
# Non-numeric keys name plainly (the late-report surface's own rule, mirrored in the wake).
lvfresh
mkstate idle 1000 0 0
plant_report_entry review-42 code-reviewer crashed
lvwatch
expect "watch: a non-numeric key names plainly (no ticket-number prefix)" \
  "REPORT LANDED [seq=<seq>] (multipi-watch): review-42 code-reviewer -> crashed (landed 16m ago) — run devloop_status to collect it (act in this turn)." \
  "$(wk_first_msg | wk_seqnorm)"
# (c-r provenance, #243): seq self-attestation. The composed wake embeds the intent's
# OWN seq ([seq=<seq>] right after the kind label), and the embedded seq must equal the
# intent file's seq (the <seq>-<kind>.json filename) AND the INBOX ledger line's seq —
# the three-way agreement that lets a collector reject an unprovenanced wake (a seq
# that is absent or matches no consumed intent) without trusting the text at all.
lvfresh
mkstate idle 1000 0 0
plant_report_entry 45 implementer "done"
lvwatch
PROVF=$(wklist | sed -n 1p)
PROVEMB=$(wk_first_msg | sed -nE 's/.*\[seq=([^]]*)\].*/\1/p')
PROVFILE=$(basename "$PROVF" .json); PROVFILE=${PROVFILE%-report}
expect "watch: the REPORT LANDED wake embeds its intent seq (the seq-carrying template)" \
  "REPORT LANDED [seq=<seq>] (multipi-watch): #45 implementer -> done (landed 16m ago) — run devloop_status to collect it (act in this turn)." \
  "$(wk_first_msg | wk_seqnorm)"
expect "watch: the embedded seq equals the intent file's seq (filename <seq>-<kind>.json)" \
  "$PROVFILE" "$PROVEMB"
expect "watch: the embedded seq equals the INBOX ledger's seq (the three-way agreement)" \
  "1" "$(awk -v s="$PROVEMB" '$2 == "INBOX" && $3 == "kind=report" && $4 == "seq=" s' "$wl" 2>/dev/null | wc -l)"
# (c-r echo, ticket #252): the landed-age token self-identifies a deferred wake. The wall
# axis can defer a report wake past the moment the orchestrator already collected the report
# by direct read — the generation stays unbooked, the wake fires late. The text names the
# generation's age, so the receiver needs no forensic step to tell echo from fresh.
lvfresh
mkstate idle 1000 0 0
plant_report_entry 46 implementer "done"
lvwatch
expect "echo(#252): the wake names the generation's landed age (16m — the fixture's gap)" \
  "1" "$(wk_first_msg | grep -cF '(landed 16m ago)')"
# The age tracks the generation, not a constant: a 2h-old generation names 2h0m.
lvfresh
printf '{"47":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999992800000,"status":"done","endedAt":999992800000,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
rm -f "$lvstate/reconcile-seen.json"
mkstate idle 1000 0 0
lvwatch
expect "echo(#252): a 2h-old generation names its age — echo and fresh are told apart from the text alone" \
  "1" "$(wk_first_msg | grep -cF '(landed 2h0m ago)')"
# (c-r float, #252): a hand-built entry with a FLOAT endedAt — real writers store integer ms.
# The jq reader floors it, the integer generation contract both readers share. The age
# arithmetic stays integer, and the ledger marker is the integer generation.
lvfresh
mkstate idle 1000 0 0
printf '{"52":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999000000.5,"status":"done","endedAt":999999000000.7,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
rm -f "$lvstate/reconcile-seen.json"
lvwatch
expect "float(#252): the float-ended entry wakes once, ledgered on the INTEGER generation" \
  "1" "$(awk '$2 == "REPORT" && $3 == "n=52" && $4 == "t=999999000000"' "$wl" 2>/dev/null | wc -l)"
lvwatch
expect "float(#252): the repeat is suppressed (the integer marker matches the scan)" \
  "1" "$(grep -cF 'REPORT-SKIP n=52 seen' "$wl" 2>/dev/null)"
lvfresh
# (c-r ack, ticket #252): the bookable direct-read ack. A report collected OUTSIDE
# devloop_status (read directly) leaves its generation unbooked — the wake condition keeps
# seeing it uncollected. multipi-ack.sh <key> books the entry's CURRENT terminal generation
# into the seen ledger: the next watch tick sees it collected, and no echo wake fires.
lvack() { # lvack KEY... — the ack script in the fixture repo; sets LV_RC/LV_LINE
  local line rc
  line=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-ack.sh" "$@" 2>&1); rc=$?
  LV_RC=$rc; LV_LINE=$line
}
lvfresh
mkstate idle 1000 0 0
plant_report_entry 48 implementer "done"
lvack 48
expect "ack(#252): rc 0 books the entry's current terminal generation" "0" "$LV_RC"
expect "ack(#252): the seen ledger carries the booked generation" "999999000000" "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$lvstate/reconcile-seen.json" 48)"
lvwatch
expect "ack(#252): a booked generation never wakes (collected outside the status path)" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
[ "$(wk_n)" -gt 0 ] && fail "ack(#252): the booked report woke anyway" || pass "ack(#252): the booked report woke nothing"
# Idempotent: a second ack rewrites nothing (the write-only-on-change discipline).
lvack 48
expect "ack(#252): a second ack is rc 0 (idempotent)" "0" "$LV_RC"
expect "ack(#252): the ledger is unchanged" "999999000000" "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$lvstate/reconcile-seen.json" 48)"
# Refusals: an unknown key, a running entry, a corrupt seen ledger (never rewrite it —
# other bookings would be lost), a missing dispatch state. All rc 2, nothing half-written.
lvack 99
expect "ack(#252): an unknown key refuses (rc 2)" "2" "$LV_RC"
echo "$LV_LINE" | grep -qF "99" && pass "ack(#252): the refusal names the key" || fail "ack(#252) refusal line: $LV_LINE"
expect "ack(#252): the unknown key books nothing" "0" "$(grep -c '\"99\"' "$lvstate/reconcile-seen.json" 2>/dev/null)"
printf '{"50":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999000000,"status":"running"}}\n' >"$lvstate/dispatch.json"
lvack 50
expect "ack(#252): a running entry refuses (rc 2)" "2" "$LV_RC"
echo "$LV_LINE" | grep -qFi "running" && pass "ack(#252): the refusal says still running" || fail "ack(#252) running line: $LV_LINE"
plant_report_entry 48 implementer "done"
printf 'not json\n' >"$lvstate/reconcile-seen.json"
lvack 48
expect "ack(#252): a corrupt seen ledger refuses (rc 2 — other bookings must not be lost)" "2" "$LV_RC"
expect "ack(#252): the corrupt ledger is left untouched" "not json" "$(cat "$lvstate/reconcile-seen.json")"
expect "ack(#252): the refusal releases the ledger lock (the next ack is not wedged)" "0" "$([ -f "$lvstate/reconcile-seen.json.lock" ] && echo 1 || echo 0)"
rm -f "$lvstate/dispatch.json"
lvack 48
expect "ack(#252): a missing dispatch state refuses (rc 2)" "2" "$LV_RC"
rm -f "$lvstate/dispatch.json" "$lvstate/reconcile-seen.json"
lvfresh
# (c-r ack-null, ticket #252 fold 2): endedAt PRESENT BUT NULL. The jq reader's // chain
# and the ack's own fallback both land on startedAt — the legacy terminalTime rule. The
# ack must book startedAt, never 0: a 0 booking is an echo no ack can ever suppress.
printf '{"66":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999000000,"status":"done","endedAt":null,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
lvack 66
expect "ack(#252): a NULL endedAt books the startedAt generation (never 0)" "0" "$LV_RC"
expect "ack(#252): the ledger holds the startedAt generation" "999999000000" "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$lvstate/reconcile-seen.json" 66)"
# (c-r acklock, ticket #252 fold 2): the ack's ledger merge takes the extension's OWN
# lock — reconcile-seen.json.lock, the O_EXCL lock ackTerminals serialises through
# (state.ts lockedJson). The threat model is the extension's own comment: parallel
# sessions. A concurrent devloop_status ack and this CLI ack must not interleave into a
# lost booking. Fixture: the lock is PLANTED (held by "another writer"). The ack must
# write NOTHING while it is held, book once it clears (bounded retries), and release
# its own lock. Pre-fix the ack ignored the lock and booked instantly.
lvfresh
mkstate idle 1000 0 0
plant_report_entry 67 implementer "done"
printf '999999\n' >"$lvstate/reconcile-seen.json.lock"
(cd "$work/project" && env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-ack.sh" 67) >"$work/.acklock.out" 2>&1 &
acklock_bg=$!
sleep 0.5
expect "acklock(#252): the ack writes nothing while another writer holds the lock" "0" "$([ -f "$lvstate/reconcile-seen.json" ] && echo 1 || echo 0)"
rm -f "$lvstate/reconcile-seen.json.lock"
wait "$acklock_bg"; acklock_rc=$?
expect "acklock(#252): the ack books once the lock clears (bounded retries)" "0" "$acklock_rc"
expect "acklock(#252): the booked generation is on the ledger" "999999000000" "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$lvstate/reconcile-seen.json" 67)"
expect "acklock(#252): the ack released its own lock (the next ack is not wedged)" "0" "$([ -f "$lvstate/reconcile-seen.json.lock" ] && echo 1 || echo 0)"
# Exhaustion: the lock stays held past the 10 s window — the ack dies rc 2 (the
# unbookable family; nothing half-written) and never deletes a lock it does not hold.
# The 30 s timeout is the hang guard: a broken retry loop fails rc 124, it never wedges.
printf '999999\n' >"$lvstate/reconcile-seen.json.lock"
rm -f "$lvstate/reconcile-seen.json"
acklock_line=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" timeout 30 bash "$plugin/scripts/multipi-ack.sh" 67 2>&1); acklock_ex=$?
expect "acklock(#252): a lock held past the window refuses (rc 2 — unbookable, bounded)" "2" "$acklock_ex"
expect "acklock(#252): the refusal wrote no ledger" "0" "$([ -f "$lvstate/reconcile-seen.json" ] && echo 1 || echo 0)"
expect "acklock(#252): the held lock survives the refusal (it is not ours to delete)" "1" "$([ -f "$lvstate/reconcile-seen.json.lock" ] && echo 1 || echo 0)"
echo "$acklock_line" | grep -qiF "lock" && pass "acklock(#252): the refusal names the lock" || fail "acklock lock line: $acklock_line"
rm -f "$lvstate/reconcile-seen.json.lock"
lvfresh
# (c-r parity, ticket #252 fold): the reader-parity matrix. report_scan has TWO
# implementations — jq, and the python3 fallback that MULTIPI_NO_JQ=1 forces (the documented
# seam) — and they must agree cell for cell:
#   (1) healthy integer state — the ledger books the entry's generation: a healthy no-op;
#   (2) the r1 float fixture — endedAt 999999000000.7 booked by the ack as 999999000000.
#       Pre-fix the python reader compared the RAW value: the booked generation stayed
#       invisible and the echo survived under MULTIPI_NO_JQ=1 (r1 SHOULD FIX 1);
#   (3) the r1 corrupt-ledger fixture — pre-fix the python path woke EVERY terminal while
#       the jq path read silent, inverting the ticket's goal on jq-less boxes (SHOULD FIX 2);
#   (4) a genuinely unbooked NEW generation — the ledger holds an OLDER generation; the
#       newer round must still wake once, on the integer marker, on BOTH readers: the
#       parity fix must never swallow a real echo;
#   (5) the r2 null-endedAt fixture — endedAt PRESENT BUT NULL, startedAt booked. jq's //
#       chain falls back to startedAt; pre-fix the python reader scored present-but-null
#       as 0 and woke EVERY tick — no ack could ever suppress it (r2 SHOULD FIX 1);
#   (6) the #269 unreadable-ledger fixture — a BOOKED ledger chmod 000: present but
#       cat-refused. Pre-fix the jq `|| printf '{}'` fallback read it as an EMPTY ledger
#       and woke every terminal while python stayed silent. Post-fix BOTH read NO REPORTS
#       (the jq pipe feeds jq empty stdin: rc 0, zero lines). The fixture chmods a
#       SCRATCH ledger and restores its mode before cleanup. A runner that defeats
#       mode 000 (root) reads the file anyway. The leg would pin cell (1)'s outcome
#       twice. It SKIPs loudly instead (review-269 SF);
#   (7) the #269 parseable non-object fixture — a JSON-array ledger folds to {} on BOTH
#       readers: every terminal is due. The fold is parity, not silence; the pin guards
#       the documented stance.
# Structure: one fixture block per reader (jq, then MULTIPI_NO_JQ=1), eight expects each.
# The unreadable leg SKIPs loudly on a runner that reads mode 000.
lvwatch_rd() { # lvwatch_rd READER — one watch tick on the named reader (jq|py)
  if [ "$1" = py ]; then lvwatch MULTIPI_NO_JQ=1; else lvwatch; fi
}
for rd in jq py; do
  # (1) healthy integer state: the booked generation matches the scan — no wake.
  lvfresh
  mkstate idle 1000 0 0
  plant_report_entry 61 implementer "done"
  printf '{"61":999999000000}\n' >"$lvstate/reconcile-seen.json"
  lvwatch_rd "$rd"
  expect "parity($rd): a booked integer generation is a healthy no-op" "0" "$(wk_kind_n report)"
  # (2) the float generation booked by the ack: floor first, then compare — no echo.
  lvfresh
  mkstate idle 1000 0 0
  printf '{"52":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999900000000,"status":"done","endedAt":999999000000.7,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
  printf '{"52":999999000000}\n' >"$lvstate/reconcile-seen.json"
  lvwatch_rd "$rd"
  expect "parity($rd): the acked FLOAT generation stays invisible (no echo)" "0" "$(wk_kind_n report)"
  # (3) the corrupt ledger: BOTH readers read NO REPORTS — never every terminal at once.
  lvfresh
  mkstate idle 1000 0 0
  plant_report_entry 63 implementer "done"
  printf 'not json\n' >"$lvstate/reconcile-seen.json"
  lvwatch_rd "$rd"
  expect "parity($rd): a corrupt ledger reads NO REPORTS (healthy, not an inversion)" "0" "$(wk_kind_n report)"
  # (4) the unbooked NEW generation: still wakes, once, on the integer marker.
  lvfresh
  mkstate idle 1000 0 0
  printf '{"64":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999000000,"status":"done","endedAt":999999940000,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
  printf '{"64":999999000000}\n' >"$lvstate/reconcile-seen.json"
  lvwatch_rd "$rd"
  expect "parity($rd): the unbooked NEW generation still wakes once" "1" "$(wk_kind_n report)"
  expect "parity($rd): the wake carries the integer generation marker" "1" "$(awk '$2 == "REPORT" && $3 == "n=64" && $4 == "t=999999940000"' "$wl" 2>/dev/null | wc -l)"
  # (5) the r2 null-endedAt fixture: the booked startedAt generation stays invisible.
  lvfresh
  mkstate idle 1000 0 0
  printf '{"65":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999000000,"status":"done","endedAt":null,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
  printf '{"65":999999000000}\n' >"$lvstate/reconcile-seen.json"
  lvwatch_rd "$rd"
  expect "parity($rd): a NULL endedAt with the startedAt booked stays invisible (no echo)" "0" "$(wk_kind_n report)"
  # (6) the unreadable ledger: present but cat-refused (chmod 000) — NO REPORTS on both.
  #     The guard probes cat itself. A runner that defeats mode 000 (root) reads the file
  #     anyway, and the leg would pin cell (1)'s outcome twice — the jq regression could
  #     never go red. Such a runner SKIPs the leg loudly instead (review-269 SF).
  lvfresh
  mkstate idle 1000 0 0
  plant_report_entry 71 implementer "done"
  printf '{"71":999999000000}\n' >"$lvstate/reconcile-seen.json"
  chmod 000 "$lvstate/reconcile-seen.json"
  if cat "$lvstate/reconcile-seen.json" >/dev/null 2>&1; then
    echo "SKIP the unreadable-ledger leg ($rd): a mode-000 file reads here (uid $(id -u)); the pin cannot go red"
  else
    lvwatch_rd "$rd"
    expect "parity($rd): a PRESENT-UNREADABLE ledger reads NO REPORTS (never every terminal)" "0" "$(wk_kind_n report)"
  fi
  chmod 600 "$lvstate/reconcile-seen.json"
  # (7) the parseable non-object ledger: a stray JSON array folds to {} — every terminal
  # due, once, on both readers (the documented fold, pinned).
  lvfresh
  mkstate idle 1000 0 0
  plant_report_entry 72 implementer "done"
  printf '[1,2]\n' >"$lvstate/reconcile-seen.json"
  lvwatch_rd "$rd"
  expect "parity($rd): a parseable NON-OBJECT ledger folds to {} — every terminal due once" "1" "$(wk_kind_n report)"
done
rm -f "$lvstate/dispatch.json" "$lvstate/reconcile-seen.json"
lvfresh
# Wall axis: a WAKE within the last 3600 s suppresses a due report wake (one wake per hour, the
# safety wakes' own axis — a report is surfaced at the next stop-gate turn if the wall holds).
lvfresh
mkstate active 1000 9 780000
lvwatch
expect "watch: the tool wake still fires on its own" "1" "$(wk_kind_n tool)"
# the long tool resolves (advances to a young seq 10); the report lands — the wall window
# (this WAKE) still suppresses the report wake, on its own axis, with its own reason
mkstate active 1000 10 1000
plant_report_entry 43 implementer "done"
lvwatch
expect "watch: a due report inside the 3600 s wall window is suppressed with its reason" "1" "$(grep -cF 'REPORT-SKIP n=43 recent' "$wl" 2>/dev/null)"
expect "watch: the wall-suppressed report is not injected" "1" "$(wk_n)"
# rc 6 (the honest limit, unchanged from the other wakes): a due report with no live
# session to target.
lvfresh
mkstate idle 1000 0 0 "$DPID"
plant_report_entry 44 verifier interrupted
lvwatch
expect "watch rc 6: a due report with no live session target (the kill-and-resume fallback is printed)" "6" "$LV_RC"
echo "$LV_LINE" | grep -qF "no live session to target" && pass "watch rc 6 names the honest limit" || fail "rc 6 line: $LV_LINE"
expect "watch log: the unqueueable report wake is logged (the 24h-style window does NOT start)" "1" "$(grep -cF 'REPORT-NO-TARGET n=44' "$wl" 2>/dev/null)"
# Corrupt / missing dispatch state degrades to no wake (soft read, like the status surface).
rm -f "$lvstate/dispatch.json"
lvfresh
mkstate idle 1000 0 0
lvwatch
expect "watch: no dispatch state is a healthy no-op" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
printf 'not json at all\n' >"$lvstate/dispatch.json"
lvfresh
mkstate idle 1000 0 0
lvwatch
expect "watch: a corrupt dispatch.json never wakes (history is lossy)" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
rm -f "$lvstate/dispatch.json"
lvfresh

# (c-t) wake-inbox housekeeping (ticket #163): the daemon-side duties that run on EVERY
# check — TTL expiry bounds accumulation, and an intent unconsumed past the escalation
# grace WHILE the session's heartbeat has stopped advancing surfaces WAKE-DEAD (the
# #162 half: a dead/stuck session escalates visibly within minutes). INFORMATIONAL only:
# the one-shot rc table is untouched, and a missing/invalid sidecar suppresses the judge.
LV_NOW=1000000000000
plant_intent() { # plant_intent AGE_MS KIND — a hand-planted pending intent (the writer's shape)
  local age=$1 kind=$2
  mkdir -p "$lvstate/wake-inbox"
  printf '{"seq":"%s.%s.%s","kind":"%s","message":"plant","createAt":%s,"daemonStamp":"fixture"}\n' \
    "$LV_NOW" "$$" 0 "$kind" "$((LV_NOW - age))" >"$lvstate/wake-inbox/${LV_NOW}.$$-${age}-${kind}.json"
}
lvfresh
mkstate active 300000 0 0          # heartbeat 5 min old: past the grace, under the wedge bound
plant_intent 200000 report         # unconsumed 200 s > the 120 s default grace
lvwatch
expect "inbox rc 0: housekeeping never changes the one-shot rc" "0" "$LV_RC"
expect "inbox escalation: WAKE-DEAD names the stalled session" "1" "$(grep -cF "WAKE-DEAD session=$LVPID" "$wl" 2>/dev/null)"
echo "$LV_LINE" | grep -qF "WAKE-DEAD session=$LVPID" && pass "inbox escalation: the one-shot prints the escalation" || fail "escalation line: $LV_LINE"
echo "$LV_LINE" | grep -qF "kill $LVPID" && pass "inbox escalation: the kill-and-resume hint rides with it" || fail "escalation hint: $LV_LINE"
lvwatch >/dev/null
expect "inbox escalation: the repeat is deduped (once per session per 3600 s)" "1" "$(grep -cF 'WAKE-DEAD' "$wl" 2>/dev/null)"
# A FRESH heartbeat suppresses the escalation (a live session's 15 s tick advances it —
# a live reader has the wake in hand; there is nothing to escalate).
lvfresh
mkstate active 1000 0 0
plant_intent 200000 report
lvwatch
expect "inbox escalation: a fresh heartbeat suppresses WAKE-DEAD" "0" "$(grep -cF 'WAKE-DEAD' "$wl" 2>/dev/null)"
# TTL: the sweep removes the past-TTL intent (bounded accumulation) and ledger it;
# an intent inside the TTL survives untouched.
lvfresh
mkstate active 300000 0 0
plant_intent 200000 report
lvwatch MULTIPI_WAKE_INBOX_TTL_MS=100000
expect "inbox ttl: the past-TTL intent is expired (accumulation bounded)" "0" "$(wk_n)"
expect "inbox ttl: the expiry is ledgered INBOX-EXPIRED" "1" "$(grep -cF 'INBOX-EXPIRED kind=report' "$wl" 2>/dev/null)"
lvfresh
mkstate active 1000 0 0
plant_intent 60000 report
lvwatch
expect "inbox ttl: a within-TTL intent survives the check" "1" "$(wk_n)"
expect "inbox ttl: nothing is expired" "0" "$(grep -cF 'INBOX-EXPIRED' "$wl" 2>/dev/null)"
rm -rf "$lvstate/wake-inbox"
lvfresh

# (c-s) retargeting (ticket #153, retargeted by #163): the wake follows the CURRENT
# session, not the daemon's launcher. The sidecar still names the LAUNCHER's pid (as in
# the incident) while the extension's sessions registry says a NEWER session is live: the
# resolution flips, the flip is ledgered (TARGET → RETARGET), and the per-report marker
# lands exactly once across the flip. Delivery is project-wide BY CONSTRUCTION (ticket
# #163): every queued intent lands in the shared inbox that any live session consumes —
# the per-pty capture pins of the paste era (which pinned a channel that could never
# deliver) are deleted. Targets are LIVE PROCESSES now: plain sleeps stand in for
# sessions; no pty, no stty, no typescripts.
R71="REPORT LANDED [seq=<seq>] (multipi-watch): #71 implementer -> done (landed 16m ago) — run devloop_status to collect it (act in this turn)."
sleep 20 & PA_PID=$!; sleep 20 & PB_PID=$!
sleep 0.3
lvfresh
LV_NOW=1000000000000
LV_REG="$lvstate/orchestrator-sessions.json"
# The sidecar still names the LAUNCHER session (pid A) — as in the incident. Tick 1: the
# registry says A too, so delivery establishes the TARGET ledger baseline.
mkstate idle 1000 0 0 "$PA_PID"
printf '{"schema":1,"sessions":{"sess-A":{"pid":%s,"startedAt":1700000000000}}}\n' "$PA_PID" >"$LV_REG"
plant_report_entry 71 implementer "done"
lvwatch
expect "retarget rc 0: a due report under the registry target is queued" "0" "$LV_RC"
expect "retarget log: the first resolution is ledgered as TARGET (the launcher's pid)" "1" "$(grep -cF " TARGET pid=$PA_PID" "$wl" 2>/dev/null)"
expect "retarget log: the report's marker lands (once)" "1" "$(grep -cF 'REPORT n=71 t=999999000000' "$wl" 2>/dev/null)"
expect "retarget inbox: the queued intent carries the exact report text" "1" "$(wk_msgs | wk_seqnorm | grep -cxF "$R71")"
# Session B joins (newer startedAt). The sidecar is STILL the launcher's (A) — pre-#153
# would keep waking A's mounted-but-abandoned terminal; now the resolution flips to B
# (RETARGET ledgered) and BOTH intents rest in the one project-wide inbox.
printf '{"schema":1,"sessions":{"sess-A":{"pid":%s,"startedAt":1700000000000},"sess-B":{"pid":%s,"startedAt":1700000060000}}}\n' "$PA_PID" "$PB_PID" >"$LV_REG"
printf '{"71":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999900000000,"status":"done","endedAt":999999000000,"report":"STATUS: DONE"},"72":{"pid":1,"role":"implementer","branch":"feat/9-y","worktree":"/wt","startedAt":999900000000,"status":"done","endedAt":999999000001,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
rm -f "$lvstate/reconcile-seen.json"
lvwatch
expect "retarget rc 0: after the flip the due report is still queued" "0" "$LV_RC"
expect "retarget log: the flip is ledgered as RETARGET (B's pid, not the launcher's)" "1" "$(grep -cF " RETARGET pid=$PB_PID" "$wl" 2>/dev/null)"
expect "retarget log: the pre-flip report stays ledgred, not re-sent (REPORT-SKIP seen)" "1" "$(grep -cF 'REPORT-SKIP n=71 seen' "$wl" 2>/dev/null)"
expect "retarget log: the flipped-in report's marker lands exactly once" "1" "$(grep -cF 'REPORT n=72 t=999999000001' "$wl" 2>/dev/null)"
expect "retarget inbox: the inbox now carries exactly the two report intents" "2" "$(wk_kind_n report)"
expect "retarget inbox: the order is oldest-first (the consumer's contract)" "1" "$(wk_msgs | wk_seqnorm | sed -n 1p | grep -cxF "$R71")"
lvwatch
expect "retarget dedupe: a third tick queues NOTHING more (the markers hold)" "2" "$(wk_n)"
expect "retarget dedupe: the repeats are logged with their reason" "3" "$(grep -cF 'REPORT-SKIP ' "$wl" 2>/dev/null)"
# A registry entry whose pid is DEAD is skipped (a target is a live process): the
# resolution falls back to the sidecar pid WHEN IT IS STILL ALIVE — and the degrade is
# ledgered as a target change (never a crash, never a silent give-up).
sleep 20 & FBPID=$!          # top-level: a command-substitution-spawned pid dies with its subshell
printf '{"schema":1,"sessions":{"sess-X":{"pid":99999999,"startedAt":1700000120000}}}\n' >"$LV_REG"
mkstate idle 1000 0 0 "$FBPID"
plant_report_entry 73 verifier interrupted
lvwatch
expect "retarget fallback rc 0: a dead registry entry + a live sidecar pid falls back to the sidecar" "0" "$LV_RC"
expect "retarget fallback: the degrade is ledgered (RETARGET to the sidecar pid)" "1" "$(grep -cF " RETARGET pid=$FBPID" "$wl" 2>/dev/null)"
expect "retarget fallback: the fallback target receives the report intent (71+72 still pending + #73)" "3" "$(wk_kind_n report)"
# A corrupt registry degrades identically (history is lossy) — the same fallback resolves.
printf 'not a registry at all{\n' >"$LV_REG"
plant_report_entry 74 verifier interrupted
lvwatch
expect "retarget fallback rc 0: a corrupt registry degrades identically (history is lossy)" "0" "$LV_RC"
expect "retarget fallback: the corrupt-registry tick queues too (nothing lost)" "4" "$(wk_kind_n report)"
# No live target anywhere: the sidecar pid is dead and the registry names nothing live —
# the honest rc 6, and the due report stays unqueued.
rm -f "$LV_REG"
mkstate idle 1000 0 0 "$DPID"
plant_report_entry 75 verifier interrupted
lvwatch
expect "retarget fallback rc 6: a missing registry + a dead sidecar pid is the honest no-target" "6" "$LV_RC"
echo "$LV_LINE" | grep -qF "no live session to target" && pass "retarget fallback: the rc 6 line names the honest limit" \
  || fail "retarget fallback line: $LV_LINE"
expect "retarget fallback: the refused queue wrote nothing for #75" "4" "$(wk_kind_n report)"
kill "$PA_PID" "$PB_PID" "$FBPID" 2>/dev/null || true
wait "$PA_PID" "$PB_PID" "$FBPID" 2>/dev/null || true
rm -rf "$lvstate/wake-inbox" "$LV_REG" "$lvstate/dispatch.json" "$lvstate/reconcile-seen.json"
lvfresh

# (c2) the bounded-poll idiom (#82): the two daemon pins below replace fixed tick-completion
# sleeps with bounded polls; the idiom's two load-relevant behaviours are pinned here first.
# A flake is a test that assumes WHEN something async happens; a bounded poll assumes only
# THAT it happens, within a finite bound — load moves the arrival time, the poll absorbs it.
_wf_flag="$work/lv-waitfor.flag"
rm -f "$_wf_flag"
( sleep 0.3; touch "$_wf_flag" ) & _wf_spawn=$!
if wait_for 2000 [ -f "$_wf_flag" ]; then
  pass "bounded poll: a condition that arrives ~0.3 s succeeds inside its 2 s bound"
else
  fail "bounded poll: a condition that arrives ~0.3 s never succeeded inside its 2 s bound"
fi
wait "$_wf_spawn" 2>/dev/null || true
if wait_for 200 [ -f "$work/lv-waitfor-never" ]; then
  fail "bounded poll: reported success for a condition that never arrived"
else
  pass "bounded poll: a condition that never arrives exhausts the 200 ms bound with rc 1 (finite, no hang)"
fi
# --- concurrent-run isolation of the watch-daemon pins (ticket #227, narrowed by #358) ---
# Every fixture daemon this suite starts carries its ownership in MULTIPI_HOME: a path
# under this run's private scratch root ($work — one mktemp per run). The old hygiene
# lines killed by a MACHINE-WIDE cmdline pattern (`pkill -f 'multipi-watch.sh --daemon
# --interval 1'`): two concurrent smoke runs on one host killed each other's daemons
# mid-run — symmetric spurious FAILs on untouched sections, and failures that LOOKED like
# product defects (the two 2026-12-14 incidents). The KILL surface resolves candidates
# through /proc and keeps ONLY processes whose MULTIPI_HOME is under $work: a foreign
# suite's daemon can never match, however identical its cmdline. The COUNT surface does
# NOT resolve through /proc at all (#358): it reads this run's pidfile registration —
# see daemon_loop_count. /proc is the same surface the product's own pidfile identity
# check reads (lv_watch_daemon). The reads are pure bash (no per-pid fork): the count
# feeds a 0.2 s poll loop.
lv_owned_pids() { # lv_owned_pids FRAGMENT — one pid per line: every process whose
  # cmdline carries FRAGMENT (literal substring) AND whose MULTIPI_HOME is under this
  # run's scratch root. A process outside the root — a foreign suite's — is never listed,
  # whatever its cmdline (#227). An unreadable environ (another user's process) reads as
  # unowned: exclusion is the fail-safe direction.
  local frag=$1 p arg cmd mh
  for p in /proc/[0-9]*; do
    p=${p#/proc/}
    cmd=
    while IFS= read -r -d '' arg; do cmd+="$arg "; done 2>/dev/null <"/proc/$p/cmdline" || continue
    case "$cmd" in
      *"$frag"*) ;;
      *) continue ;;
    esac
    mh=
    while IFS= read -r -d '' arg; do
      case "$arg" in
        MULTIPI_HOME=*) mh=${arg#MULTIPI_HOME=} ;;
      esac
    done 2>/dev/null <"/proc/$p/environ" || continue
    case "$mh" in
      "$work"/*) printf '%s\n' "$p" ;;
    esac
  done
}
# The pidfile readers (ticket #149) live HERE, above their first consumer: daemon_loop_count
# (below) and the settle poll call them at runtime, and bash resolves a callee at call time
# — a definition sourced later would read as "command not found" at the first settle.
pidfile_stamped() { # 0 iff FILE is exactly one line "<digits>\t<16-hex>"
  local f=$1 line pid rest
  [ -f "$f" ] || return 1
  line=$(cat "$f" 2>/dev/null) || return 1
  case "$line" in *$'\n'*) return 1 ;; esac
  pid=${line%%$'\t'*}; rest=${line#*$'\t'}
  [ "$rest" != "$line" ] || return 1
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  [ ${#rest} -eq 16 ] || return 1
  case "$rest" in *[!0-9a-f]*) return 1 ;; esac
  return 0
}
pidfile_pid() { # pidfile_pid FILE — the pid field of "<pid>\t<hash>" (the whole line if
  # legacy). A `${line%%$'\t'*}` INSIDE double quotes is a bad substitution (ANSI-C
  # quoting does not apply there) — a prior revision of these pins aborted SILENTLY on
  # exactly that construct (the assertion never ran), hence the helper.
  local line
  line=$(cat "$1" 2>/dev/null || true)
  printf '%s' "${line%%$'\t'*}"
}
daemon_loop_count() { # Prints 0 or 1: the count of THIS run's registered watch daemon.
  # #358 scope: the count reads this run's registration surface — the pidfile in the
  # run's own state dir ($lvstate/watch.pid) — and counts the daemon it names, once.
  # A pid counts only when the line is the STAMPED <pid>\t<16-hex> form, the pid is
  # alive, and its cmdline verifies as a watch daemon (the product's own identity
  # check, lv_watch_daemon). A legacy (unstamped) line never counts: an upgrade-test
  # resident rides one, and it is not a started daemon.
  # WHY not the old /proc-environ scope: it counted every process whose cmdline carried
  # the fragment AND whose environ MULTIPI_HOME sat under the run's scratch root. The
  # suite shell exports MULTIPI_HOME under that root (smoke_part_init), so any
  # co-spawned process inheriting it sat inside the scope's home half — and a live
  # daemon from another repo or session could enter the count whenever its environment
  # lined up (#358's gate flake: expected 1, got 2). A daemon registers in its OWN
  # state dir, whatever its cmdline or MULTIPI_HOME: it cannot enter this count.
  local pid cmd arg
  pidfile_stamped "$lvstate/watch.pid" || { printf '0'; return; }
  pid=$(pidfile_pid "$lvstate/watch.pid")
  kill -0 "$pid" 2>/dev/null || { printf '0'; return; }
  cmd=
  while IFS= read -r -d '' arg; do cmd+="$arg "; done 2>/dev/null <"/proc/$pid/cmdline" || true
  case "$cmd" in
    *multipi-watch.sh*--daemon*) printf '1' ;;
    *) printf '0' ;;
  esac
}
lv_hygiene_kill() { # lv_hygiene_kill FRAGMENT — TERM then a bounded KILL to every watch
  # daemon THIS run owns (lv_owned_pids): the hygiene goal is unchanged — no stray daemon
  # leaks past the section — but the signal set is ownership-scoped: a foreign suite's
  # matching process is never signalled (#227).
  local frag=$1 p _i alive
  while read -r p; do kill "$p" 2>/dev/null || true; done < <(lv_owned_pids "$frag")
  _i=0
  while [ "$_i" -lt 25 ]; do
    alive=0
    while read -r p; do kill -0 "$p" 2>/dev/null && alive=1; done < <(lv_owned_pids "$frag")
    [ "$alive" = 0 ] && return 0
    sleep 0.2
    _i=$((_i + 1))
  done
  while read -r p; do kill -9 "$p" 2>/dev/null || true; done < <(lv_owned_pids "$frag")
}

# (d) watch --daemon: single instance, the pidfile, and a loop that actually checks
unset LV_NOW   # wall clock for the daemon (LV_NOW only bound the one-shot runs above)
mkstate idle 1000 0 0
env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 >/dev/null 2>&1 & WD_PID=$!
# #82: the pidfile appears when the daemon reaches the top of its daemon section — a
# startup event, not a tick. Poll for it (bounded) instead of assuming process startup
# completes within a fixed 1.2 s of sleep.
wait_for 5000 [ -f "$lvstate/watch.pid" ] || fail "watch daemon: the pidfile never appeared within 5 s (box too loaded?)"
expect "watch daemon: a pidfile is held" "1" "$([ -f "$lvstate/watch.pid" ] && echo 1 || echo 0)"
dl_daemon_second=$(env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 2>&1); dl_daemon_rc=$?
expect "watch daemon: a second launch exits 0" "0" "$dl_daemon_rc"
echo "$dl_daemon_second" | grep -qF "already running" && pass "watch daemon: the second launch says so" || fail "second-launch text: $dl_daemon_second"
# #104: the single-instance count is a process-table read with a multi-second transient —
# the foreground second launch spawns a wrapper that lingers while it detects the held
# pidfile, and the backgrounded daemon's own exec can briefly double-match. A single read
# (or a first-1 poll) is racy under load. Require the count to hold at exactly 1 across
# CONSECUTIVE reads inside a bound: the steady state is one persistent loop; anything else
# is the startup/teardown transient, which consecutive-stable reads outlast.
#
# Narrowed guarantee (#362): the count sees registered daemons only — the pid this run's
# pidfile names. A live loop the pidfile does not name stays invisible here. Catching an
# unregistered duplicate is the acquire path's job: its pins sit above. A second launch
# must exit 0 saying "already running", and the #82 wait pins the pidfile registration.
settle_one_loop() { # settle_one_loop — 0 once the count is 1 for 5 consecutive 0.2s reads
  local stable=0 i=0
  while [ "$i" -lt 50 ]; do
    if [ "$(daemon_loop_count)" = "1" ]; then stable=$((stable + 1)); else stable=0; fi
    [ "$stable" -ge 5 ] && return 0
    sleep 0.2; i=$((i + 1))
  done
  return 1
}
settle_one_loop \
  && pass "watch daemon: exactly ONE loop runs (no doubling)" \
  || fail "watch daemon: exactly ONE loop runs (no doubling) (settled count=$(daemon_loop_count))"
# #82: the tick-completion pin — poll the HEALTHY log line (the first tick runs at
# startup) instead of assuming it lands within a fixed 1.5 s of sleep.
if wait_for 5000 grep -qF " HEALTHY" "$wl"; then
  pass "watch daemon: the loop actually checks (HEALTHY logged)"
else
  fail "the daemon logged no check: $(tail -2 "$wl" 2>/dev/null)"
fi
# #65 round-4: wlog must take its timestamp EXPLICITLY — the global `now` one_shot used
# to set leaked into the daemon loop's CHECK-FAILED line. Under the pinned
# MULTIPI_WATCH_NOW_MS clock the behaviour is unobservable (the same ms is reused by
# design), so the shape is pinned structurally — the same idiom as the doc-agreement pin.
grep -qF "wlog() { printf '%s %s\n' \"\$1\"" "$plugin/scripts/multipi-watch.sh" &&
  grep -qF "local now" "$plugin/scripts/multipi-watch.sh" &&
  pass "watch: wlog takes its timestamp explicitly (no leaked one_shot global)" ||
  fail "watch: wlog still reads the leaked global now"
kill "$WD_PID" 2>/dev/null || true
# Bounded wait + KILL fallback: a wedged daemon must never hang the suite (and the
# daemon's own traps are the primary guarantee — this is the backstop).
_i=0
while [ "$_i" -lt 25 ] && kill -0 "$WD_PID" 2>/dev/null; do sleep 0.2; _i=$((_i + 1)); done
kill -9 "$WD_PID" 2>/dev/null || true
wait "$WD_PID" 2>/dev/null || true
[ -f "$lvstate/watch.pid" ] && fail "the daemon left its pidfile behind" || pass "watch daemon: the pidfile is released on exit"
lv_hygiene_kill 'multipi-watch.sh --daemon --interval 1'   # no stragglers may leak past this section (#227: ownership-scoped)
# (d2) watch --daemon: the pidfile is VERSION-STAMPED (ticket #149). The incident: a
# resident daemon predates the script that would replace it — bash parses the script once
# at startup, and a liveness-only pidfile can never notice. The pidfile becomes one line
# "<pid>\t<16-hex>" (16 hex = first 16 of the sha256 of the "<sha256>:<path>" lines of the
# scripts the daemon runs). A live resident the launcher cannot verify — a legacy
# numeric-only line (stamp UNKNOWN) or a different stamp — is UPGRADE-replaced: TERM, a
# bounded wait for release, acquire. A same-stamp resident still wins (exit 0, no kill,
# no re-stamp); a dead pid (either form) is swept cleanly with no upgrade; a cap timeout
# keeps the single-instance invariant (rc 4, pidfile untouched, no second daemon).
pid_dead() { ! kill -0 "$1" 2>/dev/null; }
pidfile_mine() { # 0 iff FILE is exactly one line "<$2>\t<16-hex>" — OUR pid AND the stamped
  # shape. The acquire wait must key off the new daemon's own pid, not merely "some
  # stamped line": the dead-stamped fixture PLANTS a valid stamped line, and a
  # stamp-only wait would return on the planted line (still carrying the dead
  # stand-in's pid) before the daemon re-stamps.
  pidfile_stamped "$1" && [ "$(pidfile_pid "$1")" = "$2" ]
}
lvdaemon_teardown() { # lvdaemon_teardown JOB — bounded TERM + KILL backstop, no straggler
  kill "$1" 2>/dev/null || true
  _i=0
  while [ "$_i" -lt 25 ] && kill -0 "$1" 2>/dev/null; do sleep 0.2; _i=$((_i + 1)); done
  kill -9 "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}
standin_daemon() { # standin_daemon CMD — PRINTS the pid of a stand-in "old daemon": a
  # `bash -c` whose extra arguments join its cmdline as "multipi-watch.sh --daemon",
  # so the launcher's /proc cmdline identity check (ticket #149 review) PASSES while
  # the process does CMD (a sleep loop — TERM kills it; a trapped TERM models the
  # TERM-resistant resident). Running the real script as stand-in is the wrong shape:
  # its stamp would match the launcher's and take the already-running path. The fds
  # must be redirected or the inherited pipe write-end holds the caller's $(...)
  # capture open until the stand-in dies.
  bash -c "$1" multipi-watch.sh --daemon </dev/null >/dev/null 2>&1 & echo "$!"
}
# (d2.1) legacy numeric pidfile + a LIVE stand-in resident → the current code must replace
# it: the old pid dies, the pidfile is re-stamped with the new daemon's OWN pid, exactly
# one loop runs, and the log carries UPGRADE (never UPGRADE-TIMEOUT) naming the old pid.
lvfresh
mkstate idle 1000 0 0
WUP_LEGACY=$(standin_daemon 'while :; do sleep 1; done')
kill -0 "$WUP_LEGACY" 2>/dev/null || fail "watch daemon upgrade: the stand-in 'old daemon' never started"
printf '%s\n' "$WUP_LEGACY" >"$lvstate/watch.pid"
( export MULTIPI_HOME="$lvhome" MULTIPI_WATCH_UPGRADE_STEP_MS=100 MULTIPI_WATCH_UPGRADE_CAP_MS=4000;
  exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD3_PID=$!
wait_for 5000 pid_dead "$WUP_LEGACY" \
  || fail "watch daemon upgrade (legacy line): the old resident survived the replacement"
# Backstop: if the implementation never killed the resident, this test must stay finite
# (a bare `wait` on the 300 s sleep would hang the suite with a red pin).
pid_dead "$WUP_LEGACY" 2>/dev/null || kill -9 "$WUP_LEGACY" 2>/dev/null || true
wait "$WUP_LEGACY" 2>/dev/null || true
settle_one_loop \
  && pass "watch daemon upgrade (legacy line): exactly ONE loop runs after the replacement (no doubling)" \
  || fail "watch daemon upgrade (legacy line): exactly ONE loop runs (settled count=$(daemon_loop_count))"
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD3_PID" \
  || fail "watch daemon upgrade (legacy line): the pidfile never became '<pid>\t<16-hex>' with the new daemon's pid after replacement (got: $(cat "$lvstate/watch.pid" 2>/dev/null))"
expect "watch daemon upgrade (legacy line): the log records UPGRADE naming the old pid and the new hash" \
  "1" "$(grep -cF "UPGRADE old=$WUP_LEGACY new-hash=" "$wl" 2>/dev/null)"
expect "watch daemon upgrade (legacy line): no UPGRADE-TIMEOUT on the replacement path" \
  "0" "$(grep -cF 'UPGRADE-TIMEOUT' "$wl" 2>/dev/null)"
lvdaemon_teardown "$WD3_PID"
[ -f "$lvstate/watch.pid" ] && fail "watch daemon upgrade (legacy line): the pidfile leaked on teardown" \
  || pass "watch daemon upgrade (legacy line): the pidfile is released on exit"
# (d2.2) stamped pidfile, live pid, SAME hash → already running: exit 0, no kill, no
# re-stamp, no UPGRADE line.
lvfresh
mkstate idle 1000 0 0
( export MULTIPI_HOME="$lvhome"; exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD4_PID=$!
wait_for 5000 pidfile_stamped "$lvstate/watch.pid" \
  || fail "watch daemon same-stamp: the first launch never wrote a stamped pidfile"
wd4_line=$(cat "$lvstate/watch.pid")
dl_same=$(env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 2>&1); dl_same_rc=$?
expect "watch daemon same-stamp: the second launch exits 0" "0" "$dl_same_rc"
echo "$dl_same" | grep -qF "already running" \
  && pass "watch daemon same-stamp: the second launch says so" || fail "second-launch text: $dl_same"
kill -0 "$WD4_PID" 2>/dev/null \
  && pass "watch daemon same-stamp: the resident was NOT killed" \
  || fail "watch daemon same-stamp: the same-stamp resident was killed"
expect "watch daemon same-stamp: the pidfile is byte-identical (no re-stamp)" "$wd4_line" "$(cat "$lvstate/watch.pid")"
expect "watch daemon same-stamp: no UPGRADE log line" "0" "$(grep -cF 'UPGRADE' "$wl" 2>/dev/null)"
lvdaemon_teardown "$WD4_PID"
# (d2.3) stamped pidfile, live pid, DIFFERENT hash → the replacement path (same
# assertions as d2.1).
lvfresh
mkstate idle 1000 0 0
WUP_FOREIGN=$(standin_daemon 'while :; do sleep 1; done')
kill -0 "$WUP_FOREIGN" 2>/dev/null || fail "watch daemon upgrade: the stand-in 'old daemon' never started"
printf '%s\t%s\n' "$WUP_FOREIGN" "0123456789abcdef" >"$lvstate/watch.pid"
( export MULTIPI_HOME="$lvhome" MULTIPI_WATCH_UPGRADE_STEP_MS=100 MULTIPI_WATCH_UPGRADE_CAP_MS=4000;
  exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD5_PID=$!
wait_for 5000 pid_dead "$WUP_FOREIGN" \
  || fail "watch daemon upgrade (different stamp): the old resident survived the replacement"
pid_dead "$WUP_FOREIGN" 2>/dev/null || kill -9 "$WUP_FOREIGN" 2>/dev/null || true
wait "$WUP_FOREIGN" 2>/dev/null || true
settle_one_loop \
  && pass "watch daemon upgrade (different stamp): exactly ONE loop runs after the replacement (no doubling)" \
  || fail "watch daemon upgrade (different stamp): exactly ONE loop runs (settled count=$(daemon_loop_count))"
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD5_PID" \
  || fail "watch daemon upgrade (different stamp): the pidfile never became a stamped line with the new daemon's pid after replacement (got: $(cat "$lvstate/watch.pid" 2>/dev/null))"
expect "watch daemon upgrade (different stamp): the log records UPGRADE naming the old pid and the new hash" \
  "1" "$(grep -cF "UPGRADE old=$WUP_FOREIGN new-hash=" "$wl" 2>/dev/null)"
expect "watch daemon upgrade (different stamp): no UPGRADE-TIMEOUT on the replacement path" \
  "0" "$(grep -cF 'UPGRADE-TIMEOUT' "$wl" 2>/dev/null)"
lvdaemon_teardown "$WD5_PID"
# (d2.4) dead pid in the pidfile (either form) → clean acquisition: the new daemon's
# own pid, stamped — and NO UPGRADE line (a dead pid is swept, not replaced).
lvfresh
mkstate idle 1000 0 0
sleep 0.2 & WUP_DEAD=$!; wait "$WUP_DEAD" 2>/dev/null || true
printf '%s\n' "$WUP_DEAD" >"$lvstate/watch.pid"
( export MULTIPI_HOME="$lvhome"; exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD6_PID=$!
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD6_PID" \
  || fail "watch daemon dead-legacy line: acquisition never stamped the pidfile with the new daemon's pid"
# A dead pid is swept, not upgraded — asserted once the first tick has SETTLED (the
# UPGRADE line, had the code taken the replacement path, lands before the stamp: by the
# time the first check is logged the decision is complete, and a not-yet-created log
# would otherwise read as "" and fail vacuously).
wait_for 5000 grep -qF ' HEALTHY' "$wl" \
  || fail "watch daemon dead-legacy line: no tick settled within 5 s (daemon died?)"
expect "watch daemon dead-legacy line: a dead pid is swept, not upgraded (no UPGRADE line)" \
  "0" "$(grep -cF 'UPGRADE' "$wl" 2>/dev/null)"
lvdaemon_teardown "$WD6_PID"
lvfresh
mkstate idle 1000 0 0
sleep 0.2 & WUP_DEAD2=$!; wait "$WUP_DEAD2" 2>/dev/null || true
printf '%s\t%s\n' "$WUP_DEAD2" "ffffffffffffffff" >"$lvstate/watch.pid"
( export MULTIPI_HOME="$lvhome"; exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD7_PID=$!
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD7_PID" \
  || fail "watch daemon dead-stamped line: acquisition never re-stamped the pidfile with the new daemon's pid (got: $(cat "$lvstate/watch.pid" 2>/dev/null))"
wait_for 5000 grep -qF ' HEALTHY' "$wl" \
  || fail "watch daemon dead-stamped line: no tick settled within 5 s (daemon died?)"
expect "watch daemon dead-stamped line: a dead pid is swept, not upgraded (no UPGRADE line)" \
  "0" "$(grep -cF 'UPGRADE' "$wl" 2>/dev/null)"
lvdaemon_teardown "$WD7_PID"
# (d2.5) the old resident IGNORES TERM: the cap must give up — rc 4, UPGRADE and
# UPGRADE-TIMEOUT logged, the pidfile untouched, no second daemon. Once the stubborn
# resident is gone, the next launch acquires cleanly.
lvfresh
mkstate idle 1000 0 0
WUP_TERMRESIST=$(standin_daemon 'trap "" TERM; while :; do sleep 1; done')
printf '%s\n' "$WUP_TERMRESIST" >"$lvstate/watch.pid"
env MULTIPI_HOME="$lvhome" MULTIPI_WATCH_UPGRADE_STEP_MS=100 MULTIPI_WATCH_UPGRADE_CAP_MS=800 \
  bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 >/dev/null 2>&1; dl_up_timeout_rc=$?
expect "watch daemon upgrade timeout: the launch exits rc 4 (never two daemons)" "4" "$dl_up_timeout_rc"
kill -0 "$WUP_TERMRESIST" 2>/dev/null \
  && pass "watch daemon upgrade timeout: the TERM-resistant resident is still alive" \
  || fail "watch daemon upgrade timeout: the TERM-resistant resident died unexpectedly"
expect "watch daemon upgrade timeout: the pidfile still holds the OLD pid (untouched)" \
  "$WUP_TERMRESIST" "$(cat "$lvstate/watch.pid")"
expect "watch daemon upgrade timeout: the log records UPGRADE and UPGRADE-TIMEOUT naming the old pid" \
  "1" "$(grep -cF "UPGRADE-TIMEOUT old=$WUP_TERMRESIST" "$wl" 2>/dev/null)"
expect "watch daemon upgrade timeout: no daemon was started" "0" "$(daemon_loop_count)"
kill -9 "$WUP_TERMRESIST" 2>/dev/null || true
wait "$WUP_TERMRESIST" 2>/dev/null || true
( export MULTIPI_HOME="$lvhome"; exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD8_PID=$!
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD8_PID" \
  || fail "watch daemon post-timeout: the next launch never acquired the freed pidfile"
lvdaemon_teardown "$WD8_PID"
# (d2.6) a LIVE INNOCENT pid planted in the pidfile (legacy line) must SURVIVE the
# launch: the daemon dies abnormally (OOM/SIGKILL — the documented death mode — leaves
# the line) and the kernel recycles the pid; the launcher never TERMs a process it
# cannot verify as a watch daemon — it sweeps the line like a dead one and acquires
# (ticket #149 review round 1).
lvfresh
mkstate idle 1000 0 0
sleep 300 & WUP_INNOCENT=$!
kill -0 "$WUP_INNOCENT" 2>/dev/null || fail "watch daemon pid-reuse: the stand-in innocent process never started"
printf '%s\n' "$WUP_INNOCENT" >"$lvstate/watch.pid"
( export MULTIPI_HOME="$lvhome" MULTIPI_WATCH_UPGRADE_STEP_MS=100 MULTIPI_WATCH_UPGRADE_CAP_MS=4000;
  exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD9_PID=$!
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD9_PID" \
  || fail "watch daemon pid-reuse (legacy line): the innocent line must be swept and acquired (pidfile: $(cat "$lvstate/watch.pid" 2>/dev/null))"
kill -0 "$WUP_INNOCENT" 2>/dev/null \
  || fail "watch daemon pid-reuse (legacy line): the launcher killed a process it could not verify as a watch daemon"
u6=0; u6=$(grep -cF 'UPGRADE' "$wl" 2>/dev/null) || u6=0
expect "watch daemon pid-reuse (legacy line): the sweep is quiet (no UPGRADE line)" "0" "$u6"
settle_one_loop \
  && pass "watch daemon pid-reuse (legacy line): exactly ONE loop runs after the sweep" \
  || fail "watch daemon pid-reuse (legacy line): exactly ONE loop runs (settled count=$(daemon_loop_count))"
lvdaemon_teardown "$WD9_PID"
kill "$WUP_INNOCENT" 2>/dev/null || true
wait "$WUP_INNOCENT" 2>/dev/null || true
# (d2.7) the same guard on a STAMPED line: a reused pid holding OUR current stamp must
# not read as "already running" — the stamp binds to the CODE, not the process.
# Sweep, acquire, the innocent survives, no UPGRADE line.
lvfresh
mkstate idle 1000 0 0
( export MULTIPI_HOME="$lvhome"; exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WDCAP_PID=$!
wait_for 5000 pidfile_stamped "$lvstate/watch.pid" \
  || fail "watch daemon pid-reuse (same-stamp line): no reference daemon to borrow the stamp from"
ref_line=$(cat "$lvstate/watch.pid")
lvdaemon_teardown "$WDCAP_PID"
reuse_stamp=${ref_line#*$'\t'}
sleep 300 & WUP_REUSE=$!
kill -0 "$WUP_REUSE" 2>/dev/null || fail "watch daemon pid-reuse: the stand-in innocent process never started"
printf '%s\t%s\n' "$WUP_REUSE" "$reuse_stamp" >"$lvstate/watch.pid"
( export MULTIPI_HOME="$lvhome" MULTIPI_WATCH_UPGRADE_STEP_MS=100 MULTIPI_WATCH_UPGRADE_CAP_MS=4000;
  exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD10_PID=$!
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD10_PID" \
  || fail "watch daemon pid-reuse (same-stamp line): a reused pid holding our stamp must be swept, not trusted (pidfile: $(cat "$lvstate/watch.pid" 2>/dev/null))"
kill -0 "$WUP_REUSE" 2>/dev/null \
  || fail "watch daemon pid-reuse (same-stamp line): the launcher killed a process it could not verify as a watch daemon"
u7=0; u7=$(grep -cF 'UPGRADE' "$wl" 2>/dev/null) || u7=0
expect "watch daemon pid-reuse (same-stamp line): the sweep is quiet (no UPGRADE line)" "0" "$u7"
lvdaemon_teardown "$WD10_PID"
kill "$WUP_REUSE" 2>/dev/null || true
wait "$WUP_REUSE" 2>/dev/null || true
# (d2.8) MULTIPI_WATCH_UPGRADE_STEP_MS=0 is refused at STARTUP (like `--interval 0`):
# a zero step never advances the cap and the launcher would spin on `sleep 0.000`
# (ticket #149 review). The refusal is usage-class rc 4, prompt — the pin back-stops
# itself so a spinning regression cannot hang the suite — before the pidfile is touched.
lvfresh
mkstate idle 1000 0 0
( export MULTIPI_HOME="$lvhome" MULTIPI_WATCH_UPGRADE_STEP_MS=0 MULTIPI_WATCH_UPGRADE_CAP_MS=120000;
  exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WDS_PID=$!
wait_for 3000 pid_dead "$WDS_PID" || kill -9 "$WDS_PID" 2>/dev/null || true
wait "$WDS_PID" 2>/dev/null; zstep_rc=$?
expect "watch daemon zero step: a zero poll step is refused with rc 4 (usage class; the 3 s bound held)" \
  "4" "$zstep_rc"
expect "watch daemon zero step: no daemon loop was started" "0" "$(daemon_loop_count)"
u8=0; u8=$(grep -cF 'UPGRADE' "$wl" 2>/dev/null) || u8=0
expect "watch daemon zero step: a refused launch leaves no UPGRADE side effects" "0" "$u8"
lv_hygiene_kill 'multipi-watch.sh --daemon --interval 1'   # no stragglers may leak past this section (#227: ownership-scoped)
# (d2b) the #153 daemon lifecycle boundary: the daemon is repo-owned, not launcher-owned —
# a DEAD pidfile (a crashed predecessor / a launcher's corpse) is swept at the next launch
# and the new daemon takes ownership; a LIVE pidfile is never stolen (pinned above).
mkstate idle 1000 0 0
lvfresh
printf '%s\n' "$DPID" >"$lvstate/watch.pid"
env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 >/dev/null 2>&1 & WD3_PID=$!
if wait_for 5000 grep -qF " HEALTHY" "$wl"; then
  pass "watch daemon (stale pidfile): a dead pidfile is swept and the loop checks (repo-owned, not launcher-owned)"
else
  fail "watch daemon (stale pidfile): no HEALTHY within 5 s (dead pidfile $DPID blocked the launch?) pidfile=[$(cat "$lvstate/watch.pid" 2>/dev/null)]"
fi
expect "watch daemon (stale pidfile): the new daemon took the pidfile (not the dead pid)" "$WD3_PID" "$(pidfile_pid "$lvstate/watch.pid")"
kill "$WD3_PID" 2>/dev/null || true
_i=0
while [ "$_i" -lt 25 ] && kill -0 "$WD3_PID" 2>/dev/null; do sleep 0.2; _i=$((_i + 1)); done
kill -9 "$WD3_PID" 2>/dev/null || true
wait "$WD3_PID" 2>/dev/null || true
[ -f "$lvstate/watch.pid" ] && fail "watch daemon (stale pidfile): the pidfile leaked" || pass "watch daemon (stale pidfile): the pidfile is released on exit"
lv_hygiene_kill 'multipi-watch.sh --daemon --interval 1'
# (e) watch --daemon + a malformed clock seam (#80, the #78 review tail): the daemon loop's
# CHECK-FAILED used to re-invoke lv_now, re-emitting the SAME refusal line a second time onto
# the daemon's (dropped) stderr while one_shot's own stderr redirect had already parked it in
# watch.log. Post-fix the refusal lands in the log (never onto the daemon's own streams) and
# the CHECK-FAILED line keeps writing, timestamped by the wall-clock fallback.
DERR="$work/lv-daemon.err"
rm -f "$DERR"; : >"$DERR"
lvfresh
mkstate active 200000 0 0
env MULTIPI_HOME="$lvhome" MULTIPI_WATCH_NOW_MS=08 \
  bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 2 >"$DERR" 2>&1 & WD2_PID=$!
# #82: the tick-completion pin — poll the CHECK-FAILED log line (the first tick runs at
# startup) instead of assuming a failed tick is logged within a fixed 2.5 s of sleep. It
# must also precede the stderr ABSENCE assert below: absence is only meaningful once at
# least one tick has happened and flushed its streams.
wait_for 5000 grep -qE '^[0-9]+ CHECK-FAILED$' "$wl" \
  || fail "watch daemon (bad clock): no CHECK-FAILED line within 5 s (box too loaded?)"
expect "watch daemon (bad clock): the refusal does NOT re-emit onto the daemon's stderr (the log already carries it)" \
  "0" "$(grep -cF 'must be a canonical decimal integer ms' "$DERR")"
expect "watch daemon (bad clock): the refusal STILL lands in watch.log (one emission per failed tick, never none)" \
  "1" "$( [ "$(grep -cF 'MULTIPI_WATCH_NOW_MS must be a canonical decimal integer ms' "$wl" 2>/dev/null)" -gt 0 ] && echo 1 || echo 0)"
expect "watch daemon (bad clock): every failed tick is still logged as CHECK-FAILED with a wall-clock fallback timestamp" \
  "1" "$( [ "$(grep -cE '^[0-9]+ CHECK-FAILED$' "$wl" 2>/dev/null)" -gt 0 ] && echo 1 || echo 0)"
kill "$WD2_PID" 2>/dev/null || true
_i=0
while [ "$_i" -lt 25 ] && kill -0 "$WD2_PID" 2>/dev/null; do sleep 0.2; _i=$((_i + 1)); done
kill -9 "$WD2_PID" 2>/dev/null || true
wait "$WD2_PID" 2>/dev/null || true
[ -f "$lvstate/watch.pid" ] && fail "watch daemon (bad clock): the pidfile leaked" || pass "watch daemon (bad clock): the pidfile is released on exit"
lv_hygiene_kill 'multipi-watch.sh --daemon --interval 2'
rm -f "$DERR"

# (d3) concurrent-run collision (ticket #227, scoped by #358): the two 2026-12-14 incidents
# — two smoke suites on one host, each killing the other's watch daemon by the machine-wide
# pattern (`pkill -f` over a cmdline fragment any suite's daemon carries). Symmetric spurious
# FAILs on untouched sections, and a failure that LOOKS like a product defect. The leg
# pins the regression from BOTH sides: the FOREIGN daemon (same cmdline fragment, a state
# root outside this run's scratch) is invisible to the loop count and SURVIVES this run's
# cleanup; this run's OWN daemon does not. Pre-fix the count saw 2 and the machine-wide
# kill took the foreign daemon with it — the leg fails. #358: the count reads this run's
# pidfile registration (daemon_loop_count), and the leg carries a DECOY daemon inside the
# old scope — an extra live daemon the old count would have seen — so the pin is red
# before the scoping fix and green after.
lvfresh
mkstate idle 1000 0 0
# The foreign fixture root is a SIBLING of this run's scratch root: unique per run
# (it carries the run's mktemp suffix), outside $work — that is what makes it foreign.
# The sweep never touches it (different prefix); this leg removes it at the end.
FOREIGN_HOME="${TMPDIR:-/tmp}/multipi-foreign-fixture.${work##*.}"
if mkdir -p "$FOREIGN_HOME/project" 2>/dev/null; then
  env MULTIPI_HOME="$FOREIGN_HOME" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 >/dev/null 2>&1 & FOREIGN_WD=$!
  wait_for 5000 pidfile_stamped "$FOREIGN_HOME/project/watch.pid" \
    || fail "concurrent-run collision: the foreign fixture daemon never started"
  # #358 decoy: an extra live daemon INSIDE the old count's scope — the same cmdline
  # fragment AND a MULTIPI_HOME under this run's scratch root, the two criteria the old
  # /proc-environ count keyed off (the suite shell exports a MULTIPI_HOME under $work,
  # so every co-spawned process inheriting it sits inside the scope's home half).
  # The scoped count must still read 1: the decoy registers in ITS OWN state dir, not
  # this run's pidfile. Pre-fix the count read 2 — this pin is the ticket's named red.
  DECOY_HOME="$work/lv-decoy-home"
  mkdir -p "$DECOY_HOME/project"
  env MULTIPI_HOME="$DECOY_HOME" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 >/dev/null 2>&1 &
  wait_for 5000 pidfile_stamped "$DECOY_HOME/project/watch.pid" \
    || fail "concurrent-run collision: the decoy daemon never started"
  env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 >/dev/null 2>&1 & COLLIDE_WD=$!
  wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$COLLIDE_WD" \
    || fail "concurrent-run collision: the local fixture daemon never started"
  expect "concurrent-run collision: the scoped count sees only this run's registered daemon (the foreign fixture and the decoy are invisible)" "1" "$(daemon_loop_count)"
  lv_hygiene_kill 'multipi-watch.sh --daemon --interval 1'
  kill -0 "$FOREIGN_WD" 2>/dev/null \
    && pass "concurrent-run collision: the foreign suite's daemon SURVIVES this run's cleanup" \
    || fail "concurrent-run collision: cleanup killed the FOREIGN suite's daemon (the 2026-12-14 collision)"
  kill -0 "$COLLIDE_WD" 2>/dev/null \
    && fail "concurrent-run collision: cleanup spared this run's OWN daemon (a stray-daemon leak)" \
    || pass "concurrent-run collision: this run's OWN daemon did not survive cleanup"
  [ -f "$lvstate/watch.pid" ] \
    && fail "concurrent-run collision: the own daemon left its pidfile behind" \
    || pass "concurrent-run collision: the own daemon's pidfile was released with it"
  # Teardown: the foreign fixture is MINE to remove (created above, outside this run's
  # scratch root). The shared teardown TERM-s, waits bounded, KILL-s, drops the root, then
  # UNSETS both variables — its last act. The run's four traps call the SAME function on
  # every exit path. A run that dies between spawn and here no longer leaks the daemon or
  # the root (review-227).
  # LIMIT: a SIGKILLed suite runs NOTHING. Reclaiming after SIGKILL needs an init-time
  # pidfile sweep — recorded future work, not built here.
  # The self-retiring unset closes the old two-statement gap. A signal landing after the
  # call re-enters a trap that reads empty variables and no-ops. A pid the kernel
  # recycles onto an innocent process never meets the trap later (review-227 round 2).
  smoke_scratch_foreign_teardown
else
  fail "concurrent-run collision: the foreign fixture root could not be created at $FOREIGN_HOME"
fi

# (f) blocked-ticket surfacing (ticket #104): the blocked-age wake — an open dl/blocked
# ticket older than MULTIPI_WATCH_BLOCKED_MS (default 4h) is woken once per ticket per
# 24h, naming the ticket and its question; "now resumable" when every Depends-on is
# verifiably CLOSED; timeline preferred, updatedAt fallback flagged approx=1; offline
# (no gh / failing list) skips silently. Separate fake trackers keep the global one
# pristine; the blocked start is the fixture's OWN ISO (epoch derived on this box).
bgh_issue() { # bgh_issue DIR TITLE BODY — create it in a private tracker, label it dl/blocked,
#            and print its number (the fake allocates the lowest free number; post-create
#            max is it).
  local d=$1 t=$2 b=$3 n=0 f cand
  FAKE_GH_DIR="$d" gh issue create "$t" "$b" >/dev/null
  for f in "$d/issues"/*; do
    [ -e "$f" ] || continue
    cand=$((10#$(basename "$f")))
    [ "$cand" -gt "$n" ] && n=$cand
  done
  FAKE_GH_DIR="$d" gh issue edit "$n" --add-label dl/blocked >/dev/null
  printf '%s\n' "$n"
}
BLGH="$work/blgh-1"; mkdir -p "$BLGH"
LV_BISO="2026-11-14T00:00:00Z"
TB=$(date -d "$LV_BISO" +%s%3N)
n1=$(bgh_issue "$BLGH" "Awaiting a human call" "Implementer report; the loop parked.

## Questions
Keep or delete the old snapshots?")
printf '%s dl/blocked\n' "$LV_BISO" >"$BLGH/timeline/$n1"
lvfresh

# (f1) older than the 4h default (5 days here) → the exact wake line, rc 0, one log line
LV_NOW=$((TB + 5 * 86400000))
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH" GH_REPO=owner/fixture
expect "blocked rc 0: a 5-day dl/blocked ticket is woken (a healthy sidecar still rc 0)" "0" "$LV_RC"
expect "blocked: the exact wake line (ticket, human age, the question's first line)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Keep or delete the old snapshots?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked log: the wake is recorded with the exact age, no resumable/approx flags" \
  "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=0 approx=0' "$wl" 2>/dev/null)"
expect "blocked: exactly ONE line hit the TTY (the healthy core added no WAKE/WEDGE)" \
  "1" "$(wk_n)"
expect "blocked: the healthy core still logs its HEALTHY line (existing contract untouched)" \
  "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
echo "$LV_LINE" | grep -qF "watch: queued BLOCKED n=1" && pass "blocked: the one-shot announces the queue" \
  || fail "blocked announce line: $LV_LINE"

# (f2) younger than the default (3h < 4h) → silent
LV_NOW=$((TB + 3 * 3600000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH" GH_REPO=owner/fixture
expect "blocked rc 0: a 3h ticket under the 4h default is a clean no-op" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "a young blocked ticket woke anyway" \
  || pass "blocked: a young ticket is silent (the threshold is not crossed)"
[ -n "$(grep -F ' BLOCKED' "$wl" 2>/dev/null)" ] && fail "a young ticket left a BLOCKED log line: $(grep -F ' BLOCKED' "$wl")" \
  || pass "blocked: a young ticket leaves no BLOCKED log line"

# (f3) the seam is honoured; a MALFORMED value (08 — invalid octal bait) falls back to the
# DEFAULT silently (same posture as the other runtime thresholds). Private tracker: at this
# clock the main tracker's ticket 1 would be due and muddy the absence assert.
BLGH_M="$work/blgh-mal"; mkdir -p "$BLGH_M"
LBISO="2026-11-13T00:00:00Z"; TB2=$(date -d "$LBISO" +%s%3N)
mn=$(bgh_issue "$BLGH_M" "Quick park" "Parked on a review.

## Questions
Is the bound right?")
printf '%s dl/blocked\n' "$LBISO" >"$BLGH_M/timeline/$mn"
LV_NOW=$((TB2 + 61000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_M" GH_REPO=owner/fixture MULTIPI_WATCH_BLOCKED_MS=60000
expect "blocked seam: MULTIPI_WATCH_BLOCKED_MS=60000 wakes a 61 s ticket (exact age in the log)" \
  "1" "$(grep -cF ' BLOCKED n=1 age=61000 resumed=0 approx=0' "$wl" 2>/dev/null)"
BLGH_M2="$work/blgh-mal2"; mkdir -p "$BLGH_M2"
bgh_issue "$BLGH_M2" "Under default" "Still inside the default window.

## Questions
Wait or nudge?" >/dev/null
LBISO2="2026-11-13T06:00:00Z"; TB2B=$(date -d "$LBISO2" +%s%3N)
printf '%s dl/blocked\n' "$LBISO2" >"$BLGH_M2/timeline/1"
LV_NOW=$((TB2B + 3 * 3600000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_M2" GH_REPO=owner/fixture MULTIPI_WATCH_BLOCKED_MS=08
expect "blocked seam: 08 does not crash the check (invalid octal), rc 0" "0" "$LV_RC"
[ -n "$(grep -F ' BLOCKED' "$wl" 2>/dev/null)" ] && \
  fail "a leading-zero seam honoured 08 as 8 ms and woke a ticket under the 4h default" || \
  pass "blocked: a leading-zero MULTIPI_WATCH_BLOCKED_MS fell back to the default (silently, no crash)"

# (f3b) ticket #183: the question is in an OLDER comment; a newer comment has no question.
BLGH_Q="$work/blgh-q"; mkdir -p "$BLGH_Q"
nq=$(bgh_issue "$BLGH_Q" "Question earlier in the thread" "Implementer report; the loop parked.")
FAKE_GH_DIR="$BLGH_Q" gh issue comment "$nq" --body "## Questions
Which bucket holds the fixtures?" >/dev/null
FAKE_GH_DIR="$BLGH_Q" gh issue comment "$nq" --body "Orchestrator note: parked for the operator." >/dev/null
printf '%s dl/blocked\n' "$LV_BISO" >"$BLGH_Q/timeline/$nq"
LV_NOW=$((TB + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_Q" GH_REPO=owner/fixture
expect "blocked (#183): the nudge names the question of an older comment" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Which bucket holds the fixtures?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"

# (f4) dedupe: at most one wake per ticket per 24h (ledger: the watch log), then re-arm.
# The three steps SHARE the ledger (no lvfresh between them): wake → +1h skip → +25h re-wake.
LV_NOW=$((TB2 + 61000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_M" GH_REPO=owner/fixture MULTIPI_WATCH_BLOCKED_MS=60000
expect "blocked dedupe step 1: the first wake lands (exact line, age 1m)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 1m — "Is the bound right?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked dedupe step 1: exactly one wake entry in the ledger" "1" "$(grep -cF ' BLOCKED n=1 ' "$wl" 2>/dev/null)"
LV_NOW=$((TB2 + 61000 + 3600000))
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_M" GH_REPO=owner/fixture MULTIPI_WATCH_BLOCKED_MS=60000
expect "blocked dedupe step 2: still within 24h of the wake → rc 0, no second TTY line" "0" "$LV_RC"
expect "blocked dedupe step 2: the TTY still carries exactly one line" "1" "$(wk_n)"
expect "blocked dedupe step 2: the suppression is logged with its reason" "1" "$(grep -cF ' BLOCKED-SKIP n=1' "$wl" 2>/dev/null)"
expect "blocked dedupe step 2: the ledger still holds a single wake entry" "1" "$(grep -cF ' BLOCKED n=1 ' "$wl" 2>/dev/null)"
LV_NOW=$((TB2 + 61000 + 25 * 3600000))
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_M" GH_REPO=owner/fixture MULTIPI_WATCH_BLOCKED_MS=60000
expect "blocked dedupe step 3: 25h after the wake the window lapsed → woken again with the FALLBACK wording (#478)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 25h1m — "Is the bound right?". No decision since the earlier nudge — take the least-degrading reversible step: record the assumption and proceed, or park the ticket with a comment naming the wait.' \
  "$(wk_msgs | wk_seqnorm | tail -1)"
expect "blocked dedupe step 3: the ledger now carries TWO wake entries for the ticket" \
  "2" "$(grep -cF ' BLOCKED n=1 ' "$wl" 2>/dev/null)"

# (f5) resumable: every "Depends on #k" verifiably MERGED (closed + dl/merged, ticket #186)
# → the explicit now-resumable line
BLGH_R="$work/blgh-resum"; mkdir -p "$BLGH_R"
FAKE_GH_DIR="$BLGH_R" gh issue create "Parser follow-up (unblocked)" "Waiting on the parser ticket to land.
Depends on #2

## Questions
May we proceed now?" >/dev/null
FAKE_GH_DIR="$BLGH_R" gh issue create "parser ticket" "the dependency" >/dev/null
FAKE_GH_DIR="$BLGH_R" gh issue close 2 >/dev/null
FAKE_GH_DIR="$BLGH_R" gh issue edit 2 --add-label dl/merged >/dev/null
FAKE_GH_DIR="$BLGH_R" gh issue edit 1 --add-label dl/blocked >/dev/null
LRISO="2026-11-15T00:00:00Z"; TL=$(date -d "$LRISO" +%s%3N)
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_R/timeline/1"
LV_NOW=$((TL + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_R" GH_REPO=owner/fixture
expect "blocked resumable: the now-resumable wording (every Depends-on MERGED)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "May we proceed now?". Its dependencies are all merged — now resumable. Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked resumable: the log flags resumed=1" "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=1 approx=0' "$wl" 2>/dev/null)"

# (f5b) (#186 review round 1) the loop's OWN dependency shape: a merged ticket carries its
# area label TOO (area labels are set at creation; setLifecycleLabel retires only lifecycle
# labels). The resumable claim must survive a multi-label dependency — the dependency-label
# extraction joins its lines (tr '\n' ' ') exactly like the blocked ticket's own-label scan;
# without the join a two-label dlabs never matches *" dl/merged "* and the claim dies for the
# NORMAL case (review repro: case C resumed=0).
BLGH_R2="$work/blgh-resum-2lab"; mkdir -p "$BLGH_R2"
FAKE_GH_DIR="$BLGH_R2" gh issue create "Parser follow-up (two-label dep)" "Waiting on the parser ticket to land.
Depends on #2

## Questions
May we proceed now with two labels?" >/dev/null
FAKE_GH_DIR="$BLGH_R2" gh issue create "parser ticket" "the dependency" >/dev/null
FAKE_GH_DIR="$BLGH_R2" gh issue close 2 >/dev/null
FAKE_GH_DIR="$BLGH_R2" gh issue edit 2 --add-label dl/merged >/dev/null
FAKE_GH_DIR="$BLGH_R2" gh issue edit 2 --add-label dl/area/scripts >/dev/null
FAKE_GH_DIR="$BLGH_R2" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_R2/timeline/1"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_R2" GH_REPO=owner/fixture
expect "blocked resumable (two-label dep): the now-resumable wording survives the area label" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "May we proceed now with two labels?". Its dependencies are all merged — now resumable. Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked resumable (two-label dep): the log flags resumed=1" "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=1 approx=0' "$wl" 2>/dev/null)"

# (f6) mixed deps: one dep MERGED, one still OPEN → NOT claimed (the plain line, resumed=0)
BLGH_X="$work/blgh-mixed"; mkdir -p "$BLGH_X"
FAKE_GH_DIR="$BLGH_X" gh issue create "Two dependencies" "Waiting on two tickets.
Depends on: #2, #4

## Questions
Can we start either?" >/dev/null
FAKE_GH_DIR="$BLGH_X" gh issue create "dependency A" "done" >/dev/null
FAKE_GH_DIR="$BLGH_X" gh issue create "dependency B" "still open" >/dev/null
FAKE_GH_DIR="$BLGH_X" gh issue close 2 >/dev/null
FAKE_GH_DIR="$BLGH_X" gh issue edit 2 --add-label dl/merged >/dev/null
FAKE_GH_DIR="$BLGH_X" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_X/timeline/1"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_X" GH_REPO=owner/fixture
expect "blocked mixed deps: an OPEN dependency keeps the plain line (no resumable claim)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Can we start either?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked mixed deps: the log keeps resumed=0 (never claimed on partial closure)" \
  "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=0 approx=0' "$wl" 2>/dev/null)"

# (f6b) (#186) closed WITHOUT dl/merged — the hand-closed shape: it suppresses the claim
# exactly like an open dependency does (done = MERGED: closed AND the label).
BLGH_CM="$work/blgh-closed-merged"; mkdir -p "$BLGH_CM"
FAKE_GH_DIR="$BLGH_CM" gh issue create "Hand-closed dep" "Parked behind a hand-closed ticket.
Depends on #2

## Questions
Is the work really done?" >/dev/null
FAKE_GH_DIR="$BLGH_CM" gh issue create "hand-closed dependency" "closed without the label" >/dev/null
FAKE_GH_DIR="$BLGH_CM" gh issue close 2 >/dev/null
FAKE_GH_DIR="$BLGH_CM" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_CM/timeline/1"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_CM" GH_REPO=owner/fixture
expect "blocked (#186): a CLOSED-not-MERGED dependency suppresses the claim" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Is the work really done?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked (#186): the log keeps resumed=0 (closed alone is never the claim)" \
  "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=0 approx=0' "$wl" 2>/dev/null)"

# (f7) fallback: no timeline file → updatedAt is used AND flagged approx=1 (the timeline
# call itself is provable in the fake's calls.log — the preference is real, not guessed)
BLGH_F="$work/blgh-fall"; mkdir -p "$BLGH_F"
FAKE_GH_DIR="$BLGH_F" gh issue create "No timeline" "Parked; the timeline is missing.

## Questions
Which one?" >/dev/null
FAKE_GH_DIR="$BLGH_F" gh issue edit 1 --add-label dl/blocked >/dev/null
FLISO="2026-11-16T00:00:00Z"; TF=$(date -d "$FLISO" +%s%3N)
printf '%s\n' "$FLISO" >"$BLGH_F/ts/1"
LV_NOW=$((TF + 5 * 3600000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_F" GH_REPO=owner/fixture
expect "blocked fallback: the updatedAt age still wakes (5h > 4h default)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5h0m — "Which one?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked fallback: the approximation is flagged approx=1 in the log (not silent)" \
  "1" "$(grep -cF ' BLOCKED n=1 age=18000000 resumed=0 approx=1' "$wl" 2>/dev/null)"
expect "blocked fallback: the timeline WAS attempted first (calls.log proves the preference)" \
  "1" "$(grep -cF 'repos/owner/fixture/issues/1/timeline' "$BLGH_F/calls.log" 2>/dev/null)"

# (f8) neither source parseable → BLOCKED-NO-AGE: the ticket is named, never guessed
BLGH_N="$work/blgh-noage"; mkdir -p "$BLGH_N"
FAKE_GH_DIR="$BLGH_N" gh issue create "No age at all" "Parked; no parseable time anywhere.

## Questions
When?" >/dev/null
FAKE_GH_DIR="$BLGH_N" gh issue edit 1 --add-label dl/blocked >/dev/null
printf 'not-a-date\n' >"$BLGH_N/ts/1"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_N" GH_REPO=owner/fixture
expect "blocked no-age: rc 0 (an unreadable timestamp never fails the check)" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "an age-less ticket woke with a guessed age" \
  || pass "blocked no-age: nothing is injected (no guessed age)"
expect "blocked no-age: the skip is logged with the ticket named" "1" "$(grep -cF ' BLOCKED-NO-AGE n=1' "$wl" 2>/dev/null)"

# (f9) offline: no usable gh (dead stub — auth fails) and a failing issue list are
# SILENT SKIPS — rc 0, no wake, no daemon-fatal error
BLGH_O="$work/blgh-off"; mkdir -p "$BLGH_O"
FAKE_GH_DIR="$BLGH_O" gh issue create "Old and blocked" "Parked.

## Questions
Why?" >/dev/null
FAKE_GH_DIR="$BLGH_O" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LV_BISO" >"$BLGH_O/timeline/1"
mkdir -p "$work/blgh-nox"; printf '#!/bin/sh\nexit 1\n' >"$work/blgh-nox/gh"; chmod +x "$work/blgh-nox/gh"
LV_NOW=$((TB + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_O" GH_REPO=owner/fixture PATH="$work/blgh-nox:$PATH"
expect "blocked offline: an unusable gh degrades to a silent skip (rc 0)" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "a wake fired while gh was unreachable" \
  || pass "blocked offline: no wake when gh is unavailable"
[ -n "$(grep -F ' BLOCKED' "$wl" 2>/dev/null)" ] && fail "an offline check left BLOCKED log lines" \
  || pass "blocked offline: the skip leaves no BLOCKED log line (silent by design)"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_O" GH_REPO=owner/fixture FAKE_GH_FAIL_ISSUE_LIST=1
expect "blocked offline: a failing issue list is a silent skip too (rc 0)" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "a wake fired despite the failing list" \
  || pass "blocked offline: no wake when the tracker list fails"

# (f10) a tracker with NO dl/blocked ticket: the check is a no-op (the list call only)
BLGH_E="$work/blgh-empty"; mkdir -p "$BLGH_E"
FAKE_GH_DIR="$BLGH_E" gh issue create "Plain open ticket" "nothing blocked here" >/dev/null
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_E" GH_REPO=owner/fixture
expect "blocked empty: a tracker without dl/blocked tickets is a quiet no-op (rc 0)" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "a wake fired with no blocked ticket" \
  || pass "blocked empty: no wake, no log line, the healthy no-op stands"

# (f11) probe throttle (ticket #104 gate revision): the tracker probe (gh auth + issue
# list, plus the per-ticket calls) runs at most once per BLOCKED_PROBE_THROTTLE_MS
# (15 min), ledgered by `BL-PROBE` lines in the watch log — INDEPENDENT of the 24h
# per-ticket wake dedupe. A 60 s daemon tick must not spend API calls every tick.
BLGH_T="$work/blgh-thr"; mkdir -p "$BLGH_T"
bgh_issue "$BLGH_T" "Awaiting a human call (throttle)" "Parked on a decision.

## Questions
Throttle me gently?" >/dev/null
THR_ISO="2026-11-17T00:00:00Z"; THR_T=$(date -d "$THR_ISO" +%s%3N)
printf '%s dl/blocked\n' "$THR_ISO" >"$BLGH_T/timeline/1"
LV_NOW=$((THR_T + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_T" GH_REPO=owner/fixture
expect "blocked throttle: the first probe wakes the overdue ticket" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Throttle me gently?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked throttle: the probe stamps exactly one BL-PROBE ledger line" "1" "$(grep -cF ' BL-PROBE' "$wl" 2>/dev/null)"
thr_calls_before=$(wc -l <"$BLGH_T/calls.log" 2>/dev/null || echo 0)
LV_NOW=$((LV_NOW + 60000))   # 1 min later: inside the throttle window AND the 24h dedupe
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_T" GH_REPO=owner/fixture
expect "blocked throttle rc 0: a throttled tick is still a clean no-op" "0" "$LV_RC"
expect "blocked throttle: a tick inside the 15-min window makes ZERO tracker calls" \
  "$thr_calls_before" "$(wc -l <"$BLGH_T/calls.log" 2>/dev/null || echo 0)"
expect "blocked throttle: the throttle short-circuits BEFORE the per-ticket dedupe (no BLOCKED-SKIP)" \
  "0" "$(grep -cF ' BLOCKED-SKIP' "$wl" 2>/dev/null)"
expect "blocked throttle: no second wake (the inbox still holds one intent)" "1" "$(wk_n)"
expect "blocked throttle: the ledger still carries exactly one BL-PROBE stamp" "1" "$(grep -cF ' BL-PROBE' "$wl" 2>/dev/null)"
LV_NOW=$((THR_T + 5 * 86400000 + 90060000))   # 25h+1m after the wake: 24h dedupe lapsed, throttle long past
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_T" GH_REPO=owner/fixture
expect "blocked throttle: 25h+1m later (dedupe lapsed) the second probe wakes again with the FALLBACK wording (#478)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 6d — "Throttle me gently?". No decision since the earlier nudge — take the least-degrading reversible step: record the assumption and proceed, or park the ticket with a comment naming the wait.' \
  "$(wk_msgs | wk_seqnorm | tail -1)"
expect "blocked throttle: the inbox holds the fresh re-wake (the 25h-old first intent aged out and was TTL-swept)" "1" "$(wk_n)"
expect "blocked throttle: the second probe stamped a second BL-PROBE line (and a second ledger entry)" \
  "2" "$(grep -cF ' BL-PROBE' "$wl" 2>/dev/null)"
expect "blocked throttle: the ledger carries two wake entries at the exact ages (5d at the first wake, 6d at the re-wake)" \
  "2" "$(grep -cE ' BLOCKED n=1 age=(432000000|522060000) resumed=0 approx=0' "$wl" 2>/dev/null)"

# (f12) the throttle bounds PROBING; it never eats a due wake: with no live session
# target at probe time the wake is log-only (the 24h window does NOT start), a
# target-ready check inside the throttle window stays silent and makes ZERO tracker
# calls, and the due wake lands the moment the throttle window lapses — deferred at
# most one period, far inside the 24h dedupe window (the wake, not the throttle, owns
# the cadence).
BLGH_C="$work/blgh-nothy"; mkdir -p "$BLGH_C"
bgh_issue "$BLGH_C" "Awaiting a human call (no TTY first)" "Parked on a decision.

## Questions
Any TTY nearby?" >/dev/null
NOHY_ISO="2026-11-17T06:00:00Z"; NOHY_T=$(date -d "$NOHY_ISO" +%s%3N)
printf '%s dl/blocked\n' "$NOHY_ISO" >"$BLGH_C/timeline/1"
LV_NOW=$((NOHY_T + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0 "$DPID"          # a dead pid: no live session to target
lvwatch FAKE_GH_DIR="$BLGH_C" GH_REPO=owner/fixture
expect "blocked no-target probe rc 0: a due ticket with no live session target stays rc 0" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "a no-target probe queued an intent" \
  || pass "blocked no-target probe: nothing is queued (the wake cannot land)"
expect "blocked no-target probe: the log-only BLOCKED-NO-TARGET line is written (window does NOT start)" \
  "1" "$(grep -cF ' BLOCKED-NO-TARGET n=1' "$wl" 2>/dev/null)"
expect "blocked no-target probe: the completed sweep still stamps BL-PROBE (the cost is paid once)" \
  "1" "$(grep -cF ' BL-PROBE' "$wl" 2>/dev/null)"
nhc_before=$(wc -l <"$BLGH_C/calls.log" 2>/dev/null || echo 0)
LV_NOW=$((LV_NOW + 60000))
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_C" GH_REPO=owner/fixture
expect "blocked wake-deferral: the target is back but the throttle window is not lapsed — still silent" \
  "0" "$( [ "$(wk_n)" -gt 0 ] && echo 1 || echo 0)"
expect "blocked wake-deferral: the throttled check made ZERO tracker calls" \
  "$nhc_before" "$(wc -l <"$BLGH_C/calls.log" 2>/dev/null || echo 0)"
LV_NOW=$((LV_NOW + 900000))   # 16 min after the stamp: the throttle window has lapsed
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_C" GH_REPO=owner/fixture
expect "blocked wake-deferral: the moment probing is permitted again, the due wake lands" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Any TTY nearby?". Resume or drop it.' \
  "$(wk_msgs | wk_seqnorm | tail -1)"
expect "blocked wake-deferral: the late wake starts the 24h window (one BLOCKED entry)" \
  "1" "$(grep -cF ' BLOCKED n=1 ' "$wl" 2>/dev/null)"

# (f13) throttle boundary, keyed off the ledger (the timestamps are seeded directly —
# the arithmetic is what is under test): a stamp EXACTLY 15 min old permits the probe;
# one 1 ms newer still throttles.
BLGH_B="$work/blgh-bound"; mkdir -p "$BLGH_B"
FAKE_GH_DIR="$BLGH_B" gh issue create "Boundary parking" "Plain open ticket.

## Questions
Boundary?" >/dev/null
LV_NOW=$((THR_T + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
printf '%s BL-PROBE\n' "$((LV_NOW - 900000))" >"$wl"
bb_before=$(wc -l <"$BLGH_B/calls.log" 2>/dev/null || echo 0)
lvwatch FAKE_GH_DIR="$BLGH_B" GH_REPO=owner/fixture
expect "blocked throttle boundary: a stamp exactly 900000 ms old permits the probe (auth + list)" \
  "$((bb_before + 2))" "$(wc -l <"$BLGH_B/calls.log" 2>/dev/null || echo 0)"
lvfresh
mkstate idle 1000 0 0
printf '%s BL-PROBE\n' "$((LV_NOW - 899999))" >"$wl"
bb_before=$(wc -l <"$BLGH_B/calls.log" 2>/dev/null || echo 0)
lvwatch FAKE_GH_DIR="$BLGH_B" GH_REPO=owner/fixture
expect "blocked throttle boundary: a stamp 899999 ms old still throttles (zero tracker calls)" \
  "$bb_before" "$(wc -l <"$BLGH_B/calls.log" 2>/dev/null || echo 0)"

# (f14) timeline pagination: a chatty ticket's newest dl/blocked event may sit past
# the first 100 events — the probe must paginate; `--paginate --slurp` keeps the
# concatenated pages one array, so the newest-event-wins max() semantics survive.
BLGH_P="$work/blgh-page"; mkdir -p "$BLGH_P"
FAKE_GH_DIR="$BLGH_P" gh issue create "Chatty ticket" "Parked several times.

## Questions
Which park?" >/dev/null
FAKE_GH_DIR="$BLGH_P" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n%s dl/blocked\n' "2026-11-14T00:00:00Z" "2026-11-15T00:00:00Z" >"$BLGH_P/timeline/1"
LV_NOW=$((TL + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_P" GH_REPO=owner/fixture
expect "blocked pagination: the age comes from the NEWEST of several dl/blocked events (5d, not 6d)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Which park?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked pagination: the timeline call paginates and slurps into one array" \
  "1" "$(grep -cF -e 'api --paginate --slurp repos/owner/fixture/issues/1/timeline' "$BLGH_P/calls.log" 2>/dev/null)"

# (f15) dep-cluster scoping: only the FIRST reference cluster after each "Depends on"
# marker is collected — a parenthetical mention ("#3 for the related note") is
# context, not a dependency. Claiming resumable while a referenced ticket is OPEN
# would be the dangerous false claim, so the scoping must exclude it.
BLGH_D="$work/blgh-clust"; mkdir -p "$BLGH_D"
FAKE_GH_DIR="$BLGH_D" gh issue create "Cluster scoping" "Waiting on the parser.
Depends on #2 (see #3 for the related note)

## Questions
Go?" >/dev/null
FAKE_GH_DIR="$BLGH_D" gh issue create "the closed dep" "done" >/dev/null
FAKE_GH_DIR="$BLGH_D" gh issue create "related, still open" "open" >/dev/null
FAKE_GH_DIR="$BLGH_D" gh issue close 2 >/dev/null
FAKE_GH_DIR="$BLGH_D" gh issue edit 2 --add-label dl/merged >/dev/null
FAKE_GH_DIR="$BLGH_D" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_D/timeline/1"
LV_NOW=$((TL + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_D" GH_REPO=owner/fixture
expect "blocked dep-cluster: a parenthetical #ref on the marker line is NOT a dependency (claim stands)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Go?". Its dependencies are all merged — now resumable. Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked dep-cluster: the log flags resumed=1" "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=1 approx=0' "$wl" 2>/dev/null)"

# (f16) dep-cap refusal: MORE THAN 10 distinct dependencies cannot all be verified —
# claiming "now resumable" from a truncated list would be the dangerous false claim,
# so the scan refuses (plain line, resumed=0). EXACTLY 10 are fully verifiable:
# the claim stays allowed.
BLGH_K11="$work/blgh-cap11"; mkdir -p "$BLGH_K11"
FAKE_GH_DIR="$BLGH_K11" gh issue create "Eleven dependencies" "Parking with an unusually long dependency list.
Depends on #2, #3, #4, #5, #6, #7, #8, #9, #10, #11, #12

## Questions
All closed?" >/dev/null
for k in 2 3 4 5 6 7 8 9 10 11 12; do FAKE_GH_DIR="$BLGH_K11" gh issue create "dep $k" "done" >/dev/null; done
for k in 2 3 4 5 6 7 8 9 10 11 12; do FAKE_GH_DIR="$BLGH_K11" gh issue close "$k" >/dev/null; done
FAKE_GH_DIR="$BLGH_K11" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_K11/timeline/1"
LV_NOW=$((TL + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_K11" GH_REPO=owner/fixture
expect "blocked dep cap: 11 closed deps (cap exceeded) REFUSES the resumable claim" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "All closed?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked dep cap: the log keeps resumed=0 (unverifiable above the cap, never claimed)" \
  "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=0 approx=0' "$wl" 2>/dev/null)"
BLGH_K10="$work/blgh-cap10"; mkdir -p "$BLGH_K10"
FAKE_GH_DIR="$BLGH_K10" gh issue create "Ten dependencies" "Parking with a long dependency list.
Depends on #2, #3, #4, #5, #6, #7, #8, #9, #10, #11

## Questions
All closed, exactly ten?" >/dev/null
for k in 2 3 4 5 6 7 8 9 10 11; do FAKE_GH_DIR="$BLGH_K10" gh issue create "dep $k" "done" >/dev/null; done
for k in 2 3 4 5 6 7 8 9 10 11; do FAKE_GH_DIR="$BLGH_K10" gh issue close "$k" >/dev/null; done
for k in 2 3 4 5 6 7 8 9 10 11; do FAKE_GH_DIR="$BLGH_K10" gh issue edit "$k" --add-label dl/merged >/dev/null; done
FAKE_GH_DIR="$BLGH_K10" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_K10/timeline/1"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_K10" GH_REPO=owner/fixture
expect "blocked dep cap: exactly 10 merged deps (fully verifiable) keep the claim" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "All closed, exactly ten?". Its dependencies are all merged — now resumable. Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked dep cap: the log flags resumed=1 at the exact cap" "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=1 approx=0' "$wl" 2>/dev/null)"

# (f17) (#478) the question with NUMBERED OPTIONS: a lead-in line ending in ":" above a
# numbered option list (or a bare numbered option). The old extractor reported
# "(no question found in issue)" for this well-formed shape.
BLGH_OPT="$work/blgh-options"; mkdir -p "$BLGH_OPT"
FAKE_GH_DIR="$BLGH_OPT" gh issue create "Options question" "Parked on a design call. The body holds no question." >/dev/null
FAKE_GH_DIR="$BLGH_OPT" gh issue comment 1 --body "Decision needed:

1. Keep the current design
2. Rework the layout" >/dev/null
FAKE_GH_DIR="$BLGH_OPT" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LV_BISO" >"$BLGH_OPT/timeline/1"
LV_NOW=$((TB + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_OPT" GH_REPO=owner/fixture
expect "blocked options (#478): a colon lead-in above numbered options IS the question" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Decision needed:". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"

# (f17b) the bare numbered option, no lead-in: the first option line is the question.
BLGH_OPT2="$work/blgh-options-2"; mkdir -p "$BLGH_OPT2"
FAKE_GH_DIR="$BLGH_OPT2" gh issue create "Bare options" "Parked; the comment holds only the options." >/dev/null
FAKE_GH_DIR="$BLGH_OPT2" gh issue comment 1 --body "1. Merge now
2. Wait for the release" >/dev/null
FAKE_GH_DIR="$BLGH_OPT2" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LV_BISO" >"$BLGH_OPT2/timeline/1"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_OPT2" GH_REPO=owner/fixture
expect "blocked options (#478): a bare numbered option line is the question" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "1. Merge now". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"

# (f18) (#478) the blocked timer RESETS on ticket activity: the dl/blocked label event is
# old, but the newest comment is recent — the age is measured from the comment, the ticket
# sits under the bound, and nothing wakes (the timer no longer counts worked-on time).
BLGH_ACT="$work/blgh-activity"; mkdir -p "$BLGH_ACT"
FAKE_GH_DIR="$BLGH_ACT" gh issue create "Acted on recently" "Parked a while ago." >/dev/null
FAKE_GH_DIR="$BLGH_ACT" gh issue comment 1 --body "Operator pinged; work continues." >/dev/null
FAKE_GH_DIR="$BLGH_ACT" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LV_BISO" >"$BLGH_ACT/timeline/1"
LV_NOW=$((TB + 5 * 86400000))
# The comment is 1 h old AT THE PINNED CLOCK (the fake stamps createdAt from the file mtime).
touch -d "@$((LV_NOW / 1000 - 3600))" "$BLGH_ACT"/comments/1/*
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_ACT" GH_REPO=owner/fixture
expect "blocked activity (#478): a recent comment resets the timer — 1h of waiting is not 5d" "0" "$LV_RC"
[ -n "$(grep -F ' BLOCKED' "$wl" 2>/dev/null)" ] && fail "an actively-worked ticket woke anyway" \
  || pass "blocked activity: a fresh comment leaves no BLOCKED log line"

# (f19) (#478) the fallback wording: a nudge already delivered for the ticket and the 24h
# window lapsed (no human response) — the nudge advises the least-degrading reversible
# step instead of repeating "Resume or drop it." The FIRST nudge is delivered for real
# (lvfresh cleared the ledger, so f17's earlier delivery is gone): the leg then guards the
# ledger grep pattern " BLOCKED n=<num> " against a future log-format change.
LV_NOW=$((TB + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_OPT" GH_REPO=owner/fixture
expect "blocked fallback (#478): the first delivered nudge lands in the ledger" \
  "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=0 approx=0' "$wl" 2>/dev/null)"
# Clear the inbox but KEEP the ledger: the next tick is the repeat.
rm -rf "$lvstate/wake-inbox"
LV_NOW=$((TB + 5 * 86400000 + 25 * 3600000))
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_OPT" GH_REPO=owner/fixture
expect "blocked fallback (#478): the repeat nudge advises the least-degrading reversible step" \
  "1" "$(wk_msgs | grep -cF 'least-degrading reversible step')"
expect "blocked fallback (#478): the repeat nudge no longer says Resume or drop it" \
  "0" "$(wk_msgs | tail -1 | grep -cF 'Resume or drop it')"

rm -rf "$BLGH" "$BLGH_M" "$BLGH_M2" "$BLGH_R" "$BLGH_R2" "$BLGH_X" "$BLGH_CM" "$BLGH_F" "$BLGH_N" "$BLGH_O" "$BLGH_E" "$work/blgh-nox" "$BLGH_T" "$BLGH_C" "$BLGH_B" "$BLGH_P" "$BLGH_D" "$BLGH_K11" "$BLGH_K10" "$BLGH_OPT" "$BLGH_OPT2" "$BLGH_ACT"

# Doc agreement (round-3 fold 4): the spec's --daemon sentence and the script header must
# tell the same story — the script does NOT self-daemonize; the extension's detached spawn
# IS the detach, manual launches need the operator's setsid.
LV_SPEC="$plugin/docs/superpowers/specs/2026-11-15-orchestrator-liveness.md"
grep -qF "does NOT self-daemonize" "$LV_SPEC" && \
  grep -qF "does NOT self-daemonize" "$plugin/scripts/multipi-watch.sh" && \
  pass "spec §4 and the watch header agree: the script does NOT self-daemonize" || \
  fail "spec §4 / the watch header disagree on self-daemonization"
rm -rf "$lvhome" "$work/lv-meminfo"
kill "$LVPID" 2>/dev/null || true

smoke_part_done
