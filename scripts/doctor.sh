#!/usr/bin/env bash
# Check that this machine and repository have what the dev loop needs, and print the resolved config.
#
# Usage: scripts/doctor.sh [--fix [--apply]]          (ticket #282)
#
# Exit codes:
#   plain mode   0 ready · 1 at least one problem
#   --fix        0 completed (a dry run lists the repairs; an offline skip is not a failure)
#                1 a repair FAILED to apply (each failure named on its own line)
#                2 usage or config (bad arguments, no repository, no config)
#                3 refused — a live orchestrator session holds the state (the pid is named)
#
# --fix prints each repair it would make, one line each, and changes nothing. --fix --apply
# makes them: a lifecycle label on a CLOSED ticket; a dispatch.json entry (interrupted or
# crashed) whose ticket is CLOSED — a done entry is never touched; a HANDOFF.md row whose
# ticket is CLOSED; a detached scratch worktree whose head is provably safe to lose. See the
# fix-pass block below for the rules and the docs/SPEC.md §11/§12 text for the contract.
set -u
scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$scripts_dir/lib/common.sh"
# shellcheck source=lib/liveness.sh
. "$scripts_dir/lib/liveness.sh"

problems=0
# The resolved decisions-journal path (ticket #274), filled in the config block below;
# empty when the resolver cannot speak (the journal lines then stay silent).
DEC_JOURNAL=""
DEC_JOURNAL_REL=""
ok() { echo "ok      $*"; }
missing() {
  echo "MISSING $*"
  problems=$((problems + 1))
}
problem() { printf 'PROBLEM %s\n' "$*"; problems=$((problems + 1)); }
optional() { echo "note    $*"; }

# --- the --fix repair pass (ticket #282): the loop state outside git ----------------------
# Four repairs, each printed one line per action (FIX in the dry run, FIXED/FAIL on apply):
#   1. a lifecycle label (dl/in-progress, dl/in-review, dl/approved, dl/gated, dl/blocked)
#      on a CLOSED ticket is removed (`gh issue edit --remove-label`). dl/merged is the
#      correct terminal label of a closed ticket and is never touched.
#   2. a dispatch.json entry with status interrupted or crashed whose ticket is CLOSED is
#      removed. The write goes through the extension's own state module (removeEntries in
#      state.ts): the same lock the extension uses, the same atomic rename, and a run that
#      removes nothing rewrites nothing (the file's mtime feeds the watchdog's staleness
#      axes). Every removal is reported from the LOCK-TIME set: an entry a concurrent writer
#      added after the plan read is removed AND named (ticket #294, review-282 nit 1). A done
#      entry is never touched; a non-numeric key has no ticket and never is.
#   3. a row of the notes-dir HANDOFF.md whose first table cell is a CLOSED ticket number is
#      removed (the children table and the board snapshot alike); the rest of the document
#      is kept and the file is rewritten atomically (tmp + rename). A killed run's leftover
#      `.fixtmp.<pid>` files are swept before the rewrite — dead pids only (ticket #294,
#      review-282 nit 2).
#   4. a registered worktree OUTSIDE the loop worktree dir, on a detached HEAD whose commit
#      is reachable from origin/<base> or from a closed ticket's branch, is removed
#      (`git worktree remove --force` — the incident shape includes a mid-merge worktree).
#      The main checkout, the configured gate worktree and the loop worktree dir are never
#      touched. An unverifiable head (no origin ref, no closed-ticket branch holds it) is
#      KEPT — fail closed, the cleanup-worktrees discipline.
# A live orchestrator session holding the state (the sessions registry) REFUSES the run,
# naming the pid — EXCEPT the session itself: the devloop skill §0 runs `--fix --apply` at
# its own session start, and that session is an ancestor of this script. When the tracker is
# unreachable, repairs 1-3 skip with a message and repair 4 still runs (its closed-ticket
# branch leg needs the closed set; origin reachability does not).
fix_is_lifecycle() { # LABEL -> 0 when it is a lifecycle label repair 1 retires
  local l
  for l in dl/in-progress dl/in-review dl/approved dl/gated dl/blocked; do
    [ "$1" = "$l" ] && return 0
  done
  return 1
}

fix_ppid() { # PID -> the parent pid ("" when unreadable): /proc first, ps as the fallback.
  if [ -r "/proc/$1/stat" ]; then
    sed 's/.*) //' "/proc/$1/stat" | awk '{print $2}'
  elif command -v ps >/dev/null 2>&1; then
    ps -o ppid= -p "$1" 2>/dev/null | tr -d '[:space:]'
  fi
}

fix_is_self() { # PID -> 0 when PID is this shell or one of its ancestors: the session
                # running the fix is its own session (the skill §0 self-repair).
  local pid=$1 cur=$$ p d=0
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  while [ "$d" -lt 64 ]; do
    [ "$cur" = "$pid" ] && return 0
    p=$(fix_ppid "$cur")
    case "$p" in '' | *[!0-9]* | 0 | 1) return 1 ;; esac
    cur=$p
    d=$((d + 1))
  done
  return 1
}

fix_live_session_pid() { # the NEWEST live registry session pid that is not this session.
                         # The registry reads soft (lv_session_candidates): missing, corrupt
                         # or wrong-schema all read as NO live session (the loadSessions rule).
  local s p best=""
  while IFS=$'\t' read -r s p; do
    [ -n "$p" ] || continue
    lv_pid_alive "$p" || continue
    fix_is_self "$p" && continue
    best=$p # sorted newest-first: the first non-self live pid IS the newest
    break
  done < <(lv_session_candidates)
  printf '%s' "$best"
}

fix_handoff_rows() { # NUMS_TEXT HANDOFF_FILE -> "line<TAB>ticket" per doomed table row:
                     # a pipe-table row whose first cell is a number in the closed set.
  awk -v nums="$1" '
    BEGIN { n = split(nums, a, "\n"); for (i = 1; i <= n; i++) if (a[i] ~ /^[0-9]+$/) closed[a[i]] = 1 }
    /^[[:space:]]*\|/ {
      line = $0
      sub(/^[[:space:]]*\|/, "", line)
      p = index(line, "|")
      if (p > 0) line = substr(line, 1, p - 1)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
      if (line ~ /^[0-9]+$/ && (line in closed)) print FNR "\t" line
    }' "$2"
}

fix_worktree_candidate() { # PATH HEAD BRANCH — evaluate ONE registered worktree (dynamic
                           # scope: it reads the caller's fix_* / path variables).
  local path=$1 head=$2 branch=$3 pc reason="" r
  [ -n "$path" ] && [ -z "$branch" ] && [ -n "$head" ] || return 0 # attached or unknown: not a target
  pc=$(dl_canonical "$path")
  [ "$pc" = "$root_can" ] && return 0                              # the main checkout
  [ "$pc" = "$gate_can" ] && return 0                              # the configured gate worktree
  case "$pc" in "$wt_can" | "$wt_can"/*) return 0 ;; esac          # the loop worktree dir
  if git -C "$DL_ROOT" rev-parse -q --verify "$DL_REMOTE/$DL_BASE" >/dev/null 2>&1 &&
    git -C "$DL_ROOT" merge-base --is-ancestor "$head" "$DL_REMOTE/$DL_BASE" 2>/dev/null; then
    reason="head reachable from $DL_REMOTE/$DL_BASE"
  elif [ -n "$ticket_refs" ]; then
    while IFS= read -r r; do
      [ -n "$r" ] || continue
      if git -C "$DL_ROOT" merge-base --is-ancestor "$head" "$r" 2>/dev/null; then
        reason="head reachable from $r (a closed ticket's branch)"
        break
      fi
    done <<<"$ticket_refs"
  fi
  [ -n "$reason" ] || return 0                                     # unverifiable: kept (fail closed)
  if [ "$fix_apply" = 1 ]; then
    if git -C "$DL_ROOT" worktree remove --force "$path" >/dev/null 2>&1; then
      echo "FIXED  remove detached worktree $path ($reason)"
      fix_n=$((fix_n + 1))
    else
      echo "FAIL   remove detached worktree $path ($reason) (git worktree remove failed)"
      fix_fail=$((fix_fail + 1))
    fi
  else
    echo "FIX    remove detached worktree $path ($reason)"
    fix_n=$((fix_n + 1))
  fi
  return 0
}

doctor_fix() {
  local fix_n=0 fix_fail=0

  # Prerequisites: a configured repository, or nothing can be repaired (rc 2).
  if [ -z "${DL_ROOT:-}" ]; then
    echo "doctor --fix: not inside a git repository" >&2
    return 2
  fi
  if [ ! -f "$DL_CONFIG" ]; then
    echo "doctor --fix: no config at $DL_CONFIG (run the devloop setup skill)" >&2
    return 2
  fi
  if [ -z "$(json_get "" <"$DL_CONFIG")" ]; then
    echo "doctor --fix: invalid JSON in $DL_CONFIG" >&2
    return 2
  fi
  if ! command -v git >/dev/null 2>&1; then
    echo "doctor --fix: git not found (the repair pass needs it)" >&2
    return 2
  fi
  if ! dl_have_jq && ! command -v python3 >/dev/null 2>&1; then
    echo "doctor --fix: jq or python3 is required to read the JSON state" >&2
    return 2
  fi

  # The refusal: a live orchestrator session other than this one holds the state.
  local live_pid
  live_pid=$(fix_live_session_pid)
  if [ -n "$live_pid" ]; then
    echo "doctor --fix: refusing — live orchestrator session pid $live_pid holds the loop state; wait for it to end or stop it" >&2
    return 3
  fi

  # The tracker feed: the closed-issue numbers and their labels (repairs 1-3 need both).
  local tracker_ok=0 closed_nums="" closed_pairs="" rows
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    rows=$(gh issue list --state closed --json number,labels --limit 500 2>/dev/null) || rows=""
    if [ -n "$rows" ] && [ "${rows:0:1}" = "[" ]; then
      tracker_ok=1
      if dl_have_jq; then
        closed_pairs=$(jq -r '.[] | .number as $n | (.labels // [])[] | "\($n)\t\(.name)"' <<<"$rows" 2>/dev/null) || closed_pairs=""
        closed_nums=$(jq -r '.[].number' <<<"$rows" 2>/dev/null) || closed_nums=""
      else
        closed_pairs=$(python3 -I -c '
import json, sys
for r in json.loads(sys.stdin.read()):
    for l in (r.get("labels") or []):
        print("%d\t%s" % (r["number"], l["name"]))' <<<"$rows" 2>/dev/null) || closed_pairs=""
        closed_nums=$(python3 -I -c '
import json, sys
for r in json.loads(sys.stdin.read()):
    print(r["number"])' <<<"$rows" 2>/dev/null) || closed_nums=""
      fi
    fi
  fi

  # Repair 1: a lifecycle label on a CLOSED ticket.
  if [ "$tracker_ok" = 1 ]; then
    local n l
    while IFS=$'\t' read -r n l; do
      [ -n "$n" ] || continue
      fix_is_lifecycle "$l" || continue
      if [ "$fix_apply" = 1 ]; then
        if gh issue edit "$n" --remove-label "$l" >/dev/null 2>&1; then
          echo "FIXED  remove label $l from closed #$n"
          fix_n=$((fix_n + 1))
        else
          echo "FAIL   remove label $l from closed #$n (gh issue edit failed)"
          fix_fail=$((fix_fail + 1))
        fi
      else
        echo "FIX    remove label $l from closed #$n"
        fix_n=$((fix_n + 1))
      fi
    done <<<"$closed_pairs"
  else
    echo "SKIP   repairs 1-3 skipped: the tracker is unreachable (gh missing, unauthenticated, or the list query failed)"
  fi

  # Repair 2: the doomed dispatch entries, through the extension's own state module.
  local disp="$DL_STATE/dispatch.json" fix_src="" cand
  for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
    if [ -f "$cand/state.ts" ]; then fix_src=$cand; break; fi
  done
  if [ "$tracker_ok" != 1 ]; then
    : # skipped with the message above: the closed set is what dooms an entry
  elif [ ! -f "$disp" ]; then
    : # no dispatch state: nothing to repair (a dry run never creates the file)
  elif [ -z "$fix_src" ] || ! command -v node >/dev/null 2>&1; then
    echo "SKIP   dispatch repair skipped: the extension source or node was not found"
  else
    local d_err d_out d_rc d_mode=dry k s r
    [ "$fix_apply" = 1 ] && d_mode=apply
    d_err=$(mktemp)
    # The RETURN trap owns the temp file until the function returns (the factory pattern).
    trap 'rm -f "$d_err"' RETURN
    d_out=$(
      FIX_STATE_SRC="$fix_src" FIX_STATE_DIR="$DL_STATE" FIX_CLOSED_NUMS="$closed_nums" FIX_MODE="$d_mode" \
        node --input-type=module -e '
const { readState, removeEntries } = await import(process.env.FIX_STATE_SRC + "/state.ts");
const closed = new Set(process.env.FIX_CLOSED_NUMS.split("\n").map((s) => s.trim()).filter(Boolean));
const doomed = (k, x) => /^\d+$/.test(k) && closed.has(k) && (x.status === "interrupted" || x.status === "crashed");
const dir = process.env.FIX_STATE_DIR;
const plan = Object.entries(readState(dir)).filter(([k, x]) => doomed(k, x));
if (process.env.FIX_MODE === "apply") {
  // Report from the AUTHORITATIVE lock-time set: the predicate runs under the lock, so an
  // entry a concurrent writer added AFTER the plan read is removed AND reported (the
  // plan-only loop removed it silently — review-282 nit 1). The status rides the predicate
  // calls, so the line of a concurrent entry carries its real status.
  const removedStatus = new Map();
  const removed = new Set(removeEntries(dir, (k, x) => {
    const m = doomed(k, x);
    if (m) removedStatus.set(k, x.status);
    return m;
  }));
  const planned = new Set(plan.map(([k]) => k));
  for (const [k, x] of plan) process.stdout.write(k + "\t" + (removed.has(k) ? removedStatus.get(k) : x.status) + "\t" + (removed.has(k) ? "1" : "0") + "\n");
  for (const k of removed) if (!planned.has(k)) process.stdout.write(k + "\t" + removedStatus.get(k) + "\t1\n");
} else {
  for (const [k, x] of plan) process.stdout.write(k + "\t" + x.status + "\t-\n");
}
' 2>"$d_err"
    )
    d_rc=$?
    if [ $d_rc -ne 0 ]; then
      echo "FAIL   dispatch repair (the state module failed: $(head -n 1 "$d_err" 2>/dev/null))"
      fix_fail=$((fix_fail + 1))
    else
      while IFS=$'\t' read -r k s r; do
        [ -n "$k" ] || continue
        if [ "$fix_apply" = 1 ]; then
          if [ "$r" = 1 ]; then
            echo "FIXED  remove dispatch entry $k ($s) for closed #$k"
            fix_n=$((fix_n + 1))
          else
            echo "SKIP   dispatch entry $k ($s) stopped matching under the lock — kept"
          fi
        else
          echo "FIX    remove dispatch entry $k ($s) for closed #$k"
          fix_n=$((fix_n + 1))
        fi
      done <<<"$d_out"
    fi
  fi

  # Repair 3: the HANDOFF.md rows of closed tickets.
  local notes_dir handoff
  if [ "$tracker_ok" != 1 ]; then
    : # skipped with the message above
  elif ! notes_dir=$(dl_notes_dir 2>/dev/null); then
    echo "SKIP   handoff repair skipped: the notes dir does not resolve"
  else
    handoff="$notes_dir/HANDOFF.md"
    if [ -f "$handoff" ]; then
      local doomed_rows lineno cell tmp
      doomed_rows=$(fix_handoff_rows "$closed_nums" "$handoff")
      if [ -n "$doomed_rows" ]; then
        if [ "$fix_apply" = 1 ]; then
          # A killed fix pass leaves .fixtmp.<pid> files behind (the kill window between
          # the awk and the mv — review-282 nit 2): sweep the DEAD pids' leftovers before
          # writing new ones (the dead-lock-swept-at-acquisition precedent). A live
          # process's files — a concurrent doctor — are never touched.
          local stale_files=("$handoff".fixtmp.*) stale pid
          for stale in "${stale_files[@]}"; do
            [ -e "$stale" ] || continue
            pid=${stale##*.fixtmp.}
            pid=${pid%.lines}
            case $pid in '' | *[!0-9]*) continue ;; esac
            dl_pid_alive "$pid" || rm -f "$stale"
          done
          tmp="$handoff.fixtmp.$$"
          if printf '%s\n' "$doomed_rows" | cut -f1 >"$tmp.lines" &&
            awk 'NR==FNR { doom[$0]; next } { if (!(FNR in doom)) print }' "$tmp.lines" "$handoff" >"$tmp" &&
            mv -f "$tmp" "$handoff"; then
            while IFS=$'\t' read -r lineno cell; do
              [ -n "$lineno" ] || continue
              echo "FIXED  remove HANDOFF.md row for closed #$cell (line $lineno)"
              fix_n=$((fix_n + 1))
            done <<<"$doomed_rows"
          else
            rm -f "$tmp" "$tmp.lines"
            echo "FAIL   remove HANDOFF.md rows (the rewrite failed; $handoff is untouched)"
            fix_fail=$((fix_fail + 1))
          fi
          rm -f "$tmp.lines"
        else
          while IFS=$'\t' read -r lineno cell; do
            [ -n "$lineno" ] || continue
            echo "FIX    remove HANDOFF.md row for closed #$cell (line $lineno)"
            fix_n=$((fix_n + 1))
          done <<<"$doomed_rows"
        fi
      fi
    fi
  fi

  # Repair 4: the detached scratch worktrees outside the loop worktree dir.
  local wt_dir gate_dir wt_can root_can gate_can ticket_refs="" ref short num
  wt_dir=$(dl_worktree_dir)
  gate_dir=$(dl_gate_dir)
  wt_can=$(dl_canonical "$wt_dir")
  root_can=$(dl_canonical "$DL_ROOT")
  gate_can=$(dl_canonical "$gate_dir")
  if [ "$tracker_ok" = 1 ]; then
    while IFS= read -r ref; do
      case "$ref" in '' | */HEAD) continue ;; esac
      short=${ref##*/}
      num=${short%%[!0-9]*} # the cleanup-worktrees ticket-number rule: leading digits
      [ -n "$num" ] || continue
      printf '%s\n' "$closed_nums" | grep -qx "$num" && ticket_refs+="$ref"$'\n'
    done < <(git -C "$DL_ROOT" for-each-ref --format='%(refname)' refs/heads "refs/remotes/$DL_REMOTE/" 2>/dev/null)
  fi
  local wt_path="" wt_head="" wt_branch="" line
  while IFS= read -r line; do
    case "$line" in
      "worktree "*)
        fix_worktree_candidate "$wt_path" "$wt_head" "$wt_branch"
        wt_path=${line#worktree }
        wt_head=""
        wt_branch=""
        ;;
      "HEAD "*) wt_head=${line#HEAD } ;;
      "branch "*) wt_branch=${line#branch } ;;
      detached) wt_branch="" ;;
    esac
  done < <(git -C "$DL_ROOT" worktree list --porcelain 2>/dev/null)
  fix_worktree_candidate "$wt_path" "$wt_head" "$wt_branch" # the last block

  # The summary and the rc.
  if [ "$fix_apply" = 1 ]; then
    if [ "$fix_fail" -gt 0 ]; then
      echo "doctor --fix --apply: $fix_n repaired, $fix_fail failed"
      return 1
    fi
    if [ "$fix_n" -eq 0 ]; then
      echo "doctor --fix --apply: nothing to repair"
    else
      echo "doctor --fix --apply: $fix_n repaired"
    fi
  else
    if [ "$fix_n" -eq 0 ]; then
      echo "doctor --fix: nothing to repair"
    else
      echo "doctor --fix: $fix_n repair(s) listed — dry run (nothing changed)"
    fi
  fi
  return 0
}

# Argument parsing: --fix [--apply]. Any other argument is a usage error in every mode.
fix_mode=0
fix_apply=0
for arg in "$@"; do
  case "$arg" in
    --fix) fix_mode=1 ;;
    --apply) fix_apply=1 ;;
    *)
      echo "usage: scripts/doctor.sh [--fix [--apply]]" >&2
      exit 2
      ;;
  esac
done
if [ "$fix_apply" = 1 ] && [ "$fix_mode" != 1 ]; then
  echo "usage: --apply needs --fix (scripts/doctor.sh --fix --apply)" >&2
  exit 2
fi
if [ "$fix_mode" = 1 ]; then
  dl_load_config
  doctor_fix
  exit $?
fi

if command -v git >/dev/null 2>&1; then ok "git $(git --version | cut -d' ' -f3)"; else missing "git"; fi
if command -v jq >/dev/null 2>&1; then ok "jq"; elif command -v python3 >/dev/null 2>&1; then
  optional "jq not found: JSON is read with python3"
else missing "jq or python3 (to read .devloop.json)"; fi
if command -v gh >/dev/null 2>&1; then
  if gh auth status >/dev/null 2>&1; then ok "gh (authenticated)"; else missing "gh is not logged in (gh auth login)"; fi
else missing "gh (GitHub CLI) for issues and PRs"; fi
if command -v flock >/dev/null 2>&1; then ok "flock"; else optional "flock not found: heavy.sh uses lock directories"; fi
# Loaded before the systemd check so the report can say whether a memory cap is even configured:
# "heavy.memory_max is enforced" is only true when the config actually sets one.
dl_load_config
memcap=$(cfg heavy.memory_max "")
if command -v systemd-run >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
  if [ -n "$memcap" ]; then ok "systemd user scopes (heavy.memory_max is enforced)"
  else ok "systemd user scopes (ready; no heavy.memory_max configured)"; fi
elif [ -n "$memcap" ]; then
  optional "no systemd user manager: heavy.memory_max is not enforced"
else
  optional "no systemd user manager (no heavy.memory_max configured — nothing to enforce)"
fi

if [ -z "$DL_ROOT" ]; then
  missing "a git repository (run inside the project)"
elif [ ! -f "$DL_CONFIG" ]; then
  missing "$DL_CONFIG (run the devloop setup skill)"
else
  ok "config $DL_CONFIG"
  cfg_valid=0
  if [ -n "$(json_get "" <"$DL_CONFIG")" ]; then ok "valid JSON"; cfg_valid=1; else missing "valid JSON in $DL_CONFIG"; fi
  # The checks requirement belongs to the GATE, not to the install (ticket #312).
  # An empty (or absent) array is the config schema's own default, and gate-train
  # refuses it at train time. A MISSING here ended the documented install flow red
  # on a config the installer just seeded — the state stays visible as a note.
  checks_n=$(cfg_len checks)
  if [ "$checks_n" -gt 0 ]; then ok "$checks_n gate checks"
  else optional "no checks configured yet (the gate needs at least one — define checks[] before the first train)"; fi
  if git -C "$DL_ROOT" remote get-url "$DL_REMOTE" >/dev/null 2>&1; then ok "remote $DL_REMOTE"; else missing "git remote $DL_REMOTE"; fi
  echo "        base branch   $DL_BASE"
  echo "        gate worktree $(dl_gate_dir)"
  echo "        notes         $(dl_notes_dir 2>/dev/null || echo "(not resolved — see the notes_dir problem below)")"
  echo "        reports       $(dl_reports_dir 2>/dev/null || echo "(not resolved — see the reports_dir problem below)")"
  echo "        logs          $(dl_logs_dir)"
  echo "        heavy slots   $(cfg heavy.slots 2), memory cap $(cfg heavy.memory_max none)"
  # The decisions-journal path (ticket #274): resolved through the ONE resolver
  # (vars-cli path docs.decisions) — the journal is no longer pinned to docs/DECISIONS.md.
  # An unresolved placeholder is a PROBLEM naming the key and the variable (the §6
  # wording, like the docs.prd/docs.ledger legs below); a resolver that cannot RUN is a
  # note carrying the reason (the factory posture).
  if [ "$cfg_valid" -eq 1 ]; then
    dec_src=$(dl_ext_src 2>/dev/null) || dec_src=""
    if [ -z "$dec_src" ] || ! command -v node >/dev/null 2>&1; then
      optional "decisions journal path unavailable (the extension source or node was not found)"
    else
      dec_err=$(mktemp)
      # EXIT trap owns the temp file until the normal path resets it (the factory pattern).
      trap 'rm -f "$dec_err"' EXIT
      DEC_JOURNAL=$(cd "$DL_ROOT" && node "$dec_src/vars-cli.ts" path docs.decisions 2>"$dec_err"); dec_rc=$?
      if [ "$dec_rc" -eq 2 ]; then
        problem "$(dl_first_err "$dec_err" | sed 's/^multipi: //')"
        DEC_JOURNAL=""
      elif [ "$dec_rc" -ne 0 ]; then
        optional "decisions journal path unavailable (resolver failed: $(dl_first_err "$dec_err"))"
        DEC_JOURNAL=""
      else
        DEC_JOURNAL_REL=${DEC_JOURNAL#"$DL_ROOT"/}
      fi
      rm -f "$dec_err"
      trap - EXIT
    fi
  fi
  # Factory mode and store health (dark-factory spec §2): the report is computed by
  # importing the pure modules (loadConfig/scenariosOn/resolvePaths from config.ts,
  # scanStore/storeCounts from scenarios.ts) so doctor shares exactly one notion of
  # on/off, path resolution, and scenario validity with the gate. Node prints one JSON
  # object; doctor applies the spec's note-vs-MISSING rules and does the tallying.
  if [ "$cfg_valid" -eq 1 ]; then
    factory_src=""
    for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
      if [ -f "$cand/config.ts" ] && [ -f "$cand/scenarios.ts" ]; then factory_src=$cand; break; fi
    done
    factory_json=""
    if [ -z "$factory_src" ]; then
      optional "factory report unavailable (scenario modules not found)"
    elif ! command -v node >/dev/null 2>&1; then
      optional "factory report skipped (node not found)"
    else
      # SCEN_SRC env, not string interpolation: the path never enters the JS source, so a
      # path containing a quote can't break (or alter) the one-shot — the stage's pattern.
      # stderr goes to a temp file, not /dev/null (ticket #37): when the import fails the
      # note must carry the first line of the error — a stale type:commonjs manifest, a
      # missing module — not just "import failed" (the #15 WARN pattern: diagnose, don't
      # hide). Only the extension's own source paths can appear in that line; the store
      # path is computed after a successful import, so the store-path rule holds.
      factory_err=$(mktemp)
      # EXIT trap owns the temp file until the normal path resets it (same discipline as
      # cleanup-worktrees.sh's tracker temp): a mid-run death cannot leak it.
      trap 'rm -f "$factory_err"' EXIT
      factory_json=$(
        SCEN_SRC=$factory_src node --input-type=module -e '
const { loadConfig, scenariosOn, resolvePaths } = await import(process.env.SCEN_SRC + "/config.ts");
const { scanStore, storeCounts } = await import(process.env.SCEN_SRC + "/scenarios.ts");
// A refused config is reported, not swallowed: the marker lets doctor print an
// attributed PROBLEM instead of blaming a failed import (ticket #328).
let cfg = null;
let cfgErr = "";
try {
  cfg = loadConfig(process.cwd());
} catch (e) {
  cfgErr = String((e && e.message) || e);
}
if (cfgErr) {
  process.stdout.write(JSON.stringify({ configError: cfgErr }));
} else if (cfg) {
  const on = scenariosOn(cfg);
  const source = cfg.scenarios === undefined ? (on ? "preset" : "default") : "explicit";
  const report = { mode: cfg.factory, on, source };
  if (on) {
    const store = resolvePaths(cfg).scenariosDir;
    const scanned = scanStore(store);
    report.store = store;
    if (scanned.ok) {
      const counts = storeCounts(scanned.files);
      report.total = counts.total;
      report.required = counts.required;
      report.invalid = scanned.files.filter((f) => !f.valid).map((f) => ({ file: f.file, reason: f.reason || "unknown" }));
    } else {
      // Named reason only (never the store path — the reason text carries the defect class).
      report.scanError = scanned.reason;
    }
  }
  process.stdout.write(JSON.stringify(report));
}
' 2>"$factory_err"
      )
      if [ -z "$factory_json" ]; then
        err_first=$(head -n 1 "$factory_err")
        optional "factory report unavailable (node import failed${err_first:+: $err_first})"
      fi
      # The one-shot marks a refused config (ticket #328): an attributed PROBLEM
      # replaces the report, and the import-failed note above never fires — the
      # import did not fail, the loader refused the config.
      f_cfgerr=$(json_get configError <<<"$factory_json")
      if [ -n "$f_cfgerr" ]; then
        problem "config $DL_CONFIG: $f_cfgerr"
        factory_json=""
      fi
      rm -f "$factory_err"
      trap - EXIT
    fi
    if [ -n "$factory_json" ]; then
      f_mode=$(json_get mode <<<"$factory_json")
      f_on=$(json_get on <<<"$factory_json")
      f_source=$(json_get source <<<"$factory_json")
      echo "        factory $f_mode, scenarios $([ "$f_on" = "true" ] && echo on || echo off) ($f_source)"
      if [ "$f_on" = "true" ]; then
        f_store=$(json_get store <<<"$factory_json")
        f_scanerr=$(json_get scanError <<<"$factory_json")
        if [ -n "$f_scanerr" ]; then
          # The store path exists but cannot be read (regular file, permissions): a config
          # defect the operator fixes, never a crash of the scan — the doctor names it.
          missing "scenario store: $f_scanerr ($f_store)"
        else
          f_total=$(json_get total <<<"$factory_json")
          f_required=$(json_get required <<<"$factory_json")
          echo "        store         $f_store ($f_total scenarios, $f_required required)"
          inv_count=$(json_len invalid <<<"$factory_json")
          inv_i=0
          while [ "$inv_i" -lt "$inv_count" ]; do
            missing "scenario $(json_get "invalid.$inv_i.file" <<<"$factory_json"): $(json_get "invalid.$inv_i.reason" <<<"$factory_json")"
            inv_i=$((inv_i + 1))
          done
          if [ ! -d "$f_store" ]; then
            optional "scenario store not created yet: $f_store"
          elif [ "$f_mode" = "dark" ] && [ "$f_required" -eq 0 ]; then
            missing "factory dark: no valid required scenario in $f_store (seed the store)"
          fi
        fi
      fi
    fi
  fi

  # --- policy (permission-policy spec §8) ---------------------------------------
  # Same one-evaluator discipline as the factory report: doctor imports loadPolicy
  # from policy.ts, so the doctor's "loaded/valid" means exactly what the hook's
  # loader means — the doctor cannot drift from the hook on what a broken policy is.
  # The MAIN root is passed as the policy root (a checkout may be a linked worktree;
  # the config and permissions.json live in the main tree).
  policy_perm_file="$DL_ROOT/permissions.json"
  policy_active_files=0
  [ -n "$(cfg policy "")" ] && policy_active_files=1   # explicit policy block in .devloop.json
  [ -f "$policy_perm_file" ] && policy_active_files=1
  if [ "$policy_active_files" -eq 0 ]; then
    optional "policy not configured (no policy block, no permissions.json — inactive by design) — arm it opt-in: scripts/policy.sh seed"
  elif ! command -v node >/dev/null 2>&1; then
    missing "node (the policy files are present but cannot be validated without it)"
  else
    policy_src=""
    for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
      if [ -f "$cand/policy.ts" ] && [ -f "$cand/config.ts" ]; then policy_src=$cand; break; fi
    done
    if [ -z "$policy_src" ]; then
      optional "policy report unavailable (evaluator source not found)"
    else
      policy_err=$(mktemp)
      # EXIT trap owns the temp file until the normal path resets it (the factory pattern).
      trap 'rm -f "$policy_err"' EXIT
      policy_json=$(
        POLICY_SRC=$policy_src POLICY_ROOT=$DL_ROOT node --input-type=module -e '
const { loadPolicy } = await import(process.env.POLICY_SRC + "/policy.ts");
const policy = loadPolicy(process.env.POLICY_ROOT);
const counts = { deny: 0, ask: 0, allow: 0 };
for (const r of policy.rules) counts[r.cls]++;
process.stdout.write(JSON.stringify({ ok: policy.ok, error: policy.error ?? null, posture: policy.config.posture, hasPermissionsFile: policy.hasPermissionsFile, counts }));
' 2>"$policy_err"
      )
      if [ -z "$policy_json" ]; then
        # First line of stderr only (the factory pattern): name the error class, do not
        # re-print source text; the one-shot's own output was empty, so no store paths
        # can travel either.
        perr_first=$(head -n 1 "$policy_err")
        missing "policy report (node import failed${perr_first:+: $perr_first})"
      else
        if [ "$(json_get ok <<<"$policy_json")" != "true" ]; then
          # Broken PRESENT file: the hook fails closed (it denies everything non-trusted
          # while the policy is broken), so doctor names the error AND the repair.
          missing "policy: $(json_get error <<<"$policy_json") (repair the policy files — while broken the policy FAILS CLOSED and denies everything non-trusted)"
        else
          p_posture=$(json_get posture <<<"$policy_json")
          if [ "$(json_get hasPermissionsFile <<<"$policy_json")" = "true" ]; then
            ok "policy loaded (posture $p_posture; rules: $(json_get counts.deny <<<"$policy_json") deny, $(json_get counts.ask <<<"$policy_json") ask, $(json_get counts.allow <<<"$policy_json") allow)"
          else
            ok "policy posture $p_posture (knobs only — no permissions.json)"
          fi
          # Shim presence: PATH-resolved realpath inside the installed scripts/policy-shims.
          # Spec §8: an uninstall that removes shims but leaves the policy is a BROKEN
          # state, not a quiet bypass — MISSING, fail closed.
          shim_c=$(dl_canonical "$DL_ROOT/scripts/policy-shims")
          shim_missing=""
          for bin in git gh; do
            bin_path=$(command -v "$bin" 2>/dev/null) || { shim_missing=${shim_missing:+$shim_missing, }$bin; continue; }
            case "$(dl_canonical "$bin_path")" in
              "$shim_c"/*) ;;
              *) shim_missing=${shim_missing:+$shim_missing, }$bin ;;
            esac
          done
          if [ -z "$shim_missing" ]; then
            ok "policy shims on PATH (git, gh)"
          else
            missing "policy shims on PATH ($shim_missing) — policy is active but the Layer-2 guarantee is absent (rerun scripts/install.sh)"
          fi
          # Token dir (spec §6): phase 1 observes and notes; the 0700/0600 pin lands in
          # P6, so a loose dir is a NOTE here — observability, not a wall, until then.
          tok_dir="$DL_STATE/dev-loop-tokens"
          if [ ! -d "$tok_dir" ]; then
            optional "policy token dir not created yet ($tok_dir — phase 2)"
          else
            tok_mode=$(stat -c %a "$tok_dir" 2>/dev/null)
            tok_owner=$(stat -c %U "$tok_dir" 2>/dev/null)
            if [ "$tok_mode" = 700 ] && [ -n "$tok_owner" ] && [ "$tok_owner" = "$(id -un)" ]; then
              ok "policy token dir ($tok_dir, 0700)"
            else
              optional "policy token dir is ${tok_mode:-unreadable} owned by ${tok_owner:-unknown} — 0700 owner-only is the P6 pin ($tok_dir)"
            fi
          fi
        fi
      fi
      rm -f "$policy_err"
      trap - EXIT
    fi
  fi
  if [ -f "$DL_ROOT/AGENTS.md" ]; then ok "AGENTS.md"; else missing "AGENTS.md (run the devloop setup skill)"; fi
  if [ -n "$DEC_JOURNAL" ]; then
    if [ -f "$DEC_JOURNAL" ]; then ok "decisions journal $DEC_JOURNAL_REL"; else optional "no decisions journal at $DEC_JOURNAL_REL"; fi
  fi
fi

# --- provenance stamp (ticket #428) -------------------------------------------------------
# install.sh writes .pi/MULTIPI-STAMP at the end of a successful run: the source commit
# oid, the UTC install time and the installer version. The doctor reads it for ONE
# advisory NOTE — never counted, never blocking: staleness is discoverable, not a breakage
# (the NOTE-vs-MISSING choice is recorded in DECISIONS). No stamp, or no oid in it:
# silence — a tree installed before the stamp existed is not a problem. `oid=unknown`
# is install.sh's MISSING-oid marker for a source tree without git metadata (the
# export-without-.git shape, #431): a present string carrying no oid information, so
# it reads exactly like no oid at all — the stamp file remains the record.
# The upstream source resolves in two steps: MULTIPI_SOURCE (the documented seam, §13)
# when it names a usable git checkout, else a sibling `multipi` clone beside the target.
# With neither, the stamp alone is the record.
if [ -n "$DL_ROOT" ] && [ -f "$DL_ROOT/.pi/MULTIPI-STAMP" ]; then
  stamp_oid=$(sed -nE 's/^oid=(.*)$/\1/p' "$DL_ROOT/.pi/MULTIPI-STAMP" | head -n1)
  stamp_at=$(sed -nE 's/^installed=(.*)$/\1/p' "$DL_ROOT/.pi/MULTIPI-STAMP" | head -n1)
  stamp_ver=$(sed -nE 's/^installer=(.*)$/\1/p' "$DL_ROOT/.pi/MULTIPI-STAMP" | head -n1)
  if [ "$stamp_oid" = "unknown" ]; then stamp_oid=""; fi
  if [ -n "$stamp_oid" ]; then
    stamp_when="${stamp_at:-unknown time}${stamp_ver:+ ($stamp_ver)}"
    prov_up=""
    if [ -n "${MULTIPI_SOURCE:-}" ] && git -C "$MULTIPI_SOURCE" rev-parse --verify -q HEAD >/dev/null 2>&1; then
      prov_up=$MULTIPI_SOURCE
    else
      prov_sib="$(dirname "$DL_ROOT")/multipi"
      # A target repo NAMED multipi that is not the source would resolve the sibling to
      # ITSELF — a phantom "upstream ... ahead" note about the target's own history
      # (review-428). A sibling is by definition not the target: skip it when the
      # canonical paths coincide (dl_canonical folds symlinks and dots).
      if [ "$(dl_canonical "$prov_sib")" != "$(dl_canonical "$DL_ROOT")" ] &&
        git -C "$prov_sib" rev-parse --verify -q HEAD >/dev/null 2>&1; then
        prov_up=$prov_sib
      fi
    fi
    if [ -z "$prov_up" ]; then
      optional "provenance: installed $stamp_oid at $stamp_when — no upstream source resolved (MULTIPI_SOURCE or a sibling multipi clone); the stamp alone is the record"
    else
      prov_head=$(git -C "$prov_up" rev-parse HEAD 2>/dev/null)
      if [ -n "$prov_head" ] && git -C "$prov_up" merge-base --is-ancestor "$stamp_oid" "$prov_head" 2>/dev/null; then
        prov_ahead=$(git -C "$prov_up" rev-list --count "$stamp_oid..$prov_head" 2>/dev/null)
        case $prov_ahead in '' | *[!0-9]*) prov_ahead="" ;; esac
        if [ -n "$prov_ahead" ] && [ "$prov_ahead" -gt 0 ]; then
          optional "provenance: installed $stamp_oid at $stamp_when — upstream $prov_up is $prov_ahead commit$([ "$prov_ahead" -eq 1 ] || printf s) ahead ($prov_head): rerun install.sh from the source to sync"
        else
          optional "provenance: installed $stamp_oid at $stamp_when — matches upstream $prov_up ($prov_head)"
        fi
      else
        optional "provenance: installed $stamp_oid at $stamp_when — upstream $prov_up is at ${prov_head:-unknown}: the installed oid is not in the upstream history"
      fi
    fi
  fi
fi

# Orphaned local branches (review of #15): a local branch with no worktree and no remote
# counterpart is the residue of a failed `git branch -D` after a worktree removal. It is
# NOTED, never counted — notes are advisory, and deleting a branch is the operator's consent
# (the same collector-not-bulldozer stance as cleanup-worktrees.sh). The remote probe is
# SKIPPED when the remote itself is absent: `git remote get-url` failing must not read as
# "every branch not on origin" — with no remote the scan cannot classify anything.
if [ -n "$DL_ROOT" ] && git -C "$DL_ROOT" remote get-url "$DL_REMOTE" >/dev/null 2>&1; then
  checked=""
  while IFS= read -r line; do
    case $line in branch*) checked+="${line#branch }"$'\n' ;; esac
  done < <(git -C "$DL_ROOT" worktree list --porcelain 2>/dev/null)
  while IFS= read -r br; do
    [ -n "$br" ] || continue
    [ "$br" = "$DL_BASE" ] && continue
    git -C "$DL_ROOT" rev-parse -q --verify "$DL_REMOTE/$br" >/dev/null 2>&1 && continue
    case "$checked" in *"refs/heads/$br"$'\n'*) continue ;; esac
    optional "orphaned local branch $br (no worktree, not on $DL_REMOTE — a failed branch -D?)"
  done < <(git -C "$DL_ROOT" for-each-ref --format='%(refname:short)' refs/heads 2>/dev/null)
fi

# Stale lifecycle labels (ticket #143): the label line IS the loop state — at most one
# lifecycle label (dl/in-progress, dl/in-review, dl/approved, dl/gated, dl/merged) is
# current at a time, each transition retiring the previous. Accumulation — an OPEN issue
# carrying >1, a CLOSED issue carrying one other than dl/merged — is NOTED, never counted
# (the same collector-not-bulldozer stance as the orphan-branch scan above): the repair is
# a one-line edit the operator makes with consent. dl/blocked and dl/area/* pause and
# classify, respectively — they are not lifecycle labels and never count. The scan is
# skipped silently when gh is missing, unauthenticated or the tracker query fails: a
# degraded tracker is already named by the auth check above, and the scan must not turn
# the outage into per-issue noise.
LC_LIFECYCLE=(dl/in-progress dl/in-review dl/approved dl/gated dl/merged)
lc_is_lifecycle() { local l; for l in "${LC_LIFECYCLE[@]}"; do [ "$1" = "$l" ] && return 0; done; return 1; }
lc_pairs() { # LC_PAIRS ISSUE_LIST_JSON -> one "<number><TAB><label>" line per attached label
  if command -v jq >/dev/null 2>&1; then
    jq -r '.[] | .number as $n | (.labels // [])[] | "\($n)\t\(.name)"' <<<"$1"
  else
    python3 -c 'import json,sys
for r in json.loads(sys.stdin.read()):
    for l in (r.get("labels") or []):
        print("%d\t%s" % (r["number"], l["name"]))' <<<"$1"
  fi
}
lc_scan_state() { # LC_SCAN_STATE STATE — note the stale accumulations among that state's issues
  local state=$1 rows
  rows=$(gh issue list --state "$state" --json number,labels --limit 500 2>/dev/null) || return 0
  local -A have=()
  local n l
  while IFS=$'\t' read -r n l; do
    [ -n "$n" ] || continue
    lc_is_lifecycle "$l" || continue
    have[$n]="${have[$n]:+${have[$n]}, }$l"
  done < <(lc_pairs "$rows")
  local seps
  for n in "${!have[@]}"; do
    if [ "$state" = open ]; then
      seps=${have[$n]//[^,]}
      [ $(( ${#seps} + 1 )) -gt 1 ] &&
        optional "stale lifecycle labels: open #${n} carries ${have[$n]} — each transition retires the previous (want at most one)"
    else
      [ "${have[$n]}" != "dl/merged" ] &&
        optional "stale lifecycle labels: closed #${n} carries ${have[$n]} — a closed issue ends with dl/merged (+ dl/area/*, dl/blocked)"
    fi
  done
}
if [ -n "$DL_ROOT" ] && command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  lc_scan_state open
  lc_scan_state closed
fi

# Roles (spec 2026-12-09 §1): the role set the dispatch tool accepts — the bundled roles
# plus the project's `.pi/agents` AS COMMITTED ON THE BASE BRANCH — and the `roles` config
# block. Computed by importing the extension's own modules (one notion of discovery and of
# the config, shared with the tool). A `roles.<name>` override that names no role is a
# PROBLEM (a typo silently pins nothing); an `inputs: image` role with no image-capable
# model in pi's models.json is a note — it will run in text mode. Built-in provider models
# are not listed in models.json, so that note is advisory.
if [ -n "$DL_ROOT" ] && [ -f "$DL_CONFIG" ] && command -v node >/dev/null 2>&1; then
  roles_src=""
  for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
    if [ -f "$cand/roles.ts" ] && [ -f "$cand/config.ts" ]; then roles_src=$cand; break; fi
  done
  if [ -n "$roles_src" ]; then
    roles_out=$(
      cd "$DL_ROOT" && ROLES_SRC=$roles_src node --input-type=module -e '
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import os from "node:os";
import path from "node:path";
const { loadConfig, allStages } = await import(process.env.ROLES_SRC + "/config.ts");
const { discoverRoles, isPinnedRole } = await import(process.env.ROLES_SRC + "/roles.ts");
const { resolveVars, placeholders, varFileProblem, isVarName, SPEC_VAR } = await import(process.env.ROLES_SRC + "/vars.ts");
const cfg = loadConfig(process.cwd());
if (cfg) {
  const bundled = [path.join(process.env.ROLES_SRC, "..", "agents"), path.join(process.env.ROLES_SRC, "..", "..", "agents")].find((d) => existsSync(d)) ?? "";
  const cache = mkdtempSync(path.join(os.tmpdir(), "multipi-doctor-roles-"));
  let roles = [];
  try {
    roles = discoverRoles(bundled, path.join(cfg.root, ".pi", "agents"), { root: cfg.root, branch: cfg.baseBranch, cacheDir: cache });
  } finally {
    rmSync(cache, { recursive: true, force: true });
  }
  const names = roles.map((r) => r.name);
  const project = roles.filter((r) => !isPinnedRole(r.name));
  console.log("ok\troles: " + names.length + " (" + (project.length ? "project: " + project.map((r) => r.name + " [" + r.contract + ", " + r.cwd + (r.inputs ? ", inputs " + r.inputs : "") + "]").join(", ") : "no project roles") + ")");
  for (const [name, o] of Object.entries(cfg.roles)) {
    if (!names.includes(name)) console.log("problem\troles." + name + " in the config names no role (known: " + names.join(", ") + ")");
    else console.log("ok\troles." + name + ": " + [o.model ? "model " + o.model : "", o.thinking ? "thinking " + o.thinking : ""].filter(Boolean).join(", "));
  }
  // Stages (spec 2026-12-09 §2): what the parser kept, checked against the roles. The
  // parser already drops (and warns about) an entry with an invalid name or hook point; the raw
  // count shows such a drop here.
  let rawStages = 0;
  try {
    const raw = JSON.parse(readFileSync(process.env.MULTIPI_CONFIG || path.join(cfg.root, ".devloop.json"), "utf8")).stages;
    rawStages = Array.isArray(raw) ? raw.length : 0;
  } catch { /* unreadable: the config check above already said so */ }
  if (rawStages > cfg.stages.length) console.log("problem\t" + (rawStages - cfg.stages.length) + " stages entry(ies) are invalid and were dropped (name not [a-z0-9-]+ or repeated, no role, or at not ticket/plan/review)");
  // The plan loop (spec 2026-12-09 §4): its two built-in stages ride the same checks below.
  console.log("ok\tplan loop: review " + (cfg.plan.review ? "on" : "off (lint only)") + ", max_rounds " + (cfg.plan.maxRounds > 0 ? cfg.plan.maxRounds : "off (no cap)") + ", design direction " + (cfg.plan.designDirection || "not set"));
  for (const st of allStages(cfg)) {
    const role = roles.find((r) => r.name === st.role);
    const label = "stage " + st.name + " (" + st.at + ", role " + st.role + (st.required ? ", required" : ", not required") + ")";
    if (!role) { console.log("problem\t" + label + ": the role does not exist (known: " + names.join(", ") + ")"); continue; }
    if (role.contract === "status") { console.log("problem\t" + label + ": the role has contract status; a stage needs verdict or score"); continue; }
    if (role.contract === "score" && !st.rubric) { console.log("problem\t" + label + ": the role has contract score and the stage has no rubric"); continue; }
    console.log("ok\t" + label);
    if (st.prepare && !st.trustedPaths) console.log("note\t" + "stage " + st.name + ": prepare is set without trusted_paths — a script it runs comes from the branch under review");
  }
  // Variables (spec 2026-12-09-config-variables): the raw block shows what the parser
  // dropped; the values are the CURRENT ones (a ticket keeps the values of its stamp).
  let rawCfg = {};
  try { rawCfg = JSON.parse(readFileSync(process.env.MULTIPI_CONFIG || path.join(cfg.root, ".devloop.json"), "utf8")); } catch { /* reported above */ }
  const rawVars = rawCfg.vars && typeof rawCfg.vars === "object" && !Array.isArray(rawCfg.vars) ? rawCfg.vars : {};
  const now = resolveVars(cfg).values;
  for (const [name, def] of Object.entries(rawVars)) {
    if (!isVarName(name)) { console.log("problem\tvars: the name " + JSON.stringify(name) + " is invalid (use [a-z][a-z0-9_]*)"); continue; }
    if (name === SPEC_VAR) { console.log("problem\tvars." + name + ": the name is reserved for the built-in variable"); continue; }
    if (!Object.hasOwn(cfg.vars, name)) { console.log("problem\tvars." + name + ": neither a string nor {file: <repo path>}"); continue; }
    const d = cfg.vars[name];
    const problem = typeof d === "string" ? null : varFileProblem(cfg.root, d.file);
    if (problem) console.log("problem\tvars." + name + ": " + problem + " (" + d.file + ")");
    else if (!Object.hasOwn(now, name)) console.log("problem\tvars." + name + ": the value is not one path segment ([A-Za-z0-9][A-Za-z0-9._-]*), so the variable is unset");
    else console.log("ok\tvars." + name + " = " + now[name] + (typeof d === "string" ? "" : " (first line of " + d.file + ")"));
  }
  const known = new Set([...Object.keys(cfg.vars), SPEC_VAR]);
  const expanding = [["plan.design_direction", [cfg.plan.designDirection || ""]]];
  for (const st of cfg.stages) expanding.push(["stages[" + st.name + "].paths", st.paths || []], ["stages[" + st.name + "].trusted_paths", st.trustedPaths || []]);
  for (const [key, texts] of expanding) {
    for (const name of new Set(texts.flatMap(placeholders))) {
      if (!known.has(name)) console.log("problem\t" + key + " names {{" + name + "}}, which is no known variable (known: " + [...known].sort().join(", ") + ")");
    }
  }
  // The session folders (spec 2026-12-10-state-dir-variables): notes_dir and reports_dir
  // expand project variables only; an unknown name, {{spec}} or a variable with no value
  // stops the session start, so each one is a problem here.
  {
    const { resolveSessionPaths, recordedSessionPaths } = await import(process.env.ROLES_SRC + "/sessionpaths.ts");
    const { resolveState } = await import(process.env.ROLES_SRC + "/config.ts");
    const sp = resolveSessionPaths(cfg);
    for (const e of sp.errors) console.log("problem\t" + e);
    if (sp.paths) {
      const pairs = Object.keys(sp.paths.vars).sort().map((k) => k + "=" + sp.paths.vars[k]).join(" ");
      console.log("ok\tsession folders (current values" + (pairs ? ": " + pairs : "") + "): notes " + sp.paths.notes + ", reports " + sp.paths.reports);
      const rec = recordedSessionPaths(resolveState(process.cwd()));
      if (rec && (rec.notes !== sp.paths.notes || rec.reports !== sp.paths.reports)) console.log("note\ta live session recorded other folders (notes " + rec.notes + ", reports " + rec.reports + "): it keeps them until it ends");
    }
  }
  // A placeholder anywhere else is literal text: say so once per key.
  const literal = [];
  const walk = (v, key) => {
    if (typeof v === "string") { if (placeholders(v).length > 0) literal.push(key); }
    else if (Array.isArray(v)) v.forEach((x, i) => walk(x, key + "[" + i + "]"));
    else if (v && typeof v === "object") for (const [k, x] of Object.entries(v)) walk(x, key ? key + "." + k : k);
  };
  walk(rawCfg, "");
  for (const key of literal) {
    if (key === "notes_dir" || key === "reports_dir" || key === "plan.design_direction" || /^stages\[\d+\]\.(paths|trusted_paths)\[\d+\]$/.test(key) || key === "docs.prd" || /^docs\.prd\[\d+\]$/.test(key) || key === "docs.ledger" || key === "docs.decisions" || key.startsWith("vars.")) continue;
    console.log("note\t" + key + " holds a {{name}} placeholder, but this key does not expand variables: the text is literal" + (/\.prepare$/.test(key) ? " (a prepare command reads the MULTIPI_VAR_<NAME> exports)" : ""));
  }
  const wantImage = roles.filter((r) => r.inputs === "image");
  if (wantImage.length > 0) {
    const file = path.join(process.env.PI_CODING_AGENT_DIR || path.join(os.homedir(), ".pi", "agent"), "models.json");
    let image = 0;
    const walk = (v) => {
      if (Array.isArray(v)) v.forEach(walk);
      else if (v && typeof v === "object") {
        if (Array.isArray(v.input) && v.input.includes("image")) image += 1;
        Object.values(v).forEach(walk);
      }
    };
    try { walk(JSON.parse(readFileSync(file, "utf8"))); } catch { /* no models.json: zero listed */ }
    if (image === 0) console.log("note\t" + wantImage.map((r) => r.name).join(", ") + " wants images, and models.json lists no model with image input: it will run in text mode unless a built-in provider model can see");
    else console.log("ok\timage input: " + image + " model(s) in models.json for " + wantImage.map((r) => r.name).join(", "));
  }
}' 2>/dev/null
    ) || roles_out=""
    if [ -z "$roles_out" ]; then
      optional "role report unavailable (the extension modules did not load)"
    else
      while IFS=$'\t' read -r kind msg; do
        case $kind in
          ok) ok "$msg" ;;
          problem) problem "$msg" ;;
          note) optional "$msg" ;;
        esac
      done <<<"$roles_out"
    fi
  fi
fi

# --- docs (spec ledger §1/§8, ticket #187): the PRD files and the ledger ---------------
# Checked ONLY when docs.prd is set (dormant otherwise — spec 2026-12-12 §1). Resolution
# goes through the ONE resolver (vars-cli path, the current project values) BEFORE the
# exists/parse checks; the ledger is parsed by dl_ledger_parse (lib/common.sh — the same
# parser the gate reads). Severity per defect class: a missing docs.prd file is a PROBLEM
# naming the file; the ledger ABSENT is the not-seeded note, never a PROBLEM (the normal
# phase-0/first-slice state); a ledger present but unparseable is a PROBLEM naming the line.
# A resolver that cannot RUN (any failure other than its named rc 2 — a broken extension
# copy under a foreign manifest, a node crash) is the factory posture: a note carrying the
# reason, never a PROBLEM — and only when docs.prd is set (a dormant config has no docs
# surface to report on). rc 2 is the resolver ANSWERING with a named defect (an unresolved
# placeholder, no config found): that stays a PROBLEM.
if [ -n "$DL_ROOT" ] && [ -f "$DL_CONFIG" ]; then
  docs_src=$(dl_ext_src) || docs_src=""
  docs_cfg=$(cfg docs.prd "")
  docs_set=no
  if [ -n "$docs_cfg" ] && [ "$docs_cfg" != "[]" ]; then docs_set=yes; fi
  if [ -n "$docs_src" ] && command -v node >/dev/null 2>&1; then
    docs_err=$(mktemp)
    # EXIT trap owns the temp file until the normal path resets it (the factory pattern).
    trap 'rm -f "$docs_err"' EXIT
    docs_prd=$(cd "$DL_ROOT" && node "$docs_src/vars-cli.ts" path docs.prd 2>"$docs_err"); docs_rc=$?
    docs_ledger=""; docs_lrc=0
    if [ "$docs_rc" -eq 0 ] && [ -n "$docs_prd" ]; then
      docs_ledger=$(cd "$DL_ROOT" && node "$docs_src/vars-cli.ts" path docs.ledger 2>"$docs_err"); docs_lrc=$?
    fi
    if [ "$docs_rc" -eq 2 ] || [ "$docs_lrc" -eq 2 ]; then
      problem "$(dl_first_err "$docs_err" | sed 's/^multipi: //')"
    elif [ "$docs_rc" -ne 0 ] || [ "$docs_lrc" -ne 0 ]; then
      # The resolver itself failed: the factory posture (a note, never a PROBLEM), and
      # only when docs.prd is set — a dormant config stays silent.
      if [ "$docs_set" = yes ]; then
        optional "docs report unavailable (resolver failed: $(dl_first_err "$docs_err"))"
      fi
    elif [ -n "$docs_prd" ]; then
      while IFS= read -r pf; do
        [ -n "$pf" ] || continue
        if [ -f "$pf" ]; then ok "docs.prd: $pf"; else problem "docs.prd: the file is missing: $pf"; fi
      done <<<"$docs_prd"
      if [ ! -f "$docs_ledger" ]; then
        optional "ledger not seeded yet: $docs_ledger"
      elif docs_out=$(dl_ledger_parse "$docs_ledger" 2>"$docs_err"); then
        ok "ledger $docs_ledger ($(grep -c '^section' <<<"$docs_out") sections, $(grep -c '^row' <<<"$docs_out") rows)"
      else
        problem "docs.ledger: $(head -n 1 "$docs_err" | sed 's/^multipi: ledger: //')"
      fi
    fi
    rm -f "$docs_err"
    trap - EXIT
  elif [ "$docs_set" = yes ]; then
    # docs.prd is set but the report cannot run — say so (a dormant config stays silent).
    if [ -z "$docs_src" ]; then optional "docs report unavailable (extension source not found)"
    else optional "docs report skipped (node not found)"; fi
  fi

  # --- prose trend (plain-language spec §4.5, ticket #210) ---------------------------
  # ONE information line — never a PROBLEM, never counted (the ready count and the rc
  # are untouched whatever the content: long text does not stop the loop). The share
  # comes from the ONE engine (prose.ts lintProseWithTotals — findings + the sentence
  # denominator over the WHOLE file, the trend surface, never a diff, never a second
  # sentence splitter); a zero-sentence file prints the pinned `n/a` placeholder instead
  # of a share — never NaN or Infinity. The open-ticket count lints each open body with
  # both rule ids; gh unusable (missing, unauthenticated, or the list query
  # failing) degrades that part to an explicit unavailable note — the file shares still
  # print. #417: prose off (an absent block or `prose: false`) prints the off state
  # line instead of silence — the default is visible. Compute-then-tally:
  # node prints one JSON object, doctor renders the line (the factory/policy pattern).
  if [ "$cfg_valid" -eq 1 ]; then
    prose_src=""
    for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
      if [ -f "$cand/prose.ts" ] && [ -f "$cand/config.ts" ]; then prose_src=$cand; break; fi
    done
    if [ -z "$prose_src" ]; then
      optional "prose trend report unavailable (prose engine source not found)"
    elif ! command -v node >/dev/null 2>&1; then
      optional "prose trend report skipped (node not found)"
    else
      # The open-issue bodies travel through a temp file (the env carries the PATH, never
      # the data — the stage's pattern). Every unusable-tracker shape (no gh, no auth, a
      # failed list query) leaves the file empty or the var unset: node reads an unusable
      # list as UNAVAILABLE, never as zero.
      prose_issues=""
      if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
        prose_issues=$(mktemp)
        gh issue list --state open --json number,body --limit 500 >"$prose_issues" 2>/dev/null || true
      fi
      prose_err=$(mktemp)
      # EXIT trap owns the temp files until the normal path resets them (the factory pattern).
      trap 'rm -f "$prose_err" "$prose_issues"' EXIT
      prose_json=$(
        cd "$DL_ROOT" && PROSE_SRC=$prose_src PROSE_ISSUES_FILE="$prose_issues" node --input-type=module -e '
const { loadConfig } = await import(process.env.PROSE_SRC + "/config.ts");
const { lintProseWithTotals, lintProse } = await import(process.env.PROSE_SRC + "/prose.ts");
const { globSync, readFileSync } = await import("node:fs");
const cfg = loadConfig(process.cwd());
if (!cfg || cfg.prose === false) {
  process.stdout.write(JSON.stringify({ enabled: false }));
} else {
  const rules = { maxSentenceWords: cfg.prose.maxSentenceWords, maxParagraphSentences: cfg.prose.maxParagraphSentences };
  const files = [];
  const seen = new Set();
  for (const pat of cfg.prose.paths) {
    let matches = [];
    try { matches = globSync(pat); } catch { matches = []; }
    for (const f of matches.sort()) {
      if (seen.has(f)) continue; // a file two patterns match is listed once
      seen.add(f);
      let text;
      try { text = readFileSync(f, "utf8"); } catch { continue; } // unreadable: the trend skips what it cannot read
      const r = lintProseWithTotals(text, rules);
      const long = r.findings.filter((x) => x.rule === "long-sentence").length;
      files.push({ path: f, total: r.totalSentences, long, pct: r.totalSentences > 0 ? Math.round((100 * long) / r.totalSentences) : null });
    }
  }
  let tickets = { ok: false, count: 0 };
  const issueFile = process.env.PROSE_ISSUES_FILE;
  if (issueFile) {
    try {
      const rows = JSON.parse(readFileSync(issueFile, "utf8"));
      if (Array.isArray(rows)) {
        let count = 0;
        for (const row of rows) {
          if (row && typeof row.body === "string" && lintProse(row.body, rules).length > 0) count++;
        }
        tickets = { ok: true, count };
      }
    } catch { /* an unusable list reads as unavailable, never as zero */ }
  }
  process.stdout.write(JSON.stringify({ enabled: true, files, tickets }));
}
' 2>"$prose_err"
      )
      if [ -z "$prose_json" ]; then
        perr_first=$(head -n 1 "$prose_err")
        optional "prose trend report unavailable (node import failed${perr_first:+: $perr_first})"
      elif [ "$(json_get enabled <<<"$prose_json")" = "true" ]; then
        # Render ONE line: `<path> <long>/<total> (<pct>%)` per file — `n/a` when the
        # file holds zero sentences — then the ticket part. An empty match set says so.
        prose_line=""
        prose_n=$(json_len files <<<"$prose_json")
        pi=0
        while [ "$pi" -lt "$prose_n" ]; do
          pp=$(json_get "files.$pi.path" <<<"$prose_json")
          pt=$(json_get "files.$pi.total" <<<"$prose_json")
          pl=$(json_get "files.$pi.long" <<<"$prose_json")
          if [ "$pt" = "0" ]; then pshare="n/a"; else pshare="$pl/$pt ($(json_get "files.$pi.pct" <<<"$prose_json")%)"; fi
          if [ -n "$prose_line" ]; then prose_line+="; "; fi
          prose_line+="$pp $pshare"
          pi=$((pi + 1))
        done
        [ -n "$prose_line" ] || prose_line="no files matched prose.paths"
        if [ "$(json_get tickets.ok <<<"$prose_json")" = "true" ]; then
          echo "info prose: $prose_line; open tickets with findings: $(json_get tickets.count <<<"$prose_json")"
        else
          echo "info prose: $prose_line; open tickets: unavailable (gh)"
        fi
      else
        # enabled false: the prose lint is off (#417 made the default visible) — ONE
        # info line names the off state and the opt-in. An invalid config never reaches
        # here (the section is gated on cfg_valid); an unreadable config reads as off.
        echo "info prose: off (default; opt in with a prose block)"
      fi
      rm -f "$prose_err" "$prose_issues"
      trap - EXIT
    fi
    # --- decisions: compact (ticket #212; resolved journal, ticket #274; hysteresis #280) --
    # ONE information line — never a PROBLEM, never counted (the ready count and the
    # rc are untouched whatever the content): the journal's live entries past
    # prose.decision_entries (the TRIGGER, ticket #280) report the trigger state —
    # the GATE compacts an over-trigger journal on the next train, no ticket involved.
    # The journal is the RESOLVED docs.decisions path, resolved once at the top. The
    # count rides the ONE grammar (common.sh dl_journal_index — the same reading
    # docs-archive.sh and the gate's compaction leg use). prose off (#417: an absent
    # block or `prose: false`) prints no line; an unresolved path, an INVALID config (no
    # path resolves — the line never falls back to a root literal, ticket #294), an
    # unreadable journal print no line and write no stderr (the -r guard keeps the
    # grammar reader from ever opening it); a malformed knob is a NOTE, never a problem.
    dec_prose=$(cfg prose '')
    if [ -n "$dec_prose" ] && [ "$dec_prose" != false ] && [ -n "$DEC_JOURNAL" ] && [ -f "$DEC_JOURNAL" ] && [ -r "$DEC_JOURNAL" ]; then
      dec_trigger=$(cfg prose.decision_entries 100)
      case $dec_trigger in
        "" | *[!0-9]* | 0)
          optional "decisions journal count skipped (prose.decision_entries: \"$dec_trigger\" is not a positive integer)"
          ;;
        # The canonical-form check mirrors docs-archive (ticket #370, as #366 did
        # for the keep floor). A leading-zero value is refused there, and the gate
        # suspends compaction on it. The count skips here with the same reading,
        # never as "(0100)" — no other surface would honour that value.
        0*)
          optional "decisions journal count skipped (prose.decision_entries: \"$dec_trigger\" is not a canonical number: drop the leading zeros)"
          ;;
        *)
          dec_n=$(dl_journal_index "$DEC_JOURNAL" | LC_ALL=C awk 'END{print NR}')
          if [ "$dec_n" -gt "$dec_trigger" ]; then
            dec_keep=$(cfg prose.decision_keep 40)
            case $dec_keep in
              # The canonical-form check mirrors docs-archive (ticket #366).
              # A leading-zero value is refused there, so the line never
              # advertises it as the floor. It would promise a move the gate
              # can never make.
              "" | *[!0-9]* | 0*) dec_keep_note="" ;;
              *) dec_keep_note=" ($dec_keep)" ;;
            esac
            echo "info decisions: compact — $dec_n entries over the prose.decision_entries trigger ($dec_trigger) — the gate compacts to prose.decision_keep$dec_keep_note on the next train"
          fi
          ;;
      esac
    fi
  fi
fi

# Extension runtime: the installed extension imports typebox and the pi package at load time;
# a repo missing either dies inside pi with an inscrutable load error, so doctor catches it here.
# Resolution is probed with Node's own resolver FROM THE EXTENSION DIRECTORY — the same lookup
# pi performs when it loads the extension. The probe silences stdout while a package is imported
# (so dependency side-effects cannot masquerade as verdicts) and prints exactly one verdict line
# per known package that fails to load (does not resolve, or throws at evaluation).
if [ -n "$DL_ROOT" ] && [ -d "$DL_ROOT/.pi/extensions/multipi-devloop" ]; then
  if ! command -v node >/dev/null 2>&1; then
    missing "node (the devloop extension cannot run; install Node.js)"
  else
    probe_out=$(
      cd "$DL_ROOT/.pi/extensions/multipi-devloop" && node --input-type=module -e '
const say = process.stdout.write.bind(process.stdout);
for (const pkg of ["typebox", "@earendil-works/pi-coding-agent"]) {
  process.stdout.write = () => true; // swallow import-time side effects of a dependency
  let missed = false;
  try { await import(pkg); } catch { missed = true; } finally { process.stdout.write = say; }
  if (missed) say(pkg + "\n");
}
' 2>/dev/null
    )
    probe_rc=$?
    # Only verdict lines for the two known packages count as missing-package names; any other
    # line (or a non-zero probe exit) means the probe itself did not run cleanly — nothing
    # beyond the extracted names was verified, so it is reported as its own MISSING line.
    known_missing=''
    probe_bad=0
    while IFS= read -r line; do
      case "$line" in
        typebox | @earendil-works/pi-coding-agent) known_missing+="$line"$'\n' ;;
        '') ;;
        *) probe_bad=1 ;;
      esac
    done <<<"$probe_out"
    if [ -n "$known_missing" ]; then
      while IFS= read -r pkg; do
        [ -n "$pkg" ] || continue # herestring: skip the trailing empty line
        missing "$pkg (cannot be loaded from .pi/extensions/multipi-devloop; npm i -D typebox @earendil-works/pi-coding-agent)"
      done <<<"$known_missing"
    fi
    if [ "$probe_bad" -ne 0 ] || [ "$probe_rc" -ne 0 ]; then
      missing "extension runtime probe (import check did not run cleanly; node exit $probe_rc)"
    elif [ -z "$known_missing" ]; then
      ok "extension runtime (node $(node --version), typebox, pi-coding-agent)"
    fi
  fi
fi
# Provider tool-name grammar probe (ticket #107 — #99's pin as an operational surface):
# a STATIC validation of the registered control-plane tool names against the strictest
# common provider function-name grammar — NO live API call (the doctor stays offline).
# The names and the grammar come from the extension's single source (toolnames.ts), so
# this check and the unit-test pin share one list and one ruler. The provider is taken
# from MULTIPI_PROVIDER (documented operator seam), falling back to PI_PROVIDER (pi's
# shell-tool session env); MULTIPI_PROBE_TOOL_NAMES (colon-separated) is the diagnostic
# seam that what-ifs a name change (empty = unset). The evaluator is pure node, so the
# one-shot never drags the pi runtime in — the same compute-then-tally discipline as
# the factory and policy reports: node prints one JSON object, doctor applies the lines.
probe_src=""
for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
  if [ -f "$cand/toolnames.ts" ]; then probe_src=$cand; break; fi
done
if [ -z "$probe_src" ]; then
  optional "provider tool-name grammar probe unavailable (extension source not found)"
elif ! command -v node >/dev/null 2>&1; then
  optional "provider tool-name grammar probe skipped (node not found)"
else
  probe_err=$(mktemp)
  # EXIT trap owns the temp file until the normal path resets it (the factory pattern):
  # a mid-run death cannot leak it.
  trap 'rm -f "$probe_err"' EXIT
  probe_json=$(
    PROBE_SRC=$probe_src node --input-type=module -e '
const m = await import(process.env.PROBE_SRC + "/toolnames.ts");
process.stdout.write(JSON.stringify(m.probeToolNameGrammar(m.toolNamesFromEnv(process.env), m.resolveProvider(process.env))));
' 2>"$probe_err"
  )
  if [ -z "$probe_json" ]; then
    perr_first=$(head -n 1 "$probe_err")
    optional "provider tool-name grammar probe unavailable (node import failed${perr_first:+: $perr_first})"
  else
    p_provider=$(json_get provider <<<"$probe_json")
    p_strict=$(json_get strict <<<"$probe_json")
    p_count=$(json_get count <<<"$probe_json")
    [ "$p_strict" = "true" ] && p_provider="$p_provider (grammar-strict)"
    echo "        provider      $p_provider"
    bad_n=$(json_len bad <<<"$probe_json")
    bi=0
    while [ "$bi" -lt "$bad_n" ]; do
      problem "provider $p_provider rejects tool name $(json_get "bad.$bi" <<<"$probe_json") (grammar ^[A-Za-z][A-Za-z0-9_-]*\$)"
      bi=$((bi + 1))
    done
    [ "$bad_n" -eq 0 ] && ok "provider tool-name grammar ($p_count tools)"
  fi
  rm -f "$probe_err"
  trap - EXIT
fi
[ "$problems" -eq 0 ] && echo "doctor: ready" || echo "doctor: $problems problem(s)"
[ "$problems" -eq 0 ]
