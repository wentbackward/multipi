# shellcheck shell=bash
# Shared helpers for the multipi (dev-loop) scripts: repository paths and the project config
# (.devloop.json). JSON is read with jq when it is installed, else with python3
# (MULTIPI_NO_JQ=1 forces python3).

dl_die() {
  echo "multipi: $*" >&2
  exit 2
}

dl_have_jq() {
  [ -z "${MULTIPI_NO_JQ:-}" ] && command -v jq >/dev/null 2>&1
}

dl_warn() {
  echo "multipi: $*" >&2
}

# dl_first_err FILE — the resolver's CAUSE line from a captured stderr (the #292 tempfile
# idiom, refined by #294, then ticket #310): the first `multipi: `-prefixed line when one
# is present. The config parser's fallback warnings (console.warn, `devloop config: ...`)
# land in the SAME stream BEFORE real resolver errors, so a plain head -n 1 names the
# warning and hides the cause in a doubly-broken config (review-292). When NO prefixed
# line exists, the cause is named explicitly (review-294's SHOULD FIX, #310): the first
# NON-warning line rides the "no parsable line" message, and a capture holding only
# warnings says so — a warning is never named as the cause. Blank and whitespace-only
# lines never win that match: a blank line carries no cause (#343). The caller strips the
# prefix when it wants the bare text. Prints NOTHING when the capture is empty or absent:
# the caller's own rc-based fallback then names the failure.
dl_first_err() {
  local line
  line=$(grep -m1 '^multipi: ' "$1" 2>/dev/null) && { printf '%s\n' "$line"; return 0; }
  [ -s "$1" ] || return 0
  line=$(grep -m1 -v -e '^devloop config: ' -e '^[[:space:]]*$' "$1" 2>/dev/null)
  if [ -n "$line" ]; then
    printf '%s\n' "resolver produced no parsable line: $line"
  else
    printf '%s\n' "the resolver produced no parsable line — the captured stderr holds only config warnings"
  fi
}

# json_get PATH < json  -> the value at a dotted path ("heavy.slots", "checks.0.name").
# Strings print raw, other values as JSON, missing or null values print nothing.
json_get() {
  local path=$1
  if dl_have_jq; then
    jq -r --arg p "$path" '
      ($p | if . == "" then [] else split(".") | map(tonumber? // .) end) as $k
      | (try getpath($k) catch null)
      | if . == null then empty elif type == "string" then . else tojson end' 2>/dev/null
  else
    python3 -I -c '
import json, sys
path = [p for p in sys.argv[1].split(".") if p]
try:
    value = json.load(sys.stdin)
    for key in path:
        if isinstance(value, list):
            value = value[int(key)]
        elif isinstance(value, dict):
            value = value[key]
        else:
            raise KeyError(key)
except (KeyError, IndexError, ValueError, TypeError):
    sys.exit(0)
if value is None:
    sys.exit(0)
print(value if isinstance(value, str) else json.dumps(value))
' "$path" 2>/dev/null
  fi
}

# json_len PATH < json  -> the length of the array at PATH (0 when missing or not an array).
json_len() {
  local value
  value=$(json_get "$1")
  if [ -z "$value" ]; then
    echo 0
  elif dl_have_jq; then
    printf '%s' "$value" | jq -r 'if type == "array" then length else 0 end' 2>/dev/null || echo 0
  else
    printf '%s' "$value" | python3 -I -c '
import json, sys
value = json.load(sys.stdin)
print(len(value) if isinstance(value, list) else 0)' 2>/dev/null || echo 0
  fi
}

# dl_main_root: the root of the main worktree (where .devloop.json lives), from any worktree.
dl_main_root() {
  local common
  common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
  if [ "$(basename "$common")" = ".git" ]; then
    dirname "$common"
  else
    git rev-parse --show-toplevel 2>/dev/null
  fi
}

# dl_load_config [required]: sets DL_ROOT, DL_CONFIG, DL_REPO, DL_STATE and the common settings.
# With "required", a missing repository or config file is an error; otherwise defaults apply.
dl_load_config() {
  local required=${1:-}
  DL_ROOT=$(dl_main_root) || DL_ROOT=""
  if [ -z "$DL_ROOT" ] && [ "$required" = required ]; then
    dl_die "not inside a git repository"
  fi
  DL_CONFIG=${MULTIPI_CONFIG:-${DL_ROOT:+$DL_ROOT/.devloop.json}}
  if [ "$required" = required ] && [ ! -f "$DL_CONFIG" ]; then
    dl_die "no config at ${DL_CONFIG:-.devloop.json}; run the devloop setup skill or copy templates/devloop.json"
  fi
  DL_REPO=$(basename "${DL_ROOT:-$PWD}")
  DL_STATE=${MULTIPI_HOME:-$HOME/.multipi}/$DL_REPO
  DL_REMOTE=$(cfg remote origin)
  DL_BASE=$(cfg base_branch main)
  # Fork-trap protection: a bare `gh` call in a fork can resolve to the UPSTREAM tracker
  # by default (see AGENTS.md), so pin GH_REPO to the configured origin unless the caller
  # already exported one (an explicit pin wins — the same preset rule as the factory
  # toggle). Applies to every loop script (gate/merge/open-pr/doctor/heavy/cleanup).
  # GitHub.com origins are pinned only — scp (git@github.com:), https/http and ssh://
  # forms, with optional port and .git suffix; any other host stays unpinned.
  # This block ships with the plugin (install.sh copies scripts/lib/), so a local
  # per-repo patch of it is redundant — the pin travels with the next upgrade.
  if [ -z "${GH_REPO:-}" ]; then
    local origin_url
    origin_url=$(git -C "${DL_ROOT:-.}" remote get-url "$DL_REMOTE" 2>/dev/null || true)
    GH_REPO=$(printf '%s\n' "$origin_url" | sed -nE \
      -e 's#^(https?|ssh)://git@github\.com(:[0-9]+)?/([^/]+/[^/]+)$#\3#p' \
      -e 's#^(https?|ssh)://github\.com(:[0-9]+)?/([^/]+/[^/]+)$#\3#p' \
      -e 's#^git@github\.com:([^/]+/[^/]+)$#\1#p' | sed 's#\.git$##')
  fi
  [ -n "${GH_REPO:-}" ] && export GH_REPO
  # Return 0 unconditionally: as the function's last command, the conditional above
  # would make dl_load_config fail whenever GH_REPO is empty, breaking every "&&" caller.
  return 0
}

# cfg PATH [DEFAULT]: a value from the project config, or DEFAULT.
cfg() {
  local value=""
  if [ -n "${DL_CONFIG:-}" ] && [ -f "$DL_CONFIG" ]; then
    value=$(json_get "$1" <"$DL_CONFIG")
  fi
  if [ -n "$value" ]; then printf '%s\n' "$value"; else printf '%s\n' "${2:-}"; fi
}

# cfg_len PATH: the length of an array in the project config.
cfg_len() {
  if [ -n "${DL_CONFIG:-}" ] && [ -f "$DL_CONFIG" ]; then json_len "$1" <"$DL_CONFIG"; else echo 0; fi
}

# dl_resolve PATH: an absolute path; relative paths resolve against the main worktree root.
dl_resolve() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    "~"/*) printf '%s\n' "$HOME/${1#"~/"}" ;;
    *) printf '%s\n' "${DL_ROOT:-$PWD}/$1" ;;
  esac
}

# dl_canonical PATH: an absolute path without . or .. components (unchanged if realpath is missing).
dl_canonical() {
  realpath -m -q -- "$1" 2>/dev/null || printf '%s\n' "$1"
}

# --- the decisions journal grammar (ticket #212) --------------------------------
# ONE bash reading of the journal's entry lines, shared by scripts/docs-archive.sh,
# the gate's `decisions` compaction leg and scripts/doctor.sh (the TS surfaces read
# the mirror in extension/src/decision.ts journalEntries). An entry is a `- YYYY-MM-DD`
# line (optionally followed by a space) OUTSIDE code fences and OUTSIDE a
# `## Standing decisions` section. The section is the heading plus its tight list:
# it ends at the first blank line, at the next `## ` heading, or at the last line —
# whichever comes first (a LOOSE standing list, blank lines between its items, leaks
# its later items into the entry count: the Standing decisions summary
# ticket writes a tight one).
# The fence rule (a line opening with up to three spaces then ``` or ~~~ toggles) is
# repeated verbatim in the two awk programs below; they sit side by side on purpose.
# A trailing CR is stripped from every line before any test. A CRLF journal therefore
# reads exactly as an LF one — the TS mirror strips the CR the same way (review-212).

# dl_journal_index FILE: one "<line-number>\t<date>\t<entry text>" line per entry,
# in file order (oldest first). No entries = no output.
dl_journal_index() {
  LC_ALL=C awk '
    { sub(/\r$/, "", $0) }
    /^[ ]{0,3}(```|~~~)/ { infence = !infence; next }
    infence { next }
    /^##[ \t]/ {
      h = tolower($0); sub(/[ \t]+$/, "", h)
      instand = (h == "## standing decisions")
      next
    }
    instand && /^[ \t]*$/ { instand = 0; next }
    instand { next }
    {
      text = $0
      if (text ~ /^- [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]([ ]|$)/)
        print NR "\t" substr(text, 3, 10) "\t" text
    }' "$1"
}

# dl_journal_standing FILE: "<start>\t<end>" — the 1-based line range of the first
# `## Standing decisions` section (the heading line through its last content line),
# nothing when the journal has no such section. The first section only.
dl_journal_standing() {
  LC_ALL=C awk '
    { sub(/\r$/, "", $0) }
    /^[ ]{0,3}(```|~~~)/ { infence = !infence; next }
    infence { next }
    /^##[ \t]/ {
      h = tolower($0); sub(/[ \t]+$/, "", h)
      if (h == "## standing decisions") { if (!s) s = NR; instand = 1; next }
      if (instand && !e) { e = NR - 1; instand = 0 }
      next
    }
    instand && /^[ \t]*$/ { if (!e) { e = NR - 1; instand = 0 }; next }
    END { if (s) printf "%d\t%d\n", s, (e ? e : NR) }' "$1"
}

# dl_scrub_policy_shims PATH -> the same PATH minus every entry whose git or gh is an
# INTERPRETED script (2-byte `#!` magic on the resolved file) — the dogfood policy-shim
# directories (ticket #70, authority separation: the shims protect the loop's sessions
# and must never veto the loop's own verification). Compiled binaries (whose first two
# bytes are not `#!`) are kept; unresolvable and empty entries pass through untouched.
# The caller owns the seam MULTIPI_GATE_SCRUB_POLICY_SHIMS (default 1; 0 = armed PATH).
# Pure shell end to end (the `#!` probe is a bash read, not head(1)): a PATH the scrub
# empties entirely must still reach gate-train's named dl_die, and an empty PATH carries
# no coreutils (ticket #67, review of #70 r1).
dl_scrub_policy_shims() {
  local entry real bin drop out="" magic
  local -a parts
  local IFS=':'
  read -r -a parts <<<"$1"
  for entry in ${parts[@]+"${parts[@]}"}; do
    [ -n "$entry" ] || continue
    real=$(cd "$entry" 2>/dev/null && pwd -P) || real=""
    if [ -n "$real" ]; then
      drop=0
      for bin in git gh; do
        if [ -f "$real/$bin" ]; then
          magic=""
          IFS= read -r -n 2 magic <"$real/$bin" 2>/dev/null || true
          [ "$magic" = "#!" ] && { drop=1; break; }
        fi
      done
      [ "$drop" = 1 ] && continue
    fi
    out+="${out:+:}$entry"
  done
  printf '%s\n' "$out"
  return 0
}

# dl_pid_alive PID: the process exists (the same rule as lv_pid_alive in liveness.sh).
dl_pid_alive() {
  case "$1" in '' | *[!0-9]* | 0*) return 1 ;; esac
  [ -d "/proc/$1" ] && return 0
  kill -0 "$1" 2>/dev/null
}

# dl_ext_src: the extension source dir that holds vars-cli.ts (the installed copy first,
# then the source tree). rc 1 when there is none.
dl_ext_src() {
  local cand lib_dir
  lib_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  for cand in "${DL_ROOT:+$DL_ROOT/.pi/extensions/multipi-devloop/src}" "$lib_dir/../../extension/src"; do
    if [ -n "$cand" ] && [ -f "$cand/vars-cli.ts" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

# dl_session_dir notes|reports: the notes or reports folder of the session (spec
# 2026-12-10-state-dir-variables §4) — the shell side of the ONE resolver:
#   1. the LIVE session's record in orchestrator-state.json (`paths`; state not "ended",
#      pid alive) — printed as recorded;
#   2. no record, and the key holds a {{name}} placeholder: the pure-node resolver
#      (`node <extension src>/vars-cli.ts paths`), the same code the extension runs;
#   3. no record, no placeholder: the plain path (the default is <state>/<notes|reports>).
# rc 1 with a message on stderr when a placeholder cannot be resolved (fail closed: never
# an empty segment, never the literal text). The callers must check the rc.
dl_session_dir() {
  local which=$1 sidecar recorded configured src out
  sidecar="$DL_STATE/orchestrator-state.json"
  if [ -f "$sidecar" ]; then
    recorded=$(json_get "paths.$which" <"$sidecar")
    if [ "${recorded#/}" != "$recorded" ] && [ "$(json_get state <"$sidecar")" != ended ] &&
      dl_pid_alive "$(json_get pid <"$sidecar")"; then
      printf '%s\n' "$recorded"
      return 0
    fi
  fi
  configured=$(cfg "${which}_dir" "")
  case "$configured" in
    *"{{"*)
      src=$(dl_ext_src) || { dl_warn "${which}_dir holds a {{name}} placeholder, and the extension source (vars-cli.ts) was not found"; return 1; }
      command -v node >/dev/null 2>&1 || { dl_warn "${which}_dir holds a {{name}} placeholder, and node is not installed"; return 1; }
      out=$(cd "${DL_ROOT:-.}" && node "$src/vars-cli.ts" paths "$which") || return 1
      [ -n "$out" ] || return 1
      printf '%s\n' "$out"
      ;;
    "") dl_canonical "$DL_STATE/$which" ;;
    *) dl_canonical "$(dl_resolve "$configured")" ;;
  esac
}

dl_notes_dir() { dl_session_dir notes; }

dl_reports_dir() { dl_session_dir reports; }

dl_logs_dir() {
  local configured
  configured=$(cfg logs_dir "")
  if [ -n "$configured" ]; then dl_canonical "$(dl_resolve "$configured")"; else dl_canonical "$DL_STATE/logs"; fi
}

dl_worktree_dir() {
  # Single directory holding ALL issue worktrees of this project (plus the gate worktree).
  # worktree_dir: absolute, ~/, or relative to the repo's PARENT dir (never the repo itself —
  # a worktree cannot live inside the repository it belongs to). Mirrors worktreeDir in config.ts.
  local wd
  wd=$(cfg worktree_dir "")
  if [ -z "$wd" ]; then
    dl_canonical "$DL_STATE/worktrees/$DL_REPO"
  elif [ "${wd#/}" != "$wd" ] || [ "${wd#"~"/}" != "$wd" ]; then
    dl_canonical "$(dl_resolve "$wd")"
  else
    dl_canonical "$(dl_resolve "../$wd")"
  fi
}

dl_scenarios_dir() {
  # Scenario store dir (dark-factory spec §2). scenarios.dir: absolute, ~/, or relative to
  # the repo's PARENT dir (same rule as worktree_dir — the store can never live inside the
  # repo). Default: <state>/scenarios, a sibling of the consolidated worktrees dir. Mirrors
  # scenariosDir in config.ts. An explicit "scenarios": false still yields the default path
  # (the store is off; the path is where it would live).
  local sd
  sd=$(cfg scenarios.dir "")
  if [ -z "$sd" ]; then
    dl_canonical "$DL_STATE/scenarios"
  elif [ "${sd#/}" != "$sd" ] || [ "${sd#"~"/}" != "$sd" ]; then
    dl_canonical "$(dl_resolve "$sd")"
  else
    dl_canonical "$(dl_resolve "../$sd")"
  fi
}

dl_gate_dir() {
  local configured
  configured=$(cfg gate_worktree "")
  if [ -n "$configured" ]; then
    dl_canonical "$(dl_resolve "$configured")"
  else
    # Default: <worktree dir>/gate — the same default config.ts computes, so scripts and
    # extension agree on one location.
    dl_canonical "$(dl_worktree_dir)/gate"
  fi
}

# dl_deps_from_text < TEXT -> the dependency numbers of the FIRST reference cluster after
# each "Depends on" marker (deduped, one per line, order preserved). The marker is read in
# any case, with an optional colon ("Depends on: #2" — ticket #182). The cluster is the
# run of "#<n>" refs that follows — separated by whitespace, commas or "and" only; the
# first other token (a paren, prose, a sentence break) ends it, so
# "Depends on #2 (see #3 for the related note)" yields #2 ALONE: a parenthetical mention
# is context, not a dependency, and claiming it risks the false "now resumable". The
# consumer decides what the list earns: with MORE THAN 10 distinct dependencies the
# watcher refuses the resumable claim (an unverifiable list — see bl_check). The
# extension's depsFromBody (extension/src/issues.ts) reads by the same rule.
dl_deps_from_text() {
  awk '
    tolower($0) ~ /depends on/ {
      s = substr($0, index(tolower($0), "depends on") + 10)
      if (match(s, /^[[:space:]]*:/)) s = substr(s, RSTART + RLENGTH)
      for (;;) {
        if (match(s, /^[[:space:],]+/)) { s = substr(s, RSTART + RLENGTH); continue }
        if (match(s, /^[Aa][Nn][Dd][[:space:]]+#/)) { s = substr(s, RSTART + RLENGTH - 1); continue }
        if (match(s, /^#[0-9]+/)) {
          print substr(s, 2, RLENGTH - 1)
          s = substr(s, RSTART + RLENGTH)
          continue
        }
        break
      }
    }' | awk '!seen[$0]++'
}

# dl_ledger_parse FILE -> the structured ledger of FILE on stdout, one entry per line:
#   section<TAB><level><TAB><title>
#   row<TAB><state><TAB><ticket|-><TAB><text>
#   note<TAB><text>
# state is gap | ticketed | merged; a row without a ticket prints "-" in the ticket column.
# The ticket column is the digit string AS WRITTEN (`#012` stays 012, an oversized id keeps
# every digit — no numeric coercion, matching parseLedger). A UTF-8 BOM (U+FEFF) is removed
# from every position before classification (matching parseLedger): a hand-edited file
# saved with a BOM parses exactly like the same file without one.
# The classification is pinned IDENTICALLY with parseLedger (extension/src/ledger.ts,
# spec 2026-12-12 §2); tests/unit/ledger.test.ts pins both sides on the same fixture
# (tests/fixtures/ledger-example.md). rc 0 parsed · rc 1 with a message on stderr when the
# file is missing/unreadable or a line is malformed — the malformed message names the line
# ("multipi: ledger: line <n>: <reason>"), the doctor's PROBLEM text and the gate's failure
# both read from it.
dl_ledger_parse() {
  local file=${1:-}
  if [ -z "$file" ]; then
    echo "multipi: ledger: usage: dl_ledger_parse <file>" >&2
    return 1
  fi
  if [ ! -r "$file" ]; then
    echo "multipi: ledger: cannot read $file" >&2
    return 1
  fi
  awk '
    function bad(n, msg) {
      printf "multipi: ledger: line %d: %s\n", n, msg > "/dev/stderr"
      exit 1
    }
    BEGIN { nsec = 0; oos = 0; bom = "\357\273\277" }
    {
      line = $0
      # A U+FEFF carries no meaning in a ledger: removed everywhere before classification
      # (matching parseLedger). The octal escapes are the BOM UTF-8 bytes; gsub treats
      # them as a plain string — no regex metacharacters involved.
      gsub(bom, "", line)
      sub(/^[[:space:]]+/, "", line)
      sub(/[[:space:]]+$/, "", line)
      if (line == "") next
      n = NR
      # The file-identity marker (anywhere): <!-- multipi:ledger prd=... -->
      if (line ~ /^<!--[[:space:]]*multipi:ledger([[:space:]].*)?-->$/) next
      if (substr(line, 1, 1) == "#") {
        match(line, /^#+/)
        k = RLENGTH
        rest = substr(line, k + 1)
        if (k >= 4) bad(n, "a heading of level " k " is not a section (only ## and ### are)")
        if (k == 1) {
          if (nsec == 0 && rest ~ /^[[:space:]]+[^[:space:]]/) next
          bad(n, "a # title line is allowed only before the first section heading")
        }
        if (rest !~ /^[[:space:]]+[^[:space:]]/) bad(n, "a section heading needs a title (## or ### plus text)")
        title = rest
        sub(/^[[:space:]]+/, "", title)
        sub(/[[:space:]]+$/, "", title)
        printf "section\t%d\t%s\n", k, title
        nsec = 1
        oos = (title == "Out of scope")
        next
      }
      if (substr(line, 1, 1) == "-") {
        if (nsec == 0) bad(n, "a row or bullet needs a section heading before it")
        if (substr(line, 1, 3) == "- [") {
          merged = (substr(line, 1, 6) == "- [x] ")
          if (!merged && substr(line, 1, 6) != "- [ ] ") bad(n, "a malformed checkbox row (use - [ ] text, - [ ] text — #<n> or - [x] text — #<n>)")
          body = substr(line, 7)
          ticket = "-"
          if (match(body, /[[:space:]]+—[[:space:]]+#[0-9]+$/)) {
            num = substr(body, RSTART, RLENGTH)
            sub(/^[^#]*#/, "", num)
            ticket = num
            body = substr(body, 1, RSTART - 1)
            sub(/^[[:space:]]+/, "", body)
            sub(/[[:space:]]+$/, "", body)
          }
          if (body == "") bad(n, "a row needs its requirement text")
          if (merged && ticket == "-") bad(n, "a merged row must name its ticket (- [x] <requirement> — #<n>)")
          state = merged ? "merged" : (ticket == "-" ? "gap" : "ticketed")
          printf "row\t%s\t%s\t%s\n", state, ticket, body
        } else if (substr(line, 1, 2) == "- ") {
          text = substr(line, 3)
          sub(/^[[:space:]]+/, "", text)
          sub(/[[:space:]]+$/, "", text)
          if (text == "") bad(n, "a bullet needs its text")
          if (oos == 0) bad(n, "a plain bullet is allowed only under the Out of scope section")
          printf "note\t%s\n", text
        } else {
          bad(n, "not a section, marker, row or bullet")
        }
        next
      }
      bad(n, "not a section, marker, row or bullet")
    }
  ' "$file"
}

# dl_note_file BRANCH: the PR notes file of a branch (slashes become underscores).
# rc 1 (nothing printed) when the notes folder does not resolve.
dl_note_file() {
  local d
  d=$(dl_notes_dir) || return 1
  printf '%s/pr-%s.md\n' "$d" "${1//\//_}"
}

# The blocking question of a dl/blocked ticket. Shared by the operator surfaces
# (multipi-board.sh's "└─ Q:" line, multipi-watch.sh's blocked-nudge, ticket #104) — one
# implementation, no drift.
#
# dl_question_marked TEXT -> the question that a MARKER names: the first non-empty line of
# the "## Questions" section, else the text after "STATUS: BLOCKED". rc 1 (nothing printed)
# when the text holds no marker. The dash strip matches the em/en dashes as whole literal
# sequences (an alternation, NOT a bracket class): under LC_ALL=C a bracket class matches
# ONE byte of a multi-byte dash and leaks 0x80 0x94 / 0x80 0x93 into the output (ticket
# #310). The result does not depend on the ambient locale.
dl_question_marked() {
  local q
  q=$(printf '%s\n' "$1" | awk '
    /^## Questions[[:space:]]*$/ {f = 1; next}
    f {sub(/^[[:space:]]+/, ""); if (length($0) > 0) {print; exit}}')
  [ -n "$q" ] && { printf '%s' "$q"; return 0; }
  q=$(printf '%s\n' "$1" | grep -m1 -E '^STATUS:[[:space:]]*BLOCKED' || true)
  [ -n "$q" ] || return 1
  printf '%s\n' "$q" \
    | sed -E 's/^STATUS:[[:space:]]*BLOCKED[[:space:]]*(-|—|–)[[:space:]]*//' \
    | sed -E 's/^STATUS:[[:space:]]*BLOCKED[[:space:]]*//'
}

# dl_question_plain TEXT -> the first line ending in "?". rc 1 when there is none.
dl_question_plain() {
  local q
  q=$(printf '%s\n' "$1" | grep -m1 -E '\?[[:space:]]*$' || true)
  [ -n "$q" ] || return 1
  printf '%s' "$q"
}

# dl_question_options TEXT -> the question of a text whose question carries NUMBERED
# OPTIONS (ticket #478): a lead-in line ending in ":" whose next non-blank line is a
# numbered option ("1." or "1)"), else the first numbered option line. rc 1 when the
# text holds neither shape. The dead end this catches: a well-formed comment with
# numbered options and no "?" line read as "(no question found in issue)".
dl_question_options() {
  local q
  q=$(printf '%s\n' "$1" | awk '
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      if (line == "") next
      if (prev ~ /:[[:space:]]*$/ && line ~ /^[0-9]+[.)][[:space:]]/) { print prev; found = 1; exit }
      if (first == "" && line ~ /^[0-9]+[.)][[:space:]]/) first = line
      prev = line
    }
    END { if (!found && first != "") print first }')
  [ -n "$q" ] || return 1
  printf '%s' "$q"
}

# dl_blocked_question TEXT -> the question of ONE text: the marker rule, else the plain
# rule, else the numbered-options rule, else '(no question found in issue)'.
dl_blocked_question() {
  dl_question_marked "$1" && return 0
  dl_question_plain "$1" && return 0
  dl_question_options "$1" && return 0
  printf '(no question found in issue)'
}

# dl_blocked_question_thread VIEWJSON BODY -> the question of a ticket THREAD (ticket #183).
# VIEWJSON is the output of `gh issue view <n> --json comments` (may be empty); BODY is the
# ticket body. The texts are read from the newest comment to the oldest, then the body:
# the newest text with a marker wins; with no marker in any text, the newest text with a
# line ending in "?" wins; with neither, the newest text with a numbered-options question
# wins (ticket #478). A later comment with no question does not hide the question.
# At most the 50 newest comments are read.
dl_blocked_question_thread() {
  local view=$1 body=$2 cc=0 i lo t
  local -a texts=()
  [ -n "$view" ] && cc=$(( $(printf '%s\n' "$view" | grep -oE '"body"[[:space:]]*:' | wc -l) ))
  lo=$((cc > 50 ? cc - 50 : 0))
  i=$((cc - 1))
  while [ "$i" -ge "$lo" ]; do
    # issue view's top level is an OBJECT (unlike the issue-list array): comments.N.body
    t=$(json_get "comments.$i.body" <<<"$view")
    [ -n "$t" ] && texts+=("$t")
    i=$((i - 1))
  done
  texts+=("$body")
  for t in "${texts[@]}"; do dl_question_marked "$t" && return 0; done
  for t in "${texts[@]}"; do dl_question_plain "$t" && return 0; done
  for t in "${texts[@]}"; do dl_question_options "$t" && return 0; done
  printf '(no question found in issue)'
}

# dl_train_file: where gate-train.sh records the last green train (branch, source head, gated head).
# LEGACY/DISPLAY slot since ticket #251: merge accepts against the per-train ledger below;
# this file stays the global last-green record the board, the stop-gate and the dispatch
# dependency check read, and the fallback acceptance for a train gated before the ledger.
dl_train_file() {
  printf '%s/train-green.txt\n' "$DL_STATE"
}

# dl_trains_dir: the PER-TRAIN green ledger (ticket #251) — one file per green train,
# named <ts>-<key>.txt (ts = date +%s%3N, so names sort chronologically). An interleaved
# gate run of another train never touches this directory.
dl_trains_dir() {
  printf '%s/trains\n' "$DL_STATE"
}

# dl_train_sig BASE_OID CSV: the ledger key — the first 16 hex of sha256("<base_oid>\n<csv>"),
# CSV the train's branches in gate order, comma-separated. The key pins (branch list, base);
# acceptance matches the entry's PENDING rows, so a resumed train (base moved) still selects.
dl_train_sig() {
  printf '%s\n%s' "$1" "$2" | sha256sum | cut -c1-16
}

# dl_ensure_gate_worktree: create the gate worktree (detached at the base) if it does not exist yet.
dl_ensure_gate_worktree() {
  local gate
  gate=$(dl_gate_dir)
  if [ -d "$gate" ]; then
    git -C "$gate" rev-parse --git-dir >/dev/null 2>&1 || dl_die "$gate exists but is not a git worktree"
    [ "$(cd "$gate" && dl_main_root)" = "$DL_ROOT" ] || dl_die "$gate is a worktree of another repository"
  else
    git -C "$DL_ROOT" fetch -q "$DL_REMOTE" || dl_die "git fetch $DL_REMOTE failed"
    git -C "$DL_ROOT" worktree add -q --detach "$gate" "$DL_REMOTE/$DL_BASE" >/dev/null ||
      dl_die "could not create the gate worktree at $gate"
  fi
  printf '%s\n' "$gate"
}
