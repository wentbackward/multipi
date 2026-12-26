#!/usr/bin/env bash
# tests/smoke-parts/06-doctorfix-permissions.sh — doctor.sh --fix and the dark-factory docs pins, then the orphaned-child reclaim.
# Migrated verbatim from the tests/smoke.sh monolith by #308; the legs are unchanged.
# $plugin / $work / $smoke_real_git are set by smoke_part_init (smoke-lib.sh); the checker
# cannot see assignments across the source boundary — the SC2154 wiki's own remedy applies.
# shellcheck disable=SC2154
set -u
. "${BASH_SOURCE[0]%/*}/../smoke-lib.sh"
smoke_part_init "06-doctorfix-permissions"
smoke_seed_project

# --- doctor.sh --fix (ticket #282): the repairs outside git -----------------------------
# Four repairs, the dry run, the live-session refusal and the offline skip, on fake-gh.
# The loop state lives under its OWN MULTIPI_HOME ($work/home282), isolated from the
# shared fixture state. The repairs: a lifecycle label on a CLOSED ticket; a dispatch.json
# entry (interrupted/crashed) whose ticket is CLOSED — a done entry is never touched;
# a HANDOFF.md row whose ticket is CLOSED; a detached worktree outside the loop worktree
# dir whose head is reachable from origin/<base> or a closed ticket's branch. The main
# checkout, the configured gate worktree and the loop worktree dir are never touched.
H282="$work/home282"
H282_STATE="$H282/project"
mkcfg '"gate_worktree": "'"$work"'/gate282"' # the configured gate lives OUTSIDE the worktree dir
dfx() { (cd "$work/project" && env MULTIPI_HOME="$H282" bash "$plugin/scripts/doctor.sh" "$@" 2>&1); }
new282() { gh issue create "$1" "body" | sed -nE 's#.*/issues/([0-9]+)$#\1#p'; }

# Tracker fixtures: closed tickets (label / dispatch / branch-anchor / done-entry / offline)
# and one OPEN ticket whose crashed entry must survive.
a282=$(new282 "282 label ticket")
b282=$(new282 "282 dispatch ticket")
c282=$(new282 "282 branch ticket")
f282=$(new282 "282 done-entry ticket")
g282=$(new282 "282 offline ticket")
o282=$(new282 "282 open ticket")
gh issue edit "$a282" --add-label dl/in-review >/dev/null
gh issue close "$a282" >/dev/null
for n in "$b282" "$c282" "$f282"; do gh issue close "$n" >/dev/null; done
# The closed ticket's branch: an anchor commit no origin ref holds (commit-tree: no checkout).
anchor282=$(git commit-tree "HEAD^{tree}" -m "chore: anchor for #282")
git branch -q "feat/$c282-anchor" "$anchor282"

# Worktree fixtures: two reachable scratch worktrees (one dirty), one anchored on the
# closed ticket's branch, one ORPHAN (head on no ref — must survive), one inside the
# loop worktree dir, the configured gate, and the main checkout itself (detached).
git worktree add -q --detach "$work/wt282-scratch" origin/main
git worktree add -q --detach "$work/wt282-dirty" origin/main
echo scratch >"$work/wt282-dirty/scratch.txt"
git worktree add -q --detach "$work/wt282-merged" "feat/$c282-anchor"
git worktree add -q --detach "$work/wt282-orphan" origin/main
git -C "$work/wt282-orphan" commit -q --allow-empty -m "chore: orphan head, no ref holds it"
mkdir -p "$H282_STATE/worktrees/project"
git worktree add -q --detach "$H282_STATE/worktrees/project/issue-inside" origin/main
git worktree add -q --detach "$work/gate282" origin/main
git -C "$work/project" checkout -q --detach

# State fixtures: the dispatch entries (two doomed, one done, one open, one keyless) and
# the handoff rows (two closed-ticket rows, one open-ticket row).
mkdir -p "$H282_STATE/notes"
cat >"$H282_STATE/dispatch.json" <<EOF
{
  "$a282": {"pid": 999998, "role": "implementer", "branch": "feat/x", "worktree": "/wt", "startedAt": 1, "status": "interrupted"},
  "$b282": {"pid": 999998, "role": "implementer", "branch": "feat/x", "worktree": "/wt", "startedAt": 1, "status": "crashed"},
  "$f282": {"pid": 999998, "role": "implementer", "branch": "feat/x", "worktree": "/wt", "startedAt": 1, "status": "done"},
  "$o282": {"pid": 999998, "role": "implementer", "branch": "feat/x", "worktree": "/wt", "startedAt": 1, "status": "crashed"},
  "custom": {"pid": 999998, "role": "implementer", "worktree": "/wt", "startedAt": 1, "status": "crashed"}
}
EOF
cat >"$H282_STATE/notes/HANDOFF.md" <<EOF
# Devloop handoff — loop paused by operator

Paused: 2026-12-17T00:00:00.000Z

| ticket | role | branch | elapsed | note | HEAD | dirty |
|---|---|---|---|---|---|---|
| $a282 | implementer | feat/x | 1m | paused now | abc1234 | 0 |
| $o282 | reviewer | feat/y | 2m | paused now | def5678 | 0 |

## Board at pause time

| # | title | labels |
|---|---|---|
| $a282 | 282 label ticket | dl/in-review |
| $o282 | 282 open ticket | dl/in-progress |

## Resume

1. Start a fresh pi session in this repo and say "keep going".
EOF

disp_before=$(cat "$H282_STATE/dispatch.json")
hand_before=$(cat "$H282_STATE/notes/HANDOFF.md")
wts_before=$(git -C "$work/project" worktree list)

# (1) The dry run: every repair listed one line each, nothing changed.
out=$(dfx --fix); rc=$?
expect "doctor --fix (dry run) exits 0" "0" "$rc"
printf '%s\n' "$out" | grep -qF "FIX    remove label dl/in-review from closed #$a282" &&
  pass "the dry run lists the stale label repair" || fail "no dry-run line for the closed ticket's label"
printf '%s\n' "$out" | grep -qF "FIX    remove dispatch entry $a282 (interrupted) for closed #$a282" &&
  pass "the dry run lists the interrupted dispatch repair" || fail "no dry-run line for the interrupted entry"
printf '%s\n' "$out" | grep -qF "FIX    remove dispatch entry $b282 (crashed) for closed #$b282" &&
  pass "the dry run lists the crashed dispatch repair" || fail "no dry-run line for the crashed entry"
printf '%s\n' "$out" | grep -qE "FIX    remove dispatch entry ($f282|$o282|custom) " &&
  fail "the dry run lists an entry it must never touch (done, open or keyless)" ||
  pass "a done entry, an open ticket's entry and a keyless entry are never listed"
[ "$(printf '%s\n' "$out" | grep -cF "FIX    remove HANDOFF.md row for closed #$a282")" = 2 ] &&
  pass "both handoff rows of the closed ticket are listed (children and board table)" ||
  fail "the handoff rows of the closed ticket are not both listed"
printf '%s\n' "$out" | grep -qE "FIX    remove HANDOFF.md row for closed #$o282 " &&
  fail "the dry run lists a handoff row of an OPEN ticket" || pass "an open ticket's handoff row is kept"
for w in wt282-scratch wt282-dirty wt282-merged; do
  printf '%s\n' "$out" | grep -qF "FIX    remove detached worktree $work/$w" &&
    pass "the dry run lists the detached worktree $w" || fail "no dry-run line for $w"
done
printf '%s\n' "$out" | grep -qF "FIX    remove detached worktree" &&
  printf '%s\n' "$out" | grep -c "FIX    remove detached worktree $work/wt282-" | grep -q '^3$' &&
  pass "exactly the three removable worktrees are listed" ||
  fail "the detached-worktree candidate count is wrong"
for keep in wt282-orphan gate282 issue-inside "$work/project"; do
  printf '%s\n' "$out" | grep -qF "remove detached worktree" &&
    printf '%s\n' "$out" | grep "FIX " | grep -qF "$keep" &&
    fail "the dry run listed a never-touch worktree ($keep)" || pass "$keep is never a repair candidate"
done
[ "$(cat "$H282_STATE/dispatch.json")" = "$disp_before" ] &&
  pass "the dry run leaves dispatch.json byte-identical" || fail "the dry run rewrote dispatch.json"
[ "$(cat "$H282_STATE/notes/HANDOFF.md")" = "$hand_before" ] &&
  pass "the dry run leaves HANDOFF.md byte-identical" || fail "the dry run rewrote HANDOFF.md"
gh issue view "$a282" --json labels | grep -qF '"labels":[{"name":"dl/in-review"}]' &&
  pass "the dry run leaves the label on the closed ticket" || fail "the dry run removed a label"
[ "$wts_before" = "$(git -C "$work/project" worktree list)" ] &&
  pass "the dry run leaves the worktree registry untouched" || fail "the dry run removed a worktree"

# (2) The refusal: a live orchestrator session OTHER than this one holds the state.
sleep 5 & live282=$!
printf '{"schema":1,"sessions":{"s1":{"pid":%d,"startedAt":1}}}' "$live282" >"$H282_STATE/orchestrator-sessions.json"
out=$(dfx --fix --apply); rc=$?
expect "a live session refuses the fix with rc 3" "3" "$rc"
printf '%s\n' "$out" | grep -qF "pid $live282" &&
  pass "the refusal message names the live session's pid" || fail "the refusal does not name the pid: $out"
[ "$(cat "$H282_STATE/dispatch.json")" = "$disp_before" ] &&
  pass "the refusal changes nothing" || fail "the refused run still rewrote dispatch.json"
kill "$live282" 2>/dev/null; wait "$live282" 2>/dev/null

# (3) The self-session: the session running the fix is its OWN ancestor — not a refusal.
# (The devloop skill §0 runs --fix --apply at its own session start.)
out=$(cd "$work/project" && env MULTIPI_HOME="$H282" DOCTOR="$plugin/scripts/doctor.sh" bash -c '
printf "{\"schema\":1,\"sessions\":{\"self\":{\"pid\":%d,\"startedAt\":2}}}" "$$" >"$MULTIPI_HOME/project/orchestrator-sessions.json"
exec bash "$DOCTOR" --fix'); rc=$?
expect "the session repairing itself is not refused" "0" "$rc"
printf '%s\n' "$out" | grep -q "refusing" &&
  fail "the fix refused its own session: $out" || pass "the ancestor session runs its own repair"

# (4) A dead registry pid and a corrupt registry both read as "no live session".
sleep 0.1 & dead282=$!; wait "$dead282" 2>/dev/null
printf '{"schema":1,"sessions":{"dead":{"pid":%d,"startedAt":3}}}' "$dead282" >"$H282_STATE/orchestrator-sessions.json"
out=$(dfx --fix); rc=$?
expect "a dead registry pid does not refuse" "0" "$rc"
printf 'not json at all' >"$H282_STATE/orchestrator-sessions.json"
out=$(dfx --fix); rc=$?
expect "a corrupt registry reads as no live session" "0" "$rc"
rm -f "$H282_STATE/orchestrator-sessions.json"

# (5) The apply: every listed repair happens, the keep-list survives, nothing else moves.
out=$(dfx --fix --apply); rc=$?
expect "doctor --fix --apply exits 0" "0" "$rc"
printf '%s\n' "$out" | grep -qE "^FAIL " &&
  fail "the apply reported a failed repair: $out" || pass "the apply reports no failure"
[ "$(gh issue view "$a282" --json labels | grep -c 'dl/in-review')" = 0 ] &&
  pass "the apply removes the lifecycle label from the closed ticket" ||
  fail "the closed ticket still carries dl/in-review"
left_ok=$(jq -e --arg f "$f282" --arg o "$o282" 'length == 3 and has($f) and has($o) and has("custom")' "$H282_STATE/dispatch.json" >/dev/null 2>&1 && echo yes || echo no)
expect "the apply removes only the doomed dispatch entries" "yes" "$left_ok"
hand_after=$(cat "$H282_STATE/notes/HANDOFF.md")
printf '%s\n' "$hand_after" | grep -qE "^[[:space:]]*\|[[:space:]]*$a282 " &&
  fail "the apply left a closed-ticket handoff row" || pass "the apply removes both closed-ticket handoff rows"
printf '%s\n' "$hand_after" | grep -qE "^[[:space:]]*\|[[:space:]]*$o282 " &&
  pass "the apply keeps the open ticket's handoff rows" || fail "the apply removed an open row"
printf '%s\n' "$hand_after" | grep -q '^## Resume' &&
  pass "the apply keeps the rest of the handoff document" || fail "the apply damaged the handoff document"
for w in wt282-scratch wt282-dirty wt282-merged; do
  [ ! -d "$work/$w" ] && pass "the apply removes $w" || fail "$w survived the apply"
done
wts_after=$(git -C "$work/project" worktree list)
for keep in wt282-orphan gate282 issue-inside; do
  printf '%s\n' "$wts_after" | grep -qF "$keep" &&
    pass "the apply keeps $keep" || fail "$keep was removed by the apply"
done
printf '%s\n' "$wts_after" | grep -qE "^$work/project[[:space:]]" &&
  pass "the main checkout (detached) survives the apply" || fail "the apply removed the main checkout"
for w in wt282-scratch wt282-dirty wt282-merged; do
  printf '%s\n' "$wts_after" | grep -qF "$work/$w" &&
    fail "$w is still registered after the apply" || pass "$w is deregistered after the apply"
done

# (6) Idempotent: a second apply finds nothing left to repair.
out=$(dfx --fix --apply); rc=$?
expect "the second apply exits 0" "0" "$rc"
printf '%s\n' "$out" | grep -qF "nothing to repair" &&
  pass "the second apply reports nothing to repair" || fail "the second apply still found repairs"

# (7) The offline skip: the tracker is down, repairs 1-3 skip, repair 4 still runs.
gh issue edit "$g282" --add-label dl/approved >/dev/null
gh issue close "$g282" >/dev/null
jq --arg n "$g282" '. + ($n | {($n): {pid: 999998, role: "implementer", worktree: "/wt", startedAt: 1, status: "interrupted"}})' \
  "$H282_STATE/dispatch.json" >"$H282_STATE/dispatch.json.tmp" && mv "$H282_STATE/dispatch.json.tmp" "$H282_STATE/dispatch.json"
git worktree add -q --detach "$work/wt282-offline" origin/main
out=$(cd "$work/project" && env MULTIPI_HOME="$H282" FAKE_GH_FAIL_ISSUE_LIST=1 bash "$plugin/scripts/doctor.sh" --fix --apply 2>&1); rc=$?
expect "the offline apply exits 0 (skips are not failures)" "0" "$rc"
printf '%s\n' "$out" | grep -q "SKIP" && printf '%s\n' "$out" | grep -q "tracker" &&
  pass "the offline run skips the tracker repairs with a message" || fail "no offline skip message: $out"
[ "$(gh issue view "$g282" --json labels | grep -c 'dl/approved')" = 1 ] &&
  pass "the offline run leaves the label alone (repair 1 skipped)" || fail "the offline run touched the label"
jq -e --arg n "$g282" 'has($n)' "$H282_STATE/dispatch.json" >/dev/null &&
  pass "the offline run leaves the dispatch entry alone (repair 2 skipped)" || fail "the offline run touched dispatch.json"
[ ! -d "$work/wt282-offline" ] &&
  pass "the offline run still removes the reachable detached worktree (repair 4)" ||
  fail "the offline run did not run repair 4"

# (8) Usage and the untouched plain mode.
out=$(dfx --apply); rc=$?
expect "--apply without --fix is a usage error" "2" "$rc"
out=$(dfx --bogus); rc=$?
expect "an unknown argument is a usage error" "2" "$rc"
git -C "$work/project" checkout -q main # re-attach the main checkout
mkcfg ''                                # restore the base fixture config
out=$(bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "the plain doctor stays ready after all of this" "0" "$rc"
printf '%s\n' "$out" | grep -q "doctor: ready" &&
  pass "the plain doctor output is unchanged" || fail "the plain doctor output changed"

# --- AGENTS.md + SKILL.md: the dark-factory documentation (ticket #16) ----------
# The documented seams, config keys, the guard's honest limits and the runbook are
# rg-asserted here: prose that decays silently is how loops lose their contracts.
agents_md="$plugin/AGENTS.md"
for seam in MULTIPI_CHILD_ROLE MULTIPI_SCENARIO_FILE MULTIPI_SCENARIO_ID MULTIPI_SCENARIO_TARGET MULTIPI_LIST_LAG_RETRY_MS MULTIPI_GATE_SCRUB_POLICY_SHIMS; do
  grep -qF "$seam" "$agents_md" && pass "AGENTS.md names the $seam env seam" ||
    fail "AGENTS.md is missing the $seam env seam"
done
for key in '"factory"' '"scenarios"' 'cleanup.stale_days'; do
  grep -qF "$key" "$agents_md" && pass "AGENTS.md names the $key config key" ||
    fail "AGENTS.md is missing the $key config key"
done
grep -qEi "scripts? the agent writes" "$agents_md" &&
  pass "AGENTS.md names the agent-written-script guard limit" ||
  fail "AGENTS.md does not name the agent-written-script guard limit"
grep -qEi "assembled at run time" "$agents_md" &&
  pass "AGENTS.md names the runtime-assembled-path guard limit" ||
  fail "AGENTS.md does not name the runtime-assembled-path guard limit"
grep -qEi "recursive (search|walk) of an ancestor" "$agents_md" &&
  pass "AGENTS.md names the ancestor-recursion guard limit" ||
  fail "AGENTS.md does not name the ancestor-recursion guard limit"
grep -qF "OS user" "$agents_md" && grep -qF "not v1" "$agents_md" &&
  pass "AGENTS.md names the strong-isolation escalation (OS user, not v1)" ||
  fail "AGENTS.md does not document the strong-isolation escalation"
skill_md="$plugin/skills/devloop/SKILL.md"
grep -qi "going dark" "$skill_md" &&
  pass "the skill carries the going-dark runbook" || fail "the skill has no going-dark runbook"
grep -qiE "record the switch .*scripts/decision\.sh" "$skill_md" &&
  pass "the runbook records the switch through scripts/decision.sh" ||
  fail "the runbook does not record the switch through scripts/decision.sh"
grep -qiF "scenario-writer" "$skill_md" &&
  pass "the runbook dispatches the scenario-writer for the open tickets" ||
  fail "the runbook does not dispatch the scenario-writer"
# Wrap-tolerant: the phrase may straddle a soft-wrapped line boundary in the prose.
tr '\n' ' ' <"$skill_md" | grep -qiF "ordinary pipeline" &&
  pass "the runbook merges through the ordinary pipeline" ||
  fail "the runbook does not say the switch merges through the ordinary pipeline"
grep -qiE "never ask[s]? the human to read a diff" "$skill_md" &&
  pass "the dark-mode rule: the orchestrator never asks the human to read a diff" ||
  fail "the dark-mode diff rule is missing"
for surface in "scenario title" "gate outcome" "verifier report" "dl/blocked"; do
  grep -qiF "$surface" "$skill_md" && pass "the dark review surface is named: $surface" ||
    fail "the dark review surface is missing: $surface"
done
for leak in train-scenario-results.jsonl train-scenario-judge train-scenarios-run.log; do
  grep -qF "$leak" "$skill_md" && pass "the log-hygiene rule names $leak" ||
    fail "the log-hygiene rule does not name $leak"
done
grep -qi "never forwarded to an implementer" "$skill_md" &&
  pass "the log-hygiene rule forbids forwarding stage logs to coding roles" ||
  fail "the log-hygiene never-forward rule is missing"
grep -qi "only the \`missing\`" "$skill_md" &&
  pass "the log-hygiene rule: only the missing text travels" ||
  fail "the log-hygiene rule does not say only the missing text travels"

mkcfg '' # restore the base fixture config
# #308: $store_dir crossed a part boundary in the monolith (the scenario-stage section set
# it); this part resolves it itself — the same rule, no borrowed state.
store_dir="$work/home/project/scenarios"
rm -rf "$store_dir"

# --- reclaiming orphaned children (ticket #121): stale-running reconcile + late report ----
# A real live process plays the child under the loop; killing it out from under the loop
# reproduces the incident (a dispatch that resolved at the 45-min bound leaves the child
# running, and the child's fate never reaches the orchestrator). The extension's tools are
# driven through a node driver, as in the P2 section (offline: fake-gh tracker, fake-pi
# child, its own state home + tracker + branch).
RECBASE="$work/reclaim"
REC_GH="$RECBASE/gh"
REC_HOME="$RECBASE/home"
REC_WT="$REC_HOME/project/worktrees/project/issue-1"
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP reclaim section (node not found; the extension tools cannot be driven)"
elif [ -n "$(git -C "$work/project" status --porcelain)" ]; then
  fail "reclaim precondition: the fixture tree is dirty — a prior section leaked work: $(git -C "$work/project" status --porcelain | head -5 | tr '\n' '; ') :: $(git -C "$work/project" diff .devloop.json | head -12 | tr '\n' '|')"
else
  pass "reclaim precondition: the fixture tree is clean"
  mkdir -p "$REC_GH" "$REC_HOME/project"
  FAKE_GH_DIR="$REC_GH" gh issue create "Orphaned child reclaim" "the child died out from under the loop" >/dev/null
  REC_N=1
  # The orphan's branch exists locally (the child pushed before dying); the re-dispatch reuses it.
  git -C "$work/project" branch -q "feat/$REC_N-orphaned" origin/main
  # A real live process is the child; the entry plants it at its pid, aged past the spawn grace.
  sleep 120 & REC_LIVE=$!
  printf '{"1":{"pid":%s,"role":"implementer","branch":"feat/%s-orphaned","worktree":"%s","startedAt":%s,"status":"running"}}\n' \
    "$REC_LIVE" "$REC_N" "$REC_WT" "$(( $(date +%s%3N) - 10 * 60 * 1000 ))" >"$REC_HOME/project/dispatch.json"
  recdriver() { # recdriver CMD — drive the extension's tools from the fixture repo
    # Hermetic: the runner may be a loop child — its env markers must not leak in; the
    # settle gate is orchestrator-only (#472).
    (cd "$work/project" && env -u MULTIPI_CHILD -u MULTIPI_CHILD_ROLE \
      MULTIPI_HOME="$REC_HOME" FAKE_GH_DIR="$REC_GH" \
      MULTIPI_PI_BIN="$plugin/tests/fake-pi" MULTIPI_PLUGIN_DIR="$plugin" REC_CMD="$1" \
      node --input-type=module -e '
const { makeTools, evaluateSettle } = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/src/tools.ts");
const tools = makeTools();
const call = async (name, args) => {
  const t = tools.find((x) => x.name === name);
  return t.execute("smoke-" + name, args, new AbortController().signal, undefined, { cwd: process.cwd() });
};
const txt = (r) => (r.content ?? []).map((c) => c.text ?? "").join("");
switch (process.env.REC_CMD) {
  case "status": {
    const r = await call("devloop_status", {});
    process.stdout.write("ERR=" + (r.isError ? "1" : "0") + "\n" + txt(r));
    break;
  }
  case "dispatch": {
    const r = await call("devloop_dispatch", { role: "implementer", ticket: 1 });
    const t = txt(r);
    process.stdout.write("ERR=" + (r.isError ? "1" : "0") + "\n" + t.split("\n")[0]);
    if (!r.isError) {
      // Fire-and-poll (#133): the receipt comes back with the child left running; the
      // completion handler writes the terminal entry IN THIS PROCESS. Wait for it (bounded
      // poll) so the process exits only after the child fate has landed.
      const fs = await import("node:fs");
      const p = process.env.MULTIPI_HOME + "/project/dispatch.json";
      for (let i = 0; i < 150; i++) {
        try {
          const e = JSON.parse(fs.readFileSync(p, "utf8"))["1"];
          if (e && e.status !== "running") { process.stdout.write("\nTERMINAL=" + e.status); break; }
        } catch {}
        await new Promise((res) => setTimeout(res, 100));
      }
    }
    break;
  }
  case "settle": {
    const d = await evaluateSettle(process.cwd());
    if (!d) { process.stdout.write("SETTLE=pass"); break; }
    const c = d.entries[0].content.split("\n");
    const rev = c.find((l) => l.includes("await the reviewer"));
    const sta = c.find((l) => l.includes("startable"));
    process.stdout.write("SETTLE=block\n" + (rev ?? "") + "\n" + (sta ?? ""));
    break;
  }
}
' 2>"$RECBASE/driver.err")
  }
  # 1) While the child is alive: in flight.
  recdriver status >"$RECBASE/s1.out"
  grep -q "Implementers in flight: 1/2" "$RECBASE/s1.out" && \
    pass "reclaim: a live child renders in flight (1/2)" || \
    fail "reclaim live: $(head -3 "$RECBASE/s1.out" | tr '\n' ' ')"
  # 2) KILL the child out from under the loop; the NEXT STATUS reconciles it and persists it.
  kill -9 "$REC_LIVE" 2>/dev/null || true
  wait "$REC_LIVE" 2>/dev/null || true
  recdriver status >"$RECBASE/s2.out"
  grep -q "crashed" "$RECBASE/s2.out" && \
    pass "reclaim: the next status reconciles the dead child to crashed" || \
    fail "reclaim crashed: $(head -8 "$RECBASE/s2.out" | tr '\n' ' ') | $(head -3 "$RECBASE/driver.err" | tr '\n' ' ')"
  grep -q '"status": "crashed"' "$REC_HOME/project/dispatch.json" && \
    pass "reclaim: the reclassification is persisted (crashed on disk)" || \
    fail "reclaim persist: $(head -c 300 "$REC_HOME/project/dispatch.json")"
  grep -q '"endedAt":' "$REC_HOME/project/dispatch.json" && \
    pass "reclaim: endedAt is stamped in the state file" || \
    fail "reclaim endedAt: $(head -c 300 "$REC_HOME/project/dispatch.json")"
  # 3) The #104 dead end is gone: the re-dispatch PROCEEDS (was: refused, "already running").
  # Fire-and-poll (#133): the receipt resolves with the child running; the driver waits for
  # the terminal (done) inside the process that owns the completion handler.
  recdriver dispatch >"$RECBASE/d1.out"
  grep -q "^ERR=0" "$RECBASE/d1.out" && grep -q -- "-> running" "$RECBASE/d1.out" && grep -q "^TERMINAL=done" "$RECBASE/d1.out" && \
    pass "reclaim: the re-dispatch is no longer refused — the receipt lands and the child runs to done" || \
    fail "reclaim redispatch: $(cat "$RECBASE/d1.out") | $(head -3 "$RECBASE/driver.err" | tr '\n' ' ')"
  # 4) The late-report surface: the finished child (terminal since the last status) is listed with its tail.
  recdriver status >"$RECBASE/s3.out"
  grep -q "## Late reports" "$RECBASE/s3.out" && grep -q "STATUS: DONE" "$RECBASE/s3.out" && \
    pass "reclaim: the late report surfaces with its report tail (STATUS: DONE)" || \
    fail "reclaim late: $(sed -n '/Late reports/,/Open tickets/p' "$RECBASE/s3.out" | tr '\n' ' ')"
  # 5) The stop gate drives on the delivered, unreviewed branch (the loop re-engages).
  recdriver settle >"$RECBASE/set1.out"
  grep -q "SETTLE=block" "$RECBASE/set1.out" && grep -q "await the reviewer" "$RECBASE/set1.out" && \
    pass "reclaim: the stop gate refuses to settle while the delivered branch awaits the reviewer" || \
    fail "reclaim settle: $(cat "$RECBASE/set1.out") | $(head -3 "$RECBASE/driver.err" | tr '\n' ' ')"
  # Incident shape (ticket #147): with the reviewer entry present, the lone delivered
  # in-progress ticket drives NOTHING — no startable/await line, settle passes. The old
  # pin here ("the open ticket still drives the startable clause") was the blessed
  # miscount; it is inverted by design.
  printf '{"1":{"pid":1,"role":"implementer","branch":"feat/1-orphaned","worktree":"%s","startedAt":1,"status":"done","report":"STATUS: DONE","endedAt":2},"review-1":{"pid":%s,"role":"code-reviewer","branch":"feat/1-orphaned","worktree":"%s","startedAt":%s,"status":"running"}}\n' \
    "$REC_WT" "$$" "$REC_WT" "$(date +%s%3N)" >"$REC_HOME/project/dispatch.json"
  recdriver settle >"$RECBASE/set2.out"
  if grep -q "SETTLE=block" "$RECBASE/set2.out"; then
    fail "reclaim: a lone delivered in-progress ticket with a running review must drive nothing (no startable/await line): $(cat "$RECBASE/set2.out")"
  else
    pass "reclaim: the delivered ticket with a running review drives nothing — settle passes (ticket #147)"
  fi
  # Teardown: my branch, worktree, tracker and state home (all created by this section).
  FAKE_GH_DIR="$REC_GH" gh issue close 1 >/dev/null 2>&1 || true
  git -C "$work/project" worktree remove --force "$REC_WT" 2>/dev/null || true
  git -C "$work/project" push -q origin :"feat/$REC_N-orphaned" 2>/dev/null || true
  git -C "$work/project" branch -q -D "feat/$REC_N-orphaned" 2>/dev/null || true
  rm -rf "$RECBASE"
fi

smoke_part_done
