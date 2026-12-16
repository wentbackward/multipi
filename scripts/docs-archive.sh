#!/usr/bin/env bash
# docs-archive.sh — the decisions journal compaction (plain-language spec §7.2,
# ticket #212). Moves the OLDEST entries of docs/DECISIONS.md, verbatim, to
# docs/archive/DECISIONS-<first date>--<last date>.md until the live journal is
# within the prose.decision_entries budget. The preamble and a "## Standing decisions"
# section stay in place (the moved span never crosses the section); the newest entry
# never moves; a newest-first journal is refused. An archive file is never edited: a
# taken name gets -2, -3, ... A dry run by default: it prints exactly what would move
# and writes nothing; --apply writes. Before anything is written, the script verifies
# byte for byte that the live file with the archive put back equals the original
# journal (cmp) — a verification failure writes nothing and exits 3. The write
# phase itself is all-or-nothing: both files are staged next to their targets and
# renamed in, the archive first — a failed staging writes nothing.
#
# The entry grammar and the fence/Standing rules are the shared reading in
# scripts/lib/common.sh (dl_journal_index / dl_journal_standing) — the same lines the
# gate's `decisions` compaction leg and doctor's `decisions: compact` line count.
#
# Usage: docs-archive.sh journal [--apply]
#
# Exit codes (pinned — docs/SPEC.md §12 carries the same table):
#   0 done — dry run or --apply; a within-budget journal moves nothing (idempotent)
#   2 usage or config — bad arguments; not inside a git repository; no .devloop.json;
#     `prose: false` (the off-switch covers compaction); the journal is missing;
#     `prose.decision_entries` is not a positive integer; a newest-first journal
#   3 verification failed — the byte-identity check reddened; nothing written
#
# Test seam: MULTIPI_DOCS_ARCHIVE_TEST_CORRUPT set makes the run corrupt its temporary
# archive copy, so the verification must fail (tests/smoke.sh drives it; set by mistake
# it only refuses and writes nothing — the fail-safe direction).
set -u
scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$scripts_dir/lib/common.sh"

usage="usage: docs-archive.sh journal [--apply]"
say() { echo "docs-archive: $*"; }
bad_usage() { say "$*" >&2; echo "$usage" >&2; exit 2; }
refuse() { say "$*; nothing written" >&2; exit 2; }
verify_failed() { say "$*; nothing written" >&2; exit 3; }

[ $# -ge 1 ] || bad_usage "no subcommand"
command=$1
shift
apply=""
while [ $# -gt 0 ]; do
  case $1 in
  --apply) apply=yes ;;
  *) bad_usage "unknown option $1" ;;
  esac
  shift
done
[ "$command" = journal ] || bad_usage "unknown subcommand $command"

dl_load_config required
top=$(git rev-parse --show-toplevel 2>/dev/null) || dl_die "not inside a git repository"
top=$(cd "$top" && pwd -P)
file=docs/DECISIONS.md
[ "$(cfg prose '')" != false ] || refuse "the prose block is false — compaction is off with the whole spec"
[ -f "$top/$file" ] || refuse "$file does not exist"
budget=$(cfg prose.decision_entries 60)
case $budget in
"" | *[!0-9]* | 0) refuse "prose.decision_entries: \"$budget\" is not a positive number" ;;
# A leading-zero value ("009") passes a digit test, but bash reads it decimal in
# `[ -le ]` and OCTAL in arithmetic — the run would die "value too great for base"
# with an unpinned exit. Refuse the non-canonical form here, naming the knob.
0*) refuse "prose.decision_entries: \"$budget\" is not a canonical number: drop the leading zeros" ;;
esac

# The entry index: "<line>\t<date>\t<text>" per entry, file order (oldest first).
lines=()
dates=()
texts=()
while IFS=$'\t' read -r ln dt tx; do
  [ -n "$ln" ] || continue
  lines+=("$ln")
  dates+=("$dt")
  texts+=("$tx")
done <<<"$(dl_journal_index "$top/$file")"
count=${#lines[@]}

if [ "$count" -le "$budget" ]; then
  say "$file has $count entries, within $budget: nothing to move"
  exit 0
fi
# A journal must be newest last: the first dated entry newer than the last is refused.
if [ "$count" -ge 2 ] && [[ "${dates[0]}" > "${dates[count - 1]}" ]]; then
  refuse "$file starts with ${dates[0]} and ends with ${dates[count - 1]}: a journal must be newest last"
fi

# The move: exactly count-budget oldest entries — but the span never crosses the
# Standing decisions section, so the move clamps to the entries before it (the
# reference's run-before-the-section rule). The newest entry never moves: the budget
# is positive, so count-budget <= count-1 always leaves one entry live.
move=$((count - budget))
standing=$(dl_journal_standing "$top/$file")
if [ -n "$standing" ]; then
  s_start=${standing%%$'\t'*}
  if [ "${lines[0]}" -lt "$s_start" ] && [ "${lines[move - 1]}" -gt "$s_start" ]; then
    # The span would cross the section: clamp to the entries before it.
    clamped=0
    for ((i = 0; i < move; i++)); do
      [ "${lines[i]}" -lt "$s_start" ] && clamped=$((i + 1))
    done
    move=$clamped
  fi
fi
if [ "$move" -le 0 ]; then
  say "$file has $count entries, over $budget, but no entry can move around the Standing decisions section"
  exit 0
fi

first=${lines[0]}
last=${lines[move - 1]}
moved=$((last - first + 1))
from=${dates[0]}
to=${dates[move - 1]}
stem=docs/archive/DECISIONS-${from}--${to}
name=$stem.md
n=2
while [ -e "$top/$name" ]; do
  name="${stem}-${n}.md"
  n=$((n + 1))
done

say "$file has $count entries, over $budget: $([ -n "$apply" ] && echo moving || echo would move) $move entries (lines ${first}-${last}) to $name, keeping $((count - move)) entries"
for ((i = 0; i < move; i++)); do say "  ${texts[i]}"; done
if [ "$((count - move))" -gt "$budget" ]; then
  say "$file stays over $budget: the entries around the Standing decisions section cannot move"
fi
[ -n "$apply" ] || {
  say "dry run, nothing written (--apply to write)"
  exit 0
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/docs-archive.XXXXXX") || dl_die "cannot make a temporary folder"
trap 'rm -rf "$tmp"' EXIT
head -n "$((first - 1))" "$top/$file" >"$tmp/live"
sed -n "${first},${last}p" "$top/$file" >"$tmp/archive"
tail -n "+$((last + 1))" "$top/$file" >>"$tmp/live"

# Test hook (the reference's corrupt_for_test): corrupt the TEMPORARY archive copy so
# the verification must fail. Fail-safe: set by mistake it only refuses, writes nothing.
[ -z "${MULTIPI_DOCS_ARCHIVE_TEST_CORRUPT:-}" ] || printf 'x' >>"$tmp/archive"

# Verification BEFORE anything is written: the archive holds exactly the moved span,
# and the live parts with the archive put back equal the original byte for byte.
alines=$(LC_ALL=C awk 'END{print NR}' "$tmp/archive")
if [ "$alines" -ne "$moved" ]; then
  verify_failed "verification failed: the archive span is $alines lines, expected $moved"
fi
{
  head -n "$((first - 1))" "$tmp/live"
  cat "$tmp/archive"
  tail -n "+$first" "$tmp/live"
} | cmp -s - "$top/$file" ||
  verify_failed "verification failed: $file without the moved entries plus $name is not the original"

# The write phase: stage both payloads as temps beside their targets, then rename
# both in — the archive first, then the live journal. A failed staging writes
# nothing at all; only the live rename after the archive rename can half-write,
# and its dl_die trail names where the moved entries went.
arch_dir="$top/$(dirname "$name")"
arch_tmp="$arch_dir/.$(basename "$name").$$"
live_dir="$top/$(dirname "$file")"
live_tmp="$live_dir/.$(basename "$file").$$"
mkdir -p "$arch_dir" || refuse "cannot write $name"
cat "$tmp/archive" >"$arch_tmp" || { rm -f "$arch_tmp"; refuse "cannot write $name"; }
cat "$tmp/live" >"$live_tmp" || { rm -f "$arch_tmp" "$live_tmp"; refuse "cannot write $file"; }
mv -f "$arch_tmp" "$top/$name" || { rm -f "$arch_tmp" "$live_tmp"; refuse "cannot write $name"; }
mv -f "$live_tmp" "$top/$file" || { rm -f "$live_tmp"; dl_die "cannot write $file; its moved entries are in $name"; }
trap - EXIT
say "wrote $name and $file"
