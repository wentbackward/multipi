#!/usr/bin/env bash
# multipi-watch.sh — the "every 10 minutes" net (spec 2026-11-15 §4): a watchdog that wakes
# a wedged orchestrator session before the 45-min tool bound becomes "hours of silence".
#
#   scripts/multipi-watch.sh [--daemon] [--interval SECS]
#
# THE CHANNEL (ticket #163): a due wake WRITES AN INTENT to the project's wake inbox —
# <state>/wake-inbox/<seq>-<kind>.json = {seq, kind, message, createAt, daemonStamp},
# written atomically and ledgred `INBOX kind=<k> seq=<s>` in watch.log. Any LIVE
# orchestrator session's extension consumes the inbox on its liveness tick via
# pi.sendUserMessage and moves each delivered intent to consumed/ — consumed = delivered,
# structurally. The retired channel (a paste into the session's pts) was output-direction:
# the bytes rendered on screen and the session's input queue never received them — every
# autonomous wake ever attempted was a false-positive delivery. Intents persist until a
# session consumes them or MULTIPI_WAKE_INBOX_TTL_MS expires them (the daemon's sweep);
# an intent unconsumed past MULTIPI_WAKE_INBOX_GRACE_MS while the session's heartbeat is
# not advancing escalates `WAKE-DEAD session=<pid>` + the kill-and-resume hint (once per
# session per 3600 s; informational — the one-shot rc table is untouched).
#
# SEQ PROVENANCE (ticket #243): every daemon-composed wake message embeds the intent's
# OWN seq — [seq=<seq>] right after the kind label — substituted by lv_write_intent at
# the compose site, so the message's seq, the <seq>-<kind>.json filename and the INBOX
# ledger line carry the SAME value by construction. The collector cross-references the
# embedded seq against wake-inbox/consumed/; a wake whose seq is absent or unmatchable
# is UNPROVENANCED — refuse it, ledger the refusal, never act on it. (Unprovenanced
# "REPORT LANDED" wakes were observed arriving from outside every recorded delivery
# path — pid alive, child mid-round; the seq is what makes such an injection
# self-identifying.) The interrupt surface's operator text is not a daemon template and
# carries no embedded seq — the operator's own action is its provenance.
#
# ONE-SHOT CHECK (the testable core) reads the sidecar and, against the pinned thresholds:
#   • a tool in flight longer than MULTIPI_WATCH_TOOL_MS (default 720000 = 12 min — BEFORE the
#     45-min bound) → wake:  WAKE [seq=<seq>] (multipi-watch): <tool> has been in flight <N>min. …
#   • a heartbeat older than 5 × the stale bound (MULTIPI_STATUS_STALE_MS, default 120000,
#     so the default wedge threshold is 10 min) → the stronger wake:
#     WEDGE SUSPECTED [seq=<seq>] (multipi-watch): no orchestrator heartbeat for <N>min. …
#   When BOTH fire, the WEDGE (the stronger wake) is chosen.
#   • A zero-progress stall (ticket #157): K consecutive ticks (MULTIPI_WATCH_STALL_TICKS,
#     default 6; 0 = disabled; malformed ⇒ the silent default, the runtime-threshold
#     posture) where the session is spinning yet NOTHING LOOP-SIDE moved: (a) no loop-state
#     artifact changed — the newest mtime of dispatch.json, the gate-train records
#     (gate-last.txt, train-green.txt), reports/ (the dir and its files) and the gate leg
#     logs (logs/train-*.log — a synchronous gate run writes them leg by leg, ticket #249)
#     is unchanged,
#     and at least one artifact EXISTS (a loop with no state artifacts has nothing to
#     measure — the pre-dispatch phase is the stop gate's business, not a stall), (b) every
#     in-flight child is within its expected bound (MULTIPI_BOARD_CHILD_BOUND_MIN, the
#     board's own child-bound seam; 0 = disabled) — a legitimately slow child never starts
#     a streak, and (c) the session heartbeat is FRESH — a dead or wedge-stale session is
#     the existing conditions' business, not this one's. The triad evaluates on ACTIVE
#     ticks only — the sidecar's state is the authoritative busy/idle signal ("active" = a
#     tool in flight): an idle no-op (an acked report, a quiet interlude) must stay the
#     ordinary HEALTHY no-op, never a stall, so a non-active tick neither accrues nor
#     resets the streak — it freezes it (an intermittent idle sample mid-spin must not
#     kill an in-progress streak). A miss on ANY clause zeroes the
#     streak (an artifact mtime move — a child report landing among them — an over-bound
#     child, a stale heartbeat all reset it); K consecutive hits make the wake due. Same
#     tick, same wake channel, one-shot rc table untouched; the WEDGE and the long-tool
#     WAKE outrank it, it outranks the report wake. The wake line:
#     ZERO-PROGRESS STALL [seq=<seq>] (multipi-watch): no loop state progress for <N> ticks — last
#     artifact move <age>, <k> children in flight. …  Accumulating ticks ledger
#     `STALL n=<n>`; the delivered wake ledgers as a WAKE line (`WAKE stall ticks=<n>
#     kids=<k>`) so the shared 3600 s wall axis sees it in BOTH directions (a recent
#     WAKE/WEDGE suppresses a due stall tick — `STALL-SKIP recent ticks=<n>` — and a
#     delivered stall starts the window); an undelivered one (`STALL-NO-TARGET ticks=<n>`,
#     the existing rc 6 row) starts no window and retries the next tick, like an
#     undelivered report. The streak state is <state>/watch-stall.json (the last observed
#     artifact mtime + the count, atomic tmp+rename; a lost or corrupt file reads as a
#     fresh baseline — a lost counter restarts the streak, the wall axis caps the damage).
#   DEDUPE: at most one wake per tool.seq (sidecar's lastWakeSeq watermark — raised after a
#   WAKE) AND at most one wake per 3600 s of wall clock (timestamps in the watch log).
#   • Blocked-ticket nudge (ticket #104): an open ticket labelled dl/blocked whose blocked
#     age is older than MULTIPI_WATCH_BLOCKED_MS (default 14400000 = 4h) → an informational
#     line in the watch log AND (where a live session exists to target) a wake:
#     BLOCKED [seq=<seq>] (multipi-watch): #<n> has awaited a human decision for <age> — "<question>".
#     Resume or drop it.   (When every "Depends on #k" on the ticket is verifiably MERGED
#     — CLOSED AND carrying dl/merged, the merge bookkeeping's fact, ticket #186 —
#     "Its dependencies are all merged — now resumable." is inserted before the last
#     sentence.) Blocked age = the created_at of the newest dl/blocked label event on the
#     issue's timeline (gh api --paginate --slurp — the newest event can sit past the
#     first page of a chatty ticket; slurped into one array, the max() survives);
#     the fallback is the issue-list row's updatedAt (the log
#     flags it approx=1 — the documented approximation, never a silent guess). The resumable
#     claim is refused when more than 10 distinct dependencies are referenced (an
#     unverifiable list must never earn the claim). This is a
#     SEPARATE dedupe axis: at most one nudge per ticket per 24h, ledgered in the watch log
#     (`BLOCKED n=<n>` lines — the same pattern as lastWakeSeq); it does not count as a
#     WAKE/WEDGE for the 3600 s wall axis. The TRACKER PROBE itself (gh auth + issue list
#     + the per-ticket calls) is throttled to at most one per 15 min, ledgered by
#     `BL-PROBE` stamps in the watch log — a 60 s daemon tick must not burn API calls every
#     tick; a due wake defers at most one 15-min period (far inside the 24h window — the
#     wake owns the cadence, the throttle only bounds probing). It runs only when the check
#     reached a valid
#     sidecar (rc 0/6), and skips silently when gh is unavailable or a tracker call fails —
#     it never fails the check and never changes the rc table. Log tokens: BLOCKED /
#     BLOCKED-SKIP / BLOCKED-NO-TARGET / BLOCKED-NO-AGE / BL-PROBE / BL-THROTTLED.
#   • Report-landing wake (ticket #133, fire-and-poll dispatch): a child entry that turned
#     terminal (done/crashed/no-status/interrupted) in <state>/dispatch.json whose generation is NOT in
#     the ack ledger (<state>/reconcile-seen.json) → one wake intent PER uncollected report:
#     REPORT LANDED [seq=<seq>] (multipi-watch): #<key> <role> -> <status> (landed <age> ago) — run devloop_status to collect it (act in this turn).
#     (non-numeric keys — review-/analyst-/verifier- — name plainly, the late-report surface's rule).
#     The landed-age token names the generation's age at compose time (ticket #252). A
#     wall-axis-deferred wake can land after the orchestrator already collected the report
#     by direct read. The age lets that receiver name the echo from the text alone. A report
#     collected outside devloop_status books its generation with `scripts/multipi-ack.sh <key>`.
#     Priority: the WEDGE and the tool WAKE outrank it (a report stays due — unacked — until
#     collected, so losing the race only delays it a tick). Dedupe is a SEPARATE axis:
#     per report (per key+generation, ledgered by `REPORT n=<key> t=<t>` lines in the watch
#     log — the same pattern as BLOCKED n=), and it participates in the 3600 s WALL axis:
#     a WAKE/WEDGE inside the window suppresses it for the tick (`REPORT-SKIP n=<key>
#     recent`) — the report then surfaces at the next stop-gate turn. A report that could
#     not be queued (`REPORT-NO-TARGET`: no live session to target) starts no window
#     (retried when a live session returns) and yields the same rc 6 + kill-and-resume
#     fallback as the other wakes. Missing or corrupt dispatch state reads as NO REPORTS (soft read,
#     the state surface's "history is lossy" stance — never a spurious wake). The one-shot
#     rc table is untouched (a due-but-unqueueable report is the existing rc 6 row).
#   Targeting (ticket #153, retargeted by #163): every wake resolves its target FRESH per
#   check — the sessions registry (<state>/orchestrator-sessions.json, maintained by the
#   extension's liveness seat: session_start adds, session_shutdown removes) supplies the
#   newest LIVE session, else the sidecar's pid WHEN IT IS STILL ALIVE — a target is a
#   live orchestrator PROCESS, not a terminal: delivery runs through the inbox, so
#   liveness is the only qualification ("" = no live session to target = the rc 6 row).
#   A change of the resolved pid is ledgered in the watch log: TARGET on the first recorded
#   resolution, RETARGET thereafter (the audit trail of which session is current).
#   Every check appends one line to <state>/watch.log: "<now-ms> <HEALTHY|WAKE|WEDGE|
#   STALL|STALL-SKIP|STALL-NO-TARGET|SUPPRESSED:<reason>|IDLE:<reason>|NOTARGET|BUMP-FAILED|
#   BLOCKED…|BL-PROBE|BL-THROTTLED|REPORT|REPORT-SKIP|REPORT-NO-TARGET|TARGET|RETARGET|INBOX|INBOX-EXPIRED|WAKE-DEAD|VARS-CHANGED]. BUMP-FAILED: a WAKE was due and
#   queued but its lastWakeSeq bump failed (e.g. no python3) — the 3600 s wall axis caps
#   the damage, the log surfaces the lost seq axis.
#
# ONE-SHOT RC (pinned in this header and the smoke):
#   0  check completed (healthy no-op, dedupe-suppressed, or a wake was queued)
#   4  bad usage / the sidecar file exists but is unreadable / (--daemon) the
#      upgrade-replace wait exhausted its cap: a live foreign-stamp resident the new
#      launcher cannot displace (never two daemons; manual start once the old one exits)
#      / a refused MULTIPI_WATCH_UPGRADE_STEP_MS=0 (a zero step would spin the
#      launcher — rejected at startup before the pidfile is touched)
#   5  nothing to wake: no sidecar, unreadable-adjacent state, or state not active|idle
#   6  a wake was due but NO LIVE SESSION exists to target (the kill-and-resume fallback
#      is printed) — or the intent write itself failed
#
# --daemon: single instance via <state>/watch.pid (a live pidfile wins: a second launch
# prints "already running" and exits 0 WITHOUT doubling). Loops: one-shot check, sleep
# --interval (default 60 s), repeat; its output goes to <state>/watch.log. Auto-started
# detached by the extension's session_start (TUI sessions only); it serves the NEXT session
# too and self-idles (IDLE:no-sidecar) when nothing is active.
#
# The pidfile is VERSION-STAMPED (ticket #149 — the stale-resident incident): one line
# "<pid>\t<16-hex>". The stamp is the first 16 hex of the sha256 of the concatenated
# "<sha256>:<path>" lines of the scripts the daemon actually runs (this script + the
# lib/*.sh it sources, resolved from the script's own dir), written once at acquisition
# and removed by the existing traps (no clobber hazard). bash parses the script once at
# startup, so a launcher verifies a live resident the same way the pidfile did — and
# the PID ITSELF must verify: a live pid whose cmdline does not carry
# "multipi-watch.sh" + "--daemon" (a recycled pid — an innocent process) is swept like
# a dead line and NEVER TERMed, whatever the stamp says (ticket #149 review round 1).
# Within a verified daemon: a live SAME-stamp resident still wins ("already running",
# exit 0, no kill); a live resident the launcher CANNOT verify as the same code — a
# legacy numeric-only line (stamp UNKNOWN) or a different stamp — is UPGRADE-replaced:
# the launcher logs
# `UPGRADE old=<pid> new-hash=<16hex>` to watch.log, sends TERM and polls (every
# MULTIPI_WATCH_UPGRADE_STEP_MS, default 5000; capped at MULTIPI_WATCH_UPGRADE_CAP_MS,
# default 120000 = 2x the 60 s interval — the old daemon's TERM trap is deferred until
# its in-flight sleep returns, so the cap must absorb one full interval) until the
# pidfile disappears or the pid dies, then acquires; cap exceeded → `UPGRADE-TIMEOUT
# old=<pid>` logged and the launcher exits 4 (manual start after the old one exits).
# A dead pid (either line form) is swept quietly; a corrupt line is removed.
# Manual --daemon launches need `setsid bash scripts/multipi-watch.sh --daemon &` (or
# nohup): the script does NOT self-daemonize (left optional on purpose) — the extension's
# detached spawn is the designed path, and a plain background job dies with its terminal.
#
# Documented seams:
#   MULTIPI_WATCH_TOOL_MS     integer ms; the tool-in-flight wake threshold (default 720000)
#   MULTIPI_WATCH_BLOCKED_MS  integer ms; the blocked-ticket nudge threshold (default
#                             14400000 = 4h; malformed ⇒ silent default, the same posture as
#                             the other runtime thresholds)
#   MULTIPI_STATUS_STALE_MS   integer ms; the stale bound (default 120000; wedge = 5×)
#   MULTIPI_WATCH_NOW_MS      integer epoch-ms (canonical decimal — a leading zero is
#                             refused, never read as octal); the issuing clock — tests
#                             drive wake choice without sleeping
#   MULTIPI_WAKE_INBOX_TTL_MS integer ms; the wake-inbox TTL — an intent no session ever
#                             consumed is expired by the sweep (default 86400000 = 24h;
#                             malformed ⇒ silent default, the runtime-threshold posture)
#   MULTIPI_WAKE_INBOX_GRACE_MS integer ms; the wake-inbox escalation grace — an intent
#                             unconsumed past this age with a non-advancing heartbeat
#                             escalates WAKE-DEAD (default 120000; malformed ⇒ silent
#                             default)
#   MULTIPI_WATCH_UPGRADE_STEP_MS integer ms; the upgrade-replace poll step (default
#                             5000 = 5 s; 0 is refused at startup — the launcher exits
#                             rc 4 before touching the pidfile: a zero step would spin
#                             it; malformed ⇒ the default, the runtime-threshold
#                             posture)
#   MULTIPI_WATCH_UPGRADE_CAP_MS  integer ms; the upgrade-replace poll cap (default
#                             120000 = 2x the 60 s interval — the old daemon's deferred
#                             TERM trap means a live resident may ignore our TERM for up to
#                             one full interval; malformed ⇒ the default)
#   MULTIPI_WATCH_STALL_TICKS   canonical decimal integer (the int_or runtime-threshold
#                             posture — malformed ⇒ the silent default); the zero-progress
#                             stall streak length in TICKS (ticket #157; default 6; 0 =
#                             disabled — the streak still accrues, the wake never fires)
#   MULTIPI_BOARD_CHILD_BOUND_MIN  canonical decimal MINUTES (the board's child-bound
#                             seam, shared here): the stall triad's "no over-bound
#                             child" clause (default 480; 0 = disabled)
set -u
scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$scripts_dir/lib/common.sh"
# shellcheck source=lib/liveness.sh
. "$scripts_dir/lib/liveness.sh"

WAKE_DEDUPE_WALL_MS=3600000
BLOCKED_DEDUPE_WALL_MS=86400000   # one blocked-nudge per ticket per 24h (ledger: watch.log)
# Tracker-probe throttle (ticket #104 gate revision): internal cost constant, NOT an
# operator seam (like the two dedupe walls above) — the smoke's seam-hygiene pin keys off
# the documented MULTIPI_* set, and the cadence is a property of the probe, not of the
# operator. A due wake defers at most one period: 15 min is far inside the 24h window.
BLOCKED_PROBE_THROTTLE_MS=900000

die_usage() {
  echo "usage: scripts/multipi-watch.sh [--daemon] [--interval SECS]" >&2
  exit 4
}

daemon=0
interval=60
while [ $# -gt 0 ]; do
  case "$1" in
    --daemon) daemon=1 ;;
    --interval)
      [ $# -ge 2 ] || die_usage
      interval=$2
      case "$interval" in '' | *[!0-9]* | 0) die_usage ;; esac
      shift ;;
    *) die_usage ;;
  esac
  shift
done

dl_load_config
[ -n "${DL_ROOT:-}" ] || { echo "multipi-watch: not inside a git repository" >&2; exit 4; }
LV_DAEMON_STAMP=$(lv_code_stamp "$scripts_dir/multipi-watch.sh")
tool_bound=$(int_or "${MULTIPI_WATCH_TOOL_MS:-}" 720000)
stale=$(int_or "${MULTIPI_STATUS_STALE_MS:-}" 120000)
blocked_bound=$(int_or "${MULTIPI_WATCH_BLOCKED_MS:-}" 14400000)
stall_ticks=$(int_or "${MULTIPI_WATCH_STALL_TICKS:-}" 6)   # 0 = disabled (ticket #157)
child_bound_min=$(int_or "${MULTIPI_BOARD_CHILD_BOUND_MIN:-}" 480)   # 0 = disabled (the board's seam)
bound_ms=$((child_bound_min * 60 * 1000))
inbox_ttl=$(int_or "${MULTIPI_WAKE_INBOX_TTL_MS:-}" 86400000)   # ticket #163
inbox_grace=$(int_or "${MULTIPI_WAKE_INBOX_GRACE_MS:-}" 120000) # ticket #163
stall_state="$DL_STATE/watch-stall.json"   # the zero-progress streak counter (ticket #157)
log="$DL_STATE/watch.log"
mkdir -p "$DL_STATE" 2>/dev/null || true
# wlog NOW MESSAGE — takes its timestamp EXPLICITLY (#65 round-4: the global `now`
# one_shot used to set leaked into the daemon loop's CHECK-FAILED line — the daemon
# scopes its own). The message is $2, never $*: $* would re-expand the timestamp too.
wlog() { printf '%s %s\n' "$1" "$2" >>"$log" 2>/dev/null || true; }

iso_to_ms() { # ISO8601 (UTC) -> epoch ms (prints nothing and returns 1 when unparseable)
  local ms
  ms=$(date -d "$1" +%s%3N 2>/dev/null) || return 1
  case "$ms" in '' | *[!0-9]*) return 1 ;; *) printf '%s' "$ms"; return 0 ;; esac
}

# tl_blocked_iso TIMELINE_JSON -> the created_at of the NEWEST dl/blocked label event
# ("" when none / unparseable). jq first, python3 second — the common.sh dependency rule.
tl_blocked_iso() {
  local js=$1
  if dl_have_jq; then
    jq -r '[ .[] | select(.event? == "labeled" and ((.label.name? // "") == "dl/blocked")) | .created_at ] | max // empty' <<<"$js" 2>/dev/null || true
  else
    python3 -I -c '
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)
xs = [e.get("created_at") for e in data
      if isinstance(e, dict) and e.get("event") == "labeled"
      and isinstance(e.get("label"), dict) and e["label"].get("name") == "dl/blocked"]
xs = [x for x in xs if isinstance(x, str)]
if xs:
    print(max(xs))
' <<<"$js" 2>/dev/null || true
  fi
}

# The dependency numbers of a ticket text: dl_deps_from_text (lib/common.sh).

bl_check() {
  # The blocked-ticket nudge (ticket #104). Called by one_shot ONLY after the core check
  # reached a valid sidecar (rc 0 or 6): the nudge is delivered into the live session's
  # TTY, and there is no delivery target (nor a session to own the rc) otherwise. Every
  # failure mode — no gh, auth failure, list failure, unreadable timestamps — degrades to
  # a silent skip: the nudge must never fail the check, never change the one-shot rc,
  # and never kill the daemon. Its own dedupe (per ticket per 24h, ledger: watch.log)
  # is independent of the WAKE/WEDGE dedupe axes.
  local now sc pid lastprobe nudged tail_word
  now=$(lv_now) || return 0
  sc=$(lv_sidecar)
  [ -f "$sc" ] && lv_valid "$sc" || return 0
  pid=$(lv_num "$sc" pid)
  # Probe throttle (ticket #104 gate revision): the tracker probe (gh auth + issue list
  # + the per-ticket calls) costs API calls, so it runs at most once per
  # BLOCKED_PROBE_THROTTLE_MS, ledgered by `BL-PROBE` stamps in the watch log —
  # independent of the 24h per-ticket wake dedupe, and it short-circuits BEFORE that
  # dedupe (a throttled tick makes ZERO tracker calls and logs nothing per-ticket). The
  # stamp lands BEFORE the gh calls: an outage burns at most one probe's cost per
  # period. A due wake defers at most one 15-min period — far inside the 24h window;
  # the wake owns the cadence, the throttle only bounds probing.
  lastprobe=$(lv_last_probe_ts "$log")
  if [ "$lastprobe" -gt 0 ] && [ $((now - lastprobe)) -lt "$BLOCKED_PROBE_THROTTLE_MS" ]; then
    wlog "$now" "BL-THROTTLED"
    return 0
  fi
  wlog "$now" "BL-PROBE"
  command -v gh >/dev/null 2>&1 || return 0
  gh auth status >/dev/null 2>&1 || return 0
  local rows
  rows=$(gh issue list --state open --label dl/blocked --json number,title,labels,body,updatedAt --limit 500 2>/dev/null) || return 0
  local ncount i num labs body upd tl iso approx t age last cview cc ctext q st deps ndeps d dview dlabs resumed=0 msg lastc tc activity
  ncount=$(( $(printf '%s\n' "$rows" | grep -oE '"number"[[:space:]]*:' | wc -l) ))
  i=0
  while [ "$i" -lt "$ncount" ]; do
    num=$(json_get "$i.number" <<<"$rows")
    case "$num" in '' | *[!0-9]*) break ;; esac
    labs=$(json_get "$i.labels" <<<"$rows" \
      | grep -oE '"name"[[:space:]]*:[[:space:]]*"[^"]*"' \
      | sed -E 's/^"name"[[:space:]]*:[[:space:]]*"//; s/"$//' | tr '\n' ' ')
    # Client-side label re-check: the real gh honours --label, the stand-in does not.
    case " $labs " in
      *" dl/blocked "*) : ;;
      *) i=$((i + 1)); continue ;;
    esac
    body=$(json_get "$i.body" <<<"$rows")
    upd=$(json_get "$i.updatedAt" <<<"$rows")
    # The blocked start: the newest dl/blocked label event on the timeline (preferred);
    # the row's updatedAt is the DOCUMENTED approximation (approx=1 in the log line).
    # --paginate --slurp: on a chatty ticket the newest dl/blocked event can sit past
    # the first page; slurped, the concatenated pages are ONE JSON array, so
    # tl_blocked_iso's max() survives the page boundary.
    iso=""; approx=0
    if [ -n "${GH_REPO:-}" ]; then
      tl=$(gh api --paginate --slurp "repos/$GH_REPO/issues/$num/timeline" 2>/dev/null || true)
      iso=$(tl_blocked_iso "$tl")
    fi
    if [ -z "$iso" ]; then iso=$upd; approx=1; fi
    t=$(iso_to_ms "$iso") || { wlog "$now" "BLOCKED-NO-AGE n=$num"; i=$((i + 1)); continue; }
    age=$((now - t)); [ "$age" -lt 0 ] && age=0
    [ "$age" -gt "$blocked_bound" ] || { i=$((i + 1)); continue; }
    last=$(lv_last_blocked_ts "$log" "$num")
    if [ "$last" -gt 0 ] && [ $((now - last)) -lt "$BLOCKED_DEDUPE_WALL_MS" ]; then
      wlog "$now" "BLOCKED-SKIP n=$num"
      i=$((i + 1)); continue
    fi
    # The question (comments newest to oldest, then the body — the board's same rule) and the
    # resumable claim (every Depends-on verifiably MERGED — CLOSED + dl/merged, #186;
    # unverifiable ⇒ never claimed).
    cview=$(gh issue view "$num" --json comments 2>/dev/null || true)
    # The activity reset (ticket #478): the blocked timer counts from the NEWEST of the
    # dl/blocked label event and the newest comment — time during which the ticket was
    # worked on is not waiting time. A comment stamped AFTER the clock in force (a fixture
    # with a pinned LV_NOW) can never reset: only past activity counts.
    activity=0
    lastc=$(grep -oE '"createdAt"[[:space:]]*:[[:space:]]*"[^"]+"' <<<"$cview" | sed -E 's/.*"([^"]+)"$/\1/' | sort | tail -n 1)
    if [ -n "$lastc" ]; then
      tc=$(iso_to_ms "$lastc") || tc=""
      if [ -n "$tc" ] && [ "$tc" -le "$now" ] && [ "$tc" -gt "$t" ]; then
        t=$tc; activity=1; age=$((now - t)); [ "$age" -lt 0 ] && age=0
      fi
    fi
    # The reset can pull the age under the bound: the ticket is being worked, not waiting.
    [ "$age" -gt "$blocked_bound" ] || { i=$((i + 1)); continue; }
    cc=$(( $(printf '%s\n' "$cview" | grep -oE '"body"[[:space:]]*:' | wc -l) ))
    ctext=""
    [ "$cc" -gt 0 ] && ctext=$(json_get "comments.$((cc - 1)).body" <<<"$cview")
    q=$(dl_blocked_question_thread "$cview" "$body")
    resumed=0
    deps=$({ printf '%s\n' "$ctext"; printf '%s\n' "$body"; } | dl_deps_from_text)
    if [ -n "$deps" ]; then
      # Refuse-to-claim (ticket #104 gate revision): MORE THAN 10 distinct dependencies
      # cannot all be verified — claiming "now resumable" from a truncated list would be
      # the dangerous false claim, so the scan refuses (plain line, resumed=0). Exactly
      # 10 stays fully verifiable: the claim is allowed. Above the cap no per-dep state
      # call is spent (the claim is foregone; the calls would only burn quota).
      ndeps=$(printf '%s\n' "$deps" | wc -l)
      if [ "$ndeps" -le 10 ]; then
        resumed=1
        for d in $deps; do
          # (#186) done = MERGED: the dependency must be CLOSED and carry dl/merged.
          # Closed alone is the hand-closed shape and never earns the claim — the
          # unverifiable-⇒-never-claim posture of #104, unchanged.
          dview=$(gh issue view "$d" --json state,labels 2>/dev/null) || true
          st=$(json_get state <<<"$dview")
          [ "$st" = CLOSED ] || { resumed=0; break; }
          # The join (tr) matches the sibling extraction above: a multi-line dlabs would
          # never match the spaced case pattern — and a merged dep carrying its area label
          # too is the loop's NORMAL shape (review round 1, #186).
          dlabs=$(grep -oE '"name"[[:space:]]*:[[:space:]]*"[^"]*"' <<<"$dview" \
            | sed -E 's/^"name"[[:space:]]*:[[:space:]]*"//; s/"$//' | tr '\n' ' ')
          case " $dlabs " in
            *" dl/merged "*) : ;;
            *) resumed=0; break ;;
          esac
        done
      fi
    fi
    # The fallback (ticket #478): a nudge already delivered for this ticket and the 24h
    # window lapsed — the repeat does NOT nag again; it advises the least-degrading
    # reversible step (the absorb-or-block posture: proceed on a recorded assumption,
    # or park the wait as a comment). The wording says "no decision", not "no response":
    # a comment older than the blocked bound does not suppress the nudge, so the script
    # cannot claim the human never answered (review #478).
    nudged=0
    [ -f "$log" ] && nudged=$(grep -cF " BLOCKED n=$num " "$log" 2>/dev/null) || nudged=0
    tail_word="Resume or drop it."
    [ "$nudged" -ge 1 ] && tail_word="No decision since the earlier nudge — take the least-degrading reversible step: record the assumption and proceed, or park the ticket with a comment naming the wait."
    msg="BLOCKED [seq=__SEQ__] (multipi-watch): #$num has awaited a human decision for $(lv_human_dur "$age") — \"$q\"."
    [ "$resumed" = 1 ] && msg="$msg Its dependencies are all merged — now resumable."
    msg="$msg $tail_word"
    resolve_target "$pid"
    # The nudge QUEUES an intent (ticket #163): delivered by whichever live session's
    # extension consumes the inbox next. No live session to target is the NO-TARGET
    # condition: log-only, and the 24h window does NOT start — the nudge is retried the
    # next tick a live session exists.
    if [ -n "$LV_TARGET_PID" ] && lv_write_intent blocked "$msg" >/dev/null; then
      wlog "$now" "BLOCKED n=$num age=$age resumed=$resumed approx=$approx$( [ "$activity" = 1 ] && printf ' activity=1' )"
      echo "watch: queued BLOCKED n=$num intent (pid ${LV_TARGET_PID})"
    else
      # No live session to target: the informational log line still lands; the dedupe
      # window does NOT start — the nudge is retried the next tick a session returns.
      wlog "$now" "BLOCKED-NO-TARGET n=$num"
      echo "watch: BLOCKED n=$num is due but no live session to target (log only)"
    fi
    i=$((i + 1))
  done
  return 0
}

# resolve_target SIDECAR_PID — the #153 retargeting, retargeted by #163: the wake goes to
# the CURRENT orchestrator SESSION (its liveness seat consumes the inbox), not at the
# daemon's launcher. Resolution: the registry's newest live session (lv_pick_session_pid),
# else the sidecar pid when it is still alive; "" = no live session to target. A target
# is a live PROCESS — delivery runs through the project's wake inbox, so no terminal is
# involved. A change of the resolved pid is ledgered: TARGET on the first recorded
# resolution, RETARGET thereafter — the audit of which session is current.
resolve_target() {
  local pid=$1 last
  LV_TARGET_PID=$(lv_pick_session_pid "$pid")
  [ -n "$LV_TARGET_PID" ] || return 0
  last=$(lv_last_target_pid "$log")
  if [ "$last" -eq 0 ]; then
    wlog "$(lv_now 2>/dev/null || date +%s%3N)" "TARGET pid=$LV_TARGET_PID"
  elif [ "$last" -ne "$LV_TARGET_PID" ]; then
    wlog "$(lv_now 2>/dev/null || date +%s%3N)" "RETARGET pid=$LV_TARGET_PID"
  fi
  return 0
}

core_check() {
  local now sc state pid tick ev hb toolseq toolname toolstart lastwakeseq
  local wedge_age tool_age kind ikind min_n msg lw reports
  now=$(lv_now) || return 4
  sc=$(lv_sidecar)
  if [ ! -f "$sc" ]; then
    wlog "$now" "IDLE:no-sidecar"
    echo "watch: no sidecar (nothing to wake)"
    return 5
  fi
  if ! lv_valid "$sc"; then
    echo "multipi-watch: sidecar unreadable at $sc" >&2
    return 4
  fi
  state=$(lv_field "$sc" state)
  case "$state" in
    active | idle) : ;;
    *) wlog "$now" "IDLE:state-${state}"; echo "watch: state '${state}' — nothing to wake"; return 5 ;;
  esac
  pid=$(lv_num "$sc" pid)
  # A variable of the session folders changed during the session (spec
  # 2026-12-10-state-dir-variables §3.3): the extension marks it in the sidecar and stops
  # the dispatch of new children; the watcher reports ONE line (informational — the rc
  # table is untouched), ledgered once per session and value as VARS-CHANGED.
  local vc_name vc_was vc_now vc_tok
  vc_name=$(lv_field "$sc" paths.changed.name)
  if [ -n "$vc_name" ]; then
    vc_was=$(lv_field "$sc" paths.changed.was)
    vc_now=$(lv_field "$sc" paths.changed.now)
    echo "watch: variable \`${vc_name}\` changed during the session (was \`${vc_was}\`, now \`${vc_now}\`): end the session and start a new one"
    vc_tok="VARS-CHANGED session=$pid ${vc_name} was=${vc_was} now=${vc_now}"
    grep -qF -- "$vc_tok" "$log" 2>/dev/null || wlog "$now" "$vc_tok"
  fi
  tick=$(lv_num "$sc" lastTickAt)
  ev=$(lv_num "$sc" lastEventAt)
  hb=$tick; [ "$ev" -gt "$hb" ] && hb=$ev
  toolseq=$(lv_num "$sc" tool.seq)
  toolname=$(lv_field "$sc" tool.name)
  toolstart=$(lv_num "$sc" tool.startedAt)
  lastwakeseq=$(lv_num "$sc" lastWakeSeq -1)

  wedge_age=$((now - hb))
  [ "$wedge_age" -lt 0 ] && wedge_age=0
  tool_age=0
  [ "$toolseq" -gt 0 ] && tool_age=$((now - toolstart)) && [ "$tool_age" -lt 0 ] && tool_age=0
  reports=$(report_scan)
  local wedge_cond=0 tool_cond=0
  [ "$wedge_age" -gt $((stale * 5)) ] && wedge_cond=1
  [ "$toolseq" -gt 0 ] && [ "$tool_age" -gt "$tool_bound" ] && tool_cond=1

  # The zero-progress stall triad (ticket #157), evaluated on ACTIVE ticks (the sidecar's
  # state is the authoritative busy/idle signal — "active" = a tool in flight; an idle
  # no-op is the ordinary HEALTHY no-op, never a stall) regardless of which wake wins:
  # (a) at least one loop-state artifact exists and its newest mtime has NOT
  # moved since the last observation, (b) no in-flight child past its expected bound (or
  # none in flight), (c) the heartbeat is fresh — a dead or wedge-stale session belongs to
  # the existing conditions, not this one. A miss on ANY clause zeroes the streak (an
  # artifact mtime move — a child report landing among them — an over-bound child, a
  # non-fresh heartbeat all reset it); a hit accrues. K consecutive hits make the wake
  # due; the dedupe is the shared 3600 s wall axis, like the safety wakes. A non-active
  # tick neither accrues nor resets: it FREEZES the streak (an intermittent idle sample
  # mid-spin must not kill an in-progress spin).
  local art_ms=0 prev_art=0 prev_streak=0 ko kids=0 over=0 streak=0 stall_due=0
  if [ "$state" = active ]; then
    art_ms=$(watch_artifact_ms)
    if [ -f "$stall_state" ]; then
      prev_art=$(lv_num "$stall_state" artifactMs 0)
      prev_streak=$(lv_num "$stall_state" streak 0)
    fi
    ko=$(watch_children "$now" "$bound_ms")
    kids=${ko% *}; over=${ko#* }
    if [ "$art_ms" -gt 0 ] && [ "$art_ms" -eq "$prev_art" ] && [ "$over" = 0 ] && [ "$wedge_age" -le $((stale * 5)) ]; then
      streak=$((prev_streak + 1))
    fi
    stall_write "$art_ms" "$streak"
    [ "$stall_ticks" -gt 0 ] && [ "$streak" -ge "$stall_ticks" ] && stall_due=1
  fi

  if [ "$wedge_cond" = 0 ] && [ "$tool_cond" = 0 ] && [ "$stall_due" = 0 ] && [ -z "$reports" ]; then
    if [ "$streak" -gt 0 ]; then
      wlog "$now" "STALL n=$streak"
      echo "watch: zero-progress accumulating (streak ${streak} of ${stall_ticks})"
    else
      wlog "$now" "HEALTHY"
      echo "watch: healthy (pid ${pid})"
    fi
    return 0
  fi

  # The strongest wake wins: the wedge, then the long tool, then the zero-progress stall,
  # then an uncollected report (a report stays due — unacked — until collected, so losing
  # the race only delays it a tick).
  kind=WAKE
  min_n=$((tool_age / 60000))
  msg="WAKE [seq=__SEQ__] (multipi-watch): ${toolname} has been in flight ${min_n}min. If it is wedged, say so and abort/retry; otherwise continue."
  if [ "$wedge_cond" = 1 ]; then
    kind=WEDGE
    min_n=$((wedge_age / 60000))
    msg="WEDGE SUSPECTED [seq=__SEQ__] (multipi-watch): no orchestrator heartbeat for ${min_n}min. Check scripts/multipi-status.sh; if dead, kill ${pid} and resume in a fresh session (step 0)."
  elif [ "$tool_cond" = 0 ] && [ "$stall_due" = 1 ]; then
    local rc
    stall_check "$now" "$pid" "$streak" "$kids" "$art_ms" || rc=$?
    return ${rc:-0}
  elif [ "$tool_cond" = 0 ]; then
    kind=REPORT
  fi
  if [ "$kind" = REPORT ]; then
    # One wake intent per report, per-report ledger + the shared 3600 s wall axis (ticket #133).
    # Returns 0 (nothing queued, or all ledgred) or 6 (due but no live session to target —
    # the one-shot rc table's existing row, with the kill-and-resume fallback printed).
    local rc
    report_check "$now" "$pid" "$reports" || rc=$?
    return ${rc:-0}
  fi

  # Dedupe axis 1: per tool.seq (the sidecar's monotonic watermark).
  if [ "$kind" = WAKE ] && [ "$lastwakeseq" -eq "$toolseq" ]; then
    wlog "$now" "SUPPRESSED:seq"
    echo "watch: suppressed (already woken for seq ${toolseq})"
    return 0
  fi
  # Dedupe axis 2: at most one wake per 3600 s of wall clock (the watch log is the ledger).
  lw=$(lv_last_wake_ts "$log")
  if [ "$lw" -gt 0 ] && [ $((now - lw)) -lt "$WAKE_DEDUPE_WALL_MS" ]; then
    wlog "$now" "SUPPRESSED:recent"
    echo "watch: suppressed (last wake < 3600 s ago)"
    return 0
  fi

  resolve_target "$pid"
  if [ -z "$LV_TARGET_PID" ]; then
    wlog "$now" "NOTARGET"
    lv_no_target_fallback "$pid"
    return 6
  fi
  ikind=tool
  [ "$kind" = WEDGE ] && ikind=wedge
  if ! lv_write_intent "$ikind" "$msg" >/dev/null; then
    wlog "$now" "NOTARGET"
    lv_no_target_fallback "$pid"
    return 6
  fi
  if [ "$kind" = WAKE ]; then
    wlog "$now" "WAKE tool=${toolname}"
    # A failed bump (a python3-less box, CAS exhaustion) does NOT fail the wake: the wall
    # axis caps the damage at one duplicate wake. Log the degradation — the seq axis is
    # lost, so the operator must be able to see that it was lost.
    lv_bump_wake_seq "$sc" "$toolseq" || wlog "$now" "BUMP-FAILED tool=${toolname} seq=${toolseq}"
  else
    wlog "$now" "WEDGE hb-age=${wedge_age}"
  fi
  echo "watch: queued ${kind} intent for pid ${LV_TARGET_PID}"
  return 0
}

# report_scan: the uncollected terminal entries of <state>/dispatch.json, one line per
# report: "key<TAB>role<TAB>status<TAB>t" — t = endedAt (or startedAt for legacy entries),
# the SAME generation identity as the extension's terminalTime (state.ts). An entry is
# UNCOLLECTED when its generation is absent from the ack ledger (reconcile-seen.json) —
# the same rule as the status surface's unseenTerminals. Missing or corrupt state reads
# as NO REPORTS (soft read, the state surface's "history is lossy" stance — never a
# spurious wake, never a crash). The ledger stance is the same on BOTH readers, case by
# case. A MISSING ledger books nothing — every terminal is due. A ledger PRESENT BUT
# UNREADABLE (chmod 000, IO error) reads as NO REPORTS. The jq pipe feeds jq EMPTY stdin
# (rc 0, zero lines); python returns None. A WHOLLY unparseable ledger reads as NO REPORTS
# on both readers. A PARTIALLY parseable ledger splits: jq STREAMS, so it prints the
# parseable PREFIX's due terminals, then dies on the trailing junk with stderr silenced.
# python fails atomically and prints nothing. The split wake is bounded and self-
# suppressing, and no writer emits the shape: every writer renames atomically
# (review-269 r2). A PARSEABLE NON-OBJECT ledger (a
# stray JSON array) folds to {} on BOTH readers — every terminal is due. The fold is
# parity, not silence (ticket #269). jq first, python3 second (the common.sh rule).
report_scan() {
  local st="$DL_STATE/dispatch.json" sn="$DL_STATE/reconcile-seen.json"
  [ -f "$st" ] || return 0
  if dl_have_jq; then
    # The if-form, NOT `[ -f "$sn" ] && cat || printf '{}'`: a refusing cat must feed
    # jq EMPTY stdin, never the {} fallback. {} reads as an EMPTY ledger — it woke every
    # terminal (ticket #269). Empty stdin yields rc 0 and zero lines: NO REPORTS.
    { if [ -f "$sn" ]; then cat "$sn" 2>/dev/null; else printf '{}'; fi; } | jq -r --slurpfile st "$st" '
      ($st[0] | if type == "object" then . else {} end) as $st
      | (if type == "object" then . else {} end) as $sn
      | [ $st | to_entries[]
          | select((.value | type) == "object"
                   and ((.value.status? | type) == "string")
                   and .value.status != "running")
          | ((.value.endedAt? // .value.startedAt? // 0) | if type == "number" then floor else 0 end) as $t
          | select((($sn[.key]) // -1) != $t)
          | [.key, (.value.role? // "?"), .value.status, ($t | tostring)] | @tsv
        ]
      | .[]' 2>/dev/null || true
  else
    python3 -I - "$st" "$sn" <<'PY' 2>/dev/null || true
import json, math, sys
def load_state(p):
    # Missing or corrupt state reads as {} — no entries, no reports (soft read).
    try:
        with open(p) as f:
            d = json.load(f)
        return d if isinstance(d, dict) else {}
    except Exception:
        return {}
def load_ledger(p):
    # The ledger stance mirrors the jq reader. A MISSING ledger reads as {}: every
    # terminal is due. A ledger present but unreadable or wholly unparseable yields
    # None: the scan reports NOTHING — never every terminal at once. A PARTIALLY
    # parseable ledger splits: python prints nothing, while jq prints the parseable
    # PREFIX's terminals before its silenced parse error (review-269 r2).
    try:
        with open(p) as f:
            d = json.load(f)
    except FileNotFoundError:
        return {}
    except Exception:
        return None
    return d if isinstance(d, dict) else {}
st = load_state(sys.argv[1])
sn = load_ledger(sys.argv[2])
if sn is None:
    sys.exit(0)
for k, v in st.items():
    if not isinstance(v, dict):
        continue
    status = v.get("status")
    if not isinstance(status, str) or status == "running":
        continue
    t = v.get("endedAt")
    # Present-but-null falls back like jq's // chain: only a MISSING or NULL endedAt
    # defers to startedAt (the legacy terminalTime rule). A .get default would miss the
    # null key and score 0 — an echo no ack could ever suppress (ticket #252 r2).
    if t is None:
        t = v.get("startedAt", 0)
    if isinstance(t, bool) or not isinstance(t, (int, float)):
        t = 0
    else:
        t = math.floor(t)  # the integer-ms generation contract — the jq reader floors
    if sn.get(k, -1) == t:
        continue
    print("\t".join([str(k), str(v.get("role", "?")), status, str(t)]))
PY
  fi
  return 0
}

# watch_artifact_ms: the newest mtime (ms) of the zero-progress artifact set (0 when none
# exist): dispatch.json, the gate-train records (gate-last.txt, train-green.txt), the
# per-train ledger <state>/trains/ (ticket #251: a multi-branch merge rewrites its ledger
# entry per merged branch, so each merged branch resets the streak — pre-fix the set did
# not follow the ledger and false-fired against a healthy merge), reports/ (the directory
# AND every file it holds — in-place edits move the file mtime, additions/removals move
# the dir's) and the gate leg logs logs/train-*.log (ticket #249: a synchronous gate run
# writes them leg by leg, so any in-progress gate keeps resetting the streak — pre-fix the
# triad could not see them and false-fired against every train).
# The deliberately loop-side proxy (ticket #157): daemon-observable without session
# internals. The logs dir resolves through dl_logs_dir — the SAME resolution gate-train.sh
# writes through (it honours a configured logs_dir); a dir that does not resolve or exist
# contributes nothing (the daemon never dies on it).
watch_artifact_ms() {
  local d t dir logs best=0 f m
  # The SESSION's reports folder (spec 2026-12-10-state-dir-variables §4.1); a folder that
  # does not resolve reads as the default (the daemon never dies on it).
  d=$(dl_reports_dir 2>/dev/null) || d="$DL_STATE/reports"
  # The per-train ledger dir (ticket #251), resolved through the SAME helper gate-train.sh
  # writes its entries through.
  t=$(dl_trains_dir 2>/dev/null) || t="$DL_STATE/trains"
  for f in "$DL_STATE/dispatch.json" "$DL_STATE/gate-last.txt" "$DL_STATE/train-green.txt" "$d" "$t"; do
    [ -e "$f" ] || continue
    m=$(stat -c %Y "$f" 2>/dev/null || true)
    case "$m" in '' | *[!0-9]*) : ;; *) [ $((m * 1000)) -gt "$best" ] && best=$((m * 1000)) ;; esac
  done
  # Every file under reports/ and trains/: an in-place edit moves the file mtime;
  # additions and removals move the dirs' own mtimes (covered in the loop above).
  for dir in "$d" "$t"; do
    [ -d "$dir" ] || continue
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      m=$(stat -c %Y "$f" 2>/dev/null || true)
      case "$m" in '' | *[!0-9]*) : ;; *) [ $((m * 1000)) -gt "$best" ] && best=$((m * 1000)) ;; esac
    done < <(find "$dir" -maxdepth 1 -type f 2>/dev/null)
  done
  # The gate leg logs (ticket #249): ONLY the train-*.log pattern — an unrelated write
  # under logs/ (a judge log, a stray) must never mask a real zero-progress spin.
  logs=$(dl_logs_dir 2>/dev/null) || logs=""
  if [ -n "$logs" ] && [ -d "$logs" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      m=$(stat -c %Y "$f" 2>/dev/null || true)
      case "$m" in '' | *[!0-9]*) : ;; *) [ $((m * 1000)) -gt "$best" ] && best=$((m * 1000)) ;; esac
    done < <(find "$logs" -maxdepth 1 -type f -name 'train-*.log' 2>/dev/null)
  fi
  printf '%s' "$best"
}

# watch_children NOW BOUND_MS: prints "inflight over" — the dispatch entries that read
# running with a LIVE pid (the board's in-flight rule); "over" counts the ones past
# BOUND_MS (0 = the bound is disabled, none over). Soft read: missing/corrupt state is
# "no children" (history is lossy — never a false triad miss). jq first, python3 second.
watch_children() {
  local now=$1 bound_ms=$2 lines="" p s inf=0 over=0 age
  if [ -f "$DL_STATE/dispatch.json" ]; then
    if dl_have_jq; then
      lines=$(jq -r 'to_entries[]
        | select(((.value | type) == "object") and ((.value.status? // "") == "running"))
        | [ ((.value.pid? // 0) | if type == "number" then . else 0 end),
            ((.value.startedAt? // 0) | if type == "number" then . else 0 end) ]
        | @tsv' "$DL_STATE/dispatch.json" 2>/dev/null || true)
    else
      lines=$(python3 -I - "$DL_STATE/dispatch.json" 2>/dev/null <<'PY' || true
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
if not isinstance(d, dict):
    sys.exit(0)
def num(v):
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        return 0
    return int(v)
for e in d.values():
    if isinstance(e, dict) and e.get("status") == "running":
        print(f"{num(e.get('pid'))}\t{num(e.get('startedAt'))}")
PY
      )
    fi
  fi
  while IFS=$'\t' read -r p s; do
    case "$p" in '' | *[!0-9]*) continue ;; esac
    lv_pid_alive "$p" || continue
    inf=$((inf + 1))
    case "$s" in
      '' | *[!0-9]*) : ;;
      *)
        age=$((now - s)); [ "$age" -lt 0 ] && age=0
        [ "$bound_ms" -gt 0 ] && [ "$age" -gt "$bound_ms" ] && over=$((over + 1))
        ;;
    esac
  done <<<"$lines"
  printf '%s %s' "$inf" "$over"
}

# stall_write ART_MS STREAK: the zero-progress streak state (<state>/watch-stall.json),
# atomic tmp+rename (the extension's writeState pattern). The daemon is the writer; a
# racing one-shot costs at most one tick of bookkeeping — the wall axis caps any damage.
stall_write() {
  printf '{"schema":1,"artifactMs":%s,"streak":%s}\n' "$1" "$2" >"$stall_state.tmp.$$" 2>/dev/null \
    && mv -f "$stall_state.tmp.$$" "$stall_state" 2>/dev/null || true
}

# report_check NOW PID REPORTS — the report-landing wake (ticket #133). One wake intent
# per uncollected report (ticket #163: the intents queue in the inbox, one per report).
# Dedupe: per report (per key+generation, the REPORT n= t= ledger in the
# watch log — an unqueued report retries, a queued one never repeats) AND the
# shared 3600 s wall axis (a WAKE/WEDGE inside the window suppresses it for the tick).
# rc contribution: 0 (nothing due or all ledgred), 6 (due but no live session to target —
# the existing row, with the kill-and-resume fallback printed).
report_check() {
  local now=$1 pid=$2 reports=$3
  local rk rr rs rt rid last lw ok ntt msg newlines due_keys rta landed tab=$'\t'
  # Wall axis: a safety wake within the last 3600 s suppresses report wakes for the tick.
  lw=$(lv_last_wake_ts "$log")
  if [ "$lw" -gt 0 ] && [ $((now - lw)) -lt "$WAKE_DEDUPE_WALL_MS" ]; then
    while IFS=$'\t' read -r rk rr rs rt; do
      [ -n "$rk" ] && wlog "$now" "REPORT-SKIP n=$rk recent"
    done <<<"$reports"
    echo "watch: report(s) due but suppressed (last WAKE/WEDGE < 3600 s ago)"
    return 0
  fi
  # Split the due list: already-delivered (ledgred) vs new. All-delivered is a clean no-op.
  newlines=""
  while IFS=$'\t' read -r rk rr rs rt; do
    [ -n "$rk" ] || continue
    last=$(lv_last_report_ts "$log" "$rk" "$rt")
    if [ "$last" -gt 0 ]; then
      wlog "$now" "REPORT-SKIP n=$rk seen"
    else
      newlines="${newlines}${rk}${tab}${rr}${tab}${rs}${tab}${rt}"$'\n'
    fi
  done <<<"$reports"
  [ -n "$newlines" ] || return 0
  resolve_target "$pid"
  local due_keys=""
  while IFS=$'\t' read -r rk rr rs rt; do
    [ -n "$rk" ] && due_keys="$due_keys $rk"
  done <<<"${newlines%$'\n'}"
  # No live session to target: every due report stays due — the dedupe window does
  # NOT start, so it is retried the next tick a live session exists. Same fallback +
  # rc 6 the other wakes use.
  if [ -z "$LV_TARGET_PID" ]; then
    for rk in $due_keys; do wlog "$now" "REPORT-NO-TARGET n=$rk"; done
    lv_no_target_fallback "$pid"
    return 6
  fi
  ok=0; ntt=0
  while IFS=$'\t' read -r rk rr rs rt; do
    [ -n "$rk" ] || continue
    case "$rk" in '' | *[!0-9]*) rid="$rk" ;; *) rid="#$rk" ;; esac
    # The landed-age token (ticket #252): the generation's age at compose time. The scan
    # pins t to an integer-ms generation on both readers, so the arithmetic is safe.
    rta=$((now - rt)); [ "$rta" -lt 0 ] && rta=0
    landed=" (landed $(lv_human_dur "$rta") ago)"
    msg="REPORT LANDED [seq=__SEQ__] (multipi-watch): ${rid} ${rr} -> ${rs}${landed} — run devloop_status to collect it (act in this turn)."
    # One intent per report: the inbox holds them independently (multiple reports queue,
    # one intent each), so no append-ordering hazard exists on this channel.
    if lv_write_intent report "$msg" >/dev/null; then
      wlog "$now" "REPORT n=$rk t=$rt"
      ok=1
    else
      wlog "$now" "REPORT-NO-TARGET n=$rk"
      ntt=1
    fi
  done <<<"${newlines%$'\n'}"
  if [ "$ntt" = 1 ]; then
    lv_no_target_fallback "$pid"
    return 6
  fi
  [ "$ok" = 1 ] && echo "watch: queued REPORT wake intent(s) for pid ${LV_TARGET_PID}"
  return 0
}

# stall_check NOW PID STREAK KIDS ART_MS: the zero-progress stall wake (ticket #157).
# Same channel as the safety wakes (resolve_target + one queued intent — ticket #163).
# rc contribution: 0 (queued, or wall-suppressed — a recent
# WAKE/WEDGE line holds the shared 3600 s window), 6 (due but no live session to target —
# the existing row with the kill-and-resume fallback printed; the window does NOT
# start, so a dead session retries next tick, exactly like an unqueued report).
# A queued wake ledgers as a WAKE line, so the wall axis sees it in BOTH directions.
stall_check() {
  local now=$1 pid=$2 streak=$3 kids=$4 art_ms=$5
  local lw kids_txt art_age msg
  lw=$(lv_last_wake_ts "$log")
  if [ "$lw" -gt 0 ] && [ $((now - lw)) -lt "$WAKE_DEDUPE_WALL_MS" ]; then
    wlog "$now" "STALL-SKIP recent ticks=$streak"
    echo "watch: zero-progress wake suppressed (last wake < 3600 s ago)"
    return 0
  fi
  if [ "$art_ms" -gt 0 ]; then
    art_age=$((now - art_ms)); [ "$art_age" -lt 0 ] && art_age=0
    art_age="$(lv_human_dur "$art_age") ago"
  else
    art_age="never"
  fi
  case "$kids" in 1) kids_txt="1 child" ;; *) kids_txt="${kids} children" ;; esac
  msg="ZERO-PROGRESS STALL [seq=__SEQ__] (multipi-watch): no loop state progress for ${streak} ticks — last artifact move ${art_age}, ${kids_txt} in flight. If nothing is advancing, say so and break the stall (abort/retry or re-dispatch)."
  resolve_target "$pid"
  if [ -z "$LV_TARGET_PID" ]; then
    wlog "$now" "STALL-NO-TARGET ticks=$streak"
    lv_no_target_fallback "$pid"
    return 6
  fi
  if ! lv_write_intent stall "$msg" >/dev/null; then
    wlog "$now" "STALL-NO-TARGET ticks=$streak"
    lv_no_target_fallback "$pid"
    return 6
  fi
  wlog "$now" "WAKE stall ticks=$streak kids=$kids"
  echo "watch: queued STALL wake intent (pid ${LV_TARGET_PID})"
  return 0
}

# inbox_housekeeping — the inbox's daemon-side duties (ticket #163), run on EVERY check
# (any rc path): INFORMATIONAL ONLY, it never changes the one-shot rc.
#   1. TTL sweep: an intent older than MULTIPI_WAKE_INBOX_TTL_MS is expired and REMOVED
#      (accumulation is bounded even when nothing consumes) — ledgered INBOX-EXPIRED.
#   2. WAKE-DEAD escalation (the #162 half): the OLDEST pending intent is older than
#      MULTIPI_WAKE_INBOX_GRACE_MS and the session's heartbeat (max of lastTickAt /
#      lastEventAt — a live session advances it every 15 s) has NOT advanced past the
#      intent's arrival ⇒ the target is dead or wedged: `WAKE-DEAD session=<pid>` +
#      the kill-and-resume hint, once per session per 3600 s (ledger: watch.log).
# Best-effort by design: no sidecar ⇒ no heartbeat to judge ⇒ no escalation (the sweep
# still runs). A corrupt/unparseable intent is skipped (the scan's soft read).
inbox_housekeeping() {
  local now f ipath iseq iskind ica age sc pid hb oldest_seq="" oldest_ca=0 oldest_age=0
  now=$(lv_now) || return 0
  [ -d "$DL_STATE/wake-inbox" ] || return 0
  while IFS=$'\t' read -r ipath iseq iskind ica; do
    [ -n "$ipath" ] || continue
    case "$ica" in '' | *[!0-9]*) continue ;; esac
    age=$((now - ica)); [ "$age" -lt 0 ] && age=0
    if [ "$age" -gt "$inbox_ttl" ]; then
      rm -f "$ipath"
      wlog "$now" "INBOX-EXPIRED kind=$iskind seq=$iseq"
      continue
    fi
    if [ "$age" -gt "$inbox_grace" ] && [ -z "$oldest_seq" ]; then
      oldest_seq=$iseq
      oldest_ca=$ica
      oldest_age=$age
    fi
  done <<<"$(lv_inbox_scan)"
  [ -n "$oldest_seq" ] || return 0
  sc=$(lv_sidecar)
  { [ -f "$sc" ] && lv_valid "$sc"; } || return 0
  pid=$(lv_num "$sc" pid)
  hb=$(lv_num "$sc" lastTickAt)
  f=$(lv_num "$sc" lastEventAt)
  [ "$f" -gt "$hb" ] && hb=$f
  # The heartbeat has not advanced past the intent's arrival: nothing is consuming.
  [ "$hb" -le "$oldest_ca" ] || return 0
  f=$(lv_last_wakedead_ts "$log" "$pid")
  if [ "$f" -gt 0 ] && [ $((now - f)) -lt "$WAKE_DEDUPE_WALL_MS" ]; then
    return 0
  fi
  wlog "$now" "WAKE-DEAD session=$pid seq=$oldest_seq"
  echo "watch: WAKE-DEAD session=$pid — a $(lv_human_dur "$oldest_age")-old intent is unconsumed and the heartbeat is not advancing"
  lv_no_target_fallback "$pid"
  return 0
}

one_shot() {
  # The inbox housekeeping (TTL sweep + WAKE-DEAD escalation) runs on EVERY check,
  # whatever the core rc — accumulation is bounded and a dead target escalates visibly
  # even when the core is a quiet no-op. It never changes the returned rc.
  inbox_housekeeping || true
  # The pinned one-shot contract (rc 0/4/5/6) is core_check's. When the check reached a
  # live sidecar (rc 0 or 6), the blocked-ticket nudge (ticket #104) then runs: an
  # independent, self-deduped informational check that never changes the returned rc.
  local rc=0
  core_check || rc=$?
  case "$rc" in
    0 | 6) bl_check ;;
  esac
  return "$rc"
}

# watch_stamp: the pidfile version stamp (ticket #149) — the first 16 hex of the sha256
# of the concatenated "<sha256>:<path>" lines of the scripts this daemon actually runs
# (this script + every lib it sources, resolved from the script's own dir). Any change
# to any of the files changes the stamp, so a launcher can verify a live resident runs
# the same code it was started from. The lib list is a GLOB (review round 1): a
# future lib the script sources cannot stay invisible to the stamp; the cost — an
# unrelated lib edit changes the stamp and forces at most one bounded, LOGGED
# restart — is the trade. Ordering is the lexicographic glob, deterministic.
watch_stamp() {
  lv_code_stamp "$scripts_dir/multipi-watch.sh"
}

# lv_watch_daemon PID: 0 iff the process's cmdline (NUL separators -> spaces) carries
# BOTH "multipi-watch.sh" and "--daemon" — the identity a pidfile line must EARN before
# the launcher trusts its pid (ticket #149 review round 1): the daemon dies
# abnormally (OOM/SIGKILL leaves the pidfile line) and the kernel may recycle the pid
# to an innocent process; such a line is stale and must be swept (pidfile removed,
# acquire) — never TERMed. It reads the command line, not what runs — best effort by
# design; an unreadable or non-matching cmdline is "not a watch daemon" (the sweep,
# same as a dead line).
lv_watch_daemon() {
  local cmd
  cmd=$(tr '\0' ' ' <"/proc/$1/cmdline" 2>/dev/null) || return 1
  case "$cmd" in
    *multipi-watch.sh*--daemon* | *--daemon*multipi-watch.sh*) return 0 ;;
  esac
  return 1
}

# upgrade_wait OLD_PID — poll for the release of a UPGRADE-replaced resident: the pid
# dies or the pidfile disappears. Step MULTIPI_WATCH_UPGRADE_STEP_MS (default 5000),
# capped at MULTIPI_WATCH_UPGRADE_CAP_MS (default 120000 = 2x the 60 s interval — the
# old daemon's TERM trap is deferred until its in-flight sleep returns, so the cap must
# absorb one full interval). rc 0 = released; 1 = cap hit.
upgrade_wait() {
  local old=$1 step_ms cap_ms slept=0 tick
  step_ms=$(int_or "${MULTIPI_WATCH_UPGRADE_STEP_MS:-}" 5000)
  cap_ms=$(int_or "${MULTIPI_WATCH_UPGRADE_CAP_MS:-}" 120000)
  tick="$(printf '%d.%03d' $((step_ms / 1000)) $((step_ms % 1000)))"
  while :; do
    lv_pid_alive "$old" || return 0
    [ -f "$pidfile" ] || return 0
    [ "$slept" -ge "$cap_ms" ] && return 1
    sleep "$tick"
    slept=$((slept + step_ms))
  done
}

# upgrade_replace OLD_PID — the UPGRADE line, TERM to the old resident, the bounded
# wait; the pidfile is cleared when the resident releases it. rc 0 = released (the
# caller acquires); rc 1 = cap hit (UPGRADE-TIMEOUT logged, the caller exits 4 — the
# single-instance invariant, never two daemons).
upgrade_replace() {
  local old=$1 nw rc
  nw=$(lv_now 2>/dev/null || date +%s%3N)
  wlog "$nw" "UPGRADE old=${old} new-hash=${my_stamp}"
  kill -TERM "$old" 2>/dev/null || true
  rc=0
  upgrade_wait "$old" || rc=1
  if [ "$rc" = 0 ]; then rm -f "$pidfile"; else
    nw=$(lv_now 2>/dev/null || date +%s%3N)
    wlog "$nw" "UPGRADE-TIMEOUT old=${old}"
  fi
  return "$rc"
}

if [ "$daemon" = 1 ]; then
  # MULTIPI_WATCH_UPGRADE_STEP_MS=0 is refused before ANY side effect (pidfile, TERM,
  # log): a zero step never advances the cap, so the launcher would spin on
  # `sleep 0.000` forever. Usage class, exactly like `--interval 0` — rc 4
  # (ticket #149 review round 1).
  case "$(int_or "${MULTIPI_WATCH_UPGRADE_STEP_MS:-}" 5000)" in
    0) echo "multipi-watch: MULTIPI_WATCH_UPGRADE_STEP_MS must be a positive integer ms" >&2; exit 4 ;;
  esac
  pidfile="$DL_STATE/watch.pid"
  my_stamp=$(watch_stamp)
  if [ -f "$pidfile" ]; then
    old=$(cat "$pidfile" 2>/dev/null || true)
    # "<pid>\t<16-hex>"; a numeric-only line is the LEGACY form (stamp UNKNOWN);
    # anything else is corrupt.
    case "$old" in
      *$'\t'*) old_pid="${old%%$'\t'*}"; old_hash="${old#*$'\t'}" ;;
      *)       old_pid="$old";          old_hash="legacy" ;;
    esac
    case "$old_pid" in
      '' | *[!0-9]*) rm -f "$pidfile" ;;   # corrupt line (unchanged)
      *)
        same_stamped=0
        [[ "$old_hash" =~ ^[0-9a-f]{16}$ ]] && [ "$old_hash" = "$my_stamp" ] && same_stamped=1
        # A pidfile line is trustworthy only if the pid is alive AND its cmdline
        # verifies as a watch daemon: a dead daemon's line is stale, and a REUSED pid
        # (recycled after an abnormal death) belongs to an innocent process we must
        # never TERM — the line is swept like a dead one (ticket #149 review round 1).
        live_verified=0
        lv_pid_alive "$old_pid" && lv_watch_daemon "$old_pid" && live_verified=1
        if [ "$live_verified" = 1 ] && [ "$same_stamped" = 1 ]; then
          echo "multipi-watch: already running (pid ${old_pid})"
          exit 0
        elif [ "$live_verified" = 1 ]; then
          # A live daemon the launcher cannot verify as the same code (legacy unknown
          # stamp or a different stamp): UPGRADE-replace it (header, ticket #149).
          upgrade_replace "$old_pid" || exit 4
        else
          rm -f "$pidfile"                # dead pid — or a live pid that failed identity
        fi
        ;;
    esac
  fi
  printf '%s\t%s\n' "$$" "$my_stamp" >"$pidfile"
  trap 'rm -f "$pidfile"' EXIT
  # A trapped TERM must EXIT: bash runs the handler and CONTINUES otherwise (verified),
  # which would turn every `kill` into a pidfile release with a still-running loop.
  trap 'rm -f "$pidfile"; exit 0' INT TERM
  # The loop: check, sleep, repeat. A failed check is logged, never fatal — the net must
  # outlive the wedge it watches for.
  while :; do
    if ! one_shot >>"$log" 2>&1; then
      # The daemon scopes ITS OWN timestamp: one_shot's `now` is local to the check.
      # #80: a malformed clock already parked its refusal in $log (one_shot's stderr
      # redirect); capturing it a SECOND time here re-emitted the same line onto the
      # daemon's dropped stderr. Drop that redundant emission; the wall-clock fallback
      # keeps the CHECK-FAILED line writing.
      wlog "$(lv_now 2>/dev/null || date +%s%3N)" "CHECK-FAILED"
    fi
    sleep "$interval"
  done
fi

rc=0
one_shot || rc=$?
exit "$rc"
