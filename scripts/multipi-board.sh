#!/usr/bin/env bash
# multipi-board.sh — the one-glance operator dashboard (ticket #103): the whole loop on
# ONE screen — header (tracker @ base head, main sync), the last gate result, the
# in-flight children, the open tickets (dl/blocked FIRST, with the blocking question),
# and the blocked ages. A human runs it to decide; it never decides.
#
# Read-only. Sources: `gh issue list` / `gh issue view` / `gh pr list` (labels, titles,
# bodies, comments, PR numbers — the ONLY network this script does), the dispatch state
# file, the last-gate record (<state>/gate-last.txt, written by gate-train.sh; the
# train-green record is the legacy fallback), the spec ledger (ticket #193: rendered only
# when `docs.prd` is set — a visibility line that never touches the rc), and
# `git rev-parse` on LOCAL refs only — it never fetches. It writes nothing.
#
# rc contract (PINNED — mirrored by the smoke matrix, the same posture as
# multipi-status.sh):
#   0  board rendered; nothing needs the human
#   1  board rendered; ≥1 ticket dl/blocked (the human's decision is the bottleneck)
#   2  board rendered; ≥1 in-flight child past its expected bound OR last gate RED OR a
#      wake-inbox intent past its escalation grace (ticket #163: nothing is consuming)
#      (precedence: 2 wins when both hold — a red pipeline shadows the waiting, the
#       same severity order status gives WEDGE over IDLE; the blocked ticket still renders)
#   4  bad usage (any argument) / unreadable state (no git repository) / malformed seam
#
# Graceful degradation: when `gh` is unavailable or unauthenticated, the board renders
# LOCAL-ONLY (state file, gate record, worktrees) and says so — it never hard-fails.
#
# Documented seams:
#   MULTIPI_BOARD_REPO             the tracker slug owner/name (default: the GH_REPO the
#                                  configured origin derives — github.com only — else the
#                                  repository's basename). The seam also pins --repo for
#                                  the gh calls (the fork-trap rule).
#   MULTIPI_BOARD_CHILD_BOUND_MIN  canonical decimal integer MINUTES (a leading zero is
#                                  refused, never read as octal — the #78/#80 rule); the
#                                  expected bound of an in-flight one-shot child (default
#                                  480; 0 = disabled). Past-bound children tag OVER BOUND
#                                  and drive rc 2. (Docs: DECISIONS.md 2026-11-20.)
#   MULTIPI_WAKE_INBOX_GRACE_MS    canonical decimal integer ms; the wake-inbox
#                                  escalation grace (ticket #163, default 120000; the
#                                  same shared seam the watchdog reads — malformed ⇒ the
#                                  silent default, the watch's runtime-threshold posture).
#                                  Pending intents past this age render as pipeline trouble
#                                  and drive rc 2.
#   MULTIPI_BOARD_HOLD_MS          canonical decimal MILLISECONDS: the age past which an
#                                  ACTIVE declared hold (ticket #164, <state>/loop-holds.json)
#                                  renders as a └─ Q: HOLD question line (default 14400000 =
#                                  4h — the blocked-nudge pattern). Malformed ⇒ the silent
#                                  default (the watch's threshold posture): the aged-HOLD
#                                  line is a visibility surface, never a refusal, and the
#                                  rc contract is untouched by holds.
set -u
scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$scripts_dir/lib/common.sh"
# shellcheck source=lib/liveness.sh
. "$scripts_dir/lib/liveness.sh"

[ $# -eq 0 ] || { echo "usage: scripts/multipi-board.sh (no arguments)" >&2; exit 4; }
dl_load_config
[ -n "${DL_ROOT:-}" ] || { echo "multipi-board: not inside a git repository" >&2; exit 4; }
# #78/#80 discipline: a leading-zero bound passes the digit gate, then bash honours it as
# octal — refuse non-canonical decimals instead of honouring a typo.
bound=${MULTIPI_BOARD_CHILD_BOUND_MIN:-480}
case "$bound" in '' | *[!0-9]* | 0[0-9]*) echo "multipi-board: MULTIPI_BOARD_CHILD_BOUND_MIN must be a canonical decimal integer minutes" >&2; exit 4 ;; esac
bound_ms=$((bound * 60 * 1000))
inbox_grace=$(int_or "${MULTIPI_WAKE_INBOX_GRACE_MS:-}" 120000)
# #164: the aged-hold threshold — malformed reads as the silent default (the runtime-
# threshold posture; a threshold seam never refuses — only usage and unreadable state do).
hold_ms=${MULTIPI_BOARD_HOLD_MS:-14400000}
case "$hold_ms" in '' | *[!0-9]*) hold_ms=14400000 ;; esac
now=$(date +%s%3N)

# --- tracker slug: the seam wins, the origin-derived pin next, the basename last ---
repo=${MULTIPI_BOARD_REPO:-${GH_REPO:-$DL_REPO}}
[ -n "${MULTIPI_BOARD_REPO:-}" ] && export GH_REPO="$MULTIPI_BOARD_REPO"

# --- header: repo @ local base head (main synced | behind N | ahead) ---------------
local_head=$(git -C "$DL_ROOT" rev-parse -q --verify "refs/heads/$DL_BASE" 2>/dev/null || true)
remote_head=$(git -C "$DL_ROOT" rev-parse -q --verify "refs/remotes/$DL_REMOTE/$DL_BASE" 2>/dev/null || true)
sha=$(git -C "$DL_ROOT" rev-parse --short "${local_head:-HEAD}" 2>/dev/null || printf '?')
if [ -n "$local_head" ] && [ -n "$remote_head" ]; then
  behind=$(git -C "$DL_ROOT" rev-list --count "${local_head}..${remote_head}" 2>/dev/null || printf '0')
  ahead=$(git -C "$DL_ROOT" rev-list --count "${remote_head}..${local_head}" 2>/dev/null || printf '0')
  if [ "$behind" -eq 0 ] && [ "$ahead" -eq 0 ]; then mainbit="(main synced)"
  elif [ "$behind" -eq 0 ]; then mainbit="(main ahead $ahead)"
  elif [ "$ahead" -eq 0 ]; then mainbit="(main behind $behind)"
  else mainbit="(main behind $behind, $ahead ahead)"; fi
else
  mainbit="(remote ref not fetched)"
fi
echo "multipi board — $repo @ $sha $mainbit"

# --- gh availability: unavailable OR unauthenticated ⇒ local-only, never hard-fail --
have_gh=0
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then have_gh=1; fi
if [ "$have_gh" -ne 1 ]; then
  echo "⚠ gh unavailable — local only (state file, gate record, worktrees); the tracker view is skipped"
fi

# --- last gate: gate-last.txt (ticket #103) with the train-green record as fallback -
# Extended by ticket #176: the gate line grows a `train:` suffix naming each branch and its
# stage (red = rode the last red train; green = gated, awaiting merge; merged = squashed in).
gate_red=0
gate_line="gate: never run"
gl="$DL_STATE/gate-last.txt"
gres=""; gts=""; gdet=""; gdir=""; gbr=""
if [ -f "$gl" ]; then
  read -r f_res f_ts f_det f_dir f_br _ <"$gl" || true
  gres=${f_res#result=}
  gts=${f_ts#ts=}
  gdet=${f_det#detail=}
  gdir=${f_dir#logdir=}
  gbr=${f_br#branches=}
fi
case "$gts" in '' | *[!0-9]*) gts="" ;; esac
case "$gres" in green | red) : ;; *) gres="" ;; esac
if [ "$gres" = green ] && [ -n "$gts" ]; then
  gage=$((now - gts)); [ "$gage" -lt 0 ] && gage=0
  latest=$(find "$gdir" -maxdepth 1 -name 'train-*.log' -printf '%T@ %p\n' 2>/dev/null | sort -rn | sed -n 1p | cut -d' ' -f2-)
  gate_line="gate: GREEN $(lv_human_dur "$gage") (${latest:-${gdir:-logs}})"
elif [ "$gres" = red ] && [ -n "$gts" ]; then
  gage=$((now - gts)); [ "$gage" -lt 0 ] && gage=0
  gate_red=1
  gate_line="gate: RED $(lv_human_dur "$gage") — ${gdet:--}"
elif [ ! -f "$gl" ] && [ -f "$(dl_train_file)" ]; then
  # A train that predates the last-gate artifact: its GREEN record stands in.
  tm=$(stat -c %Y "$(dl_train_file)" 2>/dev/null || printf '0')
  tg=$((now - tm * 1000)); [ "$tg" -lt 0 ] && tg=0
  gate_line="gate: GREEN $(lv_human_dur "$tg") ($(dl_train_file))"
  gres=green   # the record stands in for a missing artifact — stage logic reads it as green
fi
# --- train stage (ticket #176): the branches of the current/last train and their stage -----
# Source: the branches= field of gate-last.txt (any result); a green record without the field
# (pre-#176 legacy) falls back to the train-green file's branch column. Stage per branch:
# red = last gate RED; green = gated, awaiting merge; merged = squashed (train record state).
train_branches=$gbr
if [ -z "$train_branches" ] && [ "$gres" = green ] && [ -f "$(dl_train_file)" ]; then
  train_branches=$(awk '{printf "%s%s", sep, $1; sep=","}' "$(dl_train_file)")
fi
# Partial-merge window (#266): since ticket #251 the merge writes per-branch progress on the
# train's LEDGER entry (<state>/trains/<ts>-<key>.txt) and consumes the global slot only when
# the FULL merge completes — during a multi-branch window the slot still carries the gate-time
# pending rows, and staging from it announces a merged branch as "awaiting merge". Stage each
# branch from the newest entry whose branch SET equals the staged set when one exists (the
# ts-prefixed name sorts chronologically, so the glob's last match is the newest; the branch
# set — not #251's order-sensitive pending-row match — keeps another train's entry from
# bleeding in); the slot answers otherwise (pre-ledger trains, completed merges).
# Display-only: the rc contract is untouched. The path is #251's dl_trains_dir literal — the
# helper does not exist pre-#251, and the board must run on both sides of that merge.
tb_entry=""
if [ -d "$DL_STATE/trains" ]; then
  tb_want=$(tr ',' '\n' <<<"$train_branches" | sed '/^[[:space:]]*$/d' | sort -u)
  if [ -n "$tb_want" ]; then
    for tf in "$DL_STATE"/trains/*.txt; do
      [ -f "$tf" ] || continue
      [ "$(awk 'NF {print $1}' "$tf" | sort -u)" = "$tb_want" ] || continue
      tb_entry=$tf
    done
  fi
fi
if [ -n "$train_branches" ]; then
  # Post-merge inference: a GREEN gate record with train-green.txt ABSENT means the last
  # train was FULLY MERGED — merge-train.sh deletes the record only at the end of the
  # full-merge path. Staging it =green would re-announce every merged branch as "awaiting
  # merge" until the next train. HONEST LIMIT (review-176 round 3): gate-train.sh ALSO
  # deletes the record at ITS start, and a gate killed in the window between (stacking +
  # heavy checks — minutes; OOM-killed gate children are this project's documented failure
  # mode) leaves the same artifact shape as a full merge. So the deletion alone is not
  # proof: per branch, the LOCAL remote-tracking ref discriminates — merge-train.sh removes
  # the branch from origin after the squash (merge.delete_branch, default true), so a still-
  # resolving refs/remotes/$DL_REMOTE/<branch> means NOT merged => stage =green (awaiting
  # merge, the truthful state); only a vanished ref infers =merged. Best effort by design
  # (the board never fetches): delete_branch=false keeps refs after merging and a stale
  # unpruned ref reads unmerged — both render the conservative =green, never a false merged.
  tb_no_record=0
  if [ "$gres" = green ] && [ ! -f "$(dl_train_file)" ]; then tb_no_record=1; fi
  train_list=""; tb_old_ifs=$IFS; IFS=','
  for tb in $train_branches; do
    IFS=$tb_old_ifs
    [ -n "$tb" ] || continue
    tb_stage=red
    if [ "$gres" = green ]; then
      if [ "$tb_no_record" = 1 ]; then
        if git -C "$DL_ROOT" rev-parse -q --verify "refs/remotes/$DL_REMOTE/$tb" >/dev/null 2>&1; then
          tb_stage=green   # the branch is still on origin — not merged (killed gate or unpushed)
        else
          tb_stage=merged  # ref gone: deleted by merge-train.sh after the squash
        fi
      else
        tb_stage=green
        tb_src=$(dl_train_file)
        [ -n "$tb_entry" ] && tb_src=$tb_entry
        tb_st=$(awk -v b="$tb" '$1 == b {print $4}' "$tb_src" 2>/dev/null)
        [ "$tb_st" = merged ] && tb_stage=merged
      fi
    fi
    train_list="${train_list:+$train_list, }$tb=$tb_stage"
  done
  IFS=$tb_old_ifs
  [ -n "$train_list" ] && gate_line="$gate_line — train: $train_list"
fi
echo "$gate_line"

# --- wake inbox: the daemon's undelivered wakes (ticket #163) — pending is normal traffic,
#     PAST-GRACE is pipeline trouble (a session should be consuming): it drives rc 2 -----
inbox_pending=0
inbox_past=0
while IFS=$'\t' read -r _ib_path _ib_seq _ib_kind ib_ca; do
  [ -n "${_ib_path:-}" ] || continue
  case "$ib_ca" in '' | *[!0-9]*) continue ;; esac
  inbox_pending=$((inbox_pending + 1))
  ib_age=$((now - ib_ca)); [ "$ib_age" -lt 0 ] && ib_age=0
  [ "$ib_age" -gt "$inbox_grace" ] && inbox_past=$((inbox_past + 1))
done <<<"$(lv_inbox_scan)"
if [ "$inbox_pending" -gt 0 ]; then
  echo "wake-inbox: $inbox_pending pending wake(s) ($inbox_past past grace — a live session consumes these; past-grace means none is)"
fi

# --- dispatch-state readers (fail-soft: a corrupt file reads as EMPTY, not error) ---
# dkeys FILE: the entry keys, one per line.  djf FILE KEY FIELD: one field of an entry
# ("" when absent). jq first, python3 second — the common.sh dependency rule.
dkeys() {
  local f=$1
  if [ -z "${MULTIPI_NO_JQ:-}" ] && command -v jq >/dev/null 2>&1; then
    jq -r 'keys_unsorted[]' "$f" 2>/dev/null
  else
    python3 -I -c 'import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
if isinstance(d, dict):
    for k in d:
        print(k)' "$f" 2>/dev/null
  fi
}
djf() {
  local f=$1 k=$2 fld=$3
  if [ -z "${MULTIPI_NO_JQ:-}" ] && command -v jq >/dev/null 2>&1; then
    jq -r --arg k "$k" --arg f "$fld" \
      '.[$k] as $e | select(type == "object") | ($e[$f] // empty) | if type == "string" then . else tojson end' "$f" 2>/dev/null
  else
    python3 -I -c 'import json, sys
try:
    v = json.load(open(sys.argv[1])).get(sys.argv[2])
except Exception:
    sys.exit(0)
if not isinstance(v, dict):
    sys.exit(0)
x = v.get(sys.argv[3])
if x is None:
    sys.exit(0)
print(x if isinstance(x, str) else json.dumps(x))' "$f" "$k" "$fld" 2>/dev/null
  fi
}

# hrows FILE: hold-registry candidates, one per line, pipe-separated fields:
# tickets (comma-joined) | reason | heldAt (numeric or "") | blocker (numeric or "").
# A missing/corrupt file or a non-array document reads as NO holds (the extension's
# reader contract: a broken registry never fabricates a hold). An entry is emitted ONLY
# when the GATE's parseLoopHolds accepts it — non-empty list of positive-integer tickets,
# a string reason, a finite heldAt ≥ 0, a positive-integer blocker — applied identically
# in BOTH backends, so the board and the gate (and the two backends) can never disagree
# about what a hold is (review #164 round 1 SHOULD FIX 1: the jq backend once rendered
# `#-1, #2.5` the gate refuses, and python dropped the entry outright).
hrows() {
  local f=$1
  if [ -z "${MULTIPI_NO_JQ:-}" ] && command -v jq >/dev/null 2>&1; then
    jq -r 'def posint: (type == "number") and (floor == .) and (. > 0);
      if type == "array" then .[] else empty end
      | select(type == "object")
      | select((.tickets | type) == "array" and (.tickets | length) > 0)
      | select(.tickets | map(posint) | all)
      | select((.reason | type) == "string")
      | select((.heldAt | type) == "number" and (.heldAt >= 0))
      | select(.blocker | posint)
      | select((has("until") | not) or .until == "closed")
      | [((.tickets | map(tostring) | join(","))),
         (.reason | gsub("[\n\r|]"; " ")),
         ((.heldAt | if floor == . then floor else . end) | tostring),
         (.blocker | tostring),
         (.until // "")]
      | join("|")' "$f" 2>/dev/null
  else
    python3 -I -c 'import json, math, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
if not isinstance(d, list):
    sys.exit(0)
def posint(x):
    return isinstance(x, int) and not isinstance(x, bool) and x > 0
for e in d:
    if not isinstance(e, dict):
        continue
    t = e.get("tickets")
    if not isinstance(t, list) or not t or not all(posint(x) for x in t):
        continue
    r = e.get("reason")
    if not isinstance(r, str):
        continue
    h = e.get("heldAt")
    if not isinstance(h, (int, float)) or isinstance(h, bool) or not math.isfinite(h) or h < 0:
        continue
    b = e.get("blocker")
    if not posint(b):
        continue
    u = e.get("until", "")
    if u not in ("", "closed"):
        continue
    r = r.replace("\n", " ").replace("\r", " ").replace("|", " ")
    hs = str(int(h)) if isinstance(h, int) or h.is_integer() else repr(h)
    print(",".join(str(x) for x in t) + "|" + r + "|" + hs + "|" + str(b) + "|" + u)' "$f" 2>/dev/null
  fi
}

# obrows CONFIG DISPATCH: one line per over-budget entry (ticket #208): the entry's
# ROLE when its persisted report word count exceeds its role's budget. The budget
# resolution mirrors config.ts's parseProseBlock (#417): an absent, null or otherwise
# non-object prose block = NO budget — the off default grants none, so stale pre-flip
# counts never flag on an upgraded project; a prose OBJECT without a usable
# report_words = the default map; an explicit report_words map REPLACES the default.
# The default mirrors DEFAULT_PROSE_REPORT_WORDS in extension/src/config.ts — keep the
# two in step. A corrupt config or dispatch file reads as NO over-budget entries (the
# board's fail-soft posture: a dashboard line never hard-fails).
obrows() {
  local conf=$1 df=$2
  local def='{"implementer":400,"code-reviewer":600,"verifier":600,"analyst":800}'
  if [ -z "${MULTIPI_NO_JQ:-}" ] && command -v jq >/dev/null 2>&1; then
    # A missing, empty or malformed config reads as {} — the board's default posture
    # (cfg()'s json_get answers empty on a parse failure); the python fallback does
    # the same, so the two backends never disagree on a corrupt config.
    local cfgjson
    cfgjson=$(cat "$conf" 2>/dev/null || true)
    printf '%s' "$cfgjson" | jq -e type >/dev/null 2>&1 || cfgjson='{}'
    jq -r --argjson def "$def" --argjson cfg "$cfgjson" '
      def budgets:
        ($cfg.prose) as $p
        | if ($p | type) == "object" then
            ($p.report_words) as $rw | if ($rw | type) == "object" then $rw else $def end
          else {} end;
      budgets as $b
      | (if type == "object" then . else {} end)
      | to_entries[]
      | select(.value | type == "object")
      | .value as $e
      | ($e.reportWords) as $w
      | select(($w | type) == "number")
      | ($e.role // "") as $r
      | ($b[$r]) as $bud
      | select(($bud | type) == "number")
      | select(($bud | floor) == $bud and $bud >= 1 and $w > $bud)
      | $r' "$df" 2>/dev/null
  else
    python3 -I -c 'import json, sys
DEF = {"implementer": 400, "code-reviewer": 600, "verifier": 600, "analyst": 800}
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
if not isinstance(d, dict):
    sys.exit(0)
try:
    cfg = json.load(open(sys.argv[2]))
except Exception:
    cfg = {}
if not isinstance(cfg, dict):
    cfg = {}
p = cfg.get("prose")
if isinstance(p, dict):
    rw = p.get("report_words")
    budgets = rw if isinstance(rw, dict) else DEF
else:
    budgets = {}
for e in d.values():
    if not isinstance(e, dict):
        continue
    w = e.get("reportWords")
    if not isinstance(w, (int, float)) or isinstance(w, bool):
        continue
    r = e.get("role", "")
    b = budgets.get(r)
    if isinstance(b, int) and not isinstance(b, bool) and b >= 1 and w > b:
        print(r)' "$df" "$conf" 2>/dev/null
  fi
}

# --- in-flight children: running entries whose pid is alive -------------------------
df="$DL_STATE/dispatch.json"
# Implementer capacity (ticket #287): implementers.max, falling back to heavy.slots (the
# pre-split capacity), then the 2 default. heavy.sh keeps heavy.slots for heavy jobs alone.
slots=$(cfg implementers.max "$(cfg heavy.slots 2)")
over_any=0
inflight_n=0
ifl_num=""; ifl_dur=""; ifl_role=""; ifl_over=""; ifl_kv=""
dkeys_list=""
[ -f "$df" ] && dkeys_list=$(dkeys "$df" || true)
for k in $dkeys_list; do
  status=$(djf "$df" "$k" status)
  [ "$status" = running ] || continue
  pid=$(djf "$df" "$k" pid)
  case "$pid" in '' | *[!0-9]*) continue ;; esac
  lv_pid_alive "$pid" || continue
  st0=$(djf "$df" "$k" startedAt)
  role=$(djf "$df" "$k" role); [ -n "$role" ] || role="?"
  dur="?"; over=0
  case "$st0" in
    '' | *[!0-9]*) : ;;
    *)
      age=$((now - st0)); [ "$age" -lt 0 ] && age=0
      dur=$(lv_human_dur "$age")
      if [ "$bound_ms" -gt 0 ] && [ "$age" -gt "$bound_ms" ]; then over=1; over_any=1; fi
      ;;
  esac
  inflight_n=$((inflight_n + 1))
  ifl_num="$ifl_num $k"
  ifl_dur="$ifl_dur $dur"
  ifl_role="$ifl_role $role"
  ifl_over="$ifl_over $over"
  ifl_kv="$ifl_kv $k:$dur"
done
if [ "$inflight_n" -eq 0 ]; then
  echo "in-flight: none"
else
  # Role census in first-seen order: "2/2 implementers" (implementers carry the capacity
  # from implementers.max, like dispatch) or "2 children (1 implementer, 1 analyst)" mixed.
  role_names=""
  for r in $ifl_role; do
    case " $role_names " in *" $r "*) : ;; *) role_names="$role_names $r" ;; esac
  done
  single=${role_names# }
  case "$single" in
    *" "*)
      bits=""
      for r in $single; do
        c=0
        for rr in $ifl_role; do [ "$rr" = "$r" ] && c=$((c + 1)); done
        [ "$c" -eq 1 ] && bit="$c $r" || bit="$c ${r}s"
        bits="${bits:+$bits, }$bit"
      done
      prefix="$inflight_n children ($bits)"
      per_role=1
      ;;
    implementer) prefix="$inflight_n/$slots implementers"; per_role=0 ;;
    *)
      if [ "$inflight_n" -eq 1 ]; then prefix="$inflight_n $single"
      else prefix="$inflight_n ${single}s"; fi
      per_role=0
      ;;
  esac
  items=""
  xd="$ifl_dur"; xo="$ifl_over"; xr="$ifl_role"
  for k in $ifl_num; do
    xd=${xd# }; d=${xd%% *}; xd=${xd#* }
    xo=${xo# }; o=${xo%% *}; xo=${xo#* }
    xr=${xr# }; r=${xr%% *}; xr=${xr#* }
    bit="$d"
    [ "$o" = 1 ] && bit="$d, OVER BOUND"
    [ "$per_role" = 1 ] && bit="$r $bit"
    items="${items:+$items, }#$k ($bit)"
  done
  echo "in-flight: $prefix — $items"
fi

# --- over-budget reports (ticket #208): the per-role counts over the dispatch
#     history — an informational line, suppressed at zero, the rc contract untouched.
ob_raw=""
if [ -f "$df" ] && [ -n "${DL_CONFIG:-}" ] && [ -f "$DL_CONFIG" ]; then
  ob_raw=$(obrows "$DL_CONFIG" "$df" || true)
fi
if [ -n "$ob_raw" ]; then
  # First-seen order, one ARRAY element per distinct role. A role key is quoted data, not a
  # word list. A hand-edited dispatch file whose role carries a space or a glob must not
  # split or glob-expand here (review #208 round 3). ob_seen keeps EVERY occurrence for the
  # count. The array carries the deduped display order.
  ob_roles=(); ob_seen=""
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    dup=0
    for x in ${ob_roles[@]+"${ob_roles[@]}"}; do
      [ "$x" = "$r" ] && { dup=1; break; }
    done
    [ "$dup" -eq 0 ] && ob_roles+=("$r")
    ob_seen="$ob_seen$r
"
  done <<<"$ob_raw"
  ob_disp=""
  for r in ${ob_roles[@]+"${ob_roles[@]}"}; do
    c=$(printf '%s\n' "$ob_seen" | grep -cxF "$r")
    if [ "$c" -eq 1 ]; then bit="$c $r"; else bit="$c ${r}s"; fi
    ob_disp="${ob_disp:+$ob_disp, }$bit"
  done
  echo "over-budget reports: $ob_disp"
fi

# --- open tickets: one issue-list query, parsed with the common json helpers --------
open_raw=""
have_issues=0
if [ "$have_gh" -eq 1 ]; then
  if open_raw=$(gh issue list --state open --json number,title,labels,body --limit 500 2>/dev/null); then
    have_issues=1
  fi
fi
# The closed-issue NUMBERS — mirroring the gate's listClosedIssues read (--state closed,
# limit 200; the board needs the numbers only — the dl/merged labels are the gate's
# dependency axis, ticket #186). The hold expiry rule needs POSITIVE closed knowledge: absence from the
# open-issue list is {closed} ∪ {untracked} (review #164 round 1 MUST FIX 1). A failed
# query leaves have_closed=0 and expiry 1 degrades to "unverifiable = ACTIVE".
closed_raw=""
have_closed=0
if [ "$have_gh" -eq 1 ]; then
  if closed_raw=$(gh issue list --state closed --json number --limit 200 2>/dev/null); then
    have_closed=1
  fi
fi
C_CLOSED=()
if [ "$have_closed" -eq 1 ]; then
  while read -r cn; do
    [ -n "$cn" ] && C_CLOSED+=("$cn")
  done < <(printf '%s\n' "$closed_raw" | grep -oE '"number"[[:space:]]*:[[:space:]]*[0-9]+' | grep -oE '[0-9]+$')
fi
T_NUM=(); T_TITLE=(); T_LBL=(); T_BODY=()
if [ "$have_issues" -eq 1 ]; then
  ncount=$(( $(printf '%s\n' "$open_raw" | grep -oE '"number"[[:space:]]*:' | wc -l) ))
  i=0
  while [ "$i" -lt "$ncount" ]; do
    num=$(json_get "$i.number" <<<"$open_raw")
    case "$num" in '' | *[!0-9]*) break ;; esac   # structural mismatch: stop, render what parsed
    T_NUM+=("$num")
    T_TITLE+=("$(json_get "$i.title" <<<"$open_raw")")
    labs=$(json_get "$i.labels" <<<"$open_raw" \
      | grep -oE '"name"[[:space:]]*:[[:space:]]*"[^"]*"' \
      | sed -E 's/^"name"[[:space:]]*:[[:space:]]*"//; s/"$//' | tr '\n' ' ')
    T_LBL+=("${labs% }")
    T_BODY+=("$(json_get "$i.body" <<<"$open_raw")")
    i=$((i + 1))
  done
fi
has_lbl() { # has_lbl LABEL LABELS
  case " $2 " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}
idx_blocked=""; idx_other=""
cnt_blocked=0
i=0
for n in ${T_NUM[@]+"${T_NUM[@]}"}; do
  if has_lbl dl/blocked "${T_LBL[i]}"; then
    idx_blocked="$idx_blocked $i"
    cnt_blocked=$((cnt_blocked + 1))
  else
    idx_other="$idx_other $i"
  fi
  i=$((i + 1))
done
sortidx() { # sortidx "i j k" — the indices ordered by ticket number
  local out
  out=$(for i in $1; do printf '%s %s\n' "${T_NUM[$i]}" "$i"; done | sort -n | awk '{print $2}')
  printf '%s' "$out"
}
idx_blocked=$(sortidx "$idx_blocked")
idx_other=$(sortidx "$idx_other")

cnt_review=0; cnt_gated=0; cnt_prog=0
for i in $idx_other; do
  lbls=${T_LBL[i]}
  has_lbl dl/in-review "$lbls" && cnt_review=$((cnt_review + 1))
  has_lbl dl/gated "$lbls" && cnt_gated=$((cnt_gated + 1))
  has_lbl dl/in-progress "$lbls" && cnt_prog=$((cnt_prog + 1))
done

# bd_question I: the first line of the blocking question of ticket index I. The comments
# are read from the newest to the oldest, then the body (ticket #183); extraction is the
# shared dl_blocked_question_thread (lib/common.sh) — the watch's blocked-nudge (ticket
# #104) uses the same rule, so both operator surfaces show the same question.
bd_question() {
  local i=$1 n cview=""
  n=${T_NUM[i]}
  [ "$have_gh" -eq 1 ] && cview=$(gh issue view "$n" --json comments 2>/dev/null || true)
  dl_blocked_question_thread "$cview" "${T_BODY[i]}"
}
# bd_branch_for N: the branch of ticket N, from the LOCAL remote refs (no fetch). A
# candidate is a branch whose slug starts with "<N>[-_.]"; the candidate carrying an
# OPEN PR wins (the PR, not the alphabet, identifies the branch), else the first.
bd_branch_for() {
  local n=$1 b base fallback="" cands=0
  while IFS= read -r b; do
    [ -n "$b" ] || continue
    b=${b#"$DL_REMOTE/"}
    case "$b" in "$DL_BASE" | train-*) continue ;; esac
    base=${b#*/}
    if [ "$base" = "$n" ] || printf '%s\n' "$base" | grep -qE "^${n}([-_.])"; then
      if [ -z "$fallback" ]; then fallback=$b; fi
      if [ "$have_gh" -eq 1 ] && [ -n "$(gh pr list --head "$b" --json number 2>/dev/null | json_get '0.number')" ]; then
        printf '%s\n' "$b"
        return 0
      fi
      cands=$((cands + 1))
      [ "$cands" -ge 4 ] && break
    fi
  done < <(git -C "$DL_ROOT" for-each-ref "refs/remotes/$DL_REMOTE" --format='%(refname:short)' 2>/dev/null | sort)
  printf '%s\n' "$fallback"
}
# render_ticket I: one line per ticket (blocked carries its question line).
render_ticket() {
  local i=$1 n title bit lab prn sha br d
  n=${T_NUM[i]}
  title=${T_TITLE[i]}
  if has_lbl dl/blocked "${T_LBL[i]}"; then
    printf '  #%s  [dl/blocked]  %s\n' "$n" "$title"
    printf '       └─ Q: %s\n' "$(bd_question "$i")"
  elif has_lbl dl/in-review "${T_LBL[i]}"; then
    bit=""
    br=$(bd_branch_for "$n")
    if [ -n "$br" ]; then
      sha=$(git -C "$DL_ROOT" rev-parse --short "refs/remotes/$DL_REMOTE/$br" 2>/dev/null || printf '?')
      prn=""
      [ "$have_gh" -eq 1 ] && prn=$(gh pr list --head "$br" --json number 2>/dev/null | json_get '0.number')
      if [ -n "$prn" ]; then bit="PR #$prn, head $sha"; else bit="head $sha (no open PR)"; fi
    fi
    printf '  #%s  [dl/in-review] %s%s\n' "$n" "$title" "${bit:+  ($bit)}"
  elif has_lbl dl/gated "${T_LBL[i]}"; then
    printf '  #%s  [dl/gated] %s  (gate green — mergeable)\n' "$n" "$title"
  elif has_lbl dl/in-progress "${T_LBL[i]}"; then
    # mid-line safe: a second child sits AFTER a space, not at the line start
    d=$(printf '%s\n' "${ifl_kv# }" | grep -oE "(^| )${n}:[^ ]+" | sed -n 1p | sed -E "s/^[[:space:]]*${n}://")
    if [ -n "$d" ]; then bit="running $d"; else bit="no child in flight"; fi
    printf '  #%s  [dl/in-progress] %s  (%s)\n' "$n" "$title" "$bit"
  else
    lab="no label"
    [ -n "${T_LBL[i]}" ] && lab=${T_LBL[i]%% *}
    printf '  #%s  [%s] %s\n' "$n" "$lab" "$title"
  fi
}

n_open=${#T_NUM[@]}
if [ "$have_gh" -ne 1 ]; then
  echo "tickets: n/a (tracker unreachable)"
elif [ "$have_issues" -ne 1 ]; then
  echo "tickets: n/a (issue list failed)"
elif [ "$n_open" -eq 0 ]; then
  echo "tickets: 0 open — nothing needs you"
else
  bits=""
  [ "$cnt_blocked" -gt 0 ] && bits="$bits${bits:+, }$cnt_blocked awaiting YOUR decision"
  [ "$cnt_review" -gt 0 ] && bits="$bits${bits:+, }$cnt_review in review"
  [ "$cnt_gated" -gt 0 ] && bits="$bits${bits:+, }$cnt_gated gated"
  [ "$cnt_prog" -gt 0 ] && bits="$bits${bits:+, }$cnt_prog in flight"
  echo "tickets: $n_open open — $bits"
  for i in $idx_blocked $idx_other; do render_ticket "$i"; done
fi

# --- spec ledger (ticket #193): the per-section done/merged state and the gap count ---
# Rendered ONLY when docs.prd is set (dormant otherwise — no line at all). docs.ledger
# (default docs/PROGRESS.md) resolves against the repo root; a value still holding a
# {{placeholder}} stays silent (the board resolves no variables). The ledger is read from
# the WORKING TREE — the same file the implementer ticks; the parse is dl_ledger_parse,
# the shared grammar (gate, doctor, devloop_status). Absent ⇒ "not seeded yet" (the
# normal phase-0 state); unparseable ⇒ the parser's line-naming warning. The rc contract
# is untouched: a visibility line never gates.
ledger_prd=$(cfg docs.prd)
if [ -n "$ledger_prd" ] && [ "$ledger_prd" != "[]" ] && [ "$ledger_prd" != "null" ]; then
  ledger_rel=$(cfg docs.ledger)
  [ -n "$ledger_rel" ] || ledger_rel="docs/PROGRESS.md"
  case "$ledger_rel" in
    *'{{'*) : ;; # a variable the board cannot resolve — the surface stays silent
    *)
      ledger_abs=$(dl_resolve "$ledger_rel")
      if [ ! -e "$ledger_abs" ]; then
        echo "ledger: $ledger_rel — not seeded yet"
      elif [ ! -r "$ledger_abs" ]; then
        echo "ledger: $ledger_rel — unreadable"
      elif ledger_tsv=$(dl_ledger_parse "$ledger_abs" 2>/dev/null); then
        echo "ledger: $ledger_rel — gaps: $(printf '%s\n' "$ledger_tsv" | awk -F'\t' '$1 == "row" && $2 == "gap"' | wc -l)"
        printf '%s\n' "$ledger_tsv" | awk -F'\t' '
          $1 == "section" { ns++; title[ns] = $3; next }
          $1 == "row" { if (ns > 0) { total[ns]++; if ($2 == "merged") merged[ns]++ }; next }
          END {
            for (i = 1; i <= ns; i++) {
              if (total[i] == 0) continue
              if (total[i] == merged[i]) printf "  %s: done\n", title[i]
              else printf "  %s: %d/%d merged\n", title[i], merged[i], total[i]
            }
          }'
      else
        ledger_err=$(dl_ledger_parse "$ledger_abs" 2>&1 >/dev/null | head -1)
        echo "ledger: $ledger_rel — unparseable at ${ledger_err#multipi: ledger: }"
      fi
      ;;
  esac
fi

# --- blocked ages: worktree mtime of the ticket's dispatch entry (last activity),
#     falling back to the dispatch file's own mtime; omitted when neither is readable -
blocked_bits=""
for i in $idx_blocked; do
  n=${T_NUM[i]}
  m=""
  wt=""
  [ -f "$df" ] && wt=$(djf "$df" "$n" worktree)
  if [ -n "$wt" ] && [ -d "$wt" ]; then
    m=$(stat -c %Y "$wt" 2>/dev/null || true)
  fi
  if [ -z "$m" ] && [ -f "$df" ]; then
    m=$(stat -c %Y "$df" 2>/dev/null || true)
  fi
  if [ -n "$m" ]; then
    bag=$((now - m * 1000)); [ "$bag" -lt 0 ] && bag=0
    blocked_bits="${blocked_bits:+$blocked_bits; }#$n blocked $(lv_human_dur "$bag")"
  fi
done
[ -n "$blocked_bits" ] && echo "blocked age: $blocked_bits"

# --- declared holds (ticket #164): active entries of <state>/loop-holds.json ----------
# A hold expires under the gate's OWN anti-masking rule — the blocker ticket is
# POSITIVELY closed (present in the closed-issue list, when the tracker was read) or the
# blocker's dispatch entry turned terminal (a dead-running entry counts as terminal, the
# board's read of reconcileState's reclaim) — and a hold aged past MULTIPI_BOARD_HOLD_MS
# renders as a question line. The rc is deliberately UNAFFECTED: a hold is a
# machine-verifiable wait (its genuinely-stuck shape expires into the gate's nudge on its
# own), so this section is visibility, never a gate.
hf="$DL_STATE/loop-holds.json"
while IFS='|' read -r htk hrsn hhda hblk huntil; do
  [ -n "$htk" ] && [ -n "$hblk" ] || continue
  # Expiry 1: the blocker is CLOSED — only on POSITIVE closed knowledge (the closed-issue
  # list). Absence from the open-issue list is {closed} ∪ {untracked}, and reading it as
  # closed would hide exactly the hold that most needs its Q: HOLD line (typo'd blocker,
  # PR-as-issue, deleted ticket) — review #164 round 1 MUST FIX 1. Without the closed list
  # the fact is unverifiable and the hold stays ACTIVE (the expiry-2 posture).
  h_expired=0
  if [ "$have_closed" -eq 1 ]; then
    for n in ${C_CLOSED[@]+"${C_CLOSED[@]}"}; do [ "$n" = "$hblk" ] && h_expired=1; done
  fi
  # Expiry 2: the blocker's dispatch entry exists and is terminal (no entry = unverifiable
  # = active). A "running" entry whose pid is dead counts as terminal — the same reclaim
  # reconcileState persists for the gate (review #164 round 1 nit 2). A hold
  # `until: closed` (ticket #184) has no expiry 2: only the closed blocker ends it.
  if [ "$h_expired" -eq 0 ] && [ "$huntil" != closed ] && [ -f "$df" ]; then
    h_bst=$(djf "$df" "$hblk" status)
    if [ -n "$h_bst" ] && [ "$h_bst" != running ]; then
      h_expired=1
    elif [ "$h_bst" = running ]; then
      h_pid=$(djf "$df" "$hblk" pid)
      case "$h_pid" in '' | *[!0-9]*) : ;; *) lv_pid_alive "$h_pid" || h_expired=1 ;; esac
    fi
  fi
  [ "$h_expired" -eq 1 ] && continue
  # tickets "169,170" -> "#169, #170"
  h_tl=""; h_ifs=$IFS; IFS=','
  for t in $htk; do h_tl="${h_tl:+$h_tl, }#$t"; done
  IFS=$h_ifs
  h_age="?"; h_stale=0
  case "$hhda" in '' | *[!0-9]*) : ;; *)
    h_d=$((now - hhda)); [ "$h_d" -lt 0 ] && h_d=0
    h_age=$(lv_human_dur "$h_d")
    [ "$hold_ms" -gt 0 ] && [ "$h_d" -gt "$hold_ms" ] && h_stale=1
    ;;
  esac
  h_un=""; [ "$huntil" = closed ] && h_un=", until it is closed"
  printf 'holds: %s held %s — %s (blocker #%s%s)\n' "$h_tl" "$h_age" "${hrsn:--}" "$hblk" "$h_un"
  [ "$h_stale" -eq 1 ] && printf '  └─ Q: HOLD %s held %s — %s — the blocker #%s is still the right constraint?\n' "$h_tl" "$h_age" "${hrsn:--}" "$hblk"
done < <(hrows "$hf" || true)

# --- the pinned rc: 2 (pipeline trouble) shadows 1 (the waiting), 0 needs nothing ----
rc=0
[ "$over_any" -eq 1 ] && rc=2
[ "$gate_red" -eq 1 ] && rc=2
[ "$inbox_past" -gt 0 ] && rc=2
[ "$cnt_blocked" -gt 0 ] && [ "$rc" -eq 0 ] && rc=1
exit $rc
