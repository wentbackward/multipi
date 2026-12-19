#!/usr/bin/env bash
# prose-lint.sh — the STE-lite prose lint CLI (spec 2026-12-13-plain-language §3, ticket #204).
#
# Lints the given files with the configured `prose` rules. The engine is
# extension/src/prose.ts (lintProse) and this script carries NO second engine: it
# resolves the extension source (the installed copy first, then the source tree —
# polish-tail's rule) and drives the prose-cli entry through node, the repo's
# one-shot pattern for the pure extension modules.
#
# Usage: prose-lint.sh [--diff <base>] <file>...
#   --diff <base>  check only the sentences that touch lines the working tree adds
#                  or changes against <base>; a sentence counts as changed when any
#                  of its lines changed (spec §3).
#
# Exit codes: 0 clean (or prose off — an absent block or `prose: false`, #417; the check
#             runs nothing)
#             1 findings (one `<file>:<line>: <rule>: <quote>` line per finding)
#             2 usage or config (bad arguments, no config, no node, no engine)
set -u

die() { echo "prose-lint: $1" >&2; exit 2; }

[ $# -ge 1 ] || { echo "usage: prose-lint.sh [--diff <base>] <file>..." >&2; exit 2; }
command -v node >/dev/null 2>&1 || die "node not found (the lint runs the pure extension module)"

scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
pl_src=""
for cand in "$scripts_dir/../.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
  if [ -f "$cand/prose-cli.ts" ]; then pl_src=$cand; break; fi
done
[ -n "$pl_src" ] || die "the prose lint module is missing (extension not installed?)"

exec node "$pl_src/prose-cli.ts" "$@"