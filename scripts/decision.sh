#!/usr/bin/env bash
# decision.sh — the append-only decisions journal writer (spec 2026-12-13-plain-language
# §7.1, ticket #211; resolved journal path, ticket #274).
#
# Appends ONE entry at the end of the RESOLVED journal — `docs.decisions` when the config
# sets one, else <repo-root>/docs/DECISIONS.md — in the journal's grammar:
# `- YYYY-MM-DD — #<n> <text>`. In a linked worktree the entry lands in the CHECKOUT's
# copy of the journal — the ledger's tick precedent — so it rides the child's branch. A
# stamped child (MULTIPI_CHILD) that runs from the MAIN checkout is refused (rc 2) —
# its journal copy belongs to its linked worktree (ticket #281). The
# date is today, or MULTIPI_DECISION_NOW when that seam is set (a YYYY-MM-DD date — tests
# pin the journal date without a day wait; malformed is a usage error, empty counts as
# unset).
#
# The journal is append-only: old entries are never edited. A correction appends a new
# entry that starts `Supersedes <date> #<n>:`; the gate's built-in `decisions` check
# reddens any mid-file change. Validation rides the ONE prose engine through
# decision-cli.ts (extension/src): an entry over `prose.decision_words` words or with
# a prose-lint finding is refused and the file stays byte-unchanged. `prose: false`
# skips the content checks — the off-switch covers every part of the spec — and still
# appends. This script carries NO engine of its own: it resolves the extension source
# (the installed copy first, then the source tree — polish-tail's rule) and execs the
# CLI through node, the repo's one-shot pattern.
#
# Usage: decision.sh add --ticket <n> "<text>"
#
# Exit codes (pinned — docs/SPEC.md §12 carries the same table):
#   0 appended — one entry at the end of the resolved journal
#   1 refused  — over prose.decision_words words or a prose-lint finding (the findings
#                printed; the file byte-unchanged)
#   2 usage, config or write failure — bad arguments; missing --ticket; empty text; a
#     text that is not one line; a malformed MULTIPI_DECISION_NOW; not inside a git
#     repository; no .devloop.json; no node or no engine; an unresolvable docs.decisions
#     placeholder (the error names the key and the variable); a journal that cannot be
#     read or written (an IO failure — rc 1 stays exclusively a content refusal); a
#     stamped child writing from the main checkout (the refusal names the checkout and
#     the journal by absolute path — ticket #281)
set -u

die() { echo "decision: $1" >&2; exit 2; }

[ $# -ge 1 ] || { echo 'usage: decision.sh add --ticket <n> "<text>"' >&2; exit 2; }
command -v node >/dev/null 2>&1 || die "node not found (the journal writer runs the pure extension module)"

scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
dec_src=""
for cand in "$scripts_dir/../.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
  if [ -f "$cand/decision-cli.ts" ]; then dec_src=$cand; break; fi
done
[ -n "$dec_src" ] || die "the decision module is missing (extension not installed?)"

exec node "$dec_src/decision-cli.ts" "$@"
