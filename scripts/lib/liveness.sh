# shellcheck shell=bash
# Shared half of the liveness surface (spec 2026-11-15): the sidecar the extension maintains
# at <state>/orchestrator-state.json, the WAKE-INBOX delivery channel (ticket #163: wake
# intents written to <state>/wake-inbox, consumed by a live session's extension) and the
# status/escalation render helpers shared by multipi-interrupt.sh, multipi-watch.sh and
# multipi-board.sh. The TypeScript twins are extension/src/liveness.ts and
# extension/src/wakeinbox.ts; both sides render the same shapes and rc tables, and both are
# pinned by tests (unit for the TS, smoke for the bash) so neither can drift silently.
#
# Requires: common.sh sourced (DL_STATE set). Nothing here touches the network.
#
# The LV_* facts set below are read by the consuming scripts (the consumer crosses a
# file, so shellcheck cannot see the use — SC2034 is suppressed file-wide on purpose, the
# same pattern as the git shim).
# shellcheck disable=SC2034

# LV_DAEMON_STAMP: the daemonStamp recorded in every intent this process writes — the
# CALLER sets it once (lv_code_stamp of its own script) before writing intents; unset
# reads as "unknown" (an intent without a stamp is still deliverable).
LV_DAEMON_STAMP=${LV_DAEMON_STAMP:-unknown}

# lv_now: the issuing clock (epoch ms). The STRICT seam MULTIPI_WATCH_NOW_MS (tests drive
# wake choice and intent timestamps without sleeping) refuses malformed values with 4
# (NEVER exit — callers run it in $(...) and handle the rc): a leading zero is malformed
# here: $((now - hb)) would crash ("value too great for base", 09) or read as epoch 8 ms
# (08 — every heartbeat looks fresh). A wrong clock silently skews every comparison.
lv_now() {
  if [ -n "${MULTIPI_WATCH_NOW_MS:-}" ]; then
    case "${MULTIPI_WATCH_NOW_MS}" in
      *[!0-9]* | 0[0-9]*) echo "multipi-watch: MULTIPI_WATCH_NOW_MS must be a canonical decimal integer ms" >&2; return 4 ;;
    esac
    printf '%s' "${MULTIPI_WATCH_NOW_MS}"
  else
    date +%s%3N
  fi
}

# int_or VALUE DEFAULT — prints a non-negative integer; a runtime-threshold seam's
# canonical-decimal read (the #76/#67 class): a non-canonical decimal is GARBAGE → the
# documented default, never bash's octal coincidence. Watchdog/board threshold posture;
# the CLOCK seam (lv_now) is strict instead — a wrong clock silently skews every comparison.
int_or() {
  case "$1" in '' | *[!0-9]* | 0[0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac
}

# lv_code_stamp SCRIPT: the version stamp — the first 16 hex of the sha256 of the
# concatenated "<sha256>:<path>" lines of SCRIPT and every lib/*.sh beside it (the
# lexicographic glob: a future sourced lib cannot stay invisible to the stamp; the
# ordering is deterministic). The daemon pidfile (ticket #149) and every intent's
# daemonStamp (#163) derive from it.
lv_code_stamp() {
  local sdir hh s acc=""
  sdir=$(cd "$(dirname "$1")" && pwd) || return 1
  for s in "$1" "$sdir"/lib/*.sh; do
    [ -r "$s" ] || continue
    hh=$(sha256sum "$s" | cut -c1-64)
    acc="${acc}${hh}:${s}"
    acc="${acc}$'\n'"
  done
  printf '%s' "$acc" | sha256sum | cut -c1-16
}

# lv_sidecar: the sidecar path of this project's state dir.
lv_sidecar() {
  printf '%s/orchestrator-state.json\n' "$DL_STATE"
}

# lv_field FILE FIELD: one dotted field of the sidecar ("" when missing/null).
lv_field() {
  json_get "$2" <"$1" 2>/dev/null || true
}

# lv_num FILE FIELD [DEFAULT]: a non-negative integer field, or DEFAULT.
lv_num() {
  local v
  v=$(lv_field "$1" "$2")
  case "$v" in
    '' | *[!0-9]*) printf '%s\n' "${3:-0}" ;;
    *) printf '%s\n' "$v" ;;
  esac
}

# lv_valid FILE: the document parses and carries the fields a reader needs.
lv_valid() {
  local f=$1
  [ -f "$f" ] || return 1
  [ "$(lv_field "$f" schema)" = "1" ] || return 1
  case "$(lv_field "$f" state)" in active | idle | ended) : ;; *) return 1 ;; esac
  case "$(lv_field "$f" pid)" in '' | *[!0-9]*) return 1 ;; esac
  case "$(lv_field "$f" lastTickAt)" in '' | *[!0-9]*) return 1 ;; esac
  return 0
}

# lv_pid_alive PID: the process exists (a /proc check, with kill -0 as the portable fallback).
# pid <= 0 is NEVER a plausible live process and is refused here without probing —
# `kill -0 0` tests the CALLER'S own process group (always "alive") and `kill -0 -1`
# broadcasts to every accessible process. This mirrors the extension's isAlive
# (extension/src/state.ts) — the single source of truth for both sides — and is what
# keeps a pid:0 dispatch record (spawn hiccup, hand-edited state) from classifying as a
# live child in every reader: watch_children/the stall triad, the board's in-flight,
# status, the daemon pidfile (ticket #166 — the #68 pid-0 class in the child path).
lv_pid_alive() {
  case "$1" in '' | *[!0-9]* | 0*) return 1 ;; esac
  [ -d "/proc/$1" ] && return 0
  kill -0 "$1" 2>/dev/null
}

# lv_human_dur MS: s / m / h Xm / d scales — the same renderings as humanDur in liveness.ts.
lv_human_dur() {
  local ms=$1 s m h d
  s=$((ms / 1000)) m=$((s / 60)) h=$((m / 60)) d=$((h / 24))
  if [ "$s" -lt 60 ]; then printf '%ss' "$s"
  elif [ "$m" -lt 60 ]; then printf '%sm' "$m"
  elif [ "$h" -lt 48 ]; then printf '%sh%sm' "$h" "$((m % 60))"
  else printf '%sd' "$d"; fi
}

# lv_human_mem KIB: GiB with one decimal, else integral MiB (humanMem in liveness.ts).
lv_human_mem() {
  local kib=$1
  if [ "$kib" -ge 1048576 ]; then
    awk -v k="$kib" 'BEGIN{printf "%.1fG", k/1048576}'
  else
    awk -v k="$kib" 'BEGIN{printf "%dM", int(k/1024+0.5)}'
  fi
}

# lv_meminfo FILE: "RAM_KIB SWAPFREE_KIB" from a /proc/meminfo-shaped file ("" when unreadable).
lv_meminfo() {
  awk '/^MemAvailable:/{m=$2} /^SwapFree:/{s=$2} END{if(m!="" && s!="") print m+0, s+0}' "$1" 2>/dev/null
}

# lv_mem_suffix [MEMINFO_PATH]: " ram=<..> swapfree=<..>" or "" (an unreadable meminfo
# degrades to no figures — the line never fails because /proc was odd that day).
lv_mem_suffix() {
  local src=${1:-/proc/meminfo} kv ram swap
  [ -f "$src" ] || return 0
  kv=$(lv_meminfo "$src")
  [ -n "$kv" ] || return 0
  ram=${kv%% *}
  swap=${kv#* }
  printf ' ram=%s swapfree=%s' "$(lv_human_mem "$ram")" "$(lv_human_mem "$swap")"
}

# lv_tty PID: the process's controlling tty from fd 0. Sets LV_TTY ("" when fd 0 is not
# /dev/tty or /dev/pts/*) and LV_TTY_RAW (for diagnostics). STATUS-surface display only —
# the wake channel (#163) no longer targets terminals at all.
lv_tty() {
  local raw
  raw=$(readlink "/proc/$1/fd/0" 2>/dev/null || true)
  LV_TTY_RAW=${raw:-n/a}
  case "$raw" in
    /dev/tty | /dev/pts/*) LV_TTY=$raw ;;
    *) LV_TTY="" ;;
  esac
}

# lv_sessions_registry: the sessions registry (ticket #153) — the state file the extension's
# liveness seat maintains (session_start adds an entry, session_shutdown removes it):
# {"schema":1,"sessions":{"<id>":{"pid":N,"startedAt":N}}}. The watchdog targets wakes at
# the CURRENT session through it, not at the daemon's launcher.
lv_sessions_registry() {
  printf '%s/orchestrator-sessions.json\n' "$DL_STATE"
}

# lv_session_candidates: one "<startedAt>\t<pid>" line per registry session, sorted NEWEST-
# first (startedAt desc; pid desc breaks ties deterministically). Soft read (jq first,
# python3 second — the common.sh rule): a missing/corrupt/wrong-schema registry reads as
# NOTHING and the caller falls back to the sidecar pid (the pre-#153 behaviour).
lv_session_candidates() {
  local reg lines=""
  reg=$(lv_sessions_registry)
  [ -f "$reg" ] || return 0
  if dl_have_jq; then
    lines=$(jq -r '
      if type=="object" and (.schema? // 0) == 1 and ((.sessions? | type) == "object") then
        .sessions | to_entries[]
        | select((.value | type) == "object")
        | [(if ((.value.startedAt? | type) == "number") and .value.startedAt? >= 0 then .value.startedAt else 0 end),
           (if ((.value.pid? | type) == "number") and .value.pid? >= 0 then .value.pid else 0 end)]
        | @tsv
      end' "$reg" 2>/dev/null || true)
  else
    lines=$(python3 -I - "$reg" 2>/dev/null <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as f:
        d = json.load(f)
except Exception:
    sys.exit(0)
if not isinstance(d, dict) or d.get("schema") != 1 or not isinstance(d.get("sessions"), dict):
    sys.exit(0)
def num(v, lo=0):
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v < lo:
        return 0
    return int(v)
for v in d["sessions"].values():
    if not isinstance(v, dict):
        continue
    print(f"{num(v.get('startedAt'))}\t{num(v.get('pid'))}")
PY
    )
  fi
  printf '%s\n' "$lines" | sort -t$'\t' -k1,1nr -k2,2nr
  return 0
}

# lv_last_target_pid LOG: the pid of the last TARGET/RETARGET ledger line (0 when none) —
# the #153 audit ledger of WHICH session received the wake (same watch-log-ledger pattern
# as lv_last_wake_ts). Only a resolved, TTY-bearing target is recorded by the caller.
lv_last_target_pid() {
  awk '$2 == "TARGET" || $2 == "RETARGET" { split($3, kv, "="); if (kv[1] == "pid") t = kv[2] } END { print t + 0 }' "$1" 2>/dev/null || echo 0
}

# lv_pick_session_pid SIDECAR_PID: prints the wake target pid ("" when unknowable) — the
# #153 retargeting: the NEWEST live registry session, else the sidecar pid WHEN IT IS
# STILL ALIVE. A target is a live orchestrator PROCESS, not a terminal: delivery runs
# through the project's wake inbox (#163), so liveness — not a usable TTY — is the only
# qualification. "" means "no live session to target" (the rc 6 row).
lv_pick_session_pid() {
  local sid=$1 s p
  while IFS=$'\t' read -r s p; do
    case "$p" in '' | *[!0-9]*) continue ;; esac
    lv_pid_alive "$p" && { printf '%s' "$p"; return 0; }
  done <<<"$(lv_session_candidates)"
  case "$sid" in '' | *[!0-9]*) : ;; *) lv_pid_alive "$sid" && printf '%s' "$sid" ;; esac
  return 0
}

# lv_no_target_fallback PID: the printed kill-and-resume instructions — the honest limit
# when no live session exists to consume the wake (a dead or vanished orchestrator has no
# inbox reader; the daemon's WAKE-DEAD escalation names the same condition on a timer).
lv_no_target_fallback() {
  echo "no live session to target (pid $1 is not running, or is wedged without a liveness reader)"
  echo "A wake needs a live orchestrator session to consume it — none is reachable."
  echo "Fallback (kill and resume):"
  echo "  kill $1 2>/dev/null || true"
  echo "  start a fresh pi session in ${DL_ROOT:-.} and say: keep going"
  echo "  (the devloop skill step 0 recovers state from git + the dl/ labels)"
}

# lv_interrupt_log DRY(0|1) PID MSG: one auditable line in <state>/interrupts.log.
# ONE LINE PER EVENT is this log's contract (operators and the loop grep it line-wise):
# the message is flattened to a single line (CR/LF/TAB -> space) and capped at 4096 chars.
lv_interrupt_log() {
  mkdir -p "$DL_STATE" 2>/dev/null || return 0
  local oneline
  oneline=$(printf '%s' "$3" | tr '\r\n\t' '   ' | cut -c1-4096)
  printf '%s pid=%s dry=%s msg=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" "$1" "$oneline" >>"$DL_STATE/interrupts.log" 2>/dev/null || true
}

# lv_last_wake_ts LOG: the timestamp (ms) of the last WAKE/WEDGE entry (0 when none).
lv_last_wake_ts() {
  awk '$2 == "WAKE" || $2 == "WEDGE" {t = $1} END {print t + 0}' "$1" 2>/dev/null || echo 0
}

# lv_last_report_ts LOG KEY T: the timestamp (ms) of the last DELIVERED `REPORT n=KEY
# t=T` entry (0 when none) — the per-report ledger of the report-landing wake
# (ticket #133), the same watch-log-ledger pattern as lv_last_wake_ts / lv_last_blocked_ts.
# Only a delivered wake counts: REPORT-SKIP / REPORT-NO-TARGET lines do not start the window
# (an undelivered report is retried once a live session returns).
lv_last_report_ts() {
  awk -v k="$2" -v t="$3" '$2 == "REPORT" && $3 == "n=" k && $4 == "t=" t { last = $1 } END { print last + 0 }' "$1" 2>/dev/null || echo 0
}

# lv_last_blocked_ts LOG N: the timestamp (ms) of the last `BLOCKED n=N` entry (0 when
# none) — the per-ticket 24h ledger of the blocked-nudge (ticket #104), the same watch-
# log-ledger pattern as lv_last_wake_ts. BLOCKED-SKIP/NO-TARGET/NO-AGE entries do not count
# (only a DELIVERED wake starts the window).
lv_last_blocked_ts() {
  awk -v n="$2" '$2 == "BLOCKED" { split($3, kv, "="); if (kv[2] == n) t = $1 } END { print t + 0 }' "$1" 2>/dev/null || echo 0
}

# lv_last_probe_ts LOG: the timestamp (ms) of the last BL-PROBE stamp (0 when none) —
# the tracker-probe throttle ledger of the blocked-nudge (ticket #104 gate revision):
# the probe (gh auth + issue list + per-ticket calls) runs at most once per
# BLOCKED_PROBE_THROTTLE_MS. Same watch-log-ledger pattern as lv_last_wake_ts.
lv_last_probe_ts() {
  awk '$2 == "BL-PROBE" {t = $1} END {print t + 0}' "$1" 2>/dev/null || echo 0
}

# lv_last_wakedead_ts LOG PID: the timestamp (ms) of the last WAKE-DEAD escalation for
# PID (0 when none) — the per-session dedupe ledger of the #163 escalation (one line per
# session per 3600 s wall window; the ledger is the watch log, the established pattern).
lv_last_wakedead_ts() {
  awk -v p="$2" '$2 == "WAKE-DEAD" { split($3, kv, "="); if (kv[1] == "session" && kv[2] == p) t = $1 } END { print t + 0 }' "$1" 2>/dev/null || echo 0
}

# --- the wake inbox (ticket #163): the delivery channel's writer side ------------------

# lv_write_intent KIND MESSAGE: writes one wake intent to <state>/wake-inbox/<seq>-<kind>
# .json and prints the seq; rc 1 on failure. THE CHANNEL (twin: extension/src/
# wakeinbox.ts): a live orchestrator session's extension consumes the intents with
# pi.sendUserMessage — consumed = delivered, structurally (a pts paste was output-
# direction: every pasted wake was a false-positive delivery). seq = "<epoch-ms>.<pid>.<n>"
# (n disambiguates same-ms writes of one writer); the document is {seq, kind, message,
# createAt, daemonStamp} written ATOMICALLY (tmp + rename — a reader only ever sees a
# complete file) and ledgers `INBOX kind=<k> seq=<s>` in <state>/watch.log. createAt is
# the issuing clock (lv_now), so the driven-clock tests pin intent age too.
# Seq provenance (ticket #243): a caller's template may embed the literal __SEQ__ where
# the message should carry its own seq; the substitution happens HERE, before the write,
# so the message's seq, the filename's seq and the INBOX ledger's seq are the SAME value
# by construction — a wake whose embedded seq is absent or matches no consumed intent is
# unprovenanced and rejectable. A message without the token (the interrupt surface's
# operator text) passes through untouched.
lv_write_intent() {
  local kind=$1 msg=$2 dir="$DL_STATE/wake-inbox" now seq n tmp
  mkdir -p "$dir" 2>/dev/null || return 1
  now=$(lv_now 2>/dev/null) || now=$(date +%s%3N)
  n=0
  while [ -e "$dir/${now}.$$.$n-$kind.json" ]; do n=$((n + 1)); done
  seq="${now}.$$.$n"
  msg=${msg//__SEQ__/"$seq"}
  tmp="$dir/.tmp.$$.${now}"
  if dl_have_jq; then
    jq -n --arg seq "$seq" --arg kind "$kind" --arg msg "$msg" --argjson ts "$now" --arg stamp "$LV_DAEMON_STAMP" \
      '{seq: $seq, kind: $kind, message: $msg, createAt: $ts, daemonStamp: $stamp}' >"$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  else
    python3 -I - "$tmp" "$seq" "$kind" "$msg" "$now" "$LV_DAEMON_STAMP" <<'PY' 2>/dev/null || { rm -f "$tmp"; return 1; }
import json, sys
tmp, seq, kind, msg, ts, stamp = sys.argv[1:7]
with open(tmp, "w") as f:
    json.dump({"seq": seq, "kind": kind, "message": msg, "createAt": int(ts), "daemonStamp": stamp}, f)
PY
  fi
  mv -f "$tmp" "$dir/${seq}-$kind.json" 2>/dev/null || { rm -f "$tmp"; return 1; }
  printf '%s INBOX kind=%s seq=%s\n' "$(lv_now 2>/dev/null || date +%s%3N)" "$kind" "$seq" >>"$DL_STATE/watch.log" 2>/dev/null || true
  printf '%s' "$seq"
}

# lv_inbox_scan: one line per PENDING intent, "<path>\t<seq>\t<kind>\t<createAt>", oldest
# first — the daemon's read of the channel it writes (the consumer's twin is
# scanWakeInbox in extension/src/wakeinbox.ts; the escalation and TTL sweep key off this).
# Soft read: a missing/corrupt/unparseable intent is SKIPPED (history is lossy — never a
# spurious escalation, never a crash); jq first, python3 second (the common.sh rule).
lv_inbox_scan() {
  local dir="$DL_STATE/wake-inbox" lines=""
  [ -d "$dir" ] || return 0
  if dl_have_jq; then
    lines=$({
      find "$dir" -maxdepth 1 -name '*.json' -type f 2>/dev/null | sort | while IFS= read -r f; do
        jq -r --arg f "$f" 'select((type == "object") and (.seq? | type) == "string" and (.seq != "") and (.kind? | type) == "string" and (.message? | type) == "string" and (.createAt? | type) == "number") | [$f, .seq, .kind, (.createAt | floor)] | @tsv' "$f" 2>/dev/null
      done
    } | sort -t$'\t' -k4,4n)
  else
    lines=$(python3 -I - "$dir" <<'PY' 2>/dev/null || true
import json, os, sys
d = sys.argv[1]
try:
    names = sorted(os.listdir(d))
except Exception:
    sys.exit(0)
rows = []
for n in names:
    if not n.endswith(".json"):
        continue
    p = os.path.join(d, n)
    try:
        with open(p) as fh:
            doc = json.load(fh)
    except Exception:
        continue
    ca = doc.get("createAt") if isinstance(doc, dict) else None
    if (isinstance(doc, dict) and isinstance(doc.get("seq"), str) and doc.get("seq")
            and isinstance(doc.get("kind"), str) and isinstance(doc.get("message"), str)
            and isinstance(ca, (int, float)) and not isinstance(ca, bool)):
        rows.append((int(ca), p, doc["seq"], doc["kind"]))
rows.sort(key=lambda r: (r[0], r[1]))
for ts_, p, s, k in rows:
    print("\t".join([p, s, k, str(ts_)]))
PY
    )
  fi
  [ -n "$lines" ] && printf '%s\n' "$lines"
  return 0
}

# lv_bump_wake_seq FILE SEQ: atomically raise the sidecar's lastWakeSeq watermark
# (read-modify-write through a tmp + rename, like the extension's own writer). The two
# publishers race on the same file, so this closes the SAME lost-update window the
# extension side does (liveness.publishState): bounded CAS loop (≤ 3) — snapshot the
# file, merge (max — never a downgrade), re-read, rename ONLY if the file is unchanged.
# On exhaustion it logs to stderr and gives up WITHOUT writing — a lost bump costs at
# most one duplicate wake, and the watchdog's 3600 s wall axis caps the damage. The CALLER
# pins the contract: a non-zero return (including a missing python3, rc 127 → 1) is logged
# as a BUMP-FAILED line in watch.log by multipi-watch.sh — the degradation is visible, not
# silent (smoke-pinned).
lv_bump_wake_seq() {
  python3 - "$1" "$2" <<'PY' || return 1
import json, os, sys, tempfile
p, seq = sys.argv[1], int(sys.argv[2])
def snap():
    try:
        with open(p, "rb") as f:
            return f.read()
    except FileNotFoundError:
        return None
for _ in range(3):
    before = snap()
    try:
        d = json.loads(before)
        if not isinstance(d, dict):
            raise ValueError
    except Exception:
        sys.exit(0)  # missing/corrupt doc: the extension's writer owns its shape — leave it
    d["lastWakeSeq"] = max(d.get("lastWakeSeq", -1), seq)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(p) or ".")
    with os.fdopen(fd, "w") as f:
        json.dump(d, f, indent=2)
        f.write("\n")
    if snap() == before:
        os.rename(tmp, p)
        sys.exit(0)
    os.unlink(tmp)
sys.stderr.write("multipi-watch: lastWakeSeq bump abandoned after 3 stale reads (bounded; wall axis caps damage)\n")
sys.exit(1)
PY
}
