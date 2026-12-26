#!/usr/bin/env bash
# tests/smoke-parts/07-deps-p3-p5.sh — merged dependencies, the stop-gate wiring and the focused status render.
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
    # Hermetic: the runner may be a loop child — its env markers must not leak in; the
    # settle gate is orchestrator-only (#472).
    (cd "$SE_REPO" && env -u MULTIPI_CHILD -u MULTIPI_CHILD_ROLE \
      MULTIPI_HOME="$SE_HOME" FAKE_GH_DIR="$SE_GH" \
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

smoke_part_done
