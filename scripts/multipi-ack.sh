#!/usr/bin/env bash
# multipi-ack.sh — the orchestrator-side report ack (ticket #252).
#
#   scripts/multipi-ack.sh <key>
#
# Books ONE dispatch entry's current terminal generation into the seen ledger
# (<state>/reconcile-seen.json) — the same cursor devloop_status books on collection.
#
# WHY: the watchdog's report-landing wake fires on a terminal entry whose generation is
# absent from the seen ledger. devloop_status books the generation when it collects a
# report. A report collected by DIRECT READ leaves it unbooked. The wake condition keeps
# seeing the entry uncollected. A wall-axis-deferred wake re-fires for a report the
# orchestrator already acted on — the 2026-12-16 echo wakes. Acking after a direct read
# closes the loop at the source: the next watch tick sees the generation booked.
#
# <key> is a dispatch key: a ticket number ("243") or a role key ("review-193"). The
# booked generation is the entry's CURRENT terminal identity — endedAt, or startedAt for
# legacy entries — the same rule as the watcher's scan and the status surface. A running
# entry has no terminal generation yet: it refuses (rc 2).
#
# The ledger write mirrors the extension's ackTerminals discipline: write-only-on-change,
# atomic (tmp+rename) AND serialised under the extension's OWN lock
# (<state>/reconcile-seen.json.lock — the O_EXCL lock ackTerminals takes, state.ts).
# Parallel sessions are the threat model the extension names. A bounded-retry acquisition
# (10 s window, the lockedJson discipline) keeps a concurrent devloop_status ack and this
# CLI ack from interleaving into a lost booking. A CORRUPT seen ledger is refused, never
# rewritten: rewriting it would drop the other entries' bookings and re-fire their wakes.
# Requires python3 (the flat-map merge — the watcher's own JSON-fallback dependency).
#
# Exit codes (contract — docs/SPEC.md §12):
#   0  booked (or already booked — idempotent; an all-known ack rewrites nothing)
#   2  usage or unbookable: no key, unknown key, entry still running, missing or
#      unreadable dispatch state, corrupt seen ledger, or the ledger lock held past the
#      10 s window (nothing is half-written)
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$here/lib/common.sh"

usage() {
  cat <<'EOF'
multipi-ack.sh <key>

Books one dispatch entry's current terminal generation into the seen ledger
(<state>/reconcile-seen.json) — the ack a report collected OUTSIDE devloop_status
(a direct read) would otherwise leave behind. <key> is a dispatch key: "243",
"review-193". Exit: 0 booked (idempotent), 2 usage/unbookable (nothing half-written).
EOF
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac
[ $# -eq 1 ] || dl_die "usage: multipi-ack.sh <key> (see --help)"
KEY=$1
[ -n "$KEY" ] || dl_die "the key must not be empty"

dl_load_config
ST="$DL_STATE/dispatch.json"
SN="$DL_STATE/reconcile-seen.json"
[ -f "$ST" ] || dl_die "no dispatch state at $ST — nothing to ack"
command -v python3 >/dev/null 2>&1 || dl_die "python3 is required to book the ack"

python3 -I - "$ST" "$SN" "$KEY" <<'PY'
import json, os, sys, time

st_path, sn_path, key = sys.argv[1], sys.argv[2], sys.argv[3]


def die(msg):
    print(f"multipi-ack: {msg}", file=sys.stderr)
    sys.exit(2)


try:
    with open(st_path) as f:
        st = json.load(f)
except Exception:
    die(f"the dispatch state at {st_path} is unreadable — nothing to ack")
if not isinstance(st, dict):
    die("the dispatch state is not an object — nothing to ack")
entry = st.get(key)
if not isinstance(entry, dict):
    die(f'no entry "{key}" in the dispatch state — nothing to ack')
if entry.get("status") == "running":
    die(f"entry {key} is still running — it has no terminal generation to book")

# The terminal identity: endedAt, or startedAt for legacy entries (terminalTime in
# state.ts). Anything non-numeric reads as 0 — the watcher scan's own rule.
t = entry.get("endedAt")
if not isinstance(t, (int, float)) or isinstance(t, bool):
    t = entry.get("startedAt")
if not isinstance(t, (int, float)) or isinstance(t, bool):
    t = 0
t = int(t)

# The merge runs under the extension's OWN ledger lock: reconcile-seen.json.lock is the
# O_EXCL lock ackTerminals serialises through (state.ts lockedJson). Its discipline:
# exclusive create, bounded retries, release on exit. A concurrent devloop_status ack and
# this CLI ack must not interleave into a lost booking — one booking lost re-fires that
# report's echo. Ten-second window, 100 ms poll — the lockedJson discipline; on exhaustion
# the ack is unbookable (rc 2) and writes nothing.
lock_path = sn_path + ".lock"
deadline = time.monotonic() + 10.0
while True:
    try:
        fd = os.open(lock_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY)
        break
    except FileExistsError:
        if time.monotonic() >= deadline:
            die(f"the seen ledger lock {lock_path} is held past the 10 s window — another ack is in flight; nothing written")
        time.sleep(0.1)
try:
    os.write(fd, str(os.getpid()).encode())
finally:
    os.close(fd)

try:
    seen = {}
    if os.path.exists(sn_path):
        try:
            with open(sn_path) as f:
                seen = json.load(f)
        except Exception:
            die("the seen ledger is unreadable — refusing to rewrite it (other bookings would be lost)")
        if not isinstance(seen, dict):
            die("the seen ledger is not an object — refusing to rewrite it (other bookings would be lost)")

    if seen.get(key) == t:
        print(f"ack: {key} already booked (generation {t}) — no change")
        sys.exit(0)

    seen[key] = t
    tmp = f"{sn_path}.tmp.{os.getpid()}"
    with open(tmp, "w") as f:
        json.dump(seen, f, indent=2)
        f.write("\n")
    os.replace(tmp, sn_path)
    print(f"ack: {key} booked at generation {t}")
finally:
    # Release OUR lock only — a refusal under a foreign held lock leaves it standing.
    try:
        os.unlink(lock_path)
    except OSError:
        pass
PY
rc=$?
[ "$rc" -eq 0 ] || exit "$rc"