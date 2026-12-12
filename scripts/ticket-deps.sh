#!/usr/bin/env bash
# Set GitHub's native "blocked by" edges of tickets from the "Depends on" line of their
# bodies (ticket #182). The stop-gate reads the edges AND the body line; the edges make the
# dependency visible in the tracker and safe against a slip in the text. Never removes an
# edge. A dependency that is closed or unknown gets no edge (none is needed).
#
# Usage: ticket-deps.sh <ticket>...
# Exit: 0 done, 2 usage / not a loop repository / the repository is unknown / no node,
#       7 the tracker failed (a ticket is not open, an edge was refused, no dependency data)
set -u
scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$scripts_dir/lib/common.sh"

[ $# -ge 1 ] || dl_die "usage: ticket-deps.sh <ticket>..."
for n in "$@"; do
  case "$n" in
    '' | *[!0-9]*) dl_die "usage: ticket-deps.sh <ticket>... ('$n' is not a ticket number)" ;;
  esac
done
dl_load_config required
[ -n "${GH_REPO:-}" ] || dl_die "cannot tell the repository (origin is not a github.com URL); set GH_REPO=<owner>/<name>"
src=$(dl_ext_src) || dl_die "cannot find the extension source"
command -v node >/dev/null 2>&1 || dl_die "node is not on PATH"
node "$src/deps-cli.ts" sync "$@"
rc=$?
case "$rc" in
  0) exit 0 ;;
  4) exit 2 ;;
  *) exit 7 ;;
esac
