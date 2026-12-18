#!/usr/bin/env bash
# maint-branch.sh — the maintenance lane's writer (ticket #283): a branch a loop
# SCRIPT writes alone for a job no ticket carries. It runs <command> in a TEMPORARY
# worktree cut from <remote>/<base>, commits the result as ONE commit carrying the
# writer trailer `Maintenance-Branch: <branch>`, pushes `dl/maint-<name>-<n>`, and
# writes the branch's PR notes file. NO CHANGE means NO branch (exit 1).
#
# The gate (gate-train.sh) refuses a dl/maint-* branch whose single commit on the
# base lacks the trailer: a model never writes a lane branch, and a hand-made one
# never joins a train. A genuine lane branch is gated with the full checks like any
# other, and merged with no ticket to label or close. The closed list of scripts
# that may write a lane branch lives in the extension
# (extension/src/maint.ts MAINTENANCE_LANE_SCRIPTS) and in docs/SPEC.md. ledger.sh
# keeps its own dl/ledger-* branch names and is not changed.
#
# Usage: maint-branch.sh <name> -- <command...>
#   <name>    a plain slug: lowercase letters, digits and dashes, the first
#             character alphanumeric. The branch is dl/maint-<name>-<n>; <n> is one
#             more than the highest round over the same name's refs — local AND
#             remote — so a reused name never collides.
#   <command> runs with the temporary worktree as its cwd. A non-zero exit ends the
#             run with the command's own exit code: a failed command writes NOTHING
#             (partial output dies with the worktree).
#
# Exit codes (pinned — docs/SPEC.md §12 carries the same table):
#   0 written — the branch is pushed and the notes file written. The local branch
#     survives as the post-merge leftover the round derivation counts (the ledger
#     precedent); merge-train deletes the remote branch at merge time
#   1 nothing changed — the command left the worktree pristine: no branch, no notes
#   2 usage or config — bad arguments; not inside a git repository; no .devloop.json;
#     a malformed name; the base ref missing; worktree, commit, push or notes failure
#   anything else — the command's own exit code (a failed command writes nothing)
set -u
scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$scripts_dir/lib/common.sh"

usage="usage: maint-branch.sh <name> -- <command...>"
say() { echo "maint-branch: $*"; }
bad_usage() { say "$*" >&2; echo "$usage" >&2; exit 2; }

[ $# -ge 1 ] || bad_usage "no name"
name=$1
case "$name" in
  "" | -* | *[!a-z0-9-]*)
    bad_usage "the name must be a plain slug — lowercase letters, digits and dashes, the first character alphanumeric (got \"$name\")"
    ;;
esac
[ $# -ge 2 ] || bad_usage "the name must be followed by -- and a command"
[ "$2" = "--" ] || bad_usage "the name must be followed by -- (the command starts after it)"
shift 2
[ $# -ge 1 ] || bad_usage "no command — the maintenance lane writes what a command produces"
cmd_display="$*"

dl_load_config required
base_ref="$DL_REMOTE/$DL_BASE"
git -C "$DL_ROOT" rev-parse --verify --quiet "$base_ref^{commit}" >/dev/null ||
  dl_die "the base branch $base_ref does not exist"

# --- the round: one more than the highest suffix over the name's refs ---------------------
# Local AND remote refs count (the ledger's precedent): a stale local leftover over-counts
# the round, and over-counting only ever skips a number — a reused name is a collision.
maint_next_round() {
  local ref suffix max=0
  git -C "$DL_ROOT" fetch -q "$DL_REMOTE" 2>/dev/null ||
    dl_warn "git fetch $DL_REMOTE failed — deriving the round from the local refs"
  while read -r ref; do
    suffix=${ref##*-}
    case "$suffix" in '' | *[!0-9]*) continue ;; esac
    [ "$suffix" -gt "$max" ] && max=$suffix
  done < <(
    git -C "$DL_ROOT" for-each-ref --format='%(refname:short)' "refs/heads/dl/maint-$name-*" 2>/dev/null
    git -C "$DL_ROOT" for-each-ref --format='%(refname:short)' "refs/remotes/$DL_REMOTE/dl/maint-$name-*" 2>/dev/null
  )
  printf '%s\n' "$((max + 1))"
}

branch="dl/maint-$name-$(maint_next_round)"

# --- the temporary worktree and the exit sweep --------------------------------------------
# A FAILED run leaves no half-written branch behind — unless the push already landed it
# on origin (then the branch lives there and deleting the local copy would orphan it).
MAINT_TMP_ROOT=""
MAINT_PUSHED=0
# Invoked via the EXIT trap below (shellcheck cannot trace trap-by-name with a trailing exit).
# shellcheck disable=SC2329
maint_on_exit() {
  local rc=$?
  [ -n "$MAINT_TMP_ROOT" ] || return 0
  git -C "$DL_ROOT" worktree remove --force "$MAINT_TMP_ROOT/wt" >/dev/null 2>&1
  if [ "$rc" -ne 0 ] && [ "$MAINT_PUSHED" = 0 ]; then
    git -C "$DL_ROOT" branch -D "$branch" >/dev/null 2>&1
  fi
  rm -rf "$MAINT_TMP_ROOT"
}
trap maint_on_exit EXIT

tmp_root=$(mktemp -d "${TMPDIR:-/tmp}/multipi-maint.XXXXXX") || dl_die "could not create a temporary directory"
MAINT_TMP_ROOT=$tmp_root
tmp_wt="$tmp_root/wt"
if ! git -C "$DL_ROOT" worktree add -q -b "$branch" "$tmp_wt" "$base_ref" 2>"$tmp_root/err"; then
  dl_die "could not create the branch $branch: $(cat "$tmp_root/err")"
fi

# --- the command runs in the worktree ------------------------------------------------------
cmd_rc=0
(cd "$tmp_wt" && "$@") || cmd_rc=$?
if [ "$cmd_rc" -ne 0 ]; then
  say "the command failed (rc $cmd_rc) — nothing written"
  exit "$cmd_rc"
fi

# --- no change means no branch -------------------------------------------------------------
if [ -z "$(git -C "$tmp_wt" status --porcelain)" ]; then
  say "the command changed nothing — no branch written"
  exit 1
fi

# --- ONE commit with the writer trailer, then the push -------------------------------------
subject="chore(maint): $name"
trailer="Maintenance-Branch: $branch"
git -C "$tmp_wt" add -A || dl_die "git add failed"
git -C "$tmp_wt" commit -q -m "$subject" -m "$trailer" || dl_die "could not commit $branch"
if ! git -C "$tmp_wt" push -q "$DL_REMOTE" "$branch" 2>"$tmp_root/pusherr"; then
  dl_die "could not push $branch to $DL_REMOTE: $(cat "$tmp_root/pusherr")"
fi
MAINT_PUSHED=1

# --- the PR notes file (merge-train.sh reads it; open-pr.sh takes its title) ---------------
note=$(dl_note_file "$branch") || dl_die "cannot resolve notes_dir"
mkdir -p "$(dirname "$note")" || dl_die "could not create the notes directory for $note"
printf '%s\n\n## Summary\nWritten by scripts/maint-branch.sh — a job a script does alone, so no ticket carries it.\n\nCommand: %s\n' \
  "$subject" "$cmd_display" >"$note" || dl_die "could not write the notes file $note"

say "wrote $branch -> $DL_REMOTE/$branch (notes: $note)"
exit 0