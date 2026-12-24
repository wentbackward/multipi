#!/usr/bin/env bash
# policy.sh — the operator-facing surface of the permission policy (spec
# 2026-11-09-multipi-permission-policy.md §8). ONE EVALUATOR: every
# evaluator-using subcommand (show, explain — audit tails the log, it never
# invokes the evaluator) imports loadPolicy/evaluate from the extension's
# policy.ts (the doctor's same candidates), so what you see here is what the
# hook decides. The policy is read from the MAIN worktree root — a checkout
# may be a linked worktree, and the config plus permissions.json live in the
# main tree.
#
#   policy.sh show             render the EFFECTIVE policy: load state, knobs,
#                              the computed additionalDirectories, rules grouped
#                              by verdict. A BROKEN (UNUSABLE) policy renders
#                              the error and its fail-closed state — exit 0,
#                              because reporting a broken policy is the job.
#   policy.sh explain CMD...   dry-run a command through the evaluator (the
#                              tripwire made interactive): verdict + rule id +
#                              reason, exit 0 for ANY verdict (a report, not an
#                              action). Honest limit: the string layer only —
#                              no trusted-program ancestry, no resolved git
#                              targets (say so in the render; a real call also
#                              reaches the Layer-2 shims). A structural-
#                              prediction section follows (ticket #454): the
#                              shims' own grammar (scripts/policy-shims/lib/
#                              classify.sh — the ONE classifier source) read off
#                              the command string, labelled PREDICTIONS with the
#                              trusted-lifting note. It degrades to a named note;
#                              the exit code never changes (a report, not an
#                              action).
#   policy.sh audit [--since S]  tail the audit log (<state>/logs/policy-audit.jsonl):
#                              the LAST $AUDIT_TAIL lines, in file order, printed
#                              verbatim (the writer bounds and sanitizes each line,
#                              the reader never alters it). --since S keeps only
#                              lines whose ts is within S seconds of now (S is a
#                              positive integer, a trailing "s" is accepted:
#                              --since 60 and --since 60s). ts may be ISO-8601 or
#                              epoch (seconds or milliseconds); an UNPARSEABLE or
#                              MISSING ts is KEPT — the reader never drops evidence.
#                              Absent log: a named note, exit 0.
#   policy.sh seed [--force]   OPT-IN arming (permissions-experience design §4.3):
#                              write the seed template to the repo root's
#                              permissions.json. The template resolves the installed
#                              copy first (.pi/templates/permissions.json — where
#                              install.sh lands it), then the plugin tree for a source
#                              checkout (templates/permissions.json) — the
#                              evaluator-source order above. Refuses to overwrite an
#                              existing file without --force. Prints every rule class
#                              present in the seed, each with a one-line reason. Then
#                              runs the doctor's policy-validation leg — the SAME
#                              loadPolicy the doctor imports (ONE EVALUATOR) — and
#                              reports the loaded verdict, posture and rule counts, so
#                              the operator sees it green.
#
# Exit codes (PINNED — parsers key off these):
#   0  the command ran and rendered (any verdict, any policy state); seed: the seed
#      landed, the classes printed, the policy loaded green
#   1  the evaluator is unreachable (no node, no evaluator source, node crashed)
#   2  usage/config (bad invocation, or no usable dev-loop project — not a git
#      repository or no config; the shared dl_die code, as in the sibling scripts);
#      seed: overwrite refused without --force, destination is a DIRECTORY, seed
#      template missing, write failed, or the landed policy is UNUSABLE
#      (the environment-error family)
set -u
scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$scripts_dir/lib/common.sh"

# Bounded output: no more than the newest N lines are ever printed.
AUDIT_TAIL=50

usage() {
  echo "usage: policy.sh show | explain <command...> | audit [--since <seconds>] | seed [--force]" >&2
  exit 2
}

dl_load_config required

# Evaluator source — the same candidates as doctor's reports (installed extension
# first, then the plugin tree for a source checkout).
policy_src=""
for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
  if [ -f "$cand/policy.ts" ] && [ -f "$cand/config.ts" ]; then policy_src=$cand; break; fi
done
command -v node >/dev/null 2>&1 || { echo "policy.sh: node not found (the evaluator needs Node.js; install it)" >&2; exit 1; }
[ -n "$policy_src" ] || { echo "policy.sh: evaluator source not found (expected $DL_ROOT/.pi/extensions/multipi-devloop/src/policy.ts — run scripts/install.sh)" >&2; exit 1; }

# run_eval MODE [COMMAND] → sets EVAL_JSON, returns 1 with a named reason on failure.
# The command travels via env (POLICY_CMD), never string-interpolated into the JS
# source — the same discipline as the doctor's SCEN_SRC pattern.
run_eval() {
  local mode=$1 err rc first
  err=$(mktemp)
  # The EXIT trap owns the scratch file until the normal path resets it (the doctor's
  # policy-report pattern): a hard TERM/INT mid-import must not leak it.
  trap 'rm -f "$err"' EXIT
  EVAL_JSON=$(
    POLICY_SRC=$policy_src POLICY_ROOT=$DL_ROOT POLICY_MODE=$mode POLICY_CMD=${2-} node --input-type=module -e '
const { loadPolicy, evaluate } = await import(process.env.POLICY_SRC + "/policy.ts");
const policy = loadPolicy(process.env.POLICY_ROOT);
const out = { ok: policy.ok, error: policy.error ?? null, config: policy.config, hasPermissionsFile: policy.hasPermissionsFile };
if (process.env.POLICY_MODE === "explain") {
  out.decision = evaluate(policy, { actor: "policy.sh", tool: "bash", command: process.env.POLICY_CMD });
} else {
  out.counts = { deny: 0, ask: 0, allow: 0 };
  out.rulesByClass = { deny: [], ask: [], allow: [] };
  for (const r of policy.rules) { out.counts[r.cls]++; out.rulesByClass[r.cls].push(r.id); }
}
process.stdout.write(JSON.stringify(out));
' 2>"$err"
  )
  rc=$?
  if [ "$rc" -ne 0 ] || [ -z "$EVAL_JSON" ]; then
    first=$(head -n 1 "$err")
    echo "policy.sh: evaluator failed${first:+: $first}" >&2
    rm -f "$err"
    trap - EXIT
    return 1
  fi
  rm -f "$err"
  trap - EXIT
  return 0
}

# audit_ts_epoch LINE → epoch seconds on stdout, EMPTY when unparseable (the caller
# treats empty as "keep the line" — evidence is never dropped by the reader).
audit_ts_epoch() {
  local ts iso_shape
  ts=$(json_get ts <<<"$1")
  [ -n "$ts" ] || return 0
  case $ts in
    ''|*[!0-9]*) ;; # not all digits: try ISO below
    *)
      # 13+ digits = epoch milliseconds, fewer = epoch seconds.
      if [ "${#ts}" -ge 13 ]; then echo $(( 10#${ts:0:13} / 1000 )); else echo $(( 10#$ts )); fi
      return 0
      ;;
  esac
  # ISO-8601: only a FULL date+time shape reaches date. A bare time ("12:00") or a
  # bare date parses on GNU `date -d` (as today) and is rejected by BSD — a
  # platform coin-flip on malformed ts — and a free-form date -d would happily
  # parse relative phrases like "30 seconds" as a timestamp. The writer emits
  # full-second Z stamps; an offset (±HH:MM) is accepted as ISO. Anything else
  # stays "unparseable" — the line is kept (evidence is never dropped).
  iso_shape='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(Z|[-+][0-9]{2}:?[0-9]{2})?$'
  [[ $ts =~ $iso_shape ]] || return 0
  # GNU date first, then the BSD/macOS spelling.
  date -u -d "$ts" +%s 2>/dev/null && return 0
  date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$ts" +%s 2>/dev/null && return 0
  return 0
}

cmd_show() {
  [ $# -eq 0 ] || usage
  run_eval show || exit 1
  if [ "$(json_get ok <<<"$EVAL_JSON")" != "true" ]; then
    echo "policy: UNUSABLE — $(json_get error <<<"$EVAL_JSON")"
    echo "the hook is FAILING CLOSED: every non-trusted call is denied until the policy files are repaired"
    return 0
  fi
  local posture
  posture=$(json_get config.posture <<<"$EVAL_JSON")
  echo "policy: loaded (root $DL_ROOT)"
  if [ "$posture" = "allow" ]; then
    echo "posture:         allow — unmatched calls pass"
  else
    echo "posture:         ask — unmatched calls escalate"
  fi
  echo "repos:           $(json_get config.repos <<<"$EVAL_JSON")"
  echo "secondaries:     $(json_get config.secondaries <<<"$EVAL_JSON")"
  echo "token ttl:       $(json_get config.tokenTtlMinutes <<<"$EVAL_JSON") minutes"
  # Computed, not hand-maintained (spec §2): the SAME dl_* helpers the loop itself
  # uses resolve these, so the render cannot drift from reality.
  echo "additionalDirectories (computed from .devloop.json):"
  echo "    $DL_ROOT                  self: the repo tree"
  echo "    $(dl_worktree_dir)         worktrees"
  echo "    $(dl_notes_dir || true)            notes"
  echo "    $(dl_gate_dir)             gate worktree"
  local total cls n i
  total=$(( $(json_len rulesByClass.deny <<<"$EVAL_JSON") + $(json_len rulesByClass.ask <<<"$EVAL_JSON") + $(json_len rulesByClass.allow <<<"$EVAL_JSON") ))
  echo "rules ($total total; $(json_len rulesByClass.deny <<<"$EVAL_JSON") deny, $(json_len rulesByClass.ask <<<"$EVAL_JSON") ask, $(json_len rulesByClass.allow <<<"$EVAL_JSON") allow):"
  for cls in deny ask allow; do
    n=$(json_len "rulesByClass.$cls" <<<"$EVAL_JSON")
    echo "  [$cls] ($n)"
    i=0
    while [ "$i" -lt "$n" ]; do
      echo "        - $(json_get "rulesByClass.$cls.$i" <<<"$EVAL_JSON")"
      i=$((i + 1))
    done
  done
}

cmd_explain() {
  [ $# -ge 1 ] || usage
  local command=$*
  run_eval explain "$command" || exit 1
  local verdict rid reason
  verdict=$(json_get decision.verdict <<<"$EVAL_JSON")
  rid=$(json_get decision.ruleId <<<"$EVAL_JSON")
  reason=$(json_get decision.reason <<<"$EVAL_JSON")
  echo "explain: $command"
  echo "verdict: $verdict"
  if [ -n "$rid" ]; then echo "rule:    $rid"; else echo "rule:    (none — posture default)"; fi
  echo "reason:  $reason"
  echo "(string layer only — no trusted-program ancestry or resolved git targets; a real call also reaches the shims)"
  # Structural prediction (ticket #454; design §4.2): the SAME grammar the shims judge
  # from — lib/classify.sh, the ONE classifier source — read off the command string.
  # Labelled PREDICTIONS, never verdicts. A missing classifier degrades to a named
  # note; the rc contract never moves (a report, not an action).
  local classify="$scripts_dir/policy-shims/lib/classify.sh"
  echo "structural prediction (derived from the command string — PREDICTIONS, not a verdict):"
  if [ ! -f "$classify" ]; then
    echo "  (unavailable — scripts/policy-shims/lib/classify.sh not found)"
  else
    # shellcheck source=policy-shims/lib/classify.sh
    . "$classify"
    local base pred_v pred_r pred_c pred_n found=0
    base=$(json_get base_branch <"$DL_CONFIG" 2>/dev/null)
    [ -n "$base" ] || base=main
    while IFS=$'\t' read -r pred_v pred_r pred_c pred_n; do
      [ -n "$pred_v" ] || continue
      found=1
      [ "$pred_c" = "possible" ] && pred_c="may ask"
      printf '  %s %s %s %s\n' "$pred_v" "$pred_r" "$pred_c" "$pred_n"
    done < <(pc_predict "$command" "$base")
    if [ "$found" = 0 ]; then
      echo "  (nothing statically predictable in this command string)"
    fi
    echo "  trusted-program ancestry lifts the policy:base-branch and policy:force-push denials and the gh:pr-merge ask — never the tag asks. This context proves no ancestry: the predictions stand as untrusted."
    echo "  not derivable from a string: trusted ancestry · resolved git targets · whether a bare push name is a tag or a branch · what quoting or wrapping hides"
  fi
}

cmd_audit() {
  local since="" log cutoff="" line ts_epoch
  while [ $# -gt 0 ]; do
    case $1 in
      --since)
        [ $# -ge 2 ] || usage
        since=$2
        shift 2
        ;;
      *) usage ;;
    esac
  done
  if [ -n "$since" ]; then
    # Positive integer seconds; a trailing s/S is accepted (the "60s" spelling).
    case $since in
      '' | *[!0-9sS]*) usage ;;
    esac
    since=${since//[Ss]/s} # lowercase any stray capital, then strip one trailing s
    since=${since%s}
    case $since in
      '' | *[!0-9]*) usage ;;
    esac
    since=$(( 10#$since )) # decimal: a leading-zero value must not hit octal math
    [ "$since" -gt 0 ] || usage # "positive integer" — a 0-second window is meaningless
  fi
  log="$(dl_logs_dir)/policy-audit.jsonl"
  if [ ! -f "$log" ]; then
    echo "audit: no events recorded yet ($log absent)"
    return 0
  fi
  # No --since ⇒ no time filter at all (cutoff stays empty, every parseable ts passes).
  if [ -n "$since" ]; then
    cutoff=$(( $(date +%s) - since ))
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    ts_epoch=$(audit_ts_epoch "$line")
    if [ -z "$ts_epoch" ]; then
      printf '%s\n' "$line" # unparseable/missing ts: KEPT (the reader never drops evidence)
    elif [ -n "$cutoff" ] && [ "$ts_epoch" -lt "$cutoff" ]; then
      : # older than --since: dropped
    else
      printf '%s\n' "$line"
    fi
  done <"$log" | tail -n "$AUDIT_TAIL"
}

# cmd_seed — opt-in arming (design §4.3). The class reasons live HERE and in the
# permissions skill — never inside the JSON (the ticket's split: the seed carries the
# rules, the explainer carries the why).
cmd_seed() {
  local force="" cand tmpl dest tmp n total=0 cls
  while [ $# -gt 0 ]; do
    case $1 in
      --force) force=1; shift ;;
      *) usage ;;
    esac
  done
  tmpl=""
  for cand in "$DL_ROOT/.pi/templates/permissions.json" "$scripts_dir/../templates/permissions.json"; do
    if [ -f "$cand" ]; then tmpl=$cand; break; fi
  done
  [ -n "$tmpl" ] || { echo "policy.sh seed: seed template not found (looked in $DL_ROOT/.pi/templates/ and $scripts_dir/../templates/ — rerun scripts/install.sh)" >&2; exit 2; }
  dest="$DL_ROOT/permissions.json"
  if [ -e "$dest" ] && [ -z "$force" ]; then
    echo "policy.sh seed: $dest already exists — refusing to overwrite; rerun with --force to replace it" >&2
    exit 2
  fi
  # A DIRECTORY at the destination must be refused, not moved into: `mv -f tmp dir`
  # lands the temp file INSIDE the directory (stray .seedtmp residue, then EISDIR
  # when the evaluator reads the directory as the policy). review-456 fold-in.
  if [ -d "$dest" ]; then
    echo "policy.sh seed: $dest is a directory — refusing to seed over it (remove or move it aside, then rerun)" >&2
    exit 2
  fi
  # Land atomically: a half-written permissions.json is a broken policy, and a broken
  # policy FAILS CLOSED at the hook — the seed must never leave that at the root.
  tmp="$dest.seedtmp.$$"
  if ! cp -f "$tmpl" "$tmp" || ! mv -f "$tmp" "$dest"; then
    rm -f "$tmp"
    echo "policy.sh seed: cannot write $dest" >&2
    exit 2
  fi
  echo "seed: wrote $dest (template: $tmpl)"
  # The explainer counts AND the validation leg ride ONE evaluator (the header's
  # discipline): loadPolicy is the doctor's own loader, so the counts and the verdict
  # below are what the hook decides. The doctor's report is not re-run — its rc carries
  # whole-repo health this subcommand does not own; the policy leg IS this import.
  run_eval show || { echo "seed: the policy landed but the evaluator leg could not run — validate it with scripts/doctor.sh" >&2; exit 1; }
  if [ "$(json_get ok <<<"$EVAL_JSON")" != "true" ]; then
    echo "seed: policy UNUSABLE — $(json_get error <<<"$EVAL_JSON")" >&2
    echo "seed: the hook FAILS CLOSED until the policy files are repaired; fix or remove $dest" >&2
    exit 2
  fi
  for cls in deny ask allow; do
    n=$(json_len "rulesByClass.$cls" <<<"$EVAL_JSON")
    total=$((total + n))
  done
  echo "seed: rule classes ($total rules total):"
  for cls in deny ask allow; do
    n=$(json_len "rulesByClass.$cls" <<<"$EVAL_JSON")
    [ "$n" -gt 0 ] || continue # only the classes PRESENT in the seed are listed
    case $cls in
      deny) echo "  deny ($n rules) — absolute refusals; no approval token lifts a deny (sudo, force-push, repo delete, secret stores, .env files, self-mint)" ;;
      ask) echo "  ask ($n rules) — mutations that wait for an operator mint (tag changes, tag pushes, PR merges, releases, base-branch pushes)" ;;
      allow) echo "  allow ($n rules) — routine loop and git commands pass silently; no operator interruption" ;;
    esac
  done
  # The doctor-leg report: the same verdict, posture and counts the doctor's policy
  # section prints — the operator sees it green.
  echo "seed: policy loaded (posture $(json_get config.posture <<<"$EVAL_JSON"); rules: $(json_len rulesByClass.deny <<<"$EVAL_JSON") deny, $(json_len rulesByClass.ask <<<"$EVAL_JSON") ask, $(json_len rulesByClass.allow <<<"$EVAL_JSON") allow)"
}

sub=${1-}
[ $# -ge 1 ] || usage
shift
case $sub in
  show) cmd_show "$@" ;;
  explain) cmd_explain "$@" ;;
  audit) cmd_audit "$@" ;;
  seed) cmd_seed "$@" ;;
  *) usage ;;
esac
