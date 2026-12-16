#!/usr/bin/env bash
# scripts/ledger.sh — the writers of the spec ledger (spec 2026-12-12-spec-ledger §3,
# ticket #188). The ledger is written deterministically, never by a model and never by
# the merge step: every change rides a branch through the gate.
#
# Usage:
#   ledger.sh seed <plan-file>               write the WHOLE ledger from the plan's
#                                            `## Ledger` section on a new branch
#                                            dl/ledger-<slug>-<round> cut from the base,
#                                            push it, and write the branch's PR notes.
#                                            The rows the plan tickets' `Ledger:` lines
#                                            name are written NUMBERED (` — #<n>`, the
#                                            title→issue resolution `tickets` uses), and
#                                            a `<heading> → out of scope: <reason>` entry
#                                            seeds as a plain bullet under the ledger's
#                                            `## Out of scope` (ticket #192).
#   ledger.sh tickets <plan-file>            add ` — #<n>` to the ledger rows the plan
#                                            tickets' `Ledger:` lines name (the number
#                                            resolved from the open issue whose title
#                                            equals the planned ticket title), on the
#                                            same kind of branch.
#   ledger.sh tick <n>                       flip `[ ]` to `[x]` on the rows carrying
#                                            ` — #<n>` — the WORKING-TREE ledger and
#                                            nothing else (no commit, no branch).
#   ledger.sh add "<text>" --under "<section>"
#                                            queue an enhancement row in
#                                            <state>/ledger-pending.json; the next
#                                            seed/tickets branch writes it as
#                                            `- [ ] (new) <text>` under the named
#                                            section and clears the queue.
#
# Exit codes (pinned — docs/SPEC.md §12 carries the same table):
#   0 written — seed/tickets: the branch is written and pushed · tick: rows ticked ·
#     add: the row is queued.
#   1 nothing to write — seed: the ledger would be byte-identical to the one on the
#     base · tickets: every named row is already numbered or ticked · tick: no row
#     carries #<n> (the normal outcome for a ticket with no row), or the rows for #<n>
#     are all ticked already.
#   2 usage or config — bad arguments; docs.prd unset (seed/tickets/tick only, NEVER
#     add); a seed plan with no `## Ledger` section; a tickets `Ledger:` value matching
#     no row of the base ledger (the value named, before any branch is written); on
#     SEED or TICKETS a planned ticket title matching no open issue (the title named,
#     before any branch is written — `Ledger: none` never triggers it; an unreachable
#     tracker warns instead and leaves the rows unnumbered, ticket #192);
#     tickets with no ledger on the base (seed it first); `--under` naming a section
#     absent from an EXISTING base ledger (checked only when one exists);
#     `add --under "Out of scope"`; a corrupt ledger-pending.json; and a branch that
#     could not be committed or pushed (rc 1 would claim "nothing to write" — it is not).
#   3 the ledger on the base (seed/tickets) or in the working tree (tick) does not
#     parse — dl_ledger_parse's message names the line. add touches no ledger, never
#     exits 3 and never exits 2 on an unset docs.prd.
#
# The plan grammars this script reads (the canonical statements ride with the plan-loop
# ticket; the grammar is pinned here so reader and writer cannot diverge):
#
#   The `## Ledger` section (seed): one entry per PRD heading, in PRD order, carrying
#   the PRD's own heading text — the `##`/`###` marker as in the PRD, markers and
#   backticks tolerated exactly as the coverage parser tolerates them; each entry
#   carries its requirement rows as `- [ ] <requirement>` lines. A
#   `<heading> → out of scope: <reason>` entry seeds as a plain `- <heading> — <reason>`
#   bullet under the ledger's `## Out of scope` (an empty reason leaves the heading
#   alone) — the heading appears in no other section. The section ends at the next
#   KNOWN plan-section head (`## Ticket:`, `## Out of scope`, `## Coverage`,
#   `## Design direction`) — entry heads may carry `##` markers, so a plain "next `##`"
#   rule would cut the section at its first entry.
#
#   The `Ledger:` lines (the plan reader, shared by seed and tickets): one line per named
#   row, inside a `## Ticket:` section; the value is the row's requirement text VERBATIM
#   (the exact string after the `- [ ] ` checkbox prefix, trimmed; no checkbox, no
#   ` — #<n>` suffix); several rows are several repeated `Ledger:` lines;
#   `Ledger: none` is the exception form — it names no row, and its ticket never
#   triggers the title match below.
#
#   Seed numbers the rows the plan tickets name (ticket #192): every `Ledger:` value
#   that matches a seeded row gains ` — #<n>`. The number comes from the open issue
#   whose title equals the planned ticket title — the SAME title→number resolution
#   `tickets` uses, valid because the skill flow raises the tickets before the seed
#   branch is written. A planned ticket title matching NO open issue is rc 2 on BOTH
#   subcommands, naming the title, BEFORE any branch is written: a deliberate
#   divergence would leave a named gap row silently unnumbered forever. A down tracker
#   is not an unmatched title — it warns and leaves the rows unnumbered.
#
# Naming rules: `<prd>` (the ledger title and the file-identity marker) is the resolved
# repo-relative first `docs.prd` entry — the raw configured value when the resolved path
# falls outside the repository (an absolute config never leaks a machine path into a
# committed file). `<slug>` is the slug of the `docs.prd` basename (lower-case, runs of
# non-alphanumerics collapsed to `-`). `<round>` is one more than the HIGHEST existing
# integer suffix over `dl/ledger-<slug>-<N>` on local refs AND origin refs (a stale
# tracking ref only ever over-counts, never collides — merge.delete_branch deletes the
# branch from origin while the local leftover survives, and a reused name is
# uncreatable). The branch is written in a TEMPORARY WORKTREE and pushed from there —
# never by `checkout -b` at the repo root: the operator's root stays on the base.
#
# A planned ticket title matching NO open issue is rc 2 on both seed and tickets (#192):
# the skill flow raises the tickets before the branch is written, so an unmatched title
# means the named rows would stay unnumbered forever. `Ledger: none` never triggers it.
#
# The open-issue query behind `seed` and `tickets` is ONE `gh issue list` call capped at
# MULTIPI_LEDGER_ISSUE_LIMIT (canonical decimal positive integer, default 2000;
# malformed or non-positive ⇒ the silent default — a threshold seam never refuses, the
# MULTIPI_BOARD_HOLD_MS posture; a leading zero is non-canonical, never read as octal).
# The cap is never silent (review round 1 of #188): a list that REACHES the cap warns,
# naming the seam — an issue past the cap can never be matched, and a planned ticket
# whose issue sits past it is refused by the rc-2 title trigger; the warning names the
# real cause (raise the cap or close finished issues).
set -u
scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$scripts_dir/lib/common.sh"

LEDGER_TMP_ROOT=""
LEDGER_TMP_FILES=()
LEDGER_BRANCH=""
LEDGER_PUSHED=0
CAND_LINES=()
OOS_BULLETS=()
declare -A FLIPS=()
declare -A ISSUE_BY_TITLE=()
# The plan tickets read by ledger_plan_ticket_values: TT = the titles in plan order,
# TV = each ticket's `Ledger:` values joined by 0x1f ("" when the ticket names none).
TT=()
TV=()

# The open-issue-list ceiling of `seed` and `tickets` (the seam: MULTIPI_LEDGER_ISSUE_LIMIT —
# canonical decimal positive integer; '' / non-digit / leading-zero / "0" all read as
# the silent default). See the header's cap paragraph.
DL_LEDGER_ISSUE_LIMIT=${MULTIPI_LEDGER_ISSUE_LIMIT:-}
case "$DL_LEDGER_ISSUE_LIMIT" in
  '' | *[!0-9]* | 0*) DL_LEDGER_ISSUE_LIMIT=2000 ;;
esac

ledger_usage() {
  echo 'usage: ledger.sh seed <plan-file> | tickets <plan-file> | tick <n> | add "<text>" --under "<section>"' >&2
  exit 2
}

# --- the shared preamble: config + the docs resolution (the ONE resolver, vars-cli) ----

# ledger_docs -> sets PRD_FIRST (the first docs.prd entry, absolute) and LEDGER_ABS
# (the resolved ledger, absolute). rc 2 (via dl_die) when docs.prd is unset — the
# feature is dormant — or when the resolver fails (the resolver's own message passes).
ledger_docs() {
  local src prd ledger
  src=$(dl_ext_src) || dl_die "the extension source (vars-cli.ts) was not found — the docs keys cannot resolve"
  command -v node >/dev/null 2>&1 || dl_die "node is not installed — the docs keys cannot resolve"
  prd=$(cd "$DL_ROOT" && node "$src/vars-cli.ts" path docs.prd 2>&1) || dl_die "$prd"
  [ -n "$prd" ] || dl_die "docs.prd is unset — seed/tickets/tick require it (add does not)"
  PRD_FIRST=${prd%%$'\n'*}
  ledger=$(cd "$DL_ROOT" && node "$src/vars-cli.ts" path docs.ledger 2>&1) || dl_die "$ledger"
  [ -n "$ledger" ] || dl_die "docs.ledger did not resolve although docs.prd is set"
  LEDGER_ABS=$ledger
}

# ledger_rel ABS -> the repo-relative form when ABS is under DL_ROOT; rc 1 otherwise.
ledger_rel() {
  case "$1" in
    "$DL_ROOT"/*) printf '%s\n' "${1#"$DL_ROOT"/}" ;;
    *) return 1 ;;
  esac
}

# ledger_prd_label -> PRD_LABEL: the `<prd>` of the title and the marker — the resolved
# repo-relative first docs.prd entry; the raw configured value (first array element or
# the string) when the resolved path falls outside the repository.
ledger_prd_label() {
  local rel raw
  if rel=$(ledger_rel "$PRD_FIRST"); then
    PRD_LABEL=$rel
    return 0
  fi
  raw=$(json_get "docs.prd.0" <"$DL_CONFIG")
  [ -n "$raw" ] || {
    raw=$(json_get "docs.prd" <"$DL_CONFIG")
    case "$raw" in \[*) raw="" ;; esac
  }
  PRD_LABEL=${raw:-$PRD_FIRST}
}

# ledger_slug -> SLUG: the slug of the PRD_LABEL basename (lower-case, runs of
# non-alphanumerics collapsed to `-`, edges trimmed; `work` when nothing survives).
ledger_slug() {
  local base
  base=$(basename "$PRD_LABEL")
  SLUG=$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//')
  [ -n "$SLUG" ] || SLUG=work
}

# ledger_next_round -> the next `<round>` integer: one more than the HIGHEST existing
# integer suffix over dl/ledger-<SLUG>-<N> on LOCAL refs and on the origin refs (a
# best-effort fetch refreshes the origin side first; a stale tracking ref only
# over-counts, and a collision at push fails closed).
ledger_next_round() {
  local ref suffix max=0
  git fetch -q "$DL_REMOTE" 2>/dev/null || dl_warn "git fetch $DL_REMOTE failed — deriving the round from the local refs"
  while read -r ref; do
    suffix=${ref##*-}
    case "$suffix" in '' | *[!0-9]*) continue ;; esac
    [ "$suffix" -gt "$max" ] && max=$suffix
  done < <(
    git for-each-ref --format='%(refname:short)' "refs/heads/dl/ledger-$SLUG-*" 2>/dev/null
    git for-each-ref --format='%(refname:short)' "refs/remotes/$DL_REMOTE/dl/ledger-$SLUG-*" 2>/dev/null
  )
  printf '%s\n' "$((max + 1))"
}

# --- the pending queue (<state>/ledger-pending.json) -----------------------------------

ledger_pending_file() { printf '%s\n' "$DL_STATE/ledger-pending.json"; }

# ledger_pending_read -> one `under<TAB>text` line per queued entry, in queue order.
# rc 0 (possibly nothing) when the file is missing or an empty list · rc 2 when it
# exists but does not parse (the queue is never silently dropped). Entries whose text
# holds a newline cannot ride a one-line-per-requirement ledger and are skipped.
ledger_pending_read() {
  local f
  f=$(ledger_pending_file)
  [ -e "$f" ] || return 1
  if dl_have_jq; then
    jq -r '
      if type == "array" then
        .[] | select((.text | type) == "string" and (.under | type) == "string")
        | select(((.text | contains("\n")) or (.under | contains("\n"))) | not)
        | .under + "\t" + .text
      else empty end' "$f" 2>/dev/null || return 2
  else
    python3 -I -c '
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(2)
if not isinstance(data, list):
    sys.exit(2)
for e in data:
    if not isinstance(e, dict):
        continue
    u, t = e.get("under"), e.get("text")
    if not isinstance(u, str) or not isinstance(t, str) or "\n" in t or "\n" in u:
        continue
    sys.stdout.write(u + "\t" + t + "\n")
' "$f" 2>/dev/null || return 2
  fi
  return 0
}

# ledger_pending_append TEXT UNDER: append one entry (atomically). The caller has
# validated the file and the dedupe.
ledger_pending_append() {
  local f cur tmp
  f=$(ledger_pending_file)
  cur="[]"
  if [ -e "$f" ]; then cur=$(cat "$f"); fi
  mkdir -p "$DL_STATE" || dl_die "cannot create the state directory $DL_STATE"
  tmp="$f.tmp.$$"
  if dl_have_jq; then
    printf '%s' "$cur" | jq --arg t "$1" --arg u "$2" '. + [{text: $t, under: $u}]' >"$tmp" ||
      { rm -f "$tmp"; dl_die "could not write the pending queue"; }
  else
    printf '%s' "$cur" | python3 -I -c '
import json, sys
data = json.loads(sys.stdin.read())
data.append({"text": sys.argv[1], "under": sys.argv[2]})
sys.stdout.write(json.dumps(data))
' "$1" "$2" >"$tmp" || { rm -f "$tmp"; dl_die "could not write the pending queue"; }
  fi
  mv "$tmp" "$f" || { rm -f "$tmp"; dl_die "could not move the pending queue into place"; }
}

# ledger_pending_clear: empty the queue after a successful branch write (a missing file
# is already empty — it is not created).
ledger_pending_clear() {
  local f tmp
  f=$(ledger_pending_file)
  [ -e "$f" ] || return 0
  tmp="$f.tmp.$$"
  if printf '[]\n' >"$tmp"; then
    mv "$tmp" "$f" || { rm -f "$tmp"; dl_warn "could not clear the pending queue $f"; }
  else
    rm -f "$tmp"
    dl_warn "could not clear the pending queue $f"
  fi
}

# --- the plan readers -------------------------------------------------------------------

# ledger_plan_entries PLAN -> the `## Ledger` section of the plan as a flat stream:
#   entry<TAB><level><TAB><title>
#   row<TAB><requirement>
#   oos<TAB><heading><TAB><reason>   (a `<heading> → out of scope: <reason>` entry;
#                                     an empty reason leaves the field empty)
# plus a final `found` line when the section exists. Heading normalization is the
# coverage parser's chain (backticks and a leading `#` marker are not part of the text);
# an oos entry splits on the FIRST arrow and normalizes the heading part AFTER the split
# (the review-191 backtick rule the lint follows).
ledger_plan_entries() {
  awk '
    function norm(h) {
      gsub(/^[ \t]+|[ \t]+$/, "", h)
      sub(/^`+/, "", h); sub(/`+$/, "", h)
      sub(/^#{1,6}[ \t]*/, "", h)
      sub(/^`+/, "", h); sub(/`+$/, "", h)
      gsub(/^[ \t]+|[ \t]+$/, "", h)
      return h
    }
    function known(h, h2) { # a KNOWN plan-section head ends the Ledger section
      h2 = tolower(h)
      return h2 ~ /^ticket:/ || h2 ~ /^out of scope([^a-z0-9]|$)/ ||
        h2 ~ /^coverage([^a-z0-9]|$)/ || h2 ~ /^design direction([^a-z0-9]|$)/
    }
    /^#+[ \t]/ {
      match($0, /^#+/)
      hl = RLENGTH
      head = substr($0, hl + 1)
      gsub(/^[ \t]+/, "", head)
      if (!inled) {
        h = tolower(head)
        gsub(/^[ \t]+|[ \t]+$/, "", h)
        if (h == "ledger") { inled = 1; found = 1 }
        next
      }
      if (known(head)) exit
      h = norm(head)
      tl = tolower(h)
      if (match(tl, /(→|->)[ \t]*out of scope([^a-z0-9]|$)/)) {
        # #192 — the entry maps to a plain bullet under the final ## Out of scope section.
        skipping = 1
        oh = norm(substr(h, 1, RSTART - 1))
        rz = substr(h, RSTART + RLENGTH)
        sub(/^[ \t]*:[ \t]*/, "", rz)
        gsub(/^[ \t]+|[ \t]+$/, "", rz)
        printf "oos\t%s\t%s\n", oh, rz
        next
      }
      skipping = 0
      lvl = hl
      if (lvl > 3) lvl = 3
      printf "entry\t%d\t%s\n", lvl, h
      next
    }
    inled && !skipping && /^[ \t]*- \[ \][ \t]/ {
      t = $0
      sub(/^[ \t]*- \[ \][ \t]*/, "", t)
      gsub(/[ \t]+$/, "", t)
      if (t != "") printf "row\t%s\n", t
    }
    END { if (found) print "found" }
  ' "$1"
}

# ledger_plan_tickets PLAN -> the `## Ticket:` sections as a flat stream:
#   ticket<TAB><title>
#   value<TAB><requirement text>   (a `Ledger: none` line emits nothing)
ledger_plan_tickets() {
  awk '
    /^##[ \t]/ {
      head = substr($0, 4)
      gsub(/^[ \t]+/, "", head)
      intkt = 0
      if (tolower(head) ~ /^ticket:/) {
        sub(/^[Tt][Ii][Cc][Kk][Ee][Tt]:[ \t]*/, "", head)
        gsub(/^[ \t]+|[ \t]+$/, "", head)
        intkt = 1
        printf "ticket\t%s\n", head
      }
      next
    }
    intkt {
      line = $0
      gsub(/^[ \t]+|[ \t]+$/, "", line)
      if (tolower(line) ~ /^ledger:/) {
        v = line
        sub(/^[Ll][Ee][Dd][Gg][Ee][Rr]:[ \t]*/, "", v)
        gsub(/^[ \t]+|[ \t]+$/, "", v)
        vl = tolower(v)
        if (vl !~ /^none([^a-z0-9]|$)/ && v != "") printf "value\t%s\n", v
      }
    }
  ' "$1"
}

# ledger_plan_ticket_values PLAN_STREAM_IN PLAN -> fills TT (the ticket titles, in plan
# order) and TV (each ticket's `Ledger:` values joined by 0x1f; "" when the ticket names
# none — `Ledger: none` and empty values emit nothing). ONE reading of the grammar, shared
# by seed and tickets (#192): the two subcommands cannot diverge on the same lines.
ledger_plan_ticket_values() {
  local plan=$1 stream=$2 kind val idx
  TT=()
  TV=()
  ledger_plan_tickets "$plan" >"$stream"
  while IFS=$'\t' read -r kind val; do
    case "$kind" in
      ticket)
        TT+=("$val")
        TV+=("")
        ;;
      value)
        idx=$(( ${#TT[@]} - 1 ))
        [ "$idx" -ge 0 ] || continue
        # shellcheck disable=SC2004 # the subscript is computed, not a literal index
        TV[$idx]+="${TV[$idx]:+$'\x1f'}$val"
        ;;
    esac
  done <"$stream"
}

# ledger_issue_map -> ISSUE_BY_TITLE: the open-issue title→number map, titles matched
# exactly (the lowest number wins a duplicate title). ONE `gh issue list` call under the
# MULTIPI_LEDGER_ISSUE_LIMIT ceiling; the cap is never silent (the #188 review round 1
# posture). rc 0 mapped (an empty list maps to nothing) · rc 1 the tracker is unreachable
# (warned) — the caller then skips the rc-2 title trigger: a down tracker is not an
# unmatched planned title.
ledger_issue_map() {
  local nums ncnt ncount jnum jtitle cur
  nums=$(gh issue list --state open --json number,title --limit "$DL_LEDGER_ISSUE_LIMIT" 2>/dev/null)
  if [ -z "$nums" ]; then
    dl_warn "the tracker is unreachable — the rows stay unnumbered"
    return 1
  fi
  ncnt=$(printf '%s\n' "$nums" | grep -oE '"number"[[:space:]]*:' | wc -l)
  for ((jnum = 0; jnum < ncnt; jnum++)); do
    ncount=$(json_get "$jnum.number" <<<"$nums")
    [ -n "$ncount" ] || break
    jtitle=$(json_get "$jnum.title" <<<"$nums")
    jtitle=${jtitle#"${jtitle%%[![:space:]]*}"}
    jtitle=${jtitle%"${jtitle##*[![:space:]]}"}
    cur=${ISSUE_BY_TITLE[$jtitle]-}
    if [ -z "$cur" ] || [ "$ncount" -lt "$cur" ]; then ISSUE_BY_TITLE[$jtitle]=$ncount; fi
  done
  [ "$ncnt" -lt "$DL_LEDGER_ISSUE_LIMIT" ] ||
    dl_warn "the open-issue list reached its ceiling of $DL_LEDGER_ISSUE_LIMIT — issues past it can never be matched (raise MULTIPI_LEDGER_ISSUE_LIMIT or close finished issues)"
  return 0
}

# ledger_resolve_titles -> the row flips of the planned tickets (FLIPS: value → ` — #<n>`).
# Every ticket with `Ledger:` values resolves its title against the open issues;
# a title matching none is rc 2 naming the title, BEFORE any branch is written (#192 —
# the skill flow raises the tickets first, so an unmatched title means the named gap rows
# would stay unnumbered forever). `Ledger: none` carries no values and never triggers the
# check. The first numbering of a row wins; a second ticket naming it warns. rc 1 when the
# tracker is unreachable (ledger_issue_map warned — the rows stay unnumbered).
ledger_resolve_titles() {
  local i v vvals num any=0
  for i in "${!TT[@]}"; do
    [ -n "${TV[$i]}" ] || continue
    any=1
    break
  done
  [ "$any" = 1 ] || return 0
  ledger_issue_map || return 1
  for i in "${!TT[@]}"; do
    [ -n "${TV[$i]}" ] || continue
    num=${ISSUE_BY_TITLE[${TT[$i]}]-}
    [ -n "$num" ] ||
      dl_die "the planned ticket \"${TT[$i]}\" matches no open issue — raise the ticket before the ledger rows can be numbered"
    IFS=$'\x1f' read -r -a vvals <<<"${TV[$i]}"
    for v in ${vvals[@]+"${vvals[@]}"}; do
      if [ -n "${FLIPS[$v]+x}" ] && [ "${FLIPS[$v]}" != " — #$num" ]; then
        dl_warn "the row \"$v\" is named by more than one ticket — the first numbering wins"
        continue
      fi
      FLIPS[$v]=" — #$num"
    done
  done
  return 0
}

# --- the candidate builder ---------------------------------------------------------------

# ledger_insert_pending: append the queued `(new)` rows to CAND_LINES — under the
# named section when it exists (at the end of its rows), else as an appended
# `## <section>` at the end of the ledger (a queued enhancement is never dropped).
# An entry under `Out of scope` (add refuses it; only a hand-edited queue holds one)
# is dropped with a warning: a checkbox row there would make the ledger unparseable.
# Sets PENDING_ADDED.
ledger_insert_pending() {
  local pending prc under text i j l found idx
  PENDING_ADDED=0
  pending=$(ledger_pending_read)
  prc=$?
  case "$prc" in
    1) return 0 ;;
    2) dl_die "the pending file $(ledger_pending_file) does not parse — fix or remove it" ;;
  esac
  while IFS=$'\t' read -r under text; do
    [ -n "$under" ] && [ -n "$text" ] || continue
    if [ "$under" = "Out of scope" ]; then
      dl_warn "pending row under \"Out of scope\" dropped — that section carries plain bullets only"
      continue
    fi
    found=0
    for ((i = 0; i < ${#CAND_LINES[@]}; i++)); do
      l=${CAND_LINES[$i]}
      [ "$l" = "## $under" ] || [ "$l" = "### $under" ] || continue
      found=1
      j=$((i + 1))
      while [ "$j" -lt "${#CAND_LINES[@]}" ]; do
        case ${CAND_LINES[$j]} in \#*) break ;; esac
        j=$((j + 1))
      done
      idx=$j
      [ "$j" -gt "$((i + 1))" ] && [ "${CAND_LINES[$((j - 1))]}" = "" ] && idx=$((j - 1))
      CAND_LINES=("${CAND_LINES[@]:0:idx}" "- [ ] (new) $text" "${CAND_LINES[@]:idx}")
      PENDING_ADDED=$((PENDING_ADDED + 1))
      break
    done
    if [ "$found" = 0 ]; then
      [ "${CAND_LINES[${#CAND_LINES[@]} - 1]}" = "" ] || CAND_LINES+=("")
      CAND_LINES+=("## $under" "- [ ] (new) $text")
      PENDING_ADDED=$((PENDING_ADDED + 1))
    fi
  done <<<"$pending"
  return 0
}

# ledger_seed_candidate PLAN -> CAND_LINES: the whole ledger from the plan's Ledger
# section (entries and rows in plan order), the FLIPS numbering of the ticket-named rows
# (#192), the out-of-scope bullets under a final `## Out of scope` section, plus the
# pending rows. Sets SECTIONS and ROWS (the counts for the summary). rc 1 when the plan
# has no `## Ledger` section.
ledger_seed_candidate() {
  local plan=$1 kind a b suffix found=0 nsec=0 nrows=0
  CAND_LINES=()
  OOS_BULLETS=()
  CAND_LINES+=("# Progress — $PRD_LABEL")
  CAND_LINES+=("<!-- multipi:ledger prd=$PRD_LABEL -->")
  CAND_LINES+=("")
  local first=1
  while IFS=$'\t' read -r kind a b; do
    case "$kind" in
      found) found=1 ;;
      oos)
        # #192 — the entry maps to a plain bullet under `## Out of scope` (an empty
        # reason leaves the heading alone); the bullet rides the final section below.
        if [ -n "$b" ]; then OOS_BULLETS+=("$a — $b"); else OOS_BULLETS+=("$a"); fi
        ;;
      entry)
        [ "$first" = 1 ] || CAND_LINES+=("")
        first=0
        local hashes="##"
        [ "$a" = 3 ] && hashes="###"
        CAND_LINES+=("$hashes $b")
        nsec=$((nsec + 1))
        ;;
      row)
        suffix=""
        [ -n "${FLIPS[$a]+x}" ] && suffix=${FLIPS[$a]}
        CAND_LINES+=("- [ ] $a$suffix")
        nrows=$((nrows + 1))
        ;;
    esac
  done < <(ledger_plan_entries "$plan")
  [ "$found" = 1 ] || return 1
  ledger_insert_pending
  # The out-of-scope section rides LAST: after the requirement entries and after any
  # section a pending row appends (the ledger's own shape — spec §2).
  if [ "${#OOS_BULLETS[@]}" -gt 0 ]; then
    CAND_LINES+=("")
    CAND_LINES+=("## Out of scope")
    for b in "${OOS_BULLETS[@]}"; do CAND_LINES+=("- $b"); done
  fi
  SECTIONS=$nsec
  ROWS=$((nrows + PENDING_ADDED))
  return 0
}

# ledger_tickets_candidate BASEFILE -> CAND_LINES: the base ledger's lines with the
# scheduled flips applied, plus the pending rows. Sets ROWS (the rows written).
ledger_tickets_candidate() {
  local base=$1 line trimmed body t i rows=0
  CAND_LINES=()
  while IFS= read -r line; do CAND_LINES+=("$line"); done <"$base"
  for i in "${!CAND_LINES[@]}"; do
    line=${CAND_LINES[$i]}
    trimmed=${line#"${line%%[![:space:]]*}"}
    case "$trimmed" in
      "- [ ] "*) ;;
      *) continue ;;
    esac
    body=${trimmed:6}
    [[ $body =~ [[:space:]]—[[:space:]]+#[0-9]+$ ]] && continue # already numbered
    t=$body
    t=${t%"${t##*[![:space:]]}"}
    if [ -n "${FLIPS[$t]+x}" ]; then
      # shellcheck disable=SC2004 # indexed-array subscript is arithmetic
      CAND_LINES[i]=${line}${FLIPS[$t]}
      rows=$((rows + 1))
    fi
  done
  ledger_insert_pending
  ROWS=$((rows + PENDING_ADDED))
  return 0
}

# --- the branch writer (seed and tickets share it) ---------------------------------------

# ledger_tmp_register FILES... — remember the subcommand's mktemp scratch for the EXIT-
# trap sweep. The guard is the footgun shield: only non-empty paths under the temp root
# carrying the multipi-ledger. prefix (the template every registered file was made with)
# are swept — an unset or foreign variable never reaches rm.
ledger_tmp_register() {
  local f root=${TMPDIR:-/tmp}
  for f in "$@"; do
    [ -n "$f" ] || continue
    case "$f" in
      "$root"/multipi-ledger.*) LEDGER_TMP_FILES+=("$f") ;;
    esac
  done
}

ledger_on_exit() {
  local rc=$?
  # The mktemp scratch of the running subcommand goes on ANY exit path (die, error,
  # success): the rc-2 refusals run with the temps alive, and the suite drives those
  # legs on every run (review-192 — the leak scaled with test frequency).
  if [ "${#LEDGER_TMP_FILES[@]}" -gt 0 ]; then
    rm -f "${LEDGER_TMP_FILES[@]}"
  fi
  [ -n "$LEDGER_TMP_ROOT" ] || return 0
  git -C "$DL_ROOT" worktree remove --force "$LEDGER_TMP_ROOT/wt" >/dev/null 2>&1
  # A FAILED run leaves no half-written branch behind (the rounds only count what
  # succeeded) — unless the push already landed it on origin (then the branch lives
  # there and deleting the local copy would orphan it). A SUCCESSFUL run keeps the
  # local branch: the post-merge leftover the round derivation counts.
  if [ "$rc" -ne 0 ] && [ -n "$LEDGER_BRANCH" ] && [ "$LEDGER_PUSHED" = 0 ]; then
    git -C "$DL_ROOT" branch -D "$LEDGER_BRANCH" >/dev/null 2>&1
  fi
  rm -rf "$LEDGER_TMP_ROOT"
}
trap ledger_on_exit EXIT

# ledger_write_branch COMMIT_MSG NOTES_TEXT -> derives the round, creates the temp
# worktree with the branch at the base, writes CAND_LINES to the ledger path, commits,
# pushes, writes the notes file and clears the queue. LEDGER_BRANCH names the branch.
ledger_write_branch() {
  local commit_msg=$1 notes_text=$2
  local round base_ref tmp_root tmp_wt note
  round=$(ledger_next_round)
  LEDGER_BRANCH="dl/ledger-$SLUG-$round"
  base_ref="$DL_REMOTE/$DL_BASE"
  git rev-parse --verify --quiet "$base_ref" >/dev/null || dl_die "the base branch $base_ref does not exist"
  tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/multipi-ledger.XXXXXX") || dl_die "could not create a temporary directory"
  tmp_wt="$tmp_root/wt"
  LEDGER_TMP_ROOT=$tmp_root
  if ! git -C "$DL_ROOT" worktree add -q -b "$LEDGER_BRANCH" "$tmp_wt" "$base_ref" 2>"$tmp_root/err"; then
    dl_die "could not create the branch $LEDGER_BRANCH: $(cat "$tmp_root/err")"
  fi
  mkdir -p "$(dirname "$tmp_wt/$LEDGER_REL")" || dl_die "cannot create the ledger directory in $tmp_wt"
  printf '%s\n' "${CAND_LINES[@]}" >"$tmp_wt/$LEDGER_REL" || dl_die "could not write the ledger in $tmp_wt"
  git -C "$tmp_wt" add -- "$LEDGER_REL" || dl_die "git add failed"
  git -C "$tmp_wt" commit -q -m "$commit_msg" || dl_die "could not commit $LEDGER_BRANCH"
  if ! git -C "$tmp_wt" push -q "$DL_REMOTE" "$LEDGER_BRANCH" 2>"$tmp_root/pusherr"; then
    dl_die "could not push $LEDGER_BRANCH to $DL_REMOTE: $(cat "$tmp_root/pusherr")"
  fi
  LEDGER_PUSHED=1
  note=$(dl_note_file "$LEDGER_BRANCH") || dl_die "cannot resolve notes_dir"
  if mkdir -p "$(dirname "$note")"; then
    printf '%s\n' "$notes_text" >"$note" || dl_die "could not write the notes file $note"
  else
    dl_die "could not create the notes directory for $note"
  fi
  ledger_pending_clear
  return 0
}

# --- the base ledger, read from the base ref ----------------------------------------------

# ledger_parse_or_die FILE: dl_ledger_parse with the pinned message passthrough; the
# message already reads "multipi: ledger: line <n>: ...". rc 3 carries the line number.
ledger_parse_or_die() {
  local parsed
  if parsed=$(dl_ledger_parse "$1" 2>&1); then return 0; fi
  printf '%s\n' "$parsed" >&2
  return 3
}

# ledger_base_extract OUTFILE -> rc 0 when the ledger exists on the base (its bytes in
# OUTFILE, parsed) · rc 1 when it does not · rc 3 (message passed through) when it does
# not parse. Runs BEFORE any branch is written.
ledger_base_extract() {
  local out=$1
  if ! git show "$DL_REMOTE/$DL_BASE:$LEDGER_REL" >"$out" 2>/dev/null; then return 1; fi
  ledger_parse_or_die "$out" || return 3
  return 0
}

# --- subcommand: seed ---------------------------------------------------------------------

cmd_seed() {
  local plan=${1:-}
  [ -n "$plan" ] && [ $# -eq 1 ] || ledger_usage
  [ -f "$plan" ] && [ -r "$plan" ] || dl_die "cannot read the plan file $plan"
  ledger_docs
  ledger_prd_label
  ledger_slug
  ledger_rel "$LEDGER_ABS" >/dev/null ||
    dl_die "docs.ledger must resolve inside the repository (it rides a branch): $LEDGER_ABS"
  LEDGER_REL=$(ledger_rel "$LEDGER_ABS")
  local base_file cand_file plan_stream brc
  # The three scratch files ride the EXIT-trap sweep (ledger_tmp_register) — no exit
  # path, die included, leaves them behind.
  base_file=$(mktemp "${TMPDIR:-/tmp}/multipi-ledger.XXXXXX")
  cand_file=$(mktemp "${TMPDIR:-/tmp}/multipi-ledger.XXXXXX")
  plan_stream=$(mktemp "${TMPDIR:-/tmp}/multipi-ledger.XXXXXX")
  ledger_tmp_register "$base_file" "$cand_file" "$plan_stream"
  ledger_base_extract "$base_file"
  brc=$?
  if [ "$brc" = 3 ]; then exit 3; fi
  if [ "$brc" != 0 ] && [ "$brc" != 1 ]; then dl_die "unexpected ledger_base_extract rc $brc"; fi
  # #192 — the numbering pass, BEFORE the candidate and any branch write: the planned
  # ticket titles resolve against the open issues (the skill flow raises them first); a
  # title matching none is rc 2 naming it. An unreachable tracker warns (ledger_resolve_
  # titles rc 1) and leaves the rows unnumbered — the tickets posture, unchanged.
  ledger_plan_ticket_values "$plan" "$plan_stream"
  ledger_resolve_titles || true
  ledger_seed_candidate "$plan" || dl_die "the plan $plan has no ## Ledger section"
  printf '%s\n' "${CAND_LINES[@]}" >"$cand_file"
  if [ "$brc" = 0 ] && cmp -s "$cand_file" "$base_file"; then
    # Byte-identical to the base: nothing to write. A non-empty queue at this point is
    # delivered verbatim (the candidate IS the base) — clear it rather than leave a
    # queue that can never ride a write.
    if [ -e "$(ledger_pending_file)" ]; then
      ledger_pending_clear
      echo "nothing to write: the ledger on $DL_REMOTE/$DL_BASE is byte-identical (the pending rows are already in it — the queue is cleared)"
      exit 1
    fi
    echo "nothing to write: the ledger on $DL_REMOTE/$DL_BASE is byte-identical"
    exit 1
  fi
  ledger_write_branch "chore(ledger): seed the spec ledger from $(basename "$plan")" \
    "$(printf 'chore(ledger): seed the spec ledger from %s\n\n%s sections, %s requirement rows (+%s queued) — written by scripts/ledger.sh seed %s on %s.\n' \
      "$PRD_LABEL" "$SECTIONS" "$ROWS" "$PENDING_ADDED" "$(basename "$plan")" "$DL_REMOTE/$DL_BASE")"
  echo "seeded: $LEDGER_BRANCH ($SECTIONS sections, $ROWS rows)"
  return 0
}

# --- subcommand: tickets -------------------------------------------------------------------

cmd_tickets() {
  local plan=${1:-}
  [ -n "$plan" ] && [ $# -eq 1 ] || ledger_usage
  [ -f "$plan" ] && [ -r "$plan" ] || dl_die "cannot read the plan file $plan"
  ledger_docs
  ledger_prd_label
  ledger_slug
  ledger_rel "$LEDGER_ABS" >/dev/null ||
    dl_die "docs.ledger must resolve inside the repository (it rides a branch): $LEDGER_ABS"
  LEDGER_REL=$(ledger_rel "$LEDGER_ABS")
  local base_file cand_file plan_stream _unused rowticket rowtext
  # The three scratch files ride the EXIT-trap sweep (ledger_tmp_register) — no exit
  # path, die included, leaves them behind.
  base_file=$(mktemp "${TMPDIR:-/tmp}/multipi-ledger.XXXXXX")
  cand_file=$(mktemp "${TMPDIR:-/tmp}/multipi-ledger.XXXXXX")
  plan_stream=$(mktemp "${TMPDIR:-/tmp}/multipi-ledger.XXXXXX")
  ledger_tmp_register "$base_file" "$cand_file" "$plan_stream"
  ledger_base_extract "$base_file"
  local brc=$?
  if [ "$brc" = 3 ]; then exit 3; fi
  if [ "$brc" = 1 ]; then
    dl_die "no ledger on $DL_REMOTE/$DL_BASE — run seed first"
  fi
  if [ "$brc" != 0 ]; then dl_die "unexpected ledger_base_extract rc $brc"; fi
  # The base rows: the text -> presence map the `Ledger:` values validate against.
  local -A BASE_ROWS=()
  while IFS=$'\t' read -r kind _unused rowticket rowtext; do
    [ "$kind" = row ] && BASE_ROWS["$rowtext"]=1
  done < <(dl_ledger_parse "$base_file")
  ledger_plan_ticket_values "$plan" "$plan_stream"
  # PHASE 1 — validation BEFORE any branch is written: every named value must match a
  # base-ledger row, or the run is rc 2 naming the value (a typo would otherwise exit
  # 0 numbering nothing and leave the row a gap forever).
  local i v vvals
  for i in "${!TT[@]}"; do
    [ -n "${TV[$i]}" ] || continue
    IFS=$'\x1f' read -r -a vvals <<<"${TV[$i]}"
    for v in ${vvals[@]+"${vvals[@]}"}; do
      [ -n "${BASE_ROWS[$v]+x}" ] ||
        dl_die "the Ledger value \"$v\" (ticket \"${TT[$i]}\") matches no row of the ledger on $DL_REMOTE/$DL_BASE"
    done
  done
  # PHASE 2 — the title→number resolution and the rc-2 trigger, SHARED with seed (#192):
  # one open-issue query, exact title matches, and a planned ticket title matching no
  # open issue refuses the run naming the title — before any branch is written. A
  # deliberate divergence would leave a named gap row silently unnumbered forever.
  # An unreachable tracker warns instead (rc 1) and leaves the rows unnumbered.
  ledger_resolve_titles || true
  # PHASE 3 — the candidate: the base lines with the flips, plus the pending rows.
  ledger_tickets_candidate "$base_file"
  printf '%s\n' "${CAND_LINES[@]}" >"$cand_file"
  if cmp -s "$cand_file" "$base_file"; then
    if [ -e "$(ledger_pending_file)" ]; then
      ledger_pending_clear
      echo "nothing to write: every named row is already numbered or ticked (the pending rows are already in the ledger — the queue is cleared)"
      exit 1
    fi
    echo "nothing to write: every named row is already numbered or ticked"
    exit 1
  fi
  local k=${#FLIPS[@]}
  ledger_write_branch "chore(ledger): number ledger rows from $(basename "$plan")" \
    "$(printf 'chore(ledger): number %s ledger row(s)\n\nWritten by scripts/ledger.sh tickets %s on %s (+%s queued row(s)).\n' \
      "$k" "$(basename "$plan")" "$DL_REMOTE/$DL_BASE" "$PENDING_ADDED")"
  echo "numbered: $LEDGER_BRANCH ($k row(s))"
  return 0
}

# --- subcommand: tick ------------------------------------------------------------------------

cmd_tick() {
  local n=${1:-}
  [ -n "$n" ] && [ $# -eq 1 ] || ledger_usage
  case "$n" in [1-9] | [1-9][0-9]*) ;; *) ledger_usage ;; esac
  ledger_docs
  # The working-tree ledger: the resolved path mapped into the checkout the script runs
  # in (an implementer ticks its own worktree, never the main root's copy). A ledger
  # configured outside the repository has no per-worktree form — it is edited as is.
  local cur_root rel ledger_file
  cur_root=$(git rev-parse --show-toplevel 2>/dev/null) || dl_die "not inside a git repository"
  if [ "$cur_root" != "$DL_ROOT" ] && rel=$(ledger_rel "$LEDGER_ABS"); then
    ledger_file="$cur_root/$rel"
  else
    ledger_file=$LEDGER_ABS
  fi
  if [ ! -f "$ledger_file" ]; then
    echo "nothing to tick: no ledger at $ledger_file"
    exit 1
  fi
  # The parse gate: a corrupt working-tree ledger is rc 3 with the line named (the
  # parser's message passes through).
  local parsed total=0 kind _unused rowticket rowtext line trimmed body ws tmp flipped=0
  parsed=$(dl_ledger_parse "$ledger_file" 2>&1) || {
    printf '%s\n' "$parsed" >&2
    exit 3
  }
  while IFS=$'\t' read -r kind _unused rowticket rowtext; do
    [ "$kind" = row ] && [ "$rowticket" = "$n" ] && total=$((total + 1))
  done <<<"$parsed"
  # The flip: the checkbox prefix of a row carrying ` — #<n>` becomes [x]; every other
  # byte of the file is preserved.
  local flipped=0
  tmp="$ledger_file.tmp.$$"
  : >"$tmp"
  while IFS= read -r line || [ -n "$line" ]; do
    ws=${line%%[![:space:]]*}
    trimmed=${line#"$ws"}
    case "$trimmed" in
      "- [ ] "*) ;;
      *)
        printf '%s\n' "$line" >>"$tmp"
        continue
        ;;
    esac
    body=${trimmed:6}
    if [[ $body =~ [[:space:]]—[[:space:]]+#$n$ ]]; then
      printf '%s\n' "${ws}- [x] ${body}" >>"$tmp"
      flipped=$((flipped + 1))
    else
      printf '%s\n' "$line" >>"$tmp"
    fi
  done <"$ledger_file"
  if [ "$flipped" -eq 0 ]; then
    rm -f "$tmp"
    if [ "$total" -eq 0 ]; then
      echo "nothing to tick: no row carries — #$n"
    else
      echo "nothing to tick: the rows for #$n are already ticked"
    fi
    exit 1
  fi
  mv "$tmp" "$ledger_file" || { rm -f "$tmp"; dl_die "could not write $ledger_file"; }
  echo "ticked: $flipped row(s) for #$n"
  return 0
}

# --- subcommand: add ------------------------------------------------------------------------

cmd_add() {
  [ $# -eq 3 ] && [ "$2" = "--under" ] || ledger_usage
  local text=$1 under=$3
  text=${text#"${text%%[![:space:]]*}"}
  text=${text%"${text##*[![:space:]]}"}
  under=${under#"${under%%[![:space:]]*}"}
  under=${under%"${under##*[![:space:]]}"}
  [ -n "$text" ] && [ -n "$under" ] || ledger_usage
  case "$text" in *$'\n'*) dl_die "the queued text must be one line (the ledger is one row per line)" ;; esac
  [[ $text =~ [[:space:]]—[[:space:]]+#[0-9]+$ ]] &&
    dl_die "the queued text must not carry a ticket suffix (the writer adds states, never tickets)"
  # The refusal: `## Out of scope` carries plain bullets only under the pinned grammar;
  # a `(new)` checkbox row there would make the ledger unparseable.
  [ "$under" != "Out of scope" ] ||
    dl_die '--under "Out of scope" is refused: that section carries plain bullets only'
  # The section check fires ONLY when a base ledger exists (add touches no ledger and
  # never exits 3: an unparseable ledger skips the check with a warning).
  local src prd ledger
  src=$(dl_ext_src 2>/dev/null) || src=""
  if [ -n "$src" ] && command -v node >/dev/null 2>&1; then
    prd=$(cd "$DL_ROOT" && node "$src/vars-cli.ts" path docs.prd 2>/dev/null) || prd=""
    if [ -n "$prd" ]; then
      ledger=$(cd "$DL_ROOT" && node "$src/vars-cli.ts" path docs.ledger 2>/dev/null) || ledger=""
      if [ -n "$ledger" ] && [ -f "$ledger" ]; then
        local sections ok=0
        if sections=$(dl_ledger_parse "$ledger" 2>/dev/null); then
          while IFS=$'\t' read -r kind _unused stitle; do
            [ "$kind" = section ] || continue
            [ "$stitle" = "$under" ] && ok=1
          done <<<"$sections"
          [ "$ok" = 1 ] || dl_die "the section \"$under\" is not in the base ledger $ledger"
        else
          dl_warn "the base ledger $ledger does not parse — the section check is skipped"
        fi
      fi
    fi
  fi
  # The dedupe: an identical queue entry is already queued (a retried add is a no-op).
  local existing erc line
  existing=$(ledger_pending_read)
  erc=$?
  if [ "$erc" = 0 ]; then
    while IFS= read -r line; do
      if [ "$line" = "$under"$'\t'"$text" ]; then
        echo "already queued: $text under $under"
        return 0
      fi
    done <<<"$existing"
  elif [ "$erc" = 2 ]; then
    dl_die "the pending file $(ledger_pending_file) does not parse — fix or remove it"
  fi
  ledger_pending_append "$text" "$under"
  echo "queued: $text under $under"
  return 0
}

# --- dispatch ---------------------------------------------------------------------------------

dl_load_config required

case "${1:-}" in
  seed) shift; cmd_seed "$@" ;;
  tickets) shift; cmd_tickets "$@" ;;
  tick) shift; cmd_tick "$@" ;;
  add) shift; cmd_add "$@" ;;
  *) ledger_usage ;;
esac