#!/usr/bin/env bash
# Merge a green train (gate-train.sh) in order, one squash merge per branch.
#
# Usage: merge-train.sh <branch> [<branch> ...]   (the gated branches in gate order; after a stop, the
#                                                  ones not merged yet, same order)
#
# Refuses unless a GREEN record exists for these branches: the per-train ledger entry (ticket
# #251, <state>/trains/ — the newest entry whose pending branches match the request), or, for
# a train gated before the ledger existed, the global <state>/train-green.txt record. For each branch: replay its own
# commits onto the current <remote>/<base>, verify the tree equals the gated train-<branch> tree, push it to
# the branch (with a lease on the head that was gated), create the PR if missing (title and body from the
# notes file), squash-merge exactly that head (--match-head-commit), confirm the PR is MERGED and delete
# the remote branch. When every row of the train is merged, the train's train-<branch> bookkeeping refs are
# deleted (they are load-bearing only while the train is in flight; an interrupted train keeps its refs so
# the resume can replay against the gated heads without re-gating).
#
# Exit: 0 all merged, 2 usage/config, 3 replay conflict, 4 tree differs from the gated one (re-gate),
# 5 notes file missing, 6 branch changed since the gate, 7 PR not merged, 8 not gated green.
#
# The squash subject (ticket #430) is chosen here, never inherited from the squashed
# commit: the PR title (the notes file's first line — the branch's Conventional subject
# by the child protocol), or the branch's own first (oldest) non-synthesis commit subject
# when the title is absent or WEARS the gate's "stack: … (gate step)" synthesis, or —
# when a resumed run's remote head is already the synthesis and the title wears it too —
# the notes file's first line again, the title's own source, which survives the push.
# The PR-number suffix the merge log carries is composed here, so it survives every service.
set -u
scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$scripts_dir/lib/common.sh"

[ $# -gt 0 ] || dl_die "usage: merge-train.sh <branch> [<branch> ...]"
dl_load_config required
command -v gh >/dev/null 2>&1 || dl_die "gh (GitHub CLI) is not installed"
gate=$(dl_gate_dir)
[ -d "$gate" ] || dl_die "no gate worktree at $gate (run gate-train.sh first)"
delete_branch=$(cfg merge.delete_branch true)
merge_method=$(cfg merge.method squash)

# Acceptance (ticket #251): the PER-TRAIN green ledger — <state>/trains/ holds one entry per
# green train (the ts-prefixed name sorts chronologically). An interleaved gate run of
# another train can no longer destroy this train's mergeability. Selection: the NEWEST entry
# whose PENDING rows match the requested branches exactly, order included. Fallback: the
# global train-green.txt record — a train gated before the ledger existed keeps today's
# semantics (an interleaved run overwrote that slot; a mismatching record still refuses).
legacy_file=$(dl_train_file)
trains_dir=$(dl_trains_dir)
matched=""
train_file=""
for f in "$trains_dir"/*.txt; do
  [ -f "$f" ] || continue
  [ "$(awk '$4 != "merged" {printf "%s ", $1}' "$f")" = "$* " ] || continue
  [ -n "$matched" ] && matched="$matched"$'\n'
  matched="$matched$f"
  train_file="$f"
done
if [ -z "$train_file" ] && [ -f "$legacy_file" ]; then
  pending=$(awk '$4 != "merged" {printf "%s ", $1}' "$legacy_file")
  [ "$pending" = "$* " ] && train_file="$legacy_file"
fi
if [ -z "$train_file" ]; then
  # No green record for THIS train (rc 8, the pinned refusal family). Name the record the
  # request relates to when one exists — the newest entry sharing a branch with it, else
  # the legacy slot ("still to merge", the subset/order shape) — else the plain refusal.
  # req is captured OUTSIDE the helper: $* inside a function is the FUNCTION's args.
  req="$* "
  shares_branch() { # FILE — does any requested branch appear in the record's branch column?
    awk -v args="$req" 'BEGIN { n = split(args, A, " ") } { for (i = 1; i <= n; i++) if ($1 == A[i]) found = 1 } END { exit !found }' "$1"
  }
  named=""
  for f in "$trains_dir"/*.txt; do
    [ -f "$f" ] || continue
    shares_branch "$f" && named="$f"
  done
  if [ -z "$named" ] && [ -f "$legacy_file" ] && shares_branch "$legacy_file"; then
    named="$legacy_file"
  fi
  if [ -n "$named" ]; then
    pending=$(awk '$4 != "merged" {printf "%s ", $1}' "$named")
    echo "MERGE refused: the green train still to merge is: ${pending% }"
  else
    echo "MERGE refused: no green train recorded (run gate-train.sh)"
  fi
  exit 8
fi

# record BRANCH FIELD VALUE: update the train file (field 2 = pushed head, field 4 = state).
record() {
  awk -v b="$1" -v f="$2" -v v="$3" '$1 == b {$f = v} {print}' "$train_file" >"$train_file.tmp" &&
    mv "$train_file.tmp" "$train_file"
}

for branch in "$@"; do
  note=$(dl_note_file "$branch") || dl_die "cannot resolve notes_dir"
  if [ ! -f "$note" ] && ! (cd "$DL_ROOT" && gh pr view "$branch" >/dev/null 2>&1); then
    echo "MERGE missing notes file $note (and no PR exists for $branch)"
    exit 5
  fi
done

previous=$(awk '$4 == "merged" {b = $1} END {print b}' "$train_file")
for branch in "$@"; do
  read -r _ source_head gated _ <<<"$(awk -v b="$branch" '$1 == b' "$train_file")"
  # Per branch, NOT the preflight's leftover value: the notes path feeds the squash
  # subject's third fallback below, and a stale $note would read the WRONG branch's file.
  note=$(dl_note_file "$branch") || dl_die "cannot resolve notes_dir"
  cd "$gate" || exit 2
  git fetch -q --prune "$DL_REMOTE" || dl_die "git fetch $DL_REMOTE failed"
  [ "$(git rev-parse "train-$branch" 2>/dev/null)" = "$gated" ] ||
    { echo "MERGE refused: train-$branch is not the gated head"; exit 8; }
  if [ "$(git rev-parse "$DL_REMOTE/$branch" 2>/dev/null)" != "$source_head" ]; then
    echo "MERGE $branch changed on $DL_REMOTE since the gate: re-gate it"
    exit 6
  fi
  # The branch's OWN first (oldest) commit subject that is not the gate's stack
  # synthesis (ticket #430). Read it NOW: the replay push below replaces
  # <remote>/<branch> with the synthesized head, and a resumed run sees only that.
  own_subject=""
  while IFS= read -r subj; do
    case $subj in
      "stack: "*" as one net-delta commit (gate step)") continue ;;
      *) own_subject=$subj; break ;;
    esac
  done < <(git log --reverse --format=%s "$DL_REMOTE/$DL_BASE..$DL_REMOTE/$branch" 2>/dev/null)
  if [ -z "$previous" ]; then
    from=$(git merge-base "train-$branch" "$DL_REMOTE/$DL_BASE")
  else
    from="train-$previous"
  fi
  git checkout -q -B "replay-$branch" "train-$branch"
  if ! git rebase -q --onto "$DL_REMOTE/$DL_BASE" "$from" "replay-$branch" >/dev/null 2>&1; then
    git rebase --abort >/dev/null 2>&1
    git checkout -q --detach "$DL_REMOTE/$DL_BASE"
    echo "MERGE replay conflict at $branch"
    exit 3
  fi
  if ! git diff --quiet "$gated" HEAD; then
    git checkout -q --detach "$DL_REMOTE/$DL_BASE"
    echo "MERGE tree differs from the gated one at $branch ($DL_BASE moved): re-gate"
    exit 4
  fi
  head=$(git rev-parse HEAD)
  if [ "$head" != "$source_head" ]; then
    if ! git push -q --force-with-lease="$branch:$source_head" "$DL_REMOTE" "replay-$branch:$branch"; then
      git checkout -q --detach "$DL_REMOTE/$DL_BASE"
      echo "MERGE push rejected for $branch (changed since the gate?)"
      exit 6
    fi
    record "$branch" 2 "$head"
  fi
  git checkout -q --detach "$DL_REMOTE/$DL_BASE"
  git branch -q -D "replay-$branch"

  cd "$DL_ROOT" || exit 2
  "$scripts_dir/open-pr.sh" "$branch" >/dev/null || { echo "MERGE could not open the PR for $branch"; exit 7; }
  sleep "${MULTIPI_GH_SETTLE_SECONDS:-3}"
  # The squash subject (ticket #430): never the synthesized stack commit's. The PR
  # title carries the branch's Conventional subject by construction — the notes
  # file's first line, which open-pr.sh feeds the PR. A missing title, or one that
  # WEARS the synthesis, falls back to the branch's own first non-synthesis subject
  # (computed above, before the replay push replaced it). A RESUMED run can exhaust
  # both: its remote head is already the synthesis, so no branch-side subject survives.
  # The third fallback is the notes file's first line — the title's own source, which
  # survives the push. The service default is no contract: #429's squash took the
  # synthesized subject off a one-commit PR head.
  subject=""
  if [ "$merge_method" = squash ]; then
    pr_title=$(gh pr view "$branch" --json title --jq .title 2>/dev/null || true)
    pr_number=$(gh pr view "$branch" --json number --jq .number 2>/dev/null || true)
    case $pr_title in
      "" | "stack: "*" as one net-delta commit (gate step)")
        subject=$own_subject
        if [ -z "$subject" ] && [ -f "$note" ]; then
          # Strip a leading "#" exactly as open-pr.sh does, so both sources yield
          # the same title.
          subject=$(head -n 1 "$note" | sed -E 's/^[[:space:]]*#+[[:space:]]*//')
        fi
        ;;
      *) subject=$pr_title ;;
    esac
    [ -n "$subject" ] && [ -n "$pr_number" ] && subject="$subject (#$pr_number)"
  fi
  merge_cmd=(gh pr merge "$branch" "--$merge_method" --match-head-commit "$head")
  [ -n "$subject" ] && merge_cmd+=(--subject "$subject")
  "${merge_cmd[@]}" >/dev/null 2>&1
  state=""
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    state=$(gh pr view "$branch" --json state --jq .state 2>/dev/null)
    [ "$state" = MERGED ] && break
    sleep "${MULTIPI_GH_SETTLE_SECONDS:-3}"
  done
  if [ "$state" != MERGED ]; then
    echo "MERGE PR for $branch is ${state:-unknown}, not MERGED"
    exit 7
  fi
  record "$branch" 4 merged
  [ "$delete_branch" = false ] || git push -q "$DL_REMOTE" --delete "$branch" >/dev/null 2>&1
  git fetch -q --prune "$DL_REMOTE"
  # Fast-forward the main checkout only when it is on the base branch and clean.
  if [ "$(git rev-parse --abbrev-ref HEAD)" = "$DL_BASE" ] && [ -z "$(git status --porcelain)" ]; then
    git merge -q --ff-only "$DL_REMOTE/$DL_BASE" >/dev/null 2>&1
  fi
  echo "merged $branch -> $(git log --oneline -1 "$DL_REMOTE/$DL_BASE")"
  # Remove the ticket's worktree now that the train is merged: the loop created it, so the
  # loop owns its deletion. A DIRTY worktree is kept — uncommitted work is evidence, and
  # nothing may be destroyed to tidy a directory. (Legacy sibling worktrees are collected by
  # scripts/cleanup-worktrees.sh.) The probe is FAIL-CLOSED like cleanup-worktrees.sh's:
  # a failing `status` is unclassifiable, never clean — it would read empty-on-failure as
  # clean and destroy uncommitted work at the most automated moment of the loop.
  wt=$(git worktree list --porcelain | awk -v b="refs/heads/$branch" '$1 == "worktree" { w = $2 } $1 == "branch" && $2 == b { print w }')
  if [ -n "$wt" ] && [ -d "$wt" ]; then
    if st=$(git -C "$wt" status --porcelain 2>/dev/null); then
      if [ -z "$st" ]; then
        git worktree remove "$wt" >/dev/null 2>&1 || true
        git worktree prune >/dev/null 2>&1 || true
        git branch -q -D "$branch" >/dev/null 2>&1 || true
        echo "cleaned worktree $wt (branch $branch)"
      else
        echo "KEPT worktree $wt — uncommitted changes; remove by hand when ready"
      fi
    else
      echo "KEPT worktree $wt — status probe failed; remove by hand when ready"
    fi
  fi
  previous=$branch
done
# Every row of the train is now merged (rows not passed as args were already merged before this
# run, and this loop only exits 0 after marking the rest): the loop that created the
# train-<branch> refs owns their deletion. All rows of the TRAIN FILE are deleted, not just
# this run's args — a resume only sees the pending branches, and the earlier rows' refs would
# leak forever otherwise. A ref that vanished by hand is no news; a ref git REFUSES to
# delete (e.g. checked out somewhere) is printed, not swallowed — the residue must be
# diagnosable, not a silent permanent leak.
awk '{print $1}' "$train_file" | while IFS= read -r branch; do
  git -C "$DL_ROOT" rev-parse -q --verify "refs/heads/train-$branch" >/dev/null || continue
  if ! del_err=$(git -C "$DL_ROOT" branch -q -D "train-$branch" 2>&1 >/dev/null); then
    reason=$(printf '%s' "$del_err" | tr '\n' ' ' | sed -e 's/[[:space:]][[:space:]]*/ /g' -e 's/^ //' -e 's/ $//')
    [ -n "$reason" ] || reason="no diagnostic captured"
    echo "KEPT train-$branch (delete refused: $reason)"
  fi
done
# Retention (ticket #251): a completed merge consumes this train's record(s) — the ledger
# entry (plus any superseded duplicate from a re-gate) or, on the legacy path, the global
# slot. The legacy slot goes on the entry path ONLY when it holds this train's record:
# another train's record must survive this merge (the board stages it).
if [ -n "$matched" ]; then
  if [ -f "$legacy_file" ] && [ "$(awk '{print $1}' "$legacy_file")" = "$(awk '{print $1}' "$train_file")" ]; then
    rm -f "$legacy_file"
  fi
  while IFS= read -r f; do rm -f "$f"; done <<<"$matched"
elif [ -f "$train_file" ]; then
  rm -f "$train_file"
fi
echo "notes kept in $(dl_notes_dir || true)"
