# shellcheck shell=bash
# classify.sh — the ONE structural classifier of the permission policy (ticket #454).
#
# The shims' classification grammar — git mutation verbs (the tag listing/mutation
# split), push refspec shapes (tag refs, base-branch destinations, wildcards, +force,
# the bare-name residual), the force-flag set (including short clusters) and the gh
# action classes (repo delete, pr merge) — lives HERE, once. Every consumer reads the
# same source, so explain, the block-time aggregation and the shims cannot drift
# silently on these classes:
#
#   - scripts/policy-shims/git and .../gh SOURCE this lib and call the pc_* functions
#     (the grammar was extracted from them verbatim — behaviour-preserving);
#   - scripts/policy.sh explain sources it and renders pc_predict's lines as the
#     structural-prediction section;
#   - the hook's block-time aggregation (extension/src/policyhook.ts) spawns the CLI
#     below and folds the certain predictions into the ask message.
#
# The driver-side (shim-layer) aggregation does NOT come through here: the hook layer
# IS the string evaluator, so the driver predicts it with the evaluator itself
# (extension/src/policy.ts) — the other layer's own algorithm, no second classifier.
#
# Interface (the CLI the non-shell consumers spawn):
#   classify.sh predict <command> [base-branch]
# Prints one TAB-separated line per predicted rule:
#   <verdict>  <rule-id>  <certain|possible>  <note>
# verdict is ask|deny (the prediction's class); certainty "possible" marks a class the
# string layer cannot settle (a bare push name MAY resolve to a tag) — consumers that
# mint directives ("will ask") use the certain lines only. base-branch defaults to
# main. Exit codes: 0 rendered (an empty prediction is a valid render); 2 usage.
#
# Pure bash: builtins and [[ ]] only — no external binaries (the gate may run on a
# scrubbed PATH). Sourcing this file sets no options and touches no globals beyond the
# documented PC_* outputs.
#
# The PC_* facts set below is read by the CONSUMERS that source this lib (the shims,
# policy.sh) — the consumer crosses a file, so shellcheck cannot see the use (the
# SIM_* pattern of policyshim.sh, verbatim): SC2034 is suppressed file-wide on purpose.
# shellcheck disable=SC2034

# pc_git_peel ARGS... — peel git's LEADING global options (the shim's closed value-
# consumer grammar: every flag-shaped token is peeled as an option; only the
# documented VALUE-CONSUMERS eat the next word — P3 review round 6: a whitelist of
# git's option surface is unmaintainable, a flag-shape + closed value-consumer set is
# the grammar). Outputs:
#   PC_ACTING        the acting directory (`-C <dir>` selects it; default $PWD)
#   PC_SUBIDX        the subcommand index, or -1 when no subcommand exists
#   PC_REDIR         repo-redirecting specifiers (--git-dir/--work-tree), space-form
#   PC_INIT_REDVAL   the redirected CREATION sites (--git-dir values; the init arm's
#                    extra judged targets, #335)
pc_git_peel() { # pc_git_peel ARGS...
  local -a args=("$@")
  PC_ACTING=$PWD
  PC_REDIR=()
  PC_INIT_REDVAL=()
  PC_SUBIDX=-1
  local i=0 a
  while [ "$i" -lt "${#args[@]}" ]; do
    a=${args[$i]}
    case "$a" in
      -C)
        [ "$((i + 1))" -lt "${#args[@]}" ] || break
        PC_ACTING=${args[$((i + 1))]}
        i=$((i + 2))
        ;;
      --git-dir | --work-tree)
        [ "$((i + 1))" -lt "${#args[@]}" ] || break
        PC_REDIR+=("$a" "${args[$((i + 1))]}")
        # init judges the --git-dir location as an extra target (#335). --work-tree does
        # not move the creation site: git rejects it without --git-dir, and init writes
        # nothing into the work tree (verified on git 2.53) — documented, not judged.
        [ "$a" = "--git-dir" ] && PC_INIT_REDVAL+=("${args[$((i + 1))]}")
        i=$((i + 2))
        ;;
      --git-dir=* | --work-tree=*)
        PC_REDIR+=("$a")
        case "$a" in "--git-dir="*) PC_INIT_REDVAL+=("${a#--git-dir=}");; esac
        i=$((i + 1)) ;;
      -c | --exec-path | --config-env | --namespace | --super-prefix | --upload-pack | --receive-pack)
        [ "$((i + 1))" -lt "${#args[@]}" ] || break   # value consumer at the end: no subcommand
        i=$((i + 2))
        ;;
      --exec-path=* | --config-env=* | --namespace=* | --super-prefix=* | --upload-pack=* | --receive-pack=*) i=$((i + 1)) ;;
      --) i=$((i + 1)); break ;;   # separator: the next token is the subcommand
      -*) i=$((i + 1)) ;;          # every other flag (long or short cluster): no value in this position
      *) break ;;                  # the subcommand
    esac
  done
  if [ "$i" -lt "${#args[@]}" ]; then PC_SUBIDX=$i; fi
}

# pc_tag_mutation ARGS... — echo 1 when `git tag ARGS` MUTATES (create/delete/force),
# 0 when it is a LISTING (read-only) or carries no name. The listing grammar is the
# shim's: a flag-carrying form without a positional (`git tag -d` asking for a name it
# lacks) is not a mutation either.
pc_tag_mutation() { # pc_tag_mutation ARGS...
  local a listish=0 has_pos=0
  for a in "$@"; do
    case "$a" in
      -l | --list | -n | -n[0-9]* | --points-at | --points-at=* | -v | --verify-tags | --contains | --no-contains | --merged | --no-merged | --sort=* | --format | --format=*) listish=1 ;;
      -*) : ;;
      *) has_pos=1 ;;
    esac
  done
  if [ "$listish" = 0 ] && [ "$has_pos" = 1 ]; then
    echo 1
  else
    echo 0
  fi
}

# pc_push_facts CUR BASE_BRANCH ARGS... — the push classifier. ARGS are the tokens
# after `push`; CUR is the checked-out branch ("" when it cannot be resolved — the
# string-layer caller passes "" and the live-state classes abstain); BASE_BRANCH is
# the protected ref. Outputs (all 0|1):
#   PC_PUSH_FORCE        a force push (-f/--force/--force-with-lease[=/--force-if-includes
#                        /=/--mirror, a short cluster carrying f, or a +refspec)
#   PC_PUSH_BASE         a base-branch destination (the base name, refs/heads/<base>,
#                        HEAD-on-base [CUR-gated], a heads/-bearing wildcard, --all/
#                        --branches, or a bare push from the base [CUR-gated])
#   PC_PUSH_TAGS         tag-ref publication (--tags/--follow-tags/--mirror, or a
#                        refs/tags/[...] destination)
#   PC_PUSH_AMBIG        a bare (slash-less, non-base) destination name — #454: git
#                        may resolve it to a TAG ref; the string layer cannot tell
#                        (the shim's named literal-name residual, design §9.1)
#   PC_PUSH_DEST_UNKNOWN an unresolvable destination (--repo=/--receive-pack=, a direct
#                        URL/path transport, a bare push from an unresolvable HEAD)
#   PC_PUSH_DRYRUN       --dry-run seen: the shim execs the real git, nothing is judged
pc_push_facts() { # pc_push_facts CUR BASE_BRANCH ARGS...
  local cur=$1 base_branch=$2
  shift 2
  local -a args=("$@")
  local force=0 base=0 tags=0 dest_unknown=0 ambig=0 dryrun=0
  local -a positionals=()
  local j=0 a r r2 dst src
  while [ "$j" -lt "${#args[@]}" ]; do
    a=${args[$j]}
    case "$a" in
      -f | --force | --force-with-lease | --force-with-lease=*) force=1 ;;
      --force-if-includes | --force-if-includes=*)
        # Conditionally forcing (round-7 should-fix): when the incoming tip is already
        # contained the update is a fast-forward, but a topic push that ISN'T contained
        # still moves the ref backwards — the base rule cannot see that, only the force
        # set can. A space-form ref, if present, simply falls into the positionals and
        # over-denies at worst (it can never UN-cover the remote/refspec: the force bit
        # is set unconditionally).
        force=1
        ;;
      -t | --tags) tags=1 ;;
      --follow-tags)
        # Publishes all tags reachable from the pushed refs (P3 review round 11):
        # tag-ref publication is the same class as --tags — it joins the tag set,
        # so the §6 tag-push ASK applies. --no-follow-tags is NOT a match.
        tags=1 ;;
      --mirror) force=1; tags=1 ;;
      --all | --branches)
        # The implicit destination set is ALL local heads (P3 review round 12): it
        # includes the base ref from ANY checked-out branch, while the no-refspec
        # rule below resolves only the CURRENT branch (reproduced: from a topic
        # branch, `git push --all origin` wrote main with zero policy lines).
        # Over-deny to the base class — the documented fail-safe direction for
        # wildcard destinations; `--no-all`/`--no-branches` are NOT a match and
        # restore the default behaviour via the existing current-branch rule.
        base=1 ;;
      --dry-run) dryrun=1 ;;   # a dry-run executes nothing: not a mutation (the caller execs)
      --repo=* | --receive-pack=*) dest_unknown=1 ;;
      -o | --push-option)
        # VALUE-CONSUMING in the space form: the next word is push-option data, not a
        # positional (round 6: `git push -o ci=no origin` used to shift the value into
        # positionals and defeat the remote/destination logic — a base push sailed past).
        [ "$((j + 1))" -lt "${#args[@]}" ] || break
        j=$((j + 1))
        ;;
      -o=* | --push-option=*) : ;;   # = form: self-contained
      --*) : ;;                      # other long flags: NEVER a short cluster (round 6:
                                     # `--no-verify` used to feed its letters to the
                                     # f/t scanner and over-deny as force)
      -?*[-a-zA-Z]*)
        # Short-flag CLUSTER: `-fu`, `-tf`, … classify char-by-char (git's grammar).
        # `-f -u origin` and `-fu origin` are the SAME call: one spelling must not bypass.
        # PURE-SHELL membership tests (round-13 should-fix, priority 1): the former
        # `tail | fold` letter split shelled out to coreutils — under a coreutils-stripped
        # PATH it emitted zero letters, `-fu` lost its force bit and the force push was
        # UNDER-denied. The tests scan exactly the characters after the leading `-`
        # (which can never match), so they are equivalent for push's short-flag
        # alphabet and take zero externals (pinned: smoke 4b-2, dead tail/fold stubs).
        [[ $a == *f* ]] && force=1
        [[ $a == *t* ]] && tags=1
        ;;
      -*) : ;;
      *) positionals+=("$a") ;;
    esac
    j=$((j + 1))
  done
  if [ "${#positionals[@]}" -ge 1 ]; then
    case "${positionals[0]}" in
      */* | .*)
        dest_unknown=1                    # direct URL/path transport: not the acting repo
        positionals=("${positionals[@]:1}")
        ;;
    esac
  fi
  # Destination facts (destination-based: a refspec whose SOURCE is the base name is not
  # a write TO the base — DECISIONS 2026-11-10). The sole slash-less positional is the
  # REMOTE: with no refspec the destination is the checked-out branch (bare-push semantics).
  if [ "${#positionals[@]}" -eq 1 ] && [[ "${positionals[0]}" != */* ]] && [[ "${positionals[0]}" != .* ]]; then
    positionals=()                                   # the lone positional is the remote, not a refspec
  fi
  if [ "${#positionals[@]}" -eq 0 ]; then
    if [ "$tags" = 0 ]; then                         # --tags/-t restrict destinations to tag refs
      if [ -z "$cur" ]; then
        dest_unknown=1                      # bare push from detached HEAD: unknown destination
      elif [ "$cur" = "$base_branch" ]; then
        base=1                                # bare push from base resolves to the base ref
      fi
    fi
  else
    # #454: with ≥ 2 positionals, git's convention makes the FIRST one the REMOTE (the
    # destination repository, not a ref) — its name never joins the ambiguity scan. The
    # class checks below still see it (the shim's over-deny direction is untouched);
    # only the new prediction fact skips it. A lone positional was already resolved as
    # the remote (or stripped as a URL) before this point.
    local idx=0 skip_ambig=-1
    [ "${#positionals[@]}" -ge 2 ] && skip_ambig=0
    for r in "${positionals[@]}"; do
      r2=${r#+}
      [ "$r" != "$r2" ] && force=1          # a +refspec is a force push (git semantics)
      if [[ "$r2" == *:* ]]; then
        dst=${r2##*:}
        src=${r2%%:*}
      else
        dst=$r2
        src=$r2
      fi
      if [ -z "$dst" ]; then dst=$src; fi            # `main:` deletes refs/heads/main — the write target is the source name
      case "$dst" in
        refs/tags/* | refs/tags) tags=1 ;;
      esac
      if [ "$dst" = "$base_branch" ] || [ "$dst" = "refs/heads/$base_branch" ]; then
        base=1
      elif [ "$dst" = "HEAD" ] && [ "$cur" = "$base_branch" ]; then
        base=1                            # HEAD resolves to the checked-out base branch
      elif [[ "$dst" == *heads/* ]] && [[ "$dst" == *"*"* || "$dst" == *"?"* ]]; then
        # A WILDCARD destination that could reach the base ref (a literal refs/heads/topic
        # does not). Known over-deny (intentional, fail-safe direction): a literal topic
        # whose name merely CONTAINS "heads/" (e.g. xheads/foo) is also treated as a
        # wildcard destination — rarer than a base-reaching glob, and the cost is an ask
        # line, not data.
        base=1
      fi
      # #454 (prediction-only fact): a bare (slash-less) destination name — not the base,
      # not HEAD — git may resolve to a local TAG of the same name (design §9.1's named
      # residual: the shim classifies the LITERAL, so it never asks on the bare spelling).
      # A slashed name is branch-shaped by the same literal rule.
      case "$dst" in
        */*) : ;;
        *)
          if [ "$idx" != "$skip_ambig" ] && [ "$dst" != "$base_branch" ] && [ "$dst" != "refs/heads/$base_branch" ] && [ "$dst" != "HEAD" ]; then
            ambig=1
          fi
          ;;
      esac
      idx=$((idx + 1))
    done
  fi
  PC_PUSH_FORCE=$force
  PC_PUSH_BASE=$base
  PC_PUSH_TAGS=$tags
  PC_PUSH_AMBIG=$ambig
  PC_PUSH_DEST_UNKNOWN=$dest_unknown
  PC_PUSH_DRYRUN=$dryrun
  return 0
}

# pc_gh_classify ARGS... — echo the gh action class of a full gh invocation:
# repo-delete | pr-merge | "" (nothing classified: the caller passes straight through).
# The shim's grammar: global flags peeled before the noun AND between noun and verb
# (round 5: `gh pr -R o/r merge 12` is the SAME call as `gh pr merge 12 -R o/r`); a
# --help/--version immediately following the VERB is documentation, not an action
# (round-7 must-fix: `gh repo delete --help` must not classify as the delete; a
# help-shaped token consumed as another flag's value is data, never a skip).
pc_gh_classify() { # pc_gh_classify ARGS...
  local -a args=("$@")
  local i=0
  while [ "$i" -lt "${#args[@]}" ]; do
    case "${args[$i]}" in
      -R | --repo | --hostname | -c | --color | --api-version)
        # -c/--color/--api-version consume a VALUE on older gh releases (round-7
        # should-fix): swallowing the value keeps it out of the noun/verb slots.
        [ "$((i + 1))" -lt "${#args[@]}" ] || break
        i=$((i + 2))
        ;;
      -q | -v | -h | --help | --version | --no-color) i=$((i + 1)) ;;
      --*=*) i=$((i + 1)) ;;
      *) break ;;
    esac
  done
  if [ "$i" -ge "${#args[@]}" ] || [ "$((i + 1))" -ge "${#args[@]}" ]; then
    echo ""
    return 0                                   # no noun+verb (bare `gh`, `gh --version`, …)
  fi
  local noun=${args[$i]}
  # Verb derivation skips global flags interleaved between noun and verb (round 5).
  local vi=$((i + 1)) va
  while [ "$vi" -lt "${#args[@]}" ]; do
    va=${args[$vi]}
    case "$va" in
      -R | --repo | --hostname | -c | --color | --api-version)
        [ "$((vi + 1))" -lt "${#args[@]}" ] || break
        vi=$((vi + 2))
        ;;
      -q | -v | -h | --help | --version | --no-color) vi=$((vi + 1)) ;;
      --*=*) vi=$((vi + 1)) ;;
      -*) break ;;  # unknown flag: stop skipping, it IS the verb position (classified or not)
      *) break ;;   # the verb
    esac
  done
  if [ "$vi" -ge "${#args[@]}" ]; then
    echo ""
    return 0                                   # noun with no verb: not a classified action
  fi
  local verb=${args[$vi]}
  if [ "$((vi + 1))" -lt "${#args[@]}" ]; then
    case "${args[$((vi + 1))]}" in -h | --help | --version) echo ""; return 0 ;; esac
  fi
  case "$noun" in
    repo)
      if [ "$verb" = "delete" ]; then echo "repo-delete"; else echo ""; fi ;;
    pr)
      if [ "$verb" = "merge" ]; then echo "pr-merge"; else echo ""; fi ;;
    *)
      echo "" ;;                               # everything else: straight through
  esac
}

# pc_predict COMMAND [BASE] — the structural PREDICTION of one command string: the
# same grammar the shims judge from, read off the string (design §4.2/§9.3: what the
# shim's own parse proves from argv, the same parse reads from a command string).
# Prints TAB-separated lines: <verdict> <rule-id> <certain|possible> <note>. Fixed
# emission order: tag-push, force-push, base-branch (the evaluator's flag order),
# then the gh classes. Nothing predictable ⇒ no lines.
#
# The honest abstentions (design §9.3 — NOT derivable from a string): trusted
# ancestry (the §5 /proc proof), resolved git targets (rev-parse ground truth),
# whether a bare push name is a tag or a branch (read "possible", never guessed),
# what quoting/wrapping/substitution hides. A compound line (`cd x && git …`) and an
# env-assignment prefix (`FOO=1 git …`) are not top-level git/gh calls: the string
# layer abstains, exactly as the anchored hook rules do.
pc_predict() { # pc_predict COMMAND [BASE]
  local cmd=$1 base=${2:-main}
  [ -n "$cmd" ] || return 0
  [ -n "$base" ] || base=main
  # Tokenize: whitespace split, simple quote characters stripped (the string-layer
  # approximation — a quoted refspec still parses; what deep quoting hides stays a
  # documented limit). Empty tokens (a bare "" argument) drop.
  local -a toks=() clean=()
  local IFS=$' \t\n'
  read -ra toks <<<"$cmd"
  local t
  for t in ${toks[@]+"${toks[@]}"}; do
    t=${t//\'/}
    t=${t//\"/}
    [ -n "$t" ] && clean+=("$t")
  done
  [ "${#clean[@]}" -ge 1 ] || return 0
  case "${clean[0]}" in
    git | gh) : ;;
    *) return 0 ;;                             # not a top-level git/gh call: abstain
  esac
  if [ "${clean[0]}" = "git" ]; then
    pc_git_peel "${clean[@]:1}"
    [ "$PC_SUBIDX" -ge 0 ] || return 0
    local sub=${clean[$((PC_SUBIDX + 1))]}
    local -a rest=()
    if [ "$((PC_SUBIDX + 2))" -lt "${#clean[@]}" ]; then
      rest=("${clean[@]:$((PC_SUBIDX + 2))}")
    fi
    case "$sub" in
      tag)
        if [ "$(pc_tag_mutation "${rest[@]}")" = 1 ]; then
          printf 'ask\tpolicy:git-tag\tcertain\ttag mutation — tags are release metadata; operator consent required\n'
        fi
        ;;
      push)
        # CUR="" — the string layer holds no live git state: the bare-push, HEAD and
        # detached-HEAD classes abstain (design §9.3).
        pc_push_facts "" "$base" "${rest[@]}"
        [ "$PC_PUSH_DRYRUN" = 1 ] && return 0   # a dry-run executes nothing: nothing is judged
        if [ "$PC_PUSH_TAGS" = 1 ]; then
          printf 'ask\tpolicy:tag-push\tcertain\tpush of tag refs — operator consent required\n'
        elif [ "$PC_PUSH_AMBIG" = 1 ]; then
          printf 'ask\tpolicy:tag-push\tpossible\ta bare push name may resolve to a tag ref\n'
        fi
        if [ "$PC_PUSH_FORCE" = 1 ]; then
          printf 'deny\tpolicy:force-push\tcertain\tforce push — the ref-history-rewrite class\n'
        fi
        if [ "$PC_PUSH_BASE" = 1 ]; then
          printf 'deny\tpolicy:base-branch\tcertain\tpush to the base branch\n'
        fi
        ;;
    esac
  else
    local action
    action=$(pc_gh_classify "${clean[@]:1}")
    case "$action" in
      repo-delete) printf 'deny\tgh:repo-delete\tcertain\tgh repo delete — dangerous class, never trust-exempt\n' ;;
      pr-merge) printf 'ask\tgh:pr-merge\tcertain\tgh pr merge — merges travel through the train\n' ;;
    esac
  fi
  return 0
}

# CLI entry: only when executed, never when sourced.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1-}" in
    predict)
      [ $# -ge 2 ] || { echo "usage: classify.sh predict <command> [base-branch]" >&2; exit 2; }
      pc_predict "$2" "${3-main}"
      ;;
    *)
      echo "usage: classify.sh predict <command> [base-branch]" >&2
      exit 2
      ;;
  esac
fi
