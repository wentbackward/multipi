#!/usr/bin/env bash
# scripts/push-rebased.sh — the sanctioned carrier for feature-branch force-push
# (ticket #199; permission-policy spec §4-L2/§5, amendment 2026-12-14).
#
# Why this script exists: the standing rebase instruction (devloop skill §4) asks an
# implementer to re-push a rebased approved branch with --force-with-lease — structurally
# infeasible under the armed policy: the ref-history-rewrite class is denied
# unconditionally (policy:force-push), and only the §5 trusted-program exemption lifts
# it — an exemption that requires a /proc PPID-chain proof to an installed scripts/*.sh.
# This carrier IS such a program: install.sh ships it with the loop's scripts/, so its
# push rides the policy's own trust model, and it enforces the constraints the ticket
# pins — the exemption must not widen them:
#
#   - FEATURE REFS ONLY — the base branch (config base_branch, default main) is refused
#     before any push or any ref-mutating git call; policy:base-branch stays absolute.
#   - MANDATORY LEASE — the expected remote pre-image is a required argument (a FULL
#     object id) and rides as --force-with-lease=<ref>:<oid>; a remote that moved fails
#     the compare-and-set and nothing is written.
#   - FULLY-QUALIFIED REFSPEC — the destination is always refs/heads/<branch>; the caller
#     supplies a branch NAME, never a refspec (no ':', no leading '+' or '-', no 'refs/'
#     prefix; git's own branch-name grammar via check-ref-format --branch).
#   - ONE AUDIT LINE PER PUSH — every push ATTEMPT appends one JSONL line to
#     <logs_dir>/push-rebased-audit.jsonl: a lease-refused attempt is audited with its
#     rc; a refusal BEFORE the push is not a push and writes none. Best effort — an
#     unwritable logs dir never rewrites the push outcome (the shim's fallback posture).
#
# Usage:
#   push-rebased.sh <remote> <branch> <expected-remote-oid>
#
# The expected oid is the branch's CURRENT remote tip — the pre-image the lease pins
# (typically `git rev-parse <remote>/<branch>`; a local rebase never moves the remote,
# so reading it before or after the rebase is the same value — and if someone else
# pushed meanwhile, the lease fails: that is the protection working).
#
# Exit codes (pinned — docs/SPEC.md §12 carries the same table):
#   0 pushed — the lease matched and the remote ref now holds the local head
#   2 usage/config — bad arguments, malformed branch or oid, no local commit at the
#     branch, not inside a configured repository
#   3 refused — the target is the base branch (feature refs only)
#   anything else — the git push's own exit (a stale/mismatched lease lands here)
set -u

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=lib/common.sh
. "$here/lib/common.sh"

usage() {
  echo "Usage: push-rebased.sh <remote> <branch> <expected-remote-oid>" >&2
  echo "  <expected-remote-oid>  the FULL object id (40 hex digits, SHA-1; 64, SHA-256)" >&2
  echo "                         the remote branch must currently hold — the lease's" >&2
  echo "                         expected pre-image; never a name or an abbreviation" >&2
}

refuse() { # refuse RC MESSAGE — one stderr line, the pinned rc, nothing else runs
  echo "push-rebased: $2" >&2
  exit "$1"
}

# Minimal JSON string escaper for the audit line: backslash and quote only. Every other
# field is validated (hex) or grammar-checked (check-ref-format forbids control chars and
# spaces), and a failed escape here is not a failure mode the push depends on.
json_esc() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  printf '%s' "$s"
}

[ "$#" -eq 3 ] || { usage; exit 2; }
remote=$1
branch=$2
expected=$3

# The remote: non-empty, never flag-shaped (a leading '-' would turn the remote slot
# into an option and silently shift the real remote into a refspec slot).
case "$remote" in
  "" | -*) refuse 2 "refusing remote '$remote' — must be a non-empty remote name or URL, never flag-shaped" ;;
esac

# Repo + config context (dl_die: rc 2 when absent). The carrier acts on the repository it
# is INVOKED in — the implementer's worktree — and reads the base branch from that repo's
# config (DL_BASE, default main — the shim's posture). Not the shim's install-root rule:
# a PATH-global wrapper protects whatever repo it meets, while the carrier is a repo-local
# tool, and in every real flow (worktree of the installed repo) the two coincide.
dl_load_config required

# --- the branch NAME: git's own grammar, plus the carrier's own guards --------------
case "$branch" in
  refs/* | -* | +*)
    refuse 2 "refusing '$branch' — pass a branch NAME (the refs/heads/ prefix is built for you): no refs/ prefix, no leading '-' or '+'" ;;
esac
git check-ref-format --branch "$branch" >/dev/null 2>&1 ||
  refuse 2 "'$branch' is not a valid branch name (git check-ref-format --branch)"

# --- the expected pre-image: a FULL object id, exact ---------------------------------
case "$expected" in
  *[!0-9a-fA-F]*)
    refuse 2 "refusing '$expected' — the expected pre-image must be a full object id (40 hex digits for SHA-1, 64 for SHA-256), never a name or an abbreviation" ;;
esac
if [ "${#expected}" -ne 40 ] && [ "${#expected}" -ne 64 ]; then
  refuse 2 "refusing '$expected' — the expected pre-image must be 40 or 64 hex digits, got ${#expected}"
fi

# --- feature refs only: base refusal precedes any push or ref-mutating git call ------
if [ "$branch" = "$DL_BASE" ]; then
  refuse 3 "refusing to push the base branch '$branch' — the carrier is FEATURE refs only; policy:base-branch stays absolute (permission-policy spec §4-L2)"
fi

# --- the local branch must exist and name a commit ------------------------------------
local_oid=$(git rev-parse --verify --quiet "refs/heads/$branch^{commit}") ||
  refuse 2 "no local commit at refs/heads/$branch — nothing to push"

# --- the push: fully-qualified refspec, lease pinned to the exact pre-image -----------
if git push --force-with-lease="refs/heads/$branch:$expected" "$remote" "refs/heads/$branch"; then
  rc=0
else
  rc=$?
fi

# --- one audit line per push attempt (the lease-refused included) ---------------------
carrier_log=$(dl_logs_dir)
ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || ts=unknown
if mkdir -p "$carrier_log" 2>/dev/null; then
  printf '{"ts":"%s","event":"carrier-push","remote":"%s","branch":"%s","expected":"%s","local":"%s","rc":%d}\n' \
    "$(json_esc "$ts")" "$(json_esc "$remote")" "$(json_esc "$branch")" \
    "$(json_esc "$expected")" "$(json_esc "$local_oid")" "$rc" \
    >>"$carrier_log/push-rebased-audit.jsonl" 2>/dev/null
fi

if [ "$rc" -ne 0 ]; then
  echo "push-rebased: push failed (rc $rc) — the lease did not match the remote's current tip, or the remote refused; see git's error above" >&2
  exit "$rc"
fi
echo "push-rebased: pushed refs/heads/$branch ($local_oid) to $remote — lease $expected matched"
