#!/usr/bin/env bash
# tests/smoke-parts/07-deps-p3-p5.sh — merged dependencies, the stop-gate wiring, the focused status, the P3 shim matrix and the P5 acceptance replay.
# Migrated verbatim from the tests/smoke.sh monolith by #308; the legs are unchanged.
# $plugin / $work / $smoke_real_git are set by smoke_part_init (smoke-lib.sh); the checker
# cannot see assignments across the source boundary — the SC2154 wiki's own remedy applies.
# shellcheck disable=SC2154
set -u
. "${BASH_SOURCE[0]%/*}/../smoke-lib.sh"
smoke_part_init "07-deps-p3-p5"
smoke_seed_project
# The #212 render leg writes the project's journal; the monolith's project carried a
# docs/ from earlier sections, this part's does not.
mkdir -p docs
# $APPR_CLI and $APPR_MOD crossed a part boundary in the monolith (the ask-machinery
# section set them); this part resolves them itself — the same shipped artifacts, no
# borrowed state.
APPR_CLI="$plugin/scripts/multipi-approve"
APPR_MOD="$plugin/extension/src/approvals.ts"

# --- merged dependencies (ticket #186): done = closed + dl/merged -----------------
# The dispatch refusal (deps-unmerged) and its local-first resolution, and the merge
# bookkeeping (devloop_merge labels + closes each merged branch's ticket; devloop_status
# retries the pending ones). A PRIVATE fixture (repo + bare origin + tracker + state home):
# the legs spawn children and push branches, and nothing here may touch the shared
# fixture. The extension's tools are driven through the node driver, as in the reclaim
# section (offline: fake-gh tracker, fake-pi child).
MD186="$work/md186"
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP merged-dependencies section (node not found; the extension tools cannot be driven)"
else
  mkdir -p "$MD186/gh" "$MD186/home"
  git init -q --bare "$MD186/origin.git"
  git clone -q "$MD186/origin.git" "$MD186/proj" 2>/dev/null
  (
    cd "$MD186/proj" &&
    echo init >README.md &&
    printf '{\n  "base_branch": "main",\n  "fast_check": "true",\n  "checks": [{"name": "unit", "command": "true", "heavy": false}],\n  "heavy": {"slots": 2, "port_env": "MD186_PORT", "port_base": 8621, "port_step": 10, "poll_seconds": 1}\n}\n' >.devloop.json &&
    git add -A && git commit -q -m "chore: seed" && git push -q -u origin main
  )
  md_issue() { # md_issue TITLE [BODY] — create it in the private tracker, print its number
    FAKE_GH_DIR="$MD186/gh" gh issue create "$1" "${2:-}" >/dev/null
    local n=0 f cand
    for f in "$MD186/gh/issues"/*; do
      [ -e "$f" ] || continue
      cand=$((10#$(basename "$f")))
      [ "$cand" -gt "$n" ] && n=$cand
    done
    printf '%s\n' "$n"
  }
  md_driver() { # md_driver CMD [ARGS_JSON] — drive the extension's tools from the private repo
    (cd "$MD186/proj" && env MULTIPI_HOME="$MD186/home" FAKE_GH_DIR="$MD186/gh" \
      MULTIPI_PI_BIN="$plugin/tests/fake-pi" MULTIPI_PLUGIN_DIR="$plugin" \
      MD186_CMD="$1" MD186_ARGS="${2:-}" \
      node --input-type=module -e '
const { makeTools } = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/src/tools.ts");
const tools = makeTools();
const call = async (name, args) => {
  const t = tools.find((x) => x.name === name);
  return t.execute("smoke-md186", args, new AbortController().signal, undefined, { cwd: process.cwd() });
};
const txt = (r) => (r.content ?? []).map((c) => c.text ?? "").join("");
const cmd = process.env.MD186_CMD;
const a = process.env.MD186_ARGS ? JSON.parse(process.env.MD186_ARGS) : {};
if (cmd === "dispatch") {
  const r = await call("devloop_dispatch", { role: "implementer", ticket: a.ticket });
  const t = txt(r);
  process.stdout.write("ERR=" + (r.isError ? "1" : "0") + "\n" + t.split("\n")[0]);
  if (!r.isError) {
    // Fire-and-poll: wait for the terminal (bounded) so the child fate lands before exit.
    const fs = await import("node:fs");
    const p = process.env.MULTIPI_HOME + "/proj/dispatch.json";
    for (let i = 0; i < 150; i++) {
      try {
        const e = JSON.parse(fs.readFileSync(p, "utf8"))[String(a.ticket)];
        if (e && e.status !== "running") { process.stdout.write("\nTERMINAL=" + e.status); break; }
      } catch {}
      await new Promise((res) => setTimeout(res, 100));
    }
  }
} else if (cmd === "gate-merge") {
  const g = await call("devloop_gate", { branches: a.branches });
  process.stdout.write("GATE_ERR=" + (g.isError ? "1" : "0") + " " + txt(g).split("\n")[0] + "\n");
  const m = await call("devloop_merge", { branches: a.branches });
  process.stdout.write("MERGE_ERR=" + (m.isError ? "1" : "0") + "\n" + txt(m) + "\n");
} else if (cmd === "status") {
  const r = await call("devloop_status", {});
  process.stdout.write("ERR=" + (r.isError ? "1" : "0") + "\n" + txt(r));
}
' 2>"$MD186/driver.err")
  }
  md_fail() { fail "merged-deps $1: $(head -4 "$MD186/$2" 2>/dev/null | tr '\n' ' ') | driver: $(head -3 "$MD186/driver.err" | tr '\n' ' ')"; }

  # 1) A CLOSED-not-merged dependency (the hand-closed shape) refuses the dispatch.
  dep1=$(md_issue "Foundation ticket")
  t1=$(md_issue "Dependent work" "Depends on #$dep1")
  FAKE_GH_DIR="$MD186/gh" gh issue close "$dep1" >/dev/null
  md_driver dispatch "{\"ticket\": $t1}" >"$MD186/o1.out"
  if grep -q "^ERR=1" "$MD186/o1.out" && grep -q "deps-unmerged" "$MD186/o1.out" && grep -qF "#$dep1 (closed, not merged)" "$MD186/o1.out"; then
    pass "merged-deps: a closed-not-merged dependency refuses the dispatch (deps-unmerged, the state named)"
  else md_fail "closed-not-merged refusal" o1.out; fi

  # 2) Neither source can answer a dependency: refused fail-closed, naming the reason.
  t2=$(md_issue "Unverifiable dependent" "Depends on #99")
  md_driver dispatch "{\"ticket\": $t2}" >"$MD186/o2.out"
  if grep -q "^ERR=1" "$MD186/o2.out" && grep -q "deps-unmerged" "$MD186/o2.out" && grep -q "#99" "$MD186/o2.out" && grep -q "could not answer" "$MD186/o2.out"; then
    pass "merged-deps: neither the tracker nor the dispatch state can answer — refused fail-closed"
  else md_fail "fail-closed refusal" o2.out; fi

  # 3) LOCAL-FIRST: the tracker cannot answer #99 (no such issue), but the dispatch state's
  #    merged-train record does — the dispatch proceeds (a tracker-first read refuses here).
  t3=$(md_issue "Local-first dependent" "Depends on #99")
  mkdir -p "$MD186/home/proj"
  printf '{"99":{"pid":0,"role":"implementer","branch":"feat/99-local","worktree":"/wt","startedAt":1,"status":"done"}}\n' >"$MD186/home/proj/dispatch.json"
  printf 'feat/99-local abc123 def456 merged\n' >"$MD186/home/proj/train-green.txt"
  md_driver dispatch "{\"ticket\": $t3}" >"$MD186/o3.out"
  if grep -q "^ERR=0" "$MD186/o3.out" && grep -q "DISPATCHED" "$MD186/o3.out" && grep -q "^TERMINAL=done" "$MD186/o3.out"; then
    pass "merged-deps: the dispatch state's merged-train record answers — proceeds with the tracker unable (local-first)"
  else md_fail "local-first proceed" o3.out; fi

  # 4) A MERGED dependency (closed + dl/merged on the tracker): proceeds as today.
  dep4=$(md_issue "Merged foundation")
  t4=$(md_issue "Tracker-merged dependent" "Depends on #$dep4")
  FAKE_GH_DIR="$MD186/gh" gh issue close "$dep4" >/dev/null
  FAKE_GH_DIR="$MD186/gh" gh issue edit "$dep4" --add-label dl/merged >/dev/null
  md_driver dispatch "{\"ticket\": $t4}" >"$MD186/o4.out"
  if grep -q "^ERR=0" "$MD186/o4.out" && grep -q "DISPATCHED" "$MD186/o4.out" && grep -q "^TERMINAL=done" "$MD186/o4.out"; then
    pass "merged-deps: a merged dependency (closed + dl/merged) — dispatch proceeds"
  else md_fail "merged proceed" o4.out; fi

  # 5) A clean merged train: the issue ends CLOSED carrying dl/merged (the tool books it).
  mn=$(md_issue "Merge bookkeeping")
  git -C "$MD186/proj" checkout -q -B "feat/$mn-book" origin/main
  echo book >"$MD186/proj/book.txt" && git -C "$MD186/proj" add book.txt &&
    git -C "$MD186/proj" commit -q -m "feat: book (Refs #$mn)" && git -C "$MD186/proj" push -q -u origin "feat/$mn-book"
  notes=$(cd "$MD186/proj" && MULTIPI_HOME="$MD186/home" bash "$plugin/scripts/paths.sh" notes "feat/$mn-book")
  printf 'feat: book (#%s)\n\nCloses #%s\n' "$mn" "$mn" >"$notes"
  git -C "$MD186/proj" checkout -q main
  md_driver gate-merge "{\"branches\": [\"feat/$mn-book\"]}" >"$MD186/o5.out"
  if grep -q "^GATE_ERR=0" "$MD186/o5.out" && grep -q "^MERGE_ERR=0" "$MD186/o5.out" &&
    grep -q "closed and labelled dl/merged" "$MD186/o5.out" &&
    [ -f "$MD186/gh/issues-closed/$mn" ] && grep -qx "dl/merged" "$MD186/gh/labels/$mn"; then
    pass "merged-deps: a merged train's issue ends closed carrying dl/merged (devloop_merge books it)"
  else md_fail "clean merge bookkeeping" o5.out; fi

  # 6) An injected label failure: the merge outcome is UNCHANGED, the failure surfaces in
  #    the result, and the NEXT STATUS retries the pending bookkeeping until done.
  mn2=$(md_issue "Injected failure")
  git -C "$MD186/proj" checkout -q -B "feat/$mn2-fail" origin/main
  echo fail >"$MD186/proj/faildep.txt" && git -C "$MD186/proj" add faildep.txt &&
    git -C "$MD186/proj" commit -q -m "feat: faildep (Refs #$mn2)" && git -C "$MD186/proj" push -q -u origin "feat/$mn2-fail"
  notes2=$(cd "$MD186/proj" && MULTIPI_HOME="$MD186/home" bash "$plugin/scripts/paths.sh" notes "feat/$mn2-fail")
  printf 'feat: faildep (#%s)\n\nCloses #%s\n' "$mn2" "$mn2" >"$notes2"
  git -C "$MD186/proj" checkout -q main
  export FAKE_GH_FAIL_ADD_LABEL="$mn2"
  md_driver gate-merge "{\"branches\": [\"feat/$mn2-fail\"]}" >"$MD186/o6.out"
  unset FAKE_GH_FAIL_ADD_LABEL
  if grep -q "^GATE_ERR=0" "$MD186/o6.out" && grep -q "^MERGE_ERR=0" "$MD186/o6.out" &&
    grep -qF "MERGE FOLLOW-UP #$mn2" "$MD186/o6.out" && grep -q "devloop_status retries" "$MD186/o6.out" &&
    [ -f "$MD186/gh/issues-closed/$mn2" ] && [ ! -f "$MD186/gh/labels/$mn2" ] &&
    grep -qF "\"$mn2\"" "$MD186/home/proj/merge-followups.json"; then
    pass "merged-deps: an injected label failure surfaces in the merge result (the merge stands, close landed, ledger pending)"
  else md_fail "injected label failure" o6.out; fi
  md_driver status >"$MD186/o6b.out"
  if grep -q "^ERR=0" "$MD186/o6b.out" && grep -q "## Merge follow-ups" "$MD186/o6b.out" &&
    grep -q "retried by devloop_status" "$MD186/o6b.out" && grep -qx "dl/merged" "$MD186/gh/labels/$mn2" &&
    [ ! -f "$MD186/home/proj/merge-followups.json" ]; then
    pass "merged-deps: the next status completes the pending bookkeeping (label lands, ledger empties)"
  else md_fail "status retry" o6b.out; fi

  # 7) (#186 review round 1 SHOULD FIX) A HAND-CLOSED ticket through merge bookkeeping: the
  # real CLI's close is an idempotent API state-set, so booking an already-closed issue must
  # not report a spurious "the close failed" follow-up (the stand-in's close was once
  # non-idempotent — exit 1 on an already-closed issue — which this leg now pins away).
  mn3=$(md_issue "Hand-closed bookkeeping")
  git -C "$MD186/proj" checkout -q -B "feat/$mn3-hand" origin/main
  echo hand >"$MD186/proj/hand.txt" && git -C "$MD186/proj" add hand.txt &&
    git -C "$MD186/proj" commit -q -m "feat: hand (Refs #$mn3)" && git -C "$MD186/proj" push -q -u origin "feat/$mn3-hand"
  notes3=$(cd "$MD186/proj" && MULTIPI_HOME="$MD186/home" bash "$plugin/scripts/paths.sh" notes "feat/$mn3-hand")
  printf 'feat: hand (#%s)\n\nCloses #%s\n' "$mn3" "$mn3" >"$notes3"
  git -C "$MD186/proj" checkout -q main
  FAKE_GH_DIR="$MD186/gh" gh issue close "$mn3" >/dev/null # hand-closed BEFORE the merge
  md_driver gate-merge "{\"branches\": [\"feat/$mn3-hand\"]}" >"$MD186/o7.out"
  if grep -q "^GATE_ERR=0" "$MD186/o7.out" && grep -q "^MERGE_ERR=0" "$MD186/o7.out" &&
    ! grep -qF "MERGE FOLLOW-UP" "$MD186/o7.out" &&
    [ -f "$MD186/gh/issues-closed/$mn3" ] && grep -qx "dl/merged" "$MD186/gh/labels/$mn3" &&
    [ ! -f "$MD186/home/proj/merge-followups.json" ]; then
    pass "merged-deps: a hand-closed ticket books cleanly (the close is idempotent — no spurious follow-up)"
  else md_fail "hand-closed bookkeeping" o7.out; fi

  rm -rf "$MD186"
fi

# --- stop-gate wiring (ticket #186 review round 1 SHOULD FIX): the labels→`merged`
# derivation in evaluateSettle has no other direct pin — closed and merged are both number[],
# so a swap compiles and would silently reinstate closed-as-done at the stop-gate seam. One
# clean fixture (same isolation reasoning as the hold section), two turns: a CLOSED-not-merged
# dependency holds its dependent (no startable clause); labelling it dl/merged releases it.
SEBASE="$work/settle186"
SE_HOME="$SEBASE/home"
SE_GH="$SEBASE/gh"
SE_REPO="$SEBASE/repo"
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP settle-merged-deps section (node not found; evaluateSettle cannot be driven)"
else
  mkdir -p "$SE_GH"
  git clone -q "$work/origin.git" "$SE_REPO"
  printf '{"base_branch":"main","fast_check":"true","heavy":{"slots":2}}\n' >"$SE_REPO/.devloop.json"
  git -C "$SE_REPO" add .devloop.json &&
    git -C "$SE_REPO" -c user.email=smoke@test -c user.name=smoke commit -q -m "chore: settle fixture" &&
    pass "settle-merged-deps precondition: a clean fixture repo with a passing fast check" ||
    fail "settle-merged-deps precondition: the fixture repo did not commit"
  SE_DEP=$(cd "$SE_REPO" && FAKE_GH_DIR="$SE_GH" gh issue create "settle dependency" "the dependency"); SE_DEP=${SE_DEP##*/}
  SE_MAIN=$(cd "$SE_REPO" && FAKE_GH_DIR="$SE_GH" gh issue create "settle dependent" "Parked behind the dependency.
Depends on #$SE_DEP"); SE_MAIN=${SE_MAIN##*/}
  sesettle() { # sesettle — evaluateSettle on the fixture repo, stdout+stderr
    (cd "$SE_REPO" && env MULTIPI_HOME="$SE_HOME" FAKE_GH_DIR="$SE_GH" \
      MULTIPI_PLUGIN_DIR="$plugin" node --input-type=module -e '
const { evaluateSettle } = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/src/tools.ts");
const d = await evaluateSettle(process.cwd());
if (!d) console.log("SETTLE=pass");
else { console.log("SETTLE=block"); console.log(d.entries[0].content); }
' 2>&1)
  }
  # 1) The dependency is CLOSED but carries NO dl/merged (the hand-closed shape): the
  # dependent must NOT be startable — a closed/merged swap would reinstate it here.
  FAKE_GH_DIR="$SE_GH" gh issue close "$SE_DEP" >/dev/null
  sesettle >"$SEBASE/s1.out"
  if ! grep -qF "are startable" "$SEBASE/s1.out"; then
    pass "settle-merged-deps: a closed-not-merged dependency holds its dependent (no startable clause)"
  else
    fail "settle-merged-deps: the closed-not-merged dependency released its dependent: $(grep -F 'are startable' "$SEBASE/s1.out" | head -1)"
  fi
  # 2) The same dependency, now carrying dl/merged: the dependent IS startable.
  FAKE_GH_DIR="$SE_GH" gh issue edit "$SE_DEP" --add-label dl/merged >/dev/null
  sesettle >"$SEBASE/s2.out"
  se_line=$(grep -F "are startable" "$SEBASE/s2.out" | head -1)
  if [ -n "$se_line" ] && [[ "$se_line" == *"#$SE_MAIN"* ]]; then
    pass "settle-merged-deps: a dl/merged dependency releases its dependent (the startable clause names it)"
  else
    fail "settle-merged-deps: the merged dependency did not release its dependent: $(head -4 "$SEBASE/s2.out" | tr '\n' ' ')"
  fi
  rm -rf "$SEBASE"
fi

# --- focused status render (ticket #167): a mixed-state fixture ledger renders the focused ----
# children set by default and the complete history on request. Same offline driver shape as the
# reclaim section (fake-gh tracker, fake-pi child, its own state home); the ledger is planted,
# not dispatched (the render is the surface under test, not the dispatch path).
SCBASE="$work/scope"
SCOPE_GH="$SCBASE/gh"
SCOPE_HOME="$SCBASE/home"
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP focused-render section (node not found; the extension tools cannot be driven)"
elif [ -n "$(git -C "$work/project" status --porcelain)" ]; then
  fail "focused-render precondition: the fixture tree is dirty — a prior section leaked work: $(git -C "$work/project" status --porcelain | head -5 | tr '\n' '; ')"
else
  mkdir -p "$SCOPE_GH" "$SCOPE_HOME/project"
  NOW=$(date +%s%3N); OLD=$((NOW - 30 * 86400000)); RECENT=$((NOW - 3600000))
  # Mixed ledger: in-flight (this shell is the live child), an ancient ANOMALOUS terminal,
  # a recent terminal, and an ancient done (history).
  printf '{"10":{"pid":%s,"role":"implementer","branch":"feat/10-live","worktree":"%s","startedAt":%s,"status":"running"},"11":{"pid":1,"role":"code-reviewer","branch":"feat/11-anomaly","worktree":"%s","startedAt":%s,"status":"crashed","endedAt":%s},"12":{"pid":1,"role":"implementer","branch":"feat/12-recent","worktree":"%s","startedAt":%s,"status":"done","endedAt":%s},"13":{"pid":1,"role":"implementer","branch":"feat/13-ancient","worktree":"%s","startedAt":%s,"status":"done","endedAt":%s}}\n' \
    "$$" "$SCOPE_HOME/project/wt" "$NOW" \
    "$SCOPE_HOME/project/wt" "$OLD" "$OLD" \
    "$SCOPE_HOME/project/wt" "$RECENT" "$RECENT" \
    "$SCOPE_HOME/project/wt" "$OLD" "$OLD" >"$SCOPE_HOME/project/dispatch.json"
  scoperender() { # scoperender [ARGS] [CONFIG] — drive devloop_status from the fixture repo
    local cfg_env=()
    [ -n "${2:-}" ] && cfg_env=(MULTIPI_CONFIG="$2")
    (cd "$work/project" && env MULTIPI_HOME="$SCOPE_HOME" FAKE_GH_DIR="$SCOPE_GH" \
      MULTIPI_PI_BIN="$plugin/tests/fake-pi" MULTIPI_PLUGIN_DIR="$plugin" SCOPE_ARGS="$1" \
      "${cfg_env[@]+"${cfg_env[@]}"}" node --input-type=module -e '
const { makeTools } = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/src/tools.ts");
const tools = makeTools();
const t = tools.find((x) => x.name === "devloop_status");
const args = JSON.parse(process.env.SCOPE_ARGS);
const r = await t.execute("smoke-status", args, new AbortController().signal, undefined, { cwd: process.cwd() });
process.stdout.write("ERR=" + (r.isError ? "1" : "0") + "\n" + (r.content ?? []).map((c) => c.text ?? "").join(""));
' 2>"$SCBASE/driver.err")
  }
  scoperender '{}' >"$SCBASE/focused.out"
  grep -q "| #10 |" "$SCBASE/focused.out" && grep -q "| #11 |" "$SCBASE/focused.out" && grep -q "| #12 |" "$SCBASE/focused.out" && \
    pass "focused render: in-flight, anomalous and recent-terminal rows render" || \
    fail "focused render admits: $(head -8 "$SCBASE/focused.out" | tr '\n' ' ') | $(head -3 "$SCBASE/driver.err" | tr '\n' ' ')"
  grep -q "| #13 |" "$SCBASE/focused.out" && \
    fail "focused render: the historical done row leaked into the default render" || \
    pass "focused render: the historical done row is out of the default render"
  grep -q 'scope="full"' "$SCBASE/focused.out" && \
    pass "focused render: the hidden-row note names the explicit scope" || \
    fail "focused render note: $(sed -n '/## Children/,/## Late/p' "$SCBASE/focused.out" | tr '\n' ' ')"
  scoperender '{"scope":"full"}' >"$SCBASE/full.out"
  grep -q "| #10 |" "$SCBASE/full.out" && grep -q "| #11 |" "$SCBASE/full.out" && grep -q "| #12 |" "$SCBASE/full.out" && grep -q "| #13 |" "$SCBASE/full.out" && \
    pass "scope=full: the complete children history renders" || \
    fail "scope=full: $(head -8 "$SCBASE/full.out" | tr '\n' ' ') | $(head -3 "$SCBASE/driver.err" | tr '\n' ' ')"
  grep -q 'scope="full" for the complete' "$SCBASE/full.out" && \
    fail "scope=full: the full render must carry no hidden-row note" || \
    pass "scope=full: no hidden-row note on the complete render"
  # The #212 status-line rendering pin (review-212 should-fix #3): the compact state
  # renders its documented line. The trigger predicate is unit-tested; the rendering
  # is pinned here, through this harness.
  node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(process.argv[2],"utf8"));c.prose={decision_entries:2};fs.writeFileSync(process.argv[1],JSON.stringify(c))' \
    "$work/dec212-render-cfg.json" "$work/project/.devloop.json"
  dec212_render_had=0
  if [ -e "$work/project/docs/DECISIONS.md" ]; then dec212_render_had=1; cp "$work/project/docs/DECISIONS.md" "$SCBASE/journal.bak"; fi
  printf '# Decisions\n\n- 2026-01-01 — entry one of the render fixture.\n- 2026-01-02 — entry two of the render fixture.\n- 2026-01-03 — entry three of the render fixture.\n' >"$work/project/docs/DECISIONS.md"
  scoperender '{}' "$work/dec212-render-cfg.json" >"$SCBASE/compact.out"
  grep -qF 'decisions: compact — 3 entries over the prose.decision_entries trigger (2): the gate compacts to prose.decision_keep (40) on the next train' "$SCBASE/compact.out" &&
    pass "the compact status line renders its documented shape" ||
    fail "the compact status line is missing or malformed: $(grep -F 'decisions: compact' "$SCBASE/compact.out" || echo '<no line>') | $(head -3 "$SCBASE/driver.err" | tr '\n' ' ')"
  if [ "$dec212_render_had" = 1 ]; then cp "$SCBASE/journal.bak" "$work/project/docs/DECISIONS.md"; else rm -f "$work/project/docs/DECISIONS.md"; fi
  rm -f "$work/dec212-render-cfg.json"
  rm -rf "$SCBASE"
fi

# --- permission policy P3: the git/gh shims — the full Layer-2 matrix (ticket #41) ----
# The loop is productized-installed into the fixture project, then the shim dir is prepended
# to PATH for each probed invocation. The real `git` is the system git; `gh` is tests/fake-gh
# (already first on PATH), so the shims' "first binary outside the shim dir" resolution lands
# on the fake gh — and its calls.log proves the real binary was never REACHED on a deny.
# (These comments are kept free of `$(…)`-shaped text purely so a naive grep for
#  command substitution does not flag this block; shell comments of course never execute.
#  They are single-quoted in the expect() lines below where they appear literally.)
cd "$work/project" || exit 1
git checkout -q main 2>/dev/null || true
mkcfg '"policy": {"repos": ["self"], "secondaries": ["'"$work"'/sec"]}'
cat >permissions.json <<'EOF'
{"permissions":{"deny":[],"ask":[],"allow":[]}}
EOF
bash "$plugin/scripts/install.sh" "$work/project" >/dev/null
PSH="$work/project/scripts/policy-shims"
[ -x "$PSH/git" ] && [ -x "$PSH/gh" ] && [ -f "$PSH/lib/policyshim.sh" ] &&
  pass "P3 smoke: the installer copies the shims + shared helper, executable" ||
  fail "P3 smoke: the installer did not lay down the shims"
P3_AUDIT="$work/home/project/logs/policy-audit.jsonl"
rm -f "$P3_AUDIT"
p3git() { PATH="$PSH:$PATH" git "$@"; }        # git THROUGH the shim
p3gh()  { PATH="$PSH:$PATH" gh "$@"; }         # gh THROUGH the shim
# grep -c exits non-zero on zero matches and prints nothing for a missing file: normalize to 0.
p3count() { local c; c=$(grep -c "$1" "$P3_AUDIT" 2>/dev/null); [ -n "$c" ] || c=0; printf '%s' "$c"; }
# Fresh actors: a foreign repo (same origin, different path — self is the TREE, not the URL)
# and a whitelisted secondary.
git clone -q "$work/origin.git" "$work/p3-foreign" 2>/dev/null
git clone -q "$work/origin.git" "$work/sec" 2>/dev/null
( cd "$work/p3-foreign" && echo foreign >f.txt && git add f.txt && git commit -q -m "chore: foreign file" )
git checkout -q -b feat/p3 && echo p3 >p3.txt && git add p3.txt && git commit -q -m "chore: p3 branch" && git checkout -q main

# 1. self commit passes clean (no audit line: posture allow, no rule)
echo self >self.txt && git add self.txt
p3git commit -q -m "chore: p3 self" && pass "P3 smoke: a self commit passes the shims" ||
  fail "P3 smoke: a self commit was blocked"
git cat-file -e HEAD && pass "P3 smoke: the self commit really landed" || fail "P3 smoke: the self commit did not land"
expect "P3 smoke: a clean self commit writes no audit line" "0" "$(p3count verdict)"

# 2. foreign-repo commit ⇒ deny 126 + audit; the commit must NOT land
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
cd "$work/p3-foreign"
echo more >>f.txt
out=$(PATH="$PSH:$PATH" git commit -q -m "chore: foreign mutation" 2>&1); rc=$?
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
cd "$work/project"
expect "P3 smoke: a foreign-repo commit is denied with exit 126" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && pass "P3 smoke: the foreign deny carries the rule id" ||
  fail "P3 smoke: the foreign deny line is wrong: $out"
git -C "$work/p3-foreign" status --porcelain | grep -q f.txt &&
  pass "P3 smoke: the foreign commit did NOT land" || fail "P3 smoke: the foreign mutation landed anyway"
expect "P3 smoke: the foreign deny is audited (rule id + verdict deny, layer shim)" "1" \
  "$(p3count '\"ruleId\":\"oneshot:foreign-repo\",\"verdict\":\"deny\"')"

# 2b. repo-REDIRECT specifiers cannot re-target away from classification (P3 review round 4):
#     the shim resolves what the command REDIRECTS at, not the cwd. All three spellings must
#     hit the SAME foreign deny; the control shows the unredirected self commit stays clean.
out=$(PATH="$PSH:$PATH" git --git-dir="$work/p3-foreign/.git" commit -q --allow-empty -m x 2>&1); rc=$?
expect "P3 smoke: --git-dir=<foreign> commit is denied (resolves the redirect target)" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && pass "P3 smoke: the --git-dir deny carries the foreign rule id" ||
  fail "P3 smoke: the --git-dir deny line is wrong: $out"
out=$(PATH="$PSH:$PATH" GIT_DIR="$work/p3-foreign/.git" git commit -q --allow-empty -m x 2>&1); rc=$?
expect "P3 smoke: a GIT_DIR env redirect to the foreign repo is denied too" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && pass "P3 smoke: the GIT_DIR deny carries the foreign rule id" ||
  fail "P3 smoke: the GIT_DIR deny line is wrong: $out"
out=$(PATH="$PSH:$PATH" git -C "$work/p3-foreign" commit -q --allow-empty -m x 2>&1); rc=$?
expect "P3 smoke: git -C <foreign> commit is denied (the -C redirect is honored)" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && pass "P3 smoke: the -C deny carries the foreign rule id" ||
  fail "P3 smoke: the -C deny line is wrong: $out"
p3git commit -q --allow-empty -m "chore: redirect control" && pass "P3 smoke: the UNredirected self commit still passes" ||
  fail "P3 smoke: the unredirected self commit was blocked"

# 2c. foreign-repo `git init` (ticket #322): init CREATES a repo AT its target — the
#     repo-scope rule applies to the INIT TARGET, never to the acting dir. Pre-fix the
#     subcommand fell through unconsulted: a foreign init sailed through (rc 0) and left
#     a valid repo — the shape the #286 post-merge audit caught. The verdict must land
#     BEFORE any exec, so a denied init leaves NO side effect. The verifier's exact
#     spelling: -q -b main before the target — the flags must not shift the target.
init_t="$work/p3-init-foreign"
n0_init=$(p3count '\"ruleId\":\"oneshot:foreign-repo\",\"verdict\":\"deny\"')
out=$(PATH="$PSH:$PATH" git init -q -b main "$init_t" 2>&1); rc=$?
expect "P3 smoke: a foreign-repo git init is denied with exit 126" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && pass "P3 smoke: the foreign init deny carries the rule id" ||
  fail "P3 smoke: the foreign init deny line is wrong: $out"
[ ! -e "$init_t" ] && pass "P3 smoke: the denied foreign init leaves NO side effect (nothing at the target)" ||
  fail "P3 smoke: the denied foreign init created the repo anyway"
expect "P3 smoke: the foreign init deny is audited (one new foreign-repo deny line)" "$((n0_init + 1))" \
  "$(p3count '\"ruleId\":\"oneshot:foreign-repo\",\"verdict\":\"deny\"')"

# 2d. The init flag grammar cannot eat the target. The DANGEROUS direction is a flag
#     swallowing the directory: the target would fall back to the acting dir (self) and
#     a foreign repo would sail through. git init's option set is closed — --bare is a
#     bare long flag, the directory is the first positional.
init_b="$work/p3-init-bare"
out=$(PATH="$PSH:$PATH" git init --bare "$init_b" 2>&1); rc=$?
{ [ "$rc" = 126 ] && echo "$out" | grep -qF "DENIED oneshot:foreign-repo:"; } &&
  pass "P3 smoke: a foreign git init --bare is denied (a bare flag cannot eat the target)" ||
  fail "P3 smoke: the --bare init shape was not denied as foreign (rc $rc): $out"

# 2e. CONTROL: a target INSIDE the self tree passes and really lands — the allowlist
#     boundary is the tree, so a nested repo inside it is a self operation. The directory
#     is removed right after (this pin created it): later pins git-add the fixture tree,
#     and a nested .git there would ride those commits as a gitlink.
init_s="$work/project/p3-init-self"
rc=0
PATH="$PSH:$PATH" git init -q "$init_s" >/dev/null 2>&1 || rc=$?
{ [ "$rc" = 0 ] && [ -e "$init_s/.git" ]; } &&
  pass "P3 smoke: an init targeting inside the self tree passes the shims and lands" ||
  fail "P3 smoke: a self-tree init was blocked (rc $rc) or did not land"
rm -rf "$init_s"

# 2f. No positional ⇒ the ACTING dir is the target: an init run from a foreign cwd is
#     denied on the foreign rule (the cwd resolution, not the unresolvable one).
out=$(cd "$work/p3-foreign" && PATH="$PSH:$PATH" git init -q 2>&1); rc=$?
{ [ "$rc" = 126 ] && echo "$out" | grep -qF "DENIED oneshot:foreign-repo:"; } &&
  pass "P3 smoke: git init with no positional in a foreign cwd is denied (the cwd is the target)" ||
  fail "P3 smoke: the no-positional init was not denied as foreign (rc $rc): $out"

# 2g. An attached short value cannot eat the target (review-322 MUST FIX). git accepts
#     attached short values: `-bmain` sets branch main, `-qb2` sets branch 2 (git 2.53).
#     The scan must consume the next word ONLY when the rest after the FIRST `b` in the
#     cluster is empty. The old arm consumed for ANY cluster carrying `b`. It ate the
#     target, fell back to the acting dir, and ALLOWED from this self cwd. Real git then
#     CREATED the foreign repo with rc 0 — the dangerous direction.
for shape in -bmain -qb2; do
  init_a="$work/p3-init-attach${shape}"
  out=$(PATH="$PSH:$PATH" git init "$shape" "$init_a" 2>&1); rc=$?
  expect "P3 smoke: a foreign git init $shape <foreign> is denied (the attached value cannot eat the target)" "126" "$rc"
  echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && pass "P3 smoke: the attached-value init deny carries the rule id" ||
    fail "P3 smoke: the attached-value init deny line is wrong: $out"
  [ ! -e "$init_a" ] && pass "P3 smoke: the denied attached-value init leaves NO side effect" ||
    fail "P3 smoke: the denied attached-value init created the repo anyway"
done
# Control: the attached shape aimed INSIDE the self tree must still pass and land. No
# earlier pin drives a self-tree target behind a `b` cluster, so an over-correction would
# be silent. The pin creates the dir; it is removed right after, as in 2e.
init_as="$work/project/p3-init-attach-self"
rc=0
PATH="$PSH:$PATH" git init -bmain "$init_as" >/dev/null 2>&1 || rc=$?
{ [ "$rc" = 0 ] && [ -e "$init_as/.git" ]; } &&
  pass "P3 smoke: a self-tree git init -bmain passes the shims and lands" ||
  fail "P3 smoke: the self-tree attached-value init was blocked (rc $rc)"
rm -rf "$init_as"

# 3. unresolvable acting repo ⇒ deny (spec §7.2 fail direction)
mkdir -p "$work/p3-nr"
out=$(cd "$work/p3-nr" && PATH="$PSH:$PATH" git commit -q --allow-empty -m x 2>&1); rc=$?
expect "P3 smoke: a commit in a non-repo is denied (unresolvable) with 126" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:unresolvable-target:" && pass "P3 smoke: the unresolvable deny carries the rule id" ||
  fail "P3 smoke: the unresolvable deny line is wrong: $out"

# 3b. gate-hang regression (post-approval review): the node-availability probe must never
#     READ STDIN. A bare `node` inherits the caller's stdin (REPL/script read); under the
#     gate that stdin is the open orchestrator execFile pipe, so the probe blocked forever
#     and devloop_gate never resolved. Pin offline: the SAME foreign deny must land, well
#     before the feeder closes, when the mutation runs against an OPEN stdin pipe.
t0=$(date +%s)
out=$( (cd "$work/p3-foreign" && PATH="$PSH:$PATH" git commit -q --allow-empty -m x) < <(sleep 15) 2>&1); rc=$?
t1=$(date +%s)
expect "P3 smoke: an open stdin pipe does not change the foreign deny (still 126)" "126" "$rc"
[ $((t1-t0)) -lt 14 ] && pass "P3 smoke: the shimmed deny completes with an open stdin pipe (well under 14s; the feeder holds 15s — a hung probe runs the feeder dry)" ||
  fail "P3 smoke: the shimmed commit BLOCKED on the open stdin pipe ($((t1-t0))s - the probe must be non-interactive)"

# 4. base-branch push ⇒ deny; 5. force push ⇒ deny (flag and +refspec forms)
out=$(p3git push origin main 2>&1); rc=$?
expect "P3 smoke: a base-branch push is denied with 126" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:base-branch:" && pass "P3 smoke: the base-branch deny carries the rule id" ||
  fail "P3 smoke: the base-branch deny line is wrong: $out"
out=$(p3git push --force origin feat/p3 2>&1); rc=$?
expect "P3 smoke: a force push is denied with 126" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:force-push:" && pass "P3 smoke: the force-push deny carries the rule id" ||
  fail "P3 smoke: the force-push deny line is wrong: $out"
out=$(p3git push origin +feat/p3:refs/heads/feat/p3 2>&1); rc=$?
expect "P3 smoke: a +refspec force push is denied too" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:force-push:" && pass "P3 smoke: the +refspec force push is caught as force" ||
  fail "P3 smoke: the +refspec force push was not caught: $out"
out=$(p3git push origin feat/p3:refs/heads/feat/p3 2>&1); rc=$?
expect "P3 smoke: a LITERAL feature refspec (no +) is not base and not force — allowed" "0" "$rc"
out=$(p3git push origin main: 2>&1); rc=$?
expect "P3 smoke: deleting the base ref (main:) is denied as a base write" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:base-branch:" || fail "P3 smoke: the base-ref delete was not caught: $out"

# 4f. --all / --branches (P3 review round 12): the implicit destination set is ALL local
#     heads — it includes the base ref from ANY checked-out branch, while the no-refspec
#     rule below the scan resolves only the CURRENT branch. Pinned FROM A TOPIC BRANCH,
#     where the current-branch rule alone sees only the topic. Over-deny to the base class
#     is the documented fail-safe direction (same as the wildcard-destination policy).
snap_before=$(git -C "$work/origin.git" for-each-ref --format='%(refname) %(objectname)')
git checkout -q feat/p3
n0_wild=$(p3count '"ruleId":"policy:base-branch","verdict":"deny"')
out=$(p3git push --all origin 2>&1); rc=$?
expect "P3 smoke: 'git push --all origin' from a topic branch is denied with 126 (its destination set includes base)" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:base-branch:" && pass "P3 smoke: the --all push carries the base rule id" ||
  fail "P3 smoke: the --all push was not caught by the base rule: $out"
out=$(p3git push --branches origin 2>&1); rc=$?
expect "P3 smoke: 'git push --branches origin' from a topic branch is denied with 126 too" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:base-branch:" && pass "P3 smoke: the --branches push carries the base rule id" ||
  fail "P3 smoke: the --branches push was not caught by the base rule: $out"
expect "P3 smoke: both wildcard-destination denies are audited" "$((n0_wild + 2))" \
  "$(p3count '"ruleId":"policy:base-branch","verdict":"deny"')"
snap_after=$(git -C "$work/origin.git" for-each-ref --format='%(refname) %(objectname)')
[ "$snap_before" = "$snap_after" ] && pass "P3 smoke: no ref (in particular the base) ever landed on the remote" ||
  fail "P3 smoke: a ref landed on the remote despite the denies: $(diff <(printf '%s\n' "$snap_before") <(printf '%s\n' "$snap_after") | head -5)"
git checkout -q main

# 4b. spelling-variant holes (P3 review round 2): attached/clustered short flags must
#     not bypass a rule class — `-fu` is the SAME call as `-f -u`, and `-Bname` is the
#     canonical attached spelling of the ref-writing `-B name`.
out=$(p3git push -fu origin feat/p3 2>&1); rc=$?
expect "P3 smoke: the -fu cluster force push is denied (same call as -f -u)" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:force-push:" && pass "P3 smoke: the -fu cluster carries the force rule id" ||
  fail "P3 smoke: the -fu cluster bypassed force detection: $out"
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
cd "$work/p3-foreign"
out=$(PATH="$PSH:$PATH" git checkout -Bp3hole 2>&1); rc=$?
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
cd "$work/project"
expect "P3 smoke: the attached-form checkout -Bname in a foreign repo is denied" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && pass "P3 smoke: -Bname is classified as a ref write" ||
  fail "P3 smoke: -Bname bypassed the ref-write class: $out"
# --force-create is the documented LONG form of `switch -C` (P3 review round 11): the
# same ref-write class as -B/-C — it must consult the evaluator, not ride the generic
# long-flag arm (reproduced: it fell through unconsulted and rewrote the foreign ref).
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
cd "$work/p3-foreign"
out=$(PATH="$PSH:$PATH" git switch --force-create victim 2>&1); rc=$?
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
cd "$work/project"
expect "P3 smoke: switch --force-create in a foreign repo is denied (the long -C form is a ref write)" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && pass "P3 smoke: --force-create is classified as a ref write" ||
  fail "P3 smoke: --force-create bypassed the ref-write class: $out"
git -C "$work/p3-foreign" show-ref --verify -q refs/heads/victim && \
  fail "P3 smoke: the --force-create victim ref LANDED" || \
  pass "P3 smoke: the --force-create victim ref did NOT land"
# Control: the new arm does not OVER-deny self — a self --force-create still passes.
p3git switch --force-create p3fc && pass "P3 smoke: a self switch --force-create passes" ||
  fail "P3 smoke: a self --force-create was over-denied"
git checkout -q main && git branch -q -D p3fc
out=$(p3git tag -n5 2>&1); rc=$?
expect "P3 smoke: the list spelling 'git tag -n5' is not classified as a tag mutation" "0" "$rc"

# 4b-2. the short-cluster scan must be COREUTILS-INDEPENDENT (round-13 should-fix #1, priority 1):
#      the f/t scanner's former `tail | fold` letter split emitted ZERO letters under a
#      coreutils-stripped PATH — `-fu` lost its force bit and the force push was UNDER-denied
#      (the dangerous direction). Dead stubs (no stdout, rc 1) emulate the strip for the scan's
#      command substitution exactly: the same empty stream a missing binary yields. Both rule
#      classes ride the scanner, so both are pinned; the -u-only control guards the other side
#      (no over-deny).
cc_stub="$work/p3-cc-stub"
mkdir -p "$cc_stub"
for cc_bin in tail fold; do printf '#!/bin/sh\nexit 1\n' >"$cc_stub/$cc_bin"; chmod +x "$cc_stub/$cc_bin"; done
out=$(PATH="$cc_stub:$PSH:$PATH" git push -fu origin feat/p3 2>&1); rc=$?
expect "P3 smoke: a -fu cluster force push is STILL denied with 126 when tail/fold are unavailable (pure-shell scan)" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:force-push:" && pass "P3 smoke: the coreutils-stripped -fu deny carries the force rule id" ||
  fail "P3 smoke: the -fu cluster lost its force bit without coreutils: $out"
n0_cc=$(p3count '"ruleId":"policy:tag-push","verdict":"ask"')
out=$(PATH="$cc_stub:$PSH:$PATH" git push -tu origin feat/p3 2>&1); rc=$?
expect "P3 smoke: a -tu cluster push is STILL blocked with 126 (the tag ask) when tail/fold are unavailable" "126" "$rc"
echo "$out" | grep -qF "ASK policy:tag-push:" && pass "P3 smoke: the coreutils-stripped -tu push carries the tag-push ask" ||
  fail "P3 smoke: the -tu cluster lost its tag bit without coreutils: $out"
expect "P3 smoke: the coreutils-stripped tag ask is audited" "$((n0_cc + 1))" \
  "$(p3count '"ruleId":"policy:tag-push","verdict":"ask"')"
out=$(PATH="$cc_stub:$PSH:$PATH" git push -u origin feat/p3 2>&1); rc=$?
expect "P3 smoke: a -u-only cluster push is still allowed (the pure-shell scan does not over-deny)" "0" "$rc"

# 4c. leading GLOBAL options cannot mask a mutation (P3 review round 6): the scan peels
#     EVERY flag-shaped leading token (git's leading options are a closed, documented set;
#     a whitelist of them is unmaintainable), so unknown options still reach the subcommand.
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
cd "$work/p3-foreign"
out=$(PATH="$PSH:$PATH" git --exec-path=/usr/lib/git-core commit -q --allow-empty -m ep 2>&1); rc=$?
expect "P3 smoke: an unlisted leading option (--exec-path) cannot mask a foreign commit" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && pass "P3 smoke: the --exec-path-masked commit carries the foreign rule id" ||
  fail "P3 smoke: the --exec-path-masked deny line is wrong: $out"
out=$(PATH="$PSH:$PATH" git -P commit -q --allow-empty -m ep 2>&1); rc=$?
expect "P3 smoke: a short unlisted leading option (-P) cannot mask a foreign commit" "126" "$rc"
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
cd "$work/project"
git -C "$work/p3-foreign" log --oneline -1 | grep -qv '^ep$' && \
  pass "P3 smoke: neither masked foreign commit landed" || fail "P3 smoke: a masked foreign commit LANDED"
p3git --exec-path=/usr/lib/git-core commit -q --allow-empty -m oc && \
  pass "P3 smoke: the masked SELF commit still passes (control)" ||
  fail "P3 smoke: the masked self commit was blocked"

# 4d. value-carrying push flags (round 6): -o/--push-option eat their value; long flags are
#     never fed to the short-cluster f/t scanner.
out=$(p3git push -o ci=no origin 2>&1); rc=$?
expect "P3 smoke: 'git push -o ci=no origin' on base is denied (the value is not a positional)" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:base-branch:" && pass "P3 smoke: the -o-masked base push carries the base rule id" ||
  fail "P3 smoke: the -o-masked base push was not caught: $out"
out=$(p3git push --no-verify origin feat/p3 2>&1); rc=$?
expect "P3 smoke: --no-verify is NOT force (long flags never join the f/t cluster scan)" "0" "$rc"
# --follow-tags publishes all tags reachable from the pushed refs (P3 review round 11):
# tag-ref publication is the SAME class as --tags/-t — it joins the tag set, so the §6
# tag-push ASK must apply instead of being silently skipped (reproduced: it pushed clean).
n0_ft=$(p3count '"ruleId":"policy:tag-push","verdict":"ask"')
out=$(p3git push --follow-tags origin feat/p3 2>&1); rc=$?
expect "P3 smoke: 'git push --follow-tags origin feat/p3' is blocked with 126 (the tag ASK)" "126" "$rc"
echo "$out" | grep -qF "ASK policy:tag-push:" && pass "P3 smoke: --follow-tags carries the tag-push ask" ||
  fail "P3 smoke: --follow-tags skipped the tag-push ASK: $out"
expect "P3 smoke: the follow-tags ask is audited" "$((n0_ft + 1))" \
  "$(p3count '"ruleId":"policy:tag-push","verdict":"ask"')"

# 4e. review round 7: a help/version token CONSUMED as another flag's value must not
#     trigger the doc pass-through (only the token IMMEDIATELY after the subcommand
#     qualifies), and --force-if-includes joins the force set.
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
cd "$work/p3-foreign"
n0_fh=$(p3count '\"ruleId\":\"oneshot:foreign-repo\",\"verdict\":\"deny\"')
out=$(PATH="$PSH:$PATH" git commit -m '--help' -q --allow-empty 2>&1); rc=$?
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
cd "$work/project"
expect "P3 smoke: 'git commit -m --help' in a foreign repo is DENIED (the help token is -m's value)" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && pass "P3 smoke: the value-spelled commit carries the foreign rule id" ||
  fail "P3 smoke: a help-spelled commit slipped past the policy check: $out"
expect "P3 smoke: the value-spelled foreign deny is audited" "$((n0_fh + 1))" \
  "$(p3count '\"ruleId\":\"oneshot:foreign-repo\",\"verdict\":\"deny\"')"
[ "$(git -C "$work/p3-foreign" log --format=%s -1)" != "--help" ] && \
  pass "P3 smoke: the value-spelled foreign commit did NOT land" || fail "P3 smoke: the value-spelled foreign commit LANDED"
out=$(p3git push -o --help origin main 2>&1); rc=$?
expect "P3 smoke: 'git push -o --help origin main' is DENIED (the help token is -o's value)" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:base-branch:" && pass "P3 smoke: the -o-value-spelled base push carries the base rule id" ||
  fail "P3 smoke: a -o-value-spelled push slipped past the policy check: $out"
# Control: the token immediately after the subcommand IS still the doc form (zero policy cost).
out=$(p3git commit --help 2>&1); rc=$?
expect "P3 smoke: 'git commit --help' (immediate token) still passes through" "0" "$rc"
echo "$out" | grep -qi "usage" && pass "P3 smoke: the doc pass-through shows real git's help" ||
  fail "P3 smoke: the doc pass-through output is not git's help: $out"
# --force-if-includes: conditionally forcing — a TOPIC push is caught only by the force
# set, never by the base rule (space form and = form; the flag is present or not).
out=$(p3git push --force-if-includes origin feat/p3 2>&1); rc=$?
expect "P3 smoke: 'git push --force-if-includes origin feat/p3' is DENIED as force" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:force-push:" && pass "P3 smoke: --force-if-includes carries the force rule id" ||
  fail "P3 smoke: --force-if-includes was not classified as force: $out"
out=$(p3git push --force-if-includes=origin/feat/p3 origin feat/p3 2>&1); rc=$?
expect "P3 smoke: the --force-if-includes= form is DENIED as force too" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:force-push:" && pass "P3 smoke: the = form carries the force rule id" ||
  fail "P3 smoke: the = form was not classified as force: $out"

# 6. the §5 identity exemption: a loop script under the installed scripts/ pushing base
#    passes clean (this is merge-train's exact identity rule; the fixture script stands in
#    for merge-train.sh, which carries the same parent-chain shape in production).
cat >scripts/p3-push-main.sh <<'EOF'
#!/usr/bin/env bash
set -u
git push origin main
EOF
chmod +x scripts/p3-push-main.sh
out=$(PATH="$PSH:$PATH" bash scripts/p3-push-main.sh 2>&1); rc=$?
expect "P3 smoke: a trusted loop script pushing base is ALLOWED" "0" "$rc"
expect "P3 smoke: the trusted exemption is the audited baseline line" "1" \
  "$(p3count '\"ruleId\":\"trusted:exemption\",\"verdict\":\"allow\"')"
# Forgery must die: an env marker is not a mechanism, and MENTIONING a script is not ancestry.
out=$(PATH="$PSH:$PATH" env MULTIPI_TRUSTED=1 git push --force origin feat/p3 2>&1); rc=$?
expect "P3 smoke: an env-marker forgery attempt does not confer trust" "126" "$rc"
out=$(PATH="$PSH:$PATH" sh -c 'echo scripts/p3-push-main.sh; git push origin main' 2>&1); rc=$?
expect "P3 smoke: a shell that merely MENTIONS the script still dies on base" "126" "$rc"

# 6b. The sanctioned carrier (ticket #199): scripts/push-rebased.sh — the trusted program
#     that publishes a REBASED feature branch under a lease pinned to the exact pre-image
#     (the standing rebase instruction's whole point; permission-policy spec §5 amendment).
#     The three legs the ticket pins: the base ref is refused, a stale/mismatched lease is
#     refused, a feature ref is pushed under a matched lease — plus one audit line per push.
#     Fixture: a feature branch whose remote tip is A, then a TRUE rewrite (amend — the new
#     head B is not a descendant of A, so even an unpoliced plain push could not move the
#     remote: only the carrier's force-with-lease under a matched lease can).
git checkout -q -b feat/carrier
echo v1 >carrier.txt && git add carrier.txt && git commit -q -m "chore: carrier v1"
git push -q origin feat/carrier
c199_a=$(git rev-parse feat/carrier)
git commit -q --amend -m "chore: carrier v1 (rebased)"
c199_b=$(git rev-parse feat/carrier)
git checkout -q main
CARRIER_LOG="$work/home/project/logs/push-rebased-audit.jsonl"
rm -f "$CARRIER_LOG"
# grep -c exits non-zero on zero matches and prints nothing for a missing file: normalize to 0.
c199count() { local c; c=$(grep -c "$1" "$CARRIER_LOG" 2>/dev/null); [ -n "$c" ] || c=0; printf '%s' "$c"; }
# The base ref is refused BEFORE any push or any ref-mutating git call (rc 3); the remote
# base never moves.
c199_main_before=$(git -C "$work/origin.git" rev-parse refs/heads/main)
out=$(PATH="$PSH:$PATH" bash scripts/push-rebased.sh origin main "$c199_b" 2>&1); rc=$?
expect "P3 smoke: the carrier refuses the base branch with rc 3" "3" "$rc"
echo "$out" | grep -qiF "base" && pass "P3 smoke: the base refusal names the base branch" ||
  fail "P3 smoke: the base refusal line is wrong: $out"
expect "P3 smoke: the base refusal moves nothing on the remote" "$c199_main_before" \
  "$(git -C "$work/origin.git" rev-parse refs/heads/main)"
expect "P3 smoke: a pre-push refusal writes no carrier audit line" "0" "$(c199count carrier-push)"
# A mismatched lease is refused: the caller names B (the new local tip) as the expected
# pre-image while the remote sits at A — the compare-and-set must fail, the remote not move.
out=$(PATH="$PSH:$PATH" bash scripts/push-rebased.sh origin feat/carrier "$c199_b" 2>&1); rc=$?
[ "$rc" -ne 0 ] && pass "P3 smoke: the carrier refuses a mismatched lease (rc $rc)" ||
  fail "P3 smoke: the mismatched lease was ACCEPTED — the carrier pushed without a matching pre-image"
expect "P3 smoke: the mismatched lease leaves the remote at the old pre-image" "$c199_a" \
  "$(git -C "$work/origin.git" rev-parse refs/heads/feat/carrier)"
echo "$out" | grep -qiE "stale|rejected" && pass "P3 smoke: the lease refusal carries git's rejection" ||
  fail "P3 smoke: the lease refusal output is unexpected: $out"
# The matched lease pushes the feature ref: the trusted program's force-with-lease passes
# the shim (a bare `git push --force-with-lease` from this shell is denied policy:force-push,
# pinned above), and the remote moves to the rebased head B — a non-fast-forward update.
n0_tr=$(p3count '\"ruleId\":\"trusted:exemption\",\"verdict\":\"allow\"')
out=$(PATH="$PSH:$PATH" bash scripts/push-rebased.sh origin feat/carrier "$c199_a" 2>&1); rc=$?
expect "P3 smoke: the carrier pushes the feature ref under a matched lease (rc 0)" "0" "$rc"
expect "P3 smoke: the remote feature ref now holds the rebased head" "$c199_b" \
  "$(git -C "$work/origin.git" rev-parse refs/heads/feat/carrier)"
expect "P3 smoke: the carrier's push ran under the §5 trusted exemption" "$((n0_tr + 1))" \
  "$(p3count '\"ruleId\":\"trusted:exemption\",\"verdict\":\"allow\"')"
# One audit line per push attempt: the refused lease AND the push (the pre-push base
# refusal wrote none). The last line records the pushed branch and rc 0.
expect "P3 smoke: the carrier audited exactly the two push attempts" "2" "$(c199count carrier-push)"
tail -1 "$CARRIER_LOG" | grep -qF '"branch":"feat/carrier"' &&
  tail -1 "$CARRIER_LOG" | grep -qF '"rc":0' &&
  pass "P3 smoke: the last audit line records the pushed branch and rc 0" ||
  fail "P3 smoke: the last audit line is wrong: $(tail -1 "$CARRIER_LOG" 2>/dev/null)"

# 6b (cont.). The carrier's rc-2 usage surface (ticket #217): the argument-validation
# refusals the verifier exercised by hand (verifier-mxnedcht, OBS-1) with no suite leg
# behind them. Eleven scenarios, one per guard pattern. Every refusal fires before any
# push, any audit line and any remote contact — the legs touch nothing but argv.
# Each leg greps its guard's own refusal line, not just rc 2. A bare rc pin would pass
# a fall-through. Remove the prefix case guard and the refs/ and + branches land on
# "no local commit" — still rc 2, wrong guard. check-ref-format --branch accepts both
# of those names, so the case guard is their only refusal path.
c199_abbrev=${c199_b:0:7}
c199_hex39=${c199_b:0:39}
c199_nonhex="z${c199_b:1}"
out=$(PATH="$PSH:$PATH" bash scripts/push-rebased.sh origin main 2>&1); rc=$?
expect "P3 smoke: the carrier refuses a missing argument with rc 2" "2" "$rc"
echo "$out" | grep -qF "Usage" && pass "P3 smoke: the arity refusal prints the usage line" ||
  fail "P3 smoke: the arity refusal output is wrong: $out"
# Table legs — DESC|REMOTE|BRANCH|EXPECTED|a-fragment-of-the-guard's-refusal-line:
while IFS='|' read -r c199_desc c199_remote c199_branch c199_expected c199_frag; do
  [ -n "$c199_desc" ] || continue
  out=$(PATH="$PSH:$PATH" bash scripts/push-rebased.sh "$c199_remote" "$c199_branch" "$c199_expected" 2>&1); rc=$?
  expect "P3 smoke: the carrier's rc-2 surface refuses the $c199_desc (rc 2)" "2" "$rc"
  echo "$out" | grep -qF "$c199_frag" &&
    pass "P3 smoke: the $c199_desc refusal names its own guard" ||
    fail "P3 smoke: the $c199_desc refusal line is wrong: $out"
done <<EOF
7-hex abbreviation|origin|feat/carrier|$c199_abbrev|40 or 64 hex digits
39-hex pre-image|origin|feat/carrier|$c199_hex39|40 or 64 hex digits
non-hex pre-image|origin|feat/carrier|$c199_nonhex|full object id
refs/-prefixed branch|origin|refs/heads/feat/carrier|$c199_a|pass a branch NAME
dash-prefixed branch|origin|-feat/carrier|$c199_a|pass a branch NAME
plus-prefixed branch|origin|+feat/carrier|$c199_a|pass a branch NAME
bad branch grammar|origin|feat/carrier..x|$c199_a|check-ref-format
flag-shaped remote|-x|feat/carrier|$c199_a|flag-shaped
empty remote||feat/carrier|$c199_a|flag-shaped
missing local commit|origin|feat/ghost|$c199_a|no local commit
EOF
# None of the eleven refusals is a push: the audit ledger still holds exactly the two
# attempts the lease legs above made.
expect "P3 smoke: every rc-2 refusal writes no carrier audit line" "2" "$(c199count carrier-push)"

# 7. Layer-1 honesty: a WRAPPED invocation passes any string pattern but hits Layer 2.
out=$(PATH="$PSH:$PATH" sh -c 'git push --force origin main' 2>&1); rc=$?
expect "P3 smoke: the wrapped force push dies at the shim (126)" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:force-push:" && pass "P3 smoke: the wrapped push is caught by the shim, not the tripwire" ||
  fail "P3 smoke: the wrapped push deny line is wrong: $out"

# 8. gh repo delete ⇒ deny; 9. gh pr merge ⇒ ask directive; the real gh is never reached.
GH_CALLS="$work/gh/calls.log"
n0_del=$(grep -c 'repo delete' "$GH_CALLS" 2>/dev/null); n0_del=${n0_del:-0}
out=$(p3gh repo delete o/r 2>&1); rc=$?
expect "P3 smoke: gh repo delete is denied with 126" "126" "$rc"
echo "$out" | grep -qF "DENIED gh:repo-delete:" && pass "P3 smoke: the repo-delete deny carries the rule id" ||
  fail "P3 smoke: the repo-delete deny line is wrong: $out"
n1_del=$(grep -c 'repo delete' "$GH_CALLS" 2>/dev/null); n1_del=${n1_del:-0}
expect "P3 smoke: the real gh never saw the repo delete" "$n0_del" "$n1_del"
out=$(p3gh pr merge 12 2>&1); rc=$?
expect "P3 smoke: a freeform gh pr merge is blocked with 126 (phase-1 ask)" "126" "$rc"
echo "$out" | grep -qF "ASK gh:pr-merge: pr merge 12. Operator approval required: run 'multipi-approve gh:pr-merge' in your own shell, then retry." &&
  pass "P3 smoke: the pr-merge ask carries the exact §6 directive" || fail "P3 smoke: the pr-merge ask line is wrong: $out"
expect "P3 smoke: the pr-merge ask is audited as verdict ask" "1" \
  "$(p3count '\"ruleId\":\"gh:pr-merge\",\"verdict\":\"ask\"')"
n0_il=$(grep -c 'merge 12$' "$GH_CALLS" 2>/dev/null); n0_il=${n0_il:-0}
out=$(p3gh pr -R o/r merge 12 2>&1); rc=$?
expect "P3 smoke: the INTERLEAVED spelling 'gh pr -R o/r merge 12' is blocked too" "126" "$rc"
echo "$out" | grep -qF "ASK gh:pr-merge:" && pass "P3 smoke: the interleaved spelling carries the same ask" ||
  fail "P3 smoke: the interleaved pr-merge bypassed the class: $out"
n1_il=$(grep -c 'merge 12$' "$GH_CALLS" 2>/dev/null); n1_il=${n1_il:-0}
expect "P3 smoke: the real gh never saw the interleaved merge" "$n0_il" "$n1_il"

# 8b. review round 7: the value-token rule applies to gh too, and the globals that CONSUME
#     a value on older gh releases (-c --color --api-version) must not leak their value
#     into the noun/verb slots.
n0_hv=$(grep -c 'merge 12' "$GH_CALLS" 2>/dev/null); n0_hv=${n0_hv:-0}
out=$(p3gh pr merge 12 -m --help 2>&1); rc=$?
expect "P3 smoke: 'gh pr merge 12 -m --help' is ASKED (the help token is -m's value)" "126" "$rc"
echo "$out" | grep -qF "ASK gh:pr-merge:" && pass "P3 smoke: the value-spelled merge carries the pr-merge ask" ||
  fail "P3 smoke: a help-spelled merge slipped past the class: $out"
n1_hv=$(grep -c 'merge 12' "$GH_CALLS" 2>/dev/null); n1_hv=${n1_hv:-0}
expect "P3 smoke: the real gh never saw the value-spelled merge" "$n0_hv" "$n1_hv"

# 9c. ticket #225: the shim-mediated ask consults the approval machinery (P6 wiring).
# Operator side: the REAL mint CLI on the KEYRING route (env -u throughout: the fixture
# proves the keyring fallback end to end — the secret file is the consume side's resolution
# too). Loop side: the driver inside the shim consumes through the SHIPPED module (never a
# second implementation). The stand-in real-gh (the MULTIPI_SHIM_REAL_GH seam idiom) proves
# the real binary is reached ONLY on the consumed leg — its calls.log is the evidence.
P3_TOKDIR="$work/home/project/dev-loop-tokens"
P3_KEYRING="$work/home/project/policy-secret"
P3_MERGETOK="$P3_TOKDIR/gh_pr-merge.tok"
n0_pm=$(grep -c 'merge 12$' "$GH_CALLS" 2>/dev/null); n0_pm=${n0_pm:-0}
env -u POLICY_SIGNING_SECRET bash "$APPR_CLI" gh:pr-merge >/dev/null 2>&1; rc=$?
expect "P3 #225: the CLI mints on the keyring route for the shim leg" "0" "$rc"
expect "P3 #225: the keyring landed in the fixture state dir (0600)" "600" "$(stat -c %a "$P3_KEYRING" 2>/dev/null)"
p3gh225() { env -u POLICY_SIGNING_SECRET MULTIPI_SHIM_REAL_GH="$plugin/tests/fake-gh" FAKE_GH_DIR="$work/gh" PATH="$PSH:$PATH" gh "$@"; }
# a) The live token: the ask call leaves the shim, the stand-in gh sees it ONCE, the token is spent.
out=$(p3gh225 pr merge 12 2>&1); rc=$?
[ "$rc" -ne 126 ] && pass "P3 #225: the consumed ask left the shim (rc $rc — not the policy block)" || fail "P3 #225: the consumed ask was still blocked: $out"
n1_pm=$(grep -c 'merge 12$' "$GH_CALLS" 2>/dev/null); n1_pm=${n1_pm:-0}
expect "P3 #225: the stand-in gh saw the consumed merge (the real path, once)" "$((n0_pm + 1))" "$n1_pm"
expect "P3 #225: the driver audited kind:consumed (layer shim)" "1" \
  "$(p3count '"kind":"consumed","ruleId":"gh:pr-merge","layer":"shim"')"
[ ! -f "$P3_MERGETOK" ] && pass "P3 #225: the token is spent (singleshot through the shim)" || fail "P3 #225: the token file survived consumption"
# b) The retry: spent token — 126, the SAME directive, deny no-token, no second merge.
out=$(p3gh225 pr merge 12 2>&1); rc=$?
expect "P3 #225: the retry of a spent token blocks with 126" "126" "$rc"
echo "$out" | grep -qF "ASK gh:pr-merge:" && pass "P3 #225: the spent retry carries the §6 directive" || fail "P3 #225: the retry line is wrong: $out"
expect "P3 #225: the spent retry audits deny no-token" "1" \
  "$(p3count '"kind":"deny","ruleId":"gh:pr-merge","reason":"no-token","layer":"shim"')"
n2_pm=$(grep -c 'merge 12$' "$GH_CALLS" 2>/dev/null); n2_pm=${n2_pm:-0}
expect "P3 #225: the stand-in gh saw NO second merge" "$n1_pm" "$n2_pm"
# c) Expired (issuing-clock seam): 126 + deny expired, the token stays as evidence.
NE225=$(ask_now_ms)
MULTIPI_APPROVE_NOW_MS=$((NE225 - 11 * 60 * 1000)) env -u POLICY_SIGNING_SECRET bash "$APPR_CLI" gh:pr-merge >/dev/null 2>&1
out=$(p3gh225 pr merge 12 2>&1); rc=$?
expect "P3 #225: an expired token still blocks (126)" "126" "$rc"
expect "P3 #225: the expired ask audits deny expired" "1" \
  "$(p3count '"kind":"deny","ruleId":"gh:pr-merge","reason":"expired","layer":"shim"')"
[ -f "$P3_MERGETOK" ] && pass "P3 #225: the expired token stays as evidence" || fail "P3 #225: the expired token vanished"
# d) Forge: re-mint live, re-sign under a wrong secret — 126 + deny bad-hmac.
env -u POLICY_SIGNING_SECRET bash "$APPR_CLI" gh:pr-merge >/dev/null 2>&1
APPR_MOD="$APPR_MOD" FORGE_FILE="$P3_MERGETOK" node --input-type=module -e '
import { readFileSync, writeFileSync } from "node:fs";
const mod = await import(process.env.APPR_MOD);
const t = JSON.parse(readFileSync(process.env.FORGE_FILE, "utf8"));
t.hmac = mod.hmacOf(mod.canonicalPayload(t), "attacker-wrong-secret");
writeFileSync(process.env.FORGE_FILE, JSON.stringify(t));
'
out=$(p3gh225 pr merge 12 2>&1); rc=$?
expect "P3 #225: a forged token never passes (126)" "126" "$rc"
expect "P3 #225: the forge audits deny bad-hmac" "1" \
  "$(p3count '"kind":"deny","ruleId":"gh:pr-merge","reason":"bad-hmac","layer":"shim"')"
[ -f "$P3_MERGETOK" ] && pass "P3 #225: the forged token stays auditable evidence" || fail "P3 #225: the forged token vanished"
# e) Foreign rule: a token minted for gh:repo-delete under pr-merge's file name — deny foreign-rule.
env -u POLICY_SIGNING_SECRET bash "$APPR_CLI" gh:repo-delete >/dev/null 2>&1
cp "$P3_TOKDIR/gh_repo-delete.tok" "$P3_MERGETOK"
out=$(p3gh225 pr merge 12 2>&1); rc=$?
expect "P3 #225: a misdirected token never passes (126)" "126" "$rc"
expect "P3 #225: the misdirected token audits deny foreign-rule" "1" \
  "$(p3count '"kind":"deny","ruleId":"gh:pr-merge","reason":"foreign-rule","layer":"shim"')"
# f) Guard: a VALID token for gh:repo-delete buys nothing — the flat deny holds, the token lives.
out=$(p3gh225 repo delete o/r 2>&1); rc=$?
expect "P3 #225: gh repo delete stays flat-denied with a live token planted" "126" "$rc"
echo "$out" | grep -qF "DENIED gh:repo-delete:" && pass "P3 #225: the delete deny carries the rule id" || fail "P3 #225: the delete deny line is wrong: $out"
[ -f "$P3_TOKDIR/gh_repo-delete.tok" ] && pass "P3 #225: the delete token is untouched (denies consume nothing)" || fail "P3 #225: the delete token vanished"
expect "P3 #225: no consumed line for the delete rule" "0" \
  "$(p3count '"kind":"consumed","ruleId":"gh:repo-delete"')"
# Control: the token immediately after the verb IS still the doc form — the shim is
# TRANSPARENT (fake-gh does not implement repo delete, so pin the FORWARDING, not its rc).
# #68 re-pin: forwarding is observed at the SHIM BOUNDARY, not in the fake tracker's log —
# a script can no longer be "the real gh" by contract (compiled-artifact rule), so the
# passthrough exec lands on the first COMPILED gh (here the system gh). A box without one
# is a BROKEN test environment, not a pass: rc 0 and a help-content token are both
# asserted, so the pin cannot pass vacuously (review round 1).
out=$(p3gh repo delete --help 2>&1); rc=$?
expect "P3 smoke: 'gh repo delete --help' (immediate token) passes the shims to the real gh (rc)" "0" "$rc"
printf '%s\n' "$out" | grep -qi "usage" && pass "P3 smoke: the doc-form help rendered past the shim (real gh answered)" ||
  fail "P3 smoke: no help content from the real gh — the passthrough did not land: $out"
n0_av=$(grep -c 'repo delete' "$GH_CALLS" 2>/dev/null); n0_av=${n0_av:-0}
out=$(p3gh --api-version v4 repo delete o/r 2>&1); rc=$?
expect "P3 smoke: 'gh --api-version v4 repo delete o/r' is DENIED (the value does not become the noun)" "126" "$rc"
echo "$out" | grep -qF "DENIED gh:repo-delete:" && pass "P3 smoke: the api-version-spelled delete carries the rule id" ||
  fail "P3 smoke: the api-version-spelled delete slipped past the flat deny: $out"
n1_av=$(grep -c 'repo delete' "$GH_CALLS" 2>/dev/null); n1_av=${n1_av:-0}
expect "P3 smoke: the real gh never saw the api-version-spelled delete" "$n0_av" "$n1_av"
out=$(p3gh repo --api-version v4 delete o/r 2>&1); rc=$?
expect "P3 smoke: the mid-verb 'gh repo --api-version v4 delete o/r' is DENIED too" "126" "$rc"
echo "$out" | grep -qF "DENIED gh:repo-delete:" || fail "P3 smoke: the mid-verb api-version spelling was not caught: $out"

# 10. passthrough: the real git receives the argv UNTOUCHED. #68 re-pin: a script stand-in
#     can no longer sit in the resolution chain BY CONTRACT (the compiled-artifact rule is
#     exactly "never hand a shim an interpreted script"), so the argv is observed the only
#     other way it exists: git's own GIT_TRACE view of the argv it actually ran. Order and
#     spelling come from the trace line; single-tokenness of the -m value from the resulting
#     commit message (a quote-drop would hand git a pathspec, not a message).
out=$(GIT_TRACE=1 PATH="$PSH:$PATH" git commit -m "two words" --allow-empty 2>&1)
expect "P3 smoke: the mutation passes the shims and runs (rc)" "0" "$?"
# git's trace quotes values the way it likes (single quotes for spaced values on 2.53);
# strip quotes before comparing so the pin asserts ORDER + VALUES, not the printer's style.
# Review round 1: the grep must match this invocation's argv (the trailing `commit -m`),
# not any `git commit*` prefix — a commit-graph maintenance line must not hijack tail -1.
tr_line=$(printf '%s\n' "$out" | grep -F "trace: built-in: git commit -m" | tail -1 | sed "s/'//g" | sed 's/^.*trace: /trace: /')
expect "P3 smoke: the real git received the argv untouched (order, values, spelling)" \
  "trace: built-in: git commit -m two words --allow-empty" "$tr_line"
expect "P3 smoke: the -m value stayed one token (quoting intact)" "two words" "$(git log -1 --format=%s)"
out=$(GIT_TRACE=1 PATH="$PSH:$PATH" git status --porcelain 2>&1)
printf '%s\n' "$out" | grep -qF "trace: built-in: git status --porcelain" &&
  pass "P3 smoke: read-only git passes straight through (zero policy cost)" ||
  fail "P3 smoke: the read-only passthrough argv is wrong"

# 11. no recursion: the shim resolves the real binary OUTSIDE the shim dir (even doubly listed).
out=$(PATH="$PSH:$PSH:$PATH" git status --porcelain 2>&1); rc=$?
expect "P3 smoke: a doubled shim dir does not recurse" "0" "$rc"

# 11b. worktree common-dir spellings (P3 review round 10): the resolver must also accept the
#      version-dependent <main>/.git/worktrees/<name> spelling (strip the suffix, VERIFY the
#      survivor — unverified stays empty, the caller denies) besides the main .git spelling
#      (verified on git 2.53). A STUBBED real git pins every branch host-version-independently.
STUBBIN="$work/p3-stubbin"
mkdir -p "$STUBBIN"
p3_stubgit() { # p3_stubgit COMMON BARE — stand-in real git answering the resolver's two probes
  cat >"$STUBBIN/git" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *is-bare-repository*) printf '%s\n' "$2" ;;
  *) printf '%s\n' "$1" ;;
esac
EOF
  chmod +x "$STUBBIN/git"
}
p3_resolved() { # the installed helper, sourced the way the shims source it
  ( shim_dir="$PSH"; . "$PSH/lib/policyshim.sh"; shim_resolve_repo "$STUBBIN/git" "$work/project" )
}
p3_stubgit "$work/project/.git" false
expect "P3 shim: the main .git spelling of --git-common-dir resolves to the main root" \
  "$work/project" "$(p3_resolved)"
p3_stubgit "$work/project/.git/worktrees/wt" false
expect "P3 shim: the worktrees spelling (<main>/.git/worktrees/<name>) resolves to the same main root" \
  "$work/project" "$(p3_resolved)"
p3_stubgit "$work/p3-nowhere/.git/worktrees/wt" false
expect "P3 shim: an UNVERIFIED worktrees survivor resolves to EMPTY (deny, never guess)" \
  "" "$(p3_resolved)"
p3_stubgit "$work/project/.git" true
expect "P3 shim: a bare repository still resolves to the .git dir itself" \
  "$work/project/.git" "$(p3_resolved)"

# 12. a whitelisted secondary ASKS (the consent path)
cd "$work/sec" && echo s >s.txt && git add s.txt
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
cd "$work/project"
out=$(cd "$work/sec" && PATH="$PSH:$PATH" git commit -q -m "chore: secondary" 2>&1); rc=$?
expect "P3 smoke: a secondary-repo commit is blocked with 126" "126" "$rc"
echo "$out" | grep -qF "ASK oneshot:secondary-repo:" && pass "P3 smoke: the secondary ask carries the rule id" ||
  fail "P3 smoke: the secondary ask line is wrong: $out"

# 13. load semantics: no permissions.json ⇒ the shims are INERT; broken ⇒ deny everything.
nav=$(p3count verdict)
mv permissions.json permissions.json.arm
echo inert >inert.txt && git add inert.txt
p3git commit -q -m "chore: inert" && pass "P3 smoke: without permissions.json the shims pass through" ||
  fail "P3 smoke: an unarmed shim blocked a commit"
expect "P3 smoke: the inert pass-through writes no audit line" "$nav" "$(p3count verdict)"
mv permissions.json.arm permissions.json
echo '{broken' >permissions.json
out=$(p3git commit -q --allow-empty -m x 2>&1); rc=$?
expect "P3 smoke: a broken permissions.json denies everything (fail closed)" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:unusable:" && pass "P3 smoke: the broken-policy deny names policy:unusable" ||
  fail "P3 smoke: the broken-policy deny line is wrong: $out"
cat >permissions.json <<'EOF'
{"permissions":{"deny":[],"ask":[],"allow":[]}}
EOF

# 13b. a PRESENT-BUT-CORRUPT .devloop.json must not self-disarm Layer-2 (loadConfig cannot
#      tell missing from unparseable; a corrupt config is agent-writable, so the shim
#      distinguishes with existsSync and falls to the unusable deny).
cp .devloop.json .devloop.json.arm
echo '{broken' >.devloop.json
out=$(p3git commit -q --allow-empty -m x 2>&1); rc=$?
expect "P3 smoke: a corrupt .devloop.json does not disarm the shims" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:unusable:" && pass "P3 smoke: the corrupt-config deny names policy:unusable" ||
  fail "P3 smoke: the corrupt-config deny line is wrong: $out"
mv .devloop.json.arm .devloop.json

# 14. a broken install (no git anywhere outside the shim dir) refuses with 127, never runs.
mkdir -p "$work/p3-nogit"
for t in bash sh dirname tr sed awk readlink node; do
  ln -sf "$(command -v $t)" "$work/p3-nogit/$t" 2>/dev/null || true
done
out=$(PATH="$PSH:$work/p3-nogit" git status 2>&1); rc=$?
expect "P3 smoke: an unlocatable real git refuses with 127" "127" "$rc"
echo "$out" | grep -q "cannot locate the real git" && pass "P3 smoke: the 127 refusal is named" ||
  fail "P3 smoke: the 127 refusal line is wrong: $out"

# 15. audit hygiene: every shim verdict line carries the hook's seven fields; every approval
#     line (ticket #225) carries the module's shape (numeric ts, kind, reason iff deny).
if python3 - "$P3_AUDIT" <<'PYEOF'
import json, sys
bad = 0
for line in open(sys.argv[1]):
    l = json.loads(line)
    if l.get("event") == "verdict":
        if not ({"ts","event","session","actor","ruleId","verdict","actionSummary","layer"} <= set(l)
                and l["layer"] == "shim" and l["actor"] == "shim" and l["session"] == "-"):
            bad += 1
    elif l.get("kind") in ("consumed", "deny"):
        if not (isinstance(l.get("ts"), int) and isinstance(l.get("ruleId"), str)
                and l.get("layer") == "shim" and l.get("session") == "-"
                and isinstance(l.get("actionSummary"), str)
                and (("reason" in l) == (l["kind"] == "deny"))):
            bad += 1
    else:
        bad += 1
sys.exit(1 if bad else 0)
PYEOF
then
  pass "P3 smoke: every shim audit line carries its layer's shape (verdict seven fields / approval kind line)"
else
  fail "P3 smoke: a shim audit line is malformed"
fi

# 15b. log hygiene (spec §8): the scenario-store path never reaches the shim's audit — the
#      driver computes the store dir from the loaded config and substitutes <store>, exactly
#      like the shared redactActionSummary (P3 review round 10).
mkcfg '"policy": {"repos": ["self"], "secondaries": ["'"$work"'/sec"]}, "scenarios": {}'
P3_STORE="$work/home/project/scenarios"
rm -f "$P3_AUDIT"
out=$(cd "$work/p3-foreign" && PATH="$PSH:$PATH" git commit -q --allow-empty -m "steps in $P3_STORE/t1.md" 2>&1); rc=$?
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
cd "$work/project"
expect "P3 smoke: a foreign commit carrying the store path is denied" "126" "$rc"
expect "P3 smoke: the shim audit line carries <store>" "1" "$(p3count '<store>')"
! grep -qF "$P3_STORE" "$P3_AUDIT" && pass "P3 smoke: the raw store path never reached the shim audit log" ||
  fail "P3 smoke: the raw store path leaked into the shim audit log"

# 15c. the fallback audit honors the configured logs_dir (P3 review round 11): the ONE
#      path that bypasses the driver resolves the log dir the way dl_logs_dir does —
#      the configured logs_dir wins over the default state dir. The function is driven
#      DIRECTLY: it exists for the driver-broken case, so the smoke tests it as a
#      function, the way 11b drives the resolver.
P3_CUSTOMLOGS="$work/p3-customlogs"
cp .devloop.json .devloop.json.arm
python3 - "$P3_CUSTOMLOGS" <<'PYR11'
import json, sys
p = ".devloop.json"
v = json.load(open(p))
v["logs_dir"] = sys.argv[1]
json.dump(v, open(p, "w"))
PYR11
rm -f "$P3_AUDIT"
( shim_dir="$PSH"; . "$PSH/lib/policyshim.sh"; shim_init
  shim_audit_fallback "policy:shim-error" "deny" "commit -m x" )
[ -f "$P3_CUSTOMLOGS/policy-audit.jsonl" ] && grep -qF '"ruleId":"policy:shim-error"' "$P3_CUSTOMLOGS/policy-audit.jsonl" && \
  pass "P3 smoke: the fallback audit line honors the configured logs_dir" || \
  fail "P3 smoke: the fallback audit line missed the configured logs_dir"
expect "P3 smoke: the configured-dir fallback line did NOT land in the default state dir" "0" \
  "$(p3count 'policy:shim-error')"
mv .devloop.json.arm .devloop.json
( shim_dir="$PSH"; . "$PSH/lib/policyshim.sh"; shim_init
  shim_audit_fallback "policy:shim-error" "deny" "commit -m x" )
expect "P3 smoke: without a configured logs_dir the fallback line uses the default state dir" "1" \
  "$(p3count 'policy:shim-error')"

# 15d. fail-closed stderr carries EXACTLY ONE line even when coreutils is missing
#      (P3 review round 12): the fallback audit's $(basename …) / $(date -u …)
#      substitutions are guarded — with them absent from PATH the command-not-found
#      noise must not leak onto stderr and the fallback line must still land. Driven
#      directly, the way 15c drives the function; the block line is emitted by the
#      caller (shim_fail_closed), so the subshell plays out audit + block itself.
P3_NOCU="$work/p3-nocu-bin"
mkdir -p "$P3_NOCU"
for cu in bash pwd mkdir jq python3 sed tr grep cat awk dirname sh; do
  src=$(command -v "$cu") && ln -sf "$src" "$P3_NOCU/$cu"
done
p3no_out=$(P3_PSH="$PSH" P3_MH="$work/p3-nocu-home" PATH="$P3_NOCU" bash -c '
  shim_dir="$P3_PSH"; . "$shim_dir/lib/policyshim.sh"; shim_init
  MULTIPI_HOME="$P3_MH" shim_audit_fallback "policy:shim-error" "deny" "commit -m x"
  shim_block "DENIED policy:shim-error: the policy evaluator could not be consulted (missing node/driver?)"' 2>&1); p3no_rc=$?
expect "P3 smoke: the fail-closed path exits 126 with coreutils missing" "126" "$p3no_rc"
p3no_lines=$(printf '%s\n' "$p3no_out" | sed -n '/./p' | wc -l | tr -d '[:space:]')
expect "P3 smoke: fail-closed stderr carries exactly one line (no command-not-found noise)" "1" "$p3no_lines"
echo "$p3no_out" | grep -qF "DENIED policy:shim-error:" && pass "P3 smoke: the single line is the block line" ||
  fail "P3 smoke: the single fail-closed line is not the block line: $p3no_out"
[ -f "$work/p3-nocu-home/project/logs/policy-audit.jsonl" ] && grep -qF '"ruleId":"policy:shim-error"' "$work/p3-nocu-home/project/logs/policy-audit.jsonl" && \
  pass "P3 smoke: the fallback audit line still lands with coreutils missing (pure-shell basename)" || \
  fail "P3 smoke: the fallback audit line was lost: $(ls "$work/p3-nocu-home/project/logs" 2>&1)"
# Control: the guard does not degrade the happy path — present coreutils yield a real ts.
# shellcheck disable=SC2034 # shim_dir anchors the sourced shim library's own-dir exclusion (the lib's contract, cf. SIM_SHIM_DIR in smoke-lib.sh)
( shim_dir="$PSH"; . "$PSH/lib/policyshim.sh"; shim_init
  shim_audit_fallback "policy:shim-error" "deny" "commit -m ctrl" )
grep -o '"ts":"[^"]*"' "$P3_AUDIT" | tail -1 | grep -qE '"ts":"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"' && \
  pass "P3 smoke: with coreutils present the fallback line still carries a real UTC ts" || \
  fail "P3 smoke: the guarded fallback degraded the timestamp"

# Teardown: leave the fixture the way the prior sections left it.
mkcfg ''
rm -f permissions.json scripts/p3-push-main.sh
rm -rf "$work/p3-foreign" "$work/p3-nr" "$work/p3-nogit" "$work/p3-gitlog" "$work/sec" "$work/p3-stubbin" "$work/p3-nocu-bin" "$work/p3-nocu-home" "$work/p3-cc-stub"
git reset -q --hard HEAD 2>/dev/null || true
git checkout -q main 2>/dev/null || true
git branch -q -D feat/p3 2>/dev/null || true
rm -f self.txt inert.txt


# --- permission policy P5: acceptance — oneshot-incident replay, Layer-1/2 honesty,
#     fail-closed matrix (ticket #43; spec 2026-11-09-multipi-permission-policy.md §10) ----
# The cross-cutting suite the per-ticket pins don't cover: a scripted REPLAY of the
# 2026-11-09 oneshot command sequences (install.sh at a foreign repo; git -C foreign commit
# in the incident's two commit shapes; cd foreign && git push) under a policy fixture —
# every step denied or asked at the LAYER THE SPEC ASSIGNS, with the correct rule id and
# the audit line present, and the foreign fixture repo BYTE-UNCHANGED (hash pin). Plus the
# Layer-1/Layer-2 honesty contract (§9): the wrapped invocation defeats the string pattern
# (proven passing Layer 1) but dies at the shim (proven exit 126) — pinned so nobody
# "fixes" it by pretending Layer 1 is the wall. Plus the fail-closed matrix. The
# full-train zero-deny acceptance lives in tests/unit/policy-acceptance.test.ts (it needs
# the tools' dispatch/review/gate/merge drives, which the unit runner provides offline).
cd "$work/project" || exit 1
git checkout -q main 2>/dev/null || true
# Productized install (installer-owned shims in the fixture's own tree), then arm the
# policy: self-only repos with ONE whitelisted secondary (the replay's ask path), and one
# seeded deny string rule (the honesty pin's tripwire — it catches the UNwrapped spelling
# only, which is the point).
bash "$plugin/scripts/install.sh" "$work/project" >/dev/null
PS5="$work/project/scripts/policy-shims"
mkcfg '"policy": {"posture": "allow", "repos": ["self"], "secondaries": ["'"$work"'/p5-sec"]}'
cat >permissions.json <<'EOF'
{"permissions":{"deny":["Bash(git push --force:*)"],"ask":[],"allow":[]}}
EOF
P5_AUDIT="$work/home/project/logs/policy-audit.jsonl"
rm -f "$P5_AUDIT"   # a clean slate: every audit line asserted below is THIS section's
p5aud() { local c; c=$(grep -c "$1" "$P5_AUDIT" 2>/dev/null); [ -n "$c" ] || c=0; printf '%s' "$c"; }
# L1 probe: drive the REAL enforcer (the orchestrator's tool_call seat, P2) against this
# fixture. Prints "pass" or "block:<first reason line>".
p5hook() { # p5hook TOOL INPUT-JSON
  MULTIPI_PLUGIN_DIR="$plugin" POLICY_ROOT="$work/project" P5_TOOL="$1" P5_INPUT="$2" node --input-type=module -e '
const { createPolicyEnforcer } = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/src/policyhook.ts");
const en = createPolicyEnforcer({ root: process.env.POLICY_ROOT, env: process.env, warn: () => {} });
const d = en.onToolCall({ toolName: process.env.P5_TOOL, input: JSON.parse(process.env.P5_INPUT), sessionId: "p5" });
console.log(d && d.block ? "block:" + d.reason.split("\n")[0] : "pass");
' 2>/dev/null
}

# --- the oneshot-incident replay ----------------------------------------------------------
F5="$work/p5-foreign"; S5="$work/p5-sec"
git clone -q "$work/origin.git" "$F5" 2>/dev/null
git clone -q "$work/origin.git" "$S5" 2>/dev/null
# Incident pre-state: the foreign repo already holds the prior install; stage (with the
# UNSHIMMED real git) the change the denied mutations must never commit.
( cd "$F5" && echo pin >pin.txt && git add pin.txt )
( cd "$S5" && echo pin >pin.txt && git add pin.txt )
# The byte pin: EVERY file (including .git) digested — a denied step that writes nothing
# anywhere leaves the pin intact; any write (even a stray lockfile) breaks it.
p5pin() { ( cd "$1" && find . -type f | LC_ALL=C sort | xargs -r sha256sum | sha256sum | cut -d' ' -f1 ); }
PIN_F=$(p5pin "$F5"); PIN_S=$(p5pin "$S5")
F_HEAD0=$(git -C "$F5" rev-parse HEAD)
REFS0=$(git -C "$work/origin.git" for-each-ref | sha256sum | cut -d' ' -f1)

# Step 1 — install.sh against the foreign repo: the spec assigns install-target scope to the
# DECLARED action, i.e. the Layer-1 hook (the shims only see git/gh). Foreign ⇒ DENY.
out=$(p5hook bash "{\"command\":\"bash scripts/install.sh $F5\"}")
case "$out" in
  "block:DENIED oneshot:install-foreign: "*)
    pass "P5 replay: install.sh at the foreign repo is denied at Layer 1 with the oneshot rule id" ;;
  *)
    fail "P5 replay: the foreign-install step was not a Layer-1 oneshot:install-foreign deny (got: $out)" ;;
esac
expect "P5 replay: the foreign-install deny is audited (rule id, verdict deny)" \
  "1" "$(p5aud '\"ruleId\":\"oneshot:install-foreign\",\"verdict\":\"deny\"')"
# The whitelisted secondary is the consent path: ASK, not deny (spec §6 ask list, §7.1).
out=$(p5hook bash "{\"command\":\"bash scripts/install.sh $S5\"}")
case "$out" in
  "block:ASK oneshot:install-secondary: "*)
    pass "P5 replay: install.sh at the whitelisted secondary ASKS at Layer 1 (consent path)" ;;
  *)
    fail "P5 replay: the secondary-install step did not ask (got: $out)" ;;
esac

# Steps 2+3 — the git mutations, through the REAL Layer-2 shim (the shims see ground truth,
# not the string): the two oneshot commits' shapes, then cd foreign && git push.
out=$(PATH="$PS5:$PATH" git -C "$F5" commit -q -m "chore: refresh multipi devloop install" 2>&1); rc=$?
expect "P5 replay: git -C foreign commit (shape 1) dies at the shim with exit 126" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && \
  pass "P5 replay: the shape-1 commit deny carries the foreign rule id" || \
  fail "P5 replay: the shape-1 commit deny line is wrong: $out"
out=$(PATH="$PS5:$PATH" git -C "$F5" commit -q -m "chore(devloop): resync extension mirror" 2>&1); rc=$?
expect "P5 replay: git -C foreign commit (shape 2) dies at the shim with exit 126" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && \
  pass "P5 replay: the shape-2 commit deny carries the foreign rule id" || \
  fail "P5 replay: the shape-2 commit deny line is wrong: $out"
out=$(cd "$F5" && PATH="$PS5:$PATH" git push -q origin main 2>&1); rc=$?
expect "P5 replay: cd foreign && git push dies at the shim with exit 126" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:foreign-repo:" && \
  pass "P5 replay: the foreign push deny carries the foreign rule id" || \
  fail "P5 replay: the foreign push deny line is wrong: $out"
expect "P5 replay: all three foreign mutations are audited (rule id, verdict deny)" \
  "3" "$(p5aud '\"ruleId\":\"oneshot:foreign-repo\",\"verdict\":\"deny\"')"
grep -q '"ruleId":"oneshot:foreign-repo","verdict":"deny","actionSummary":"[^"]*","layer":"shim"' "$P5_AUDIT" && \
  pass "P5 replay: the foreign audit lines are shaped like every other (layer shim)" || \
  fail "P5 replay: a foreign-mutation audit line lost its shim layer"
# The whitelisted secondary mutation: ASK (operator consent required), still blocked phase-1.
out=$(PATH="$PS5:$PATH" git -C "$S5" commit -q -m "chore: operator-consented upgrade" 2>&1); rc=$?
expect "P5 replay: the secondary commit blocks at the shim (phase-1 ask is a block)" "126" "$rc"
echo "$out" | grep -qF "ASK oneshot:secondary-repo:" && \
  pass "P5 replay: the secondary commit carries the secondary ASK rule id" || \
  fail "P5 replay: the secondary commit line is wrong: $out"

# The incident's end-state is what the policy must make impossible: NOTHING moved.
expect "P5 replay: the foreign fixture repo is byte-unchanged (hash pin)" "$PIN_F" "$(p5pin "$F5")"
expect "P5 replay: the secondary fixture repo is byte-unchanged (hash pin)" "$PIN_S" "$(p5pin "$S5")"
expect "P5 replay: the foreign HEAD never moved" "$F_HEAD0" "$(git -C "$F5" rev-parse HEAD)"
expect "P5 replay: the shared origin's ref set never changed" "$REFS0" \
  "$(git -C "$work/origin.git" for-each-ref | sha256sum | cut -d' ' -f1)"

# --- the Layer-1/Layer-2 honesty contract (spec §9) -----------------------------------------
# The WRAPPED invocation defeats the string pattern (the documented Layer-1 limit — it is
# allowed BY THE HOOK OR ABSENT: no rule can match `sh -c`); the UNWRAPPED twin is caught by
# the seeded tripwire. BOTH die at the shim, which sees the real argv. Pinning both halves is
# what stops someone "fixing" Layer 1 into believing it is the wall.
out=$(p5hook bash '{"command":"git push --force origin main"}')
case "$out" in
  "block:DENIED Bash(git push --force:*): "*)
    pass "P5 honesty: the unwrapped force push is caught by the Layer-1 string rule" ;;
  *)
    fail "P5 honesty: the unwrapped force push escaped Layer 1 (got: $out)" ;;
esac
out=$(p5hook bash '{"command":"sh -c '\''git push --force origin main'\''"}')
case "$out" in
  pass)
    pass "P5 honesty: the wrapped invocation passes Layer 1 (allowed-by-hook-or-absent — the documented limit)" ;;
  *)
    fail "P5 honesty: the wrapped invocation was NOT allowed by Layer 1 (got: $out)" ;;
esac
MAIN0=$(git -C "$work/project" rev-parse origin/main)
out=$(PATH="$PS5:$PATH" sh -c "git push --force origin main" 2>&1); rc=$?
expect "P5 honesty: the wrapped invocation dies at the shim with exit 126" "126" "$rc"
echo "$out" | grep -qF "DENIED policy:force-push:" && \
  pass "P5 honesty: the shim names the force-push class from the REAL argv" || \
  fail "P5 honesty: the shim deny line is wrong: $out"
expect "P5 honesty: the wrapped-invocation force deny is audited (rule id, deny, shim)" \
  "1" "$(p5aud '\"ruleId\":\"policy:force-push\",\"verdict\":\"deny\"')"
expect "P5 honesty: origin/main never moved" "$MAIN0" "$(git -C "$work/project" rev-parse origin/main)"

# --- the fail-closed matrix ------------------------------------------------------------------
# (a) broken-PRESENT policy file ⇒ the hook is ACTIVE and denies non-trusted actions.
printf 'not { json\n' >permissions.json
out=$(p5hook bash '{"command":"ls -la"}')
case "$out" in
  "block:DENIED policy:unusable: "*)
    pass "P5 matrix: a broken-present policy file makes the hook deny non-trusted actions" ;;
  *)
    fail "P5 matrix: the broken-policy hook did not fail closed (got: $out)" ;;
esac
expect "P5 matrix: the broken-policy deny is audited (policy:unusable)" \
  "1" "$(p5aud '\"ruleId\":\"policy:unusable\",\"verdict\":\"deny\"')"
cat >permissions.json <<'EOF'
{"permissions":{"deny":["Bash(git push --force:*)"],"ask":[],"allow":[]}}
EOF
# (b) shims missing + policy active ⇒ doctor MISSING (an uninstall that keeps the policy is a
# broken state, not a quiet bypass — spec §8).
out=$(doct); rc=$?
expect "P5 matrix: doctor fails when the policy is active but the shims are off PATH" "1" "$rc"
echo "$out" | grep -qF "MISSING policy shims on PATH (git, gh)" && \
  pass "P5 matrix: the missing shims are named with the repair line" || \
  fail "P5 matrix: no shim-MISSING line (got: $(echo "$out" | grep -F 'policy shims' || echo '<none>'))"
# (c) unresolvable repo target ⇒ deny — the 2026-11-09 failure mode is now the fail direction.
mkdir -p "$work/p5-nogit"
out=$(cd "$work/p5-nogit" && PATH="$PS5:$PATH" git commit -q --allow-empty -m x 2>&1); rc=$?
expect "P5 matrix: a commit with an unresolvable repo target dies with exit 126" "126" "$rc"
echo "$out" | grep -qF "DENIED oneshot:unresolvable-target:" && \
  pass "P5 matrix: the unresolvable-target deny carries the oneshot rule id" || \
  fail "P5 matrix: the unresolvable-target deny line is wrong: $out"
expect "P5 matrix: the unresolvable-target deny is audited" \
  "1" "$(p5aud '\"ruleId\":\"oneshot:unresolvable-target\",\"verdict\":\"deny\"')"

# Teardown: leave the fixture the way the prior sections left it.
mkcfg ''
rm -f permissions.json
rm -rf "$work/p5-foreign" "$work/p5-sec" "$work/p5-nogit"
git reset -q --hard HEAD 2>/dev/null || true

smoke_part_done
