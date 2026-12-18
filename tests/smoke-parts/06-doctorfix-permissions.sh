#!/usr/bin/env bash
# tests/smoke-parts/06-doctorfix-permissions.sh — doctor.sh --fix, the dark-factory docs pins, the P2 tripwire, the ask machinery and the wired hook path.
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

# --- permission policy P2: the orchestrator's tool_call tripwire (node probes, offline) ----
# Seeded sibling policy in the operator's dialect: one deny, one ask, one allow, and the
# literal-`~` token-dir deny convention the hook layer must honour WITHOUT pre-expanding:
# the hook passes paths LITERALLY, so an expanded path skips the deny (ticket #40 addendum,
# spec §9 — the documented tripwire-only limit, pinned HERE in both directions).
cat >permissions.json <<'EOF'
{
  "permissions": {
    "deny": ["Bash(sudo:*)", "Read(~/.multipi/*/dev-loop-tokens/**)"],
    "ask":  ["Bash(gh pr merge:*)"],
    "allow": ["Bash(git status:*)"]
  }
}
EOF
export AUDIT_LOG="$work/home/project/logs/policy-audit.jsonl"
multipi_policy_probe() { # args: none; prints key=value lines (the asserts below pin them)
  # -u POLICY_SIGNING_SECRET: the tripwire pins are HERMETIC against the approval machinery
  # (ticket #225) — an ambient dev-machine secret would make the ask verdict consult the token
  # store and land approval lines, shifting the auditline/fields pins below. The wired hook
  # path gets its own legs in the ask-machinery section (with a deliberate secret).
  MULTIPI_PLUGIN_DIR="$plugin" env -u MULTIPI_CHILD -u POLICY_SIGNING_SECRET node --input-type=module -e '
const fs = await import("node:fs");
const pi = { tools: [], handlers: {}, commands: [], registerTool(t) { this.tools.push(t.name); }, registerCommand(n) { this.commands.push(n); }, on(ev, h) { (this.handlers[ev] ??= []).push(h); } };
const mod = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/index.ts");
mod.default(pi);
const ctx = { cwd: process.cwd(), hasUI: false, mode: "rpc", sessionManager: { getSessionId: () => "smoke-sess" } };
for (const h of pi.handlers.session_start ?? []) await h({}, ctx);
const call = async (toolName, input) => { const out = []; for (const h of pi.handlers.tool_call ?? []) out.push(await h({ toolName, input }, ctx)); return out; };
const denied = (await call("bash", { command: "sudo reboot" })).find((r) => r?.block);
console.log("deny=" + (denied?.block ? "yes" : "no"));
console.log("denyreason=" + (denied?.reason ?? ""));
const asked = (await call("bash", { command: "gh pr merge 12" })).find((r) => r?.block);
console.log("askreason=" + (asked?.reason ?? ""));
const tok = (await call("read", { path: "~/.multipi/project/dev-loop-tokens/a.tok" })).find((r) => r?.block);
console.log("tokdeny=" + (tok ? "yes" : "no"));
const tokexp = (await call("read", { path: process.env.TOK_EXP_PATH })).find((r) => r?.block);
console.log("tokexpanded=" + (tokexp ? "blocked" : "passed"));
const blockedAllow = (await call("bash", { command: "git status" })).some((r) => r?.block);
console.log("allowpass=" + (blockedAllow ? "no" : "yes"));
const lines = fs.existsSync(process.env.AUDIT_LOG) ? fs.readFileSync(process.env.AUDIT_LOG, "utf8").trim().split("\n").map(JSON.parse) : [];
console.log("auditlines=" + lines.length);
console.log("sessionhash=" + (lines[0]?.event === "policy_session_start" && typeof lines[0]?.policyHash === "string" ? "yes" : "no"));
console.log("fields=" + (lines.slice(1).every((l) => ["ts","session","actor","ruleId","verdict","actionSummary","layer"].every((k) => k in l) && l.layer === "hook") ? "yes" : "no"));
const hasTokenDir = lines.some((l) => String(l.actionSummary).includes("<token-dir>"));
const leaksTokenDir = lines.some((l) => String(l.actionSummary).includes("dev-loop-tokens/"));
console.log("redacted=" + (hasTokenDir && !leaksTokenDir ? "yes" : "no"));
console.log("tokrule=" + (lines.find((l) => l.ruleId === "Read(~/.multipi/*/dev-loop-tokens/**)")?.verdict === "deny" ? "yes" : "no"));
' 2>/dev/null
}
TOK_EXP_PATH="$HOME/.multipi/project/dev-loop-tokens/a.tok" multipi_policy_probe > "$work/.policy-probe" 2>/dev/null
gk() { sed -n "s/^$1=//p" "$work/.policy-probe" | head -1; } # gk KEY → the probe's value for KEY
expect "P2 smoke: a seeded deny rule blocks the orchestrator's bash call" "yes" "$(gk deny)"
expect "P2 smoke: exact 'DENIED <rule-id>: <reason>' tripwire text" \
  "DENIED Bash(sudo:*): denied by rule: Bash(sudo:*)" "$(gk denyreason)"
expect "P2 smoke: exact §6 ask escalation directive shape" \
  "ASK Bash(gh pr merge:*): bash: gh pr merge 12. Operator approval required: run 'multipi-approve Bash(gh pr merge:*)' in your own shell, then retry." "$(gk askreason)"
expect "P2 smoke: LITERAL-~ token-dir read is denied by the seeded rule (as the model wrote it)" "yes" "$(gk tokdeny)"
expect "P2 smoke: the token-dir deny lands in the audit under its seeded rule id" "yes" "$(gk tokrule)"
expect "P2 smoke: the audit actionSummary redacts the token-dir path (log hygiene)" "yes" "$(gk redacted)"
expect "P2 smoke: the EXPANDED token-dir path passes — the pinned tripwire-only limit (spec §9)" "passed" "$(gk tokexpanded)"
expect "P2 smoke: a curated allow passes" "yes" "$(gk allowpass)"
expect "P2 smoke: audit = session line + one per non-default verdict + the rule-backed allow (posture passes log nothing)" "5" "$(gk auditlines)"
expect "P2 smoke: the session-start line records the effective policy hash" "yes" "$(gk sessionhash)"
expect "P2 smoke: every verdict line carries the seven audit fields, layer=hook" "yes" "$(gk fields)"
# Drift: the on-disk policy is re-hashed at every non-default verdict — a mid-session edit is noise, not silence.
rm -f "$AUDIT_LOG"
TOK_EXP_PATH=x MULTIPI_PLUGIN_DIR="$plugin" env -u MULTIPI_CHILD node --input-type=module -e '
const fs = await import("node:fs");
const pi = { tools: [], handlers: {}, commands: [], registerTool() {}, registerCommand() {}, on(ev, h) { (this.handlers[ev] ??= []).push(h); } };
const mod = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/index.ts");
mod.default(pi);
const ctx = { cwd: process.cwd(), hasUI: false, mode: "rpc", sessionManager: { getSessionId: () => "smoke-drift" } };
const first = (await (pi.handlers.tool_call ?? [])[0]({ toolName: "bash", input: { command: "sudo a" } }, ctx))?.reason ?? "";
console.log("firstdrift=" + (first.startsWith("POLICY DRIFT") ? "unexpected" : "clean"));
fs.writeFileSync("permissions.json", "{\"permissions\":{\"deny\":[\"Bash(sudo:*)\",\"Bash(rm -rf /:*)\"],\"ask\":[],\"allow\":[]}}");
const second = (await (pi.handlers.tool_call ?? [])[0]({ toolName: "bash", input: { command: "sudo b" } }, ctx))?.reason ?? "";
console.log("drift=" + (second.startsWith("POLICY DRIFT:") && second.includes("enforcing the session-loaded policy") ? "yes" : "no"));
' 2>/dev/null > "$work/.drift-out"
grep -q '^firstdrift=clean$' "$work/.drift-out" && pass "P2 smoke: no drift warning before the on-disk policy changes" || fail "P2 smoke: first verdict unexpectedly drifts"
grep -q '^drift=yes$' "$work/.drift-out" && pass "P2 smoke: a mid-session permissions.json edit is announced as POLICY DRIFT on the next non-default verdict" || fail "P2 smoke: mid-session policy edit was silent (no POLICY DRIFT warning)"
rm -f permissions.json "$work/.policy-probe" "$work/.drift-out" "$AUDIT_LOG"
unset AUDIT_LOG
# --- ask machinery (permission-policy spec §6): operator mint + singleshot consume ----
# The fixture "operator" (this script's shell, with a fixture POLICY_SIGNING_SECRET) mints
# through the REAL scripts/multipi-approve CLI; consumption goes through the SAME module
# the P2 hook / P3 shims will call (attemptConsume). The clock is driven by
# MULTIPI_APPROVE_NOW_MS (mint) and the driver's `now` (consume) — TTL is tested without
# sleeping. Tokens land under MULTIPI_HOME (already $work/home), never in the repo.
APPR_CLI="$plugin/scripts/multipi-approve"
APPR_MOD="$plugin/extension/src/approvals.ts"
APPR_POLICY_MOD="$plugin/extension/src/policy.ts"
TOKDIR="$work/home/project/dev-loop-tokens"
AUDIT_LOG="$work/home/project/logs/policy-audit.jsonl"
ASK_SECRET="smoke-operator-secret-not-a-real-credential"
export POLICY_SIGNING_SECRET="$ASK_SECRET"
ask_consume() { # ask_consume RULE [SCOPE] [NOW_MS] [SECRETFILE] -> "verdict" or "verdict:reason"
  APPR_MOD="$APPR_MOD" TOKENV="$TOKDIR" ASK_RULE="$1" ASK_SCOPE="${2:-}" ASK_NOW="${3:-}" \
    ASK_AUDIT="$AUDIT_LOG" POLICY_SIGNING_SECRET="$ASK_SECRET" ASK_SECRETFILE="${4:-}" \
    node --input-type=module -e '
import { readFileSync } from "node:fs";
const mod = await import(process.env.APPR_MOD);
const secret = process.env.ASK_SECRETFILE ? readFileSync(process.env.ASK_SECRETFILE, "utf8").trim() : process.env.POLICY_SIGNING_SECRET;
const o = { tokenDir: process.env.TOKENV, ruleId: process.env.ASK_RULE, secret, layer: "smoke" };
if (process.env.ASK_SCOPE) o.actionScope = process.env.ASK_SCOPE;
if (process.env.ASK_NOW) o.now = Number(process.env.ASK_NOW);
const out = mod.attemptConsume(o);
mod.appendAudit(process.env.ASK_AUDIT, out.audit);
console.log(out.verdict + (out.reason ? ":" + out.reason : ""));
'
}
# The fixture project's policy: the confirmed token protections (spec §6).
BASE_PORC=$(git status --porcelain) # the repo-clean pin's baseline, BEFORE this section touches the fixture
mkcfg '"policy": {"posture": "allow", "repos": ["self"], "token_ttl_minutes": 10}'
cat >permissions.json <<'EOF'
{ "permissions": { "deny": [ "Read(~/.multipi/*/dev-loop-tokens/**)", "Bash(*multipi-approve*)", "Read(~/.multipi/*/policy-secret)" ], "allow": [], "ask": [] } }
EOF

TOK_MERGE="$TOKDIR/Bash__gh_pr_merge__.tok"
TOK_TAG="$TOKDIR/Bash_git_tag___.tok"
out=$(bash "$APPR_CLI" 'Bash(*gh pr merge*)' 2>&1); rc=$?
expect "multipi-approve mints a token in the fixture operator's shell" "0" "$rc"
[ -f "$TOK_MERGE" ] && pass "the token file lands in <state>/dev-loop-tokens" || fail "no token file at $TOK_MERGE ($out)"
expect "the token dir is 0700" "700" "$(stat -c %a "$TOKDIR")"
expect "the token file is 0600" "600" "$(stat -c %a "$TOK_MERGE")"
grep -qF "$ASK_SECRET" "$TOK_MERGE" &&
  fail "the signing secret leaked into the token file" || pass "the token file carries no secret bytes"
# shellcheck disable=SC2088 # the policy rule matches the literal ~/... token path; expansion would break the deny pin
READVERDICT=$(PROJDIR="$work/project" APPR_POLICY_MOD="$APPR_POLICY_MOD" READP="~/.multipi/project/dev-loop-tokens/Bash__gh_pr_merge__.tok" \
  node --input-type=module -e '
const mod = await import(process.env.APPR_POLICY_MOD);
const p = mod.loadPolicy(process.env.PROJDIR);
const d = mod.evaluate(p, { actor: "orchestrator", tool: "read", paths: [process.env.READP] });
console.log(d.verdict);
')
expect "the agent's Read of the token dir is denied by the seeded policy (pre-consumption)" "deny" "$READVERDICT"
expect "the live token passes consumption (mint -> consume happy path)" "pass" \
  "$(ask_consume 'Bash(*gh pr merge*)' "" "$(ask_now_ms)")"
[ -f "$TOK_MERGE" ] &&
  fail "consumption left the token file behind" || pass "consumption removed the token file (singleshot)"
expect "a second use of a consumed token denies no-token" "deny:no-token" \
  "$(ask_consume 'Bash(*gh pr merge*)' "" "$(ask_now_ms)")"
# TTL at the boundary, driven by the clock seam (no sleeps): ttl 1 minute.
N0=$(ask_now_ms)
MULTIPI_APPROVE_NOW_MS="$N0" bash "$APPR_CLI" 'Bash(git tag *)' --ttl 1 >/dev/null 2>&1
expect "the TTL is honoured: 59 s of a 1-minute token is still live (clock seam)" "pass" \
  "$(ask_consume 'Bash(git tag *)' "" $((N0 + 59 * 1000)))"
MULTIPI_APPROVE_NOW_MS="$N0" bash "$APPR_CLI" 'Bash(git tag *)' --ttl 1 >/dev/null 2>&1
expect "the TTL is enforced: 61 s of a 1-minute token is expired (clock seam, no sleep)" "deny:expired" \
  "$(ask_consume 'Bash(git tag *)' "" $((N0 + 61 * 1000)))"
[ -f "$TOK_TAG" ] &&
  pass "an expired token is left in place for the operator's inspection" || fail "an expired token was consumed/deleted"
NE=$(ask_now_ms)
MULTIPI_APPROVE_NOW_MS=$((NE - 11 * 60 * 1000)) bash "$APPR_CLI" 'Bash(git tag *)' >/dev/null 2>&1
expect "a token minted 11 minutes ago (default 10-minute TTL) is expired now" "deny:expired" \
  "$(ask_consume 'Bash(git tag *)' "" "$NE")"
# Forge: re-sign a LIVE token under a WRONG secret — verification must reject it.
N1=$(ask_now_ms)
MULTIPI_APPROVE_NOW_MS="$N1" bash "$APPR_CLI" 'Bash(git tag *)' --ttl 5 >/dev/null 2>&1
H_ORIG=$(grep -o '"hmac": "[0-9a-f]*"' "$TOK_TAG" | cut -d'"' -f4)
APPR_MOD="$APPR_MOD" FORGE_FILE="$TOK_TAG" node --input-type=module -e '
import { readFileSync, writeFileSync } from "node:fs";
const mod = await import(process.env.APPR_MOD);
const t = JSON.parse(readFileSync(process.env.FORGE_FILE, "utf8"));
t.hmac = mod.hmacOf(mod.canonicalPayload(t), "attacker-wrong-secret");
writeFileSync(process.env.FORGE_FILE, JSON.stringify(t));
'
expect "a forged token (wrong-secret HMAC) is still blocked" "deny:bad-hmac" \
  "$(ask_consume 'Bash(git tag *)' "" $((N1 + 60 * 1000)))"
[ -f "$TOK_TAG" ] &&
  pass "the forged token was denied, not consumed (audited event, evidence kept)" || fail "the forged token was consumed"
# Scope binding: a scoped token never covers a foreign scope; the matching scope passes.
bash "$APPR_CLI" 'Bash(*gh pr merge*)' --target main >/dev/null 2>&1
expect "a scoped token denies a foreign scope (scope-mismatch)" "deny:scope-mismatch" \
  "$(ask_consume 'Bash(*gh pr merge*)' staging "$(ask_now_ms)")"
[ -f "$TOK_MERGE" ] &&
  pass "a scope mismatch does not spend the token" || fail "a scope mismatch consumed the token"
expect "the matching scope passes" "pass" \
  "$(ask_consume 'Bash(*gh pr merge*)' main "$(ask_now_ms)")"
# Garbage in the token slot: denied malformed, left in place.
echo "not a token" >"$TOKDIR/Bash_git_tag_delete___.tok"
expect "a garbage token file is denied malformed" "deny:malformed" \
  "$(ask_consume 'Bash(git tag delete *)' "" "$(ask_now_ms)")"
# Keyring fallback: no env secret, a fresh state dir — the CLI creates a 0600 keyring and
# the SAME secret round-trips mint (bash) -> verify (TS).
KEYRING="$work/home3/project/policy-secret"
MULTIPI_HOME="$work/home3" env -u POLICY_SIGNING_SECRET bash "$APPR_CLI" 'Bash(git tag *)' >/dev/null 2>&1; rc=$?
expect "without POLICY_SIGNING_SECRET the CLI mints via the created keyring" "0" "$rc"
expect "the keyring is 0600 under the state dir" "600" "$(stat -c %a "$KEYRING" 2>/dev/null)"
KEYTOKDIR="$work/home3/project/dev-loop-tokens"
ASK_KEYCONSUME=$(APPR_MOD="$APPR_MOD" TOKENV="$KEYTOKDIR" ASK_RULE='Bash(git tag *)' ASK_NOW="$(ask_now_ms)" \
  ASK_SECRETFILE="$KEYRING" ASK_AUDIT="$AUDIT_LOG" \
  node --input-type=module -e '
import { readFileSync } from "node:fs";
const mod = await import(process.env.APPR_MOD);
const out = mod.attemptConsume({ tokenDir: process.env.TOKENV, ruleId: process.env.ASK_RULE, secret: readFileSync(process.env.ASK_SECRETFILE, "utf8").trim(), now: Number(process.env.ASK_NOW) });
mod.appendAudit(process.env.ASK_AUDIT, out.audit);
console.log(out.verdict + (out.reason ? ":" + out.reason : ""));
')
expect "the keyring secret verifies the minted token (bash mint -> TS consume)" "pass" "$ASK_KEYCONSUME"
# --- the WIRED hook path (ticket #225): the real P2 enforcer consumes what the real CLI minted.
# createPolicyEnforcer is the extension's own seat wiring; the token dir is the fixture state
# dir the CLI writes to ($MULTIPI_HOME/project/dev-loop-tokens). One leg per deny reason,
# singleshot end to end, plus the guard: a deny verdict consumes nothing.
HOOKA_RULE='Bash(*gh pr merge*)'
HOOKB_RULE='Bash(git tag *)'
cat >permissions.json <<EOF
{ "permissions": { "deny": [ "Bash(sudo:*)" ], "ask": [ "$HOOKA_RULE", "$HOOKB_RULE" ], "allow": [] } }
EOF
hook_probe() { # hook_probe COMMAND -> "PASSED" | "BLOCKED<TAB>reason" (one enforcer per call)
  PROJDIR="$work/project" HOOKCMD="$1" MULTIPI_PLUGIN_DIR="$plugin" node --input-type=module -e '
const mod = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/src/policyhook.ts");
const f = mod.createPolicyEnforcer({ root: process.env.PROJDIR, env: process.env, warn: () => {} });
const r = f.onToolCall({ toolName: "bash", input: { command: process.env.HOOKCMD }, sessionId: "smoke-ask-hook" });
console.log(r ? "BLOCKED\t" + r.reason : "PASSED");
' 2>/dev/null
}
hook_leg_count() { # hook_leg_count FIXED-SUBSTRING -> how many audit lines carry it (0 when none)
  local c
  c=$(grep -Fc "$1" "$AUDIT_LOG" 2>/dev/null) || true
  [ -n "$c" ] || c=0
  printf '%s' "$c"
}
# a) The live token: the ask call PROCEEDS, one consumed line, the token spent.
bash "$APPR_CLI" "$HOOKA_RULE" >/dev/null 2>&1; rc=$?
expect "P2 #225: the wired hook leg mints through the real CLI" "0" "$rc"
out=$(hook_probe "gh pr merge 12")
expect "P2 #225: a live token lets the ask call PROCEED" "PASSED" "$out"
[ ! -f "$TOK_MERGE" ] && pass "P2 #225: the hook spent the token (singleshot)" || fail "P2 #225: the token file survived consumption"
expect "P2 #225: one kind:consumed line lands (layer hook)" "1" \
  "$(hook_leg_count "\"kind\":\"consumed\",\"ruleId\":\"$HOOKA_RULE\",\"layer\":\"hook\"")"
# b) The retry: the spent token blocks with the SAME directive + deny no-token.
out=$(hook_probe "gh pr merge 12")
expect "P2 #225: the spent retry BLOCKS" "BLOCKED" "${out%%$'\t'*}"
echo "$out" | grep -qF "run 'multipi-approve $HOOKA_RULE' in your own shell, then retry." &&
  pass "P2 #225: the block carries the §6 directive" || fail "P2 #225: the block line is wrong: $out"
expect "P2 #225: the spent retry audits deny no-token" "1" \
  "$(hook_leg_count "\"kind\":\"deny\",\"ruleId\":\"$HOOKA_RULE\",\"reason\":\"no-token\",\"layer\":\"hook\"")"
# c) Expired (issuing-clock seam): blocks + deny expired, the token stays as evidence.
NB225=$(ask_now_ms)
MULTIPI_APPROVE_NOW_MS=$((NB225 - 11 * 60 * 1000)) bash "$APPR_CLI" "$HOOKB_RULE" >/dev/null 2>&1
out=$(hook_probe "git tag v225")
expect "P2 #225: an expired token still blocks" "BLOCKED" "${out%%$'\t'*}"
expect "P2 #225: the expired ask audits deny expired" "1" \
  "$(hook_leg_count "\"kind\":\"deny\",\"ruleId\":\"$HOOKB_RULE\",\"reason\":\"expired\",\"layer\":\"hook\"")"
[ -f "$TOK_TAG" ] && pass "P2 #225: the expired token stays as evidence" || fail "P2 #225: the expired token vanished"
# d) Forge: re-sign a live token under a wrong secret — blocks + deny bad-hmac.
bash "$APPR_CLI" "$HOOKB_RULE" >/dev/null 2>&1 # re-mint: the live forge candidate supersedes the expired evidence
APPR_MOD="$APPR_MOD" FORGE_FILE="$TOK_TAG" node --input-type=module -e '
import { readFileSync, writeFileSync } from "node:fs";
const mod = await import(process.env.APPR_MOD);
const t = JSON.parse(readFileSync(process.env.FORGE_FILE, "utf8"));
t.hmac = mod.hmacOf(mod.canonicalPayload(t), "attacker-wrong-secret");
writeFileSync(process.env.FORGE_FILE, JSON.stringify(t));
'
out=$(hook_probe "git tag v225")
expect "P2 #225: a forged token never passes" "BLOCKED" "${out%%$'\t'*}"
expect "P2 #225: the forge audits deny bad-hmac" "1" \
  "$(hook_leg_count "\"kind\":\"deny\",\"ruleId\":\"$HOOKB_RULE\",\"reason\":\"bad-hmac\",\"layer\":\"hook\"")"
[ -f "$TOK_TAG" ] && pass "P2 #225: the forged token stays auditable evidence" || fail "P2 #225: the forged token vanished"
# e) Foreign rule: another rule's token under THIS rule's file name — deny foreign-rule.
APPR_MOD="$APPR_MOD" FORGV="$TOKDIR" ASK_RULE="$HOOKA_RULE" FOREIGN_RULE='Bash(git tag delete *)' \
  POLICY_SIGNING_SECRET="$ASK_SECRET" node --input-type=module -e '
import { writeFileSync } from "node:fs";
import path from "node:path";
const mod = await import(process.env.APPR_MOD);
const tok = mod.mintToken({ ruleId: process.env.FOREIGN_RULE, ttlMinutes: 10, secret: process.env.POLICY_SIGNING_SECRET, now: Date.now() });
writeFileSync(path.join(process.env.FORGV, mod.tokenFileName(process.env.ASK_RULE)), JSON.stringify(tok) + "\n");
'
out=$(hook_probe "gh pr merge 12")
expect "P2 #225: a misdirected token never passes" "BLOCKED" "${out%%$'\t'*}"
expect "P2 #225: the misdirected token audits deny foreign-rule" "1" \
  "$(hook_leg_count "\"kind\":\"deny\",\"ruleId\":\"$HOOKA_RULE\",\"reason\":\"foreign-rule\",\"layer\":\"hook\"")"
# f) Guard: a VALID token for a DENY rule buys nothing — the deny holds, the token lives.
bash "$APPR_CLI" 'Bash(sudo:*)' >/dev/null 2>&1
out=$(hook_probe "sudo reboot")
expect "P2 #225: the deny verdict holds with a live token planted" "BLOCKED" "${out%%$'\t'*}"
echo "$out" | grep -qF "DENIED Bash(sudo:*)" && pass "P2 #225: the deny leg carries the tripwire text" || fail "P2 #225: the deny leg's line is wrong: $out"
expect "P2 #225: the deny consumed nothing" "0" "$(hook_leg_count "\"kind\":\"consumed\",\"ruleId\":\"Bash(sudo:*)\"")"
# Hygiene: the token machinery never lands in the repo, and the audit log carries
# neither the secret nor any token hmac (log hygiene: forge attempts stay reviewable).
mkcfg '' # restore the base fixture config
rm -f permissions.json
expect "the token dir, keyring and tokens never land in the repo" "yes" \
  "$([ "$BASE_PORC" = "$(git status --porcelain)" ] && echo yes)"
find "$work/project" -name '*.tok' -print -quit | grep -q . &&
  fail "a .tok file exists inside the repo" || pass "no .tok files inside the repo"
n_audit=$(wc -l <"$AUDIT_LOG" 2>/dev/null || echo 0)
[ "$n_audit" -ge 10 ] &&
  pass "every consumption and denial was recorded (audit JSONL, $n_audit lines)" || fail "audit log has only $n_audit lines (want >= 10)"
grep -q '"kind":"consumed"' "$AUDIT_LOG" &&
  pass "the audit log carries consumed entries" || fail "no consumed audit entry"
grep -q 'bad-hmac' "$AUDIT_LOG" &&
  pass "the forge attempt is an AUDITED event (reason bad-hmac)" || fail "the forge attempt left no audit trail"
grep -qF "$ASK_SECRET" "$AUDIT_LOG" &&
  fail "the signing secret leaked into the audit log" || pass "the audit log carries no secret bytes"
grep -qF "$H_ORIG" "$AUDIT_LOG" &&
  fail "a token's hmac leaked into the audit log" || pass "the audit log carries no token hmac"
unset POLICY_SIGNING_SECRET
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
    (cd "$work/project" && env MULTIPI_HOME="$REC_HOME" FAKE_GH_DIR="$REC_GH" \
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
