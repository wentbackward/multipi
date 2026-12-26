#!/usr/bin/env bash
# tests/smoke-parts/09-board-holds.sh — the operator board, declared orchestrator holds, the TRAIN state and the unified entry point.
# Migrated verbatim from the tests/smoke.sh monolith by #308; the legs are unchanged.
# $plugin / $work / $smoke_real_git are set by smoke_part_init (smoke-lib.sh); the checker
# cannot see assignments across the source boundary — the SC2154 wiki's own remedy applies.
# shellcheck disable=SC2154
set -u
. "${BASH_SOURCE[0]%/*}/../smoke-lib.sh"
smoke_part_init "09-board-holds"
smoke_seed_project

# --- the one-glance operator board (ticket #103: scripts/multipi-board.sh) ---------
# Its own state home + tracker (other sections' issues/branches stay out of the view),
# its own local-origin fixture branches. The board is PURE READ: every fabrication below
# is a file the loop itself writes (dispatch.json, gate-last.txt, issue files, worktrees).
bdbase="$work/bd"
bddir_home="$bdbase/home"
bddir_state="$bddir_home/project"   # DL_STATE = $MULTIPI_HOME/<repo basename "project">
mkdir -p "$bddir_home" "$bdbase/nogit" "$bdbase/noxbin"
board() { # board [ENV_KV ...] — run in the fixture repo; sets BOARD_OUT / BOARD_RC
  local out rc
  out=$(cd "$work/project" && env MULTIPI_HOME="$bddir_home" FAKE_GH_DIR="$BDGH" \
    MULTIPI_BOARD_REPO=owner/fixture "$@" bash "$plugin/scripts/multipi-board.sh" 2>&1); rc=$?
  BOARD_OUT=$out; BOARD_RC=$rc
}
BDGH="$bdbase/gh-0"
mkdir -p "$BDGH"

# (a) rc 4: bad usage / unreadable state / malformed seam (the pinned matrix, first arm)
# (--bogus goes AFTER the script: through env's "$@" slot it would BE the command)
BOARD_OUT=$(cd "$work/project" && env MULTIPI_HOME="$bddir_home" FAKE_GH_DIR="$BDGH" bash "$plugin/scripts/multipi-board.sh" --bogus 2>&1); BOARD_RC=$?
expect "board rc 4: bad usage (an argument)" "4" "$BOARD_RC"
board MULTIPI_BOARD_CHILD_BOUND_MIN=09
expect "board rc 4: a leading-zero MULTIPI_BOARD_CHILD_BOUND_MIN is refused (never read as octal)" "4" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qF "MULTIPI_BOARD_CHILD_BOUND_MIN" && \
  pass "board rc 4 names the offending seam" || fail "board rc 4 line: $BOARD_OUT"
board MULTIPI_BOARD_CHILD_BOUND_MIN=abc
expect "board rc 4: a non-numeric MULTIPI_BOARD_CHILD_BOUND_MIN is refused" "4" "$BOARD_RC"
BOARD_OUT=$(cd "$bdbase/nogit" && env MULTIPI_HOME="$bddir_home" bash "$plugin/scripts/multipi-board.sh" 2>&1); BOARD_RC=$?
expect "board rc 4: not inside a git repository (unreadable state)" "4" "$BOARD_RC"

# (b) rc 0: a green board with an EMPTY tracker renders "nothing needs you"
# Earlier sections' merge trains moved origin/main without the local main — sync the
# LOCAL ref first (the board itself never fetches), then pin both header renderings.
git -C "$work/project" fetch -q origin
git -C "$work/project" checkout -q main 2>/dev/null || git -C "$work/project" checkout -qb main origin/main
git -C "$work/project" reset -q --hard origin/main
board
expect "board rc 0: a green board with zero open tickets" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qF "multipi board — owner/fixture @" && \
  pass "board: the seam MULTIPI_BOARD_REPO pins the header slug" || fail "board header: $(head -1 <<<"$BOARD_OUT")"
echo "$BOARD_OUT" | grep -qF "(main synced)" && \
  pass "board: a fresh local main renders (main synced)" || fail "board main sync: $(head -1 <<<"$BOARD_OUT")"
git -C "$work/project" reset -q --hard origin/main~1
board
echo "$BOARD_OUT" | grep -qF "(main behind 1)" && \
  pass "board: a lagging local main renders (main behind 1)" || fail "board main behind: $(head -1 <<<"$BOARD_OUT")"
git -C "$work/project" reset -q --hard origin/main
echo "$BOARD_OUT" | grep -qF "in-flight: none" && \
  pass "board: no dispatch entries renders in-flight: none" || fail "board in-flight: $(grep -F in-flight <<<"$BOARD_OUT" || echo '<none>')"
echo "$BOARD_OUT" | grep -qF "gate: never run" && \
  pass "board: no gate record renders gate: never run" || fail "board gate: $(grep -F 'gate:' <<<"$BOARD_OUT" || echo '<none>')"
echo "$BOARD_OUT" | grep -qF "nothing needs you" && \
  pass "board: an empty tracker says nothing needs you" || fail "board summary: $(grep -F tickets <<<"$BOARD_OUT" || echo '<none>')"

# (c) rc 0 + the gate line: a GREEN record with its newest train log path
BDGH="$bdbase/gh-1"; mkdir -p "$BDGH" "$bddir_state/logs"
touch "$bddir_state/logs/train-smoke.log"
# #104 NTP-slack: fabricate the gate age with slack (5h30m, not exactly 5h) — this box's
# NTP steps backwards (observed up to -891ms/60s), and a step between the fixture write
# and the board's `now` capture sinks an exactly-5h age to 4h59m, flaking the pin. 5h30m
# renders 5h2[0-9]m or 5h30m regardless of a sub-second step.
GLTS=$(( $(date +%s%3N) - (5 * 3600 + 1800) * 1000 ))
printf 'result=green ts=%s detail=- logdir=%s\n' "$GLTS" "$bddir_state/logs" >"$bddir_state/gate-last.txt"
board
expect "board rc 0: a green gate alone needs no human" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qE "gate: GREEN 5h(2[0-9]|30)m.*train-smoke\.log" && \
  pass "board: GREEN carries the human age and the newest train log path" || fail "board gate: $(grep -F 'gate:' <<<"$BOARD_OUT" || echo '<none>')"

# (d) rc 2: the last gate RED names the failing check(s)
printf 'result=red ts=%s detail=smoke,shellcheck logdir=%s\n' "$GLTS" "$bddir_state/logs" >"$bddir_state/gate-last.txt"
board
expect "board rc 2: a RED last gate" "2" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qE "gate: RED 5h(2[0-9]|30)m — smoke,shellcheck" && \
  pass "board: RED names the failing checks" || fail "board gate: $(grep -F 'gate:' <<<"$BOARD_OUT" || echo '<none>')"
rm -f "$bddir_state/gate-last.txt"

# (e) rc 2 via an in-flight child past its bound; under the bound the same child is rc 0
sleep 120 & BD_LIVE=$!
dispatch_entry() { # dispatch_entry KEY PID STARTED_AGO_MS [ROLE] — one entry in dispatch.json
  printf '{"%s":{"pid":%s,"role":"%s","worktree":"%s/wt-%s","startedAt":%s,"status":"running"}}\n' \
    "$1" "$2" "${4:-implementer}" "$bddir_state" "$1" "$(( $(date +%s%3N) - $3 ))"
}
# Fabricate the over-bound child with slack (10h30m ago, not exactly 10h): this box's NTP
# takes backwards steps (observed up to -891ms/60s), and a step inside the ~50ms window
# between the fixture write and the board's own `now` capture sinks an exactly-10h age below
# 10h, flaking the pin. 10h30m renders 10h2[0-9]m or 10h30m regardless of a sub-second step.
dispatch_entry 88 "$BD_LIVE" $(( (10 * 3600 + 1800) * 1000 )) >"$bddir_state/dispatch.json"
board MULTIPI_BOARD_CHILD_BOUND_MIN=60
expect "board rc 2: an in-flight child past its bound" "2" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qE "in-flight: 1/2 implementers — #88 \(10h(2[0-9]|30)m, OVER BOUND\)" && \
  pass "board: the over-bound child tags OVER BOUND (age + capacity from heavy.slots)" || \
  fail "board in-flight: $(grep -F in-flight <<<"$BOARD_OUT" || echo '<none>')"
dispatch_entry 88 "$BD_LIVE" $((6 * 60 * 1000)) >"$bddir_state/dispatch.json"
board MULTIPI_BOARD_CHILD_BOUND_MIN=60
expect "board rc 0: the same child UNDER its bound" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qE "in-flight: 1/2 implementers — #88 \((4|5|6)m\)" && \
  pass "board: a young child renders plain" || fail "board in-flight: $(grep -F in-flight <<<"$BOARD_OUT" || echo '<none>')"
# #166: the phantom child — a stale pid:0 entry must render as TERMINAL, not in-flight
# (pre-fix `kill -0 0` answered for the caller's own process group: a child that does not
# exist rendered in-flight — and past its bound even drove rc 2 as OVER BOUND).
printf '{"87":{"pid":0,"role":"implementer","worktree":"%s/wt-87","startedAt":%s,"status":"running"}}\n' \
  "$bddir_state" "$(( $(date +%s%3N) - (10 * 3600 + 1800) * 1000 ))" >"$bddir_state/dispatch.json"
board MULTIPI_BOARD_CHILD_BOUND_MIN=60
expect "board rc 0: a stale pid:0 entry is terminal, not an over-bound phantom" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qF "in-flight: none" && \
  pass "board: the pid:0 phantom renders no in-flight child" || \
  fail "board in-flight: $(grep -F in-flight <<<"$BOARD_OUT" || echo '<none>')"
rm -f "$bddir_state/dispatch.json"
# The wake-inbox line (ticket #163): pending intents render as traffic (rc 0); an intent
# PAST its escalation grace renders as pipeline trouble (rc 2 — nothing is consuming).
mkdir -p "$bddir_state/wake-inbox"
BV_NOW=$(date +%s%3N)
printf '{"seq":"1.1.0","kind":"tool","message":"WAKE probe","createAt":%s,"daemonStamp":"fixture"}\n' "$BV_NOW" >"$bddir_state/wake-inbox/1.1.0-tool.json"
board
expect "board rc 0: a fresh pending wake is traffic, not trouble" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qF "wake-inbox: 1 pending" && pass "board: a fresh pending wake renders the count" \
  || fail "board wake-inbox: $(grep -F wake-inbox <<<"$BOARD_OUT" || echo '<none>')"
printf '{"seq":"0.0.0","kind":"tool","message":"WAKE probe","createAt":%s,"daemonStamp":"fixture"}\n' "$((BV_NOW - 300000))" >"$bddir_state/wake-inbox/0.0.0-tool.json"
board MULTIPI_WAKE_INBOX_GRACE_MS=120000
expect "board rc 2: a past-grace pending wake is pipeline trouble (nothing is consuming)" "2" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qF "1 past grace" && pass "board: the past-grace intent renders its escalation age" \
  || fail "board wake-inbox grace: $(grep -F wake-inbox <<<"$BOARD_OUT" || echo '<none>')"
rm -rf "$bddir_state/wake-inbox"

# (e2) two in-flight children: the census, the ordering, and the SECOND child's
#     in-progress annotation (a mid-line lookup, not a line-start one). Dispatch keys
#     are ticket numbers, so the two children ride tickets 88 and 1.
sleep 120 & BD_LIVE2=$!
BDGH="$bdbase/gh-e"; mkdir -p "$BDGH"
FAKE_GH_DIR="$BDGH" gh issue create "In-flight ticket" "body one" >/dev/null
FAKE_GH_DIR="$BDGH" gh issue edit 1 --add-label dl/in-progress >/dev/null
printf '{"88":{"pid":%s,"role":"implementer","worktree":"%s/wt-88","startedAt":%s,"status":"running"},"1":{"pid":%s,"role":"implementer","worktree":"%s/wt-1","startedAt":%s,"status":"running"}}\n' \
  "$BD_LIVE" "$bddir_state" "$(( $(date +%s%3N) - 5 * 60 * 1000 ))" \
  "$BD_LIVE2" "$bddir_state" "$(( $(date +%s%3N) - 5 * 60 * 1000 ))" >"$bddir_state/dispatch.json"
board MULTIPI_BOARD_CHILD_BOUND_MIN=60
expect "board rc 0: two young children" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qE "in-flight: 2/2 implementers — #88 \([0-9]+m\), #1 \([0-9]+m\)" && \
  pass "board: the census counts two implementers at capacity" || fail "board census: $(grep -F in-flight <<<"$BOARD_OUT" || echo '<none>')"
echo "$BOARD_OUT" | grep -qE "#1  \[dl/in-progress\] In-flight ticket  \(running [0-9]+m\)" && \
  pass "board: the SECOND child's in-progress annotation is found mid-line" || \
  fail "board in-progress line: $(grep -F in-progress <<<"$BOARD_OUT" || echo '<none>')"
kill "$BD_LIVE2" 2>/dev/null || true
wait "$BD_LIVE2" 2>/dev/null || true
rm -f "$bddir_state/dispatch.json"

# (e2b) the census capacity follows implementers.max when set (#287): heavy.slots stays
#      the machine-wide heavy-job limit; the board's denominator is the implementer capacity.
sleep 60 & BD_LIVE3=$!
printf '{"base_branch":"main","heavy":{"slots":2},"implementers":{"max":5}}' >"$bdbase/implementers-config.json"
printf '{"91":{"pid":%s,"role":"implementer","worktree":"%s/wt-91","startedAt":%s,"status":"running"}}\n' \
  "$BD_LIVE3" "$bddir_state" "$(( $(date +%s%3N) - 5 * 60 * 1000 ))" >"$bddir_state/dispatch.json"
board MULTIPI_CONFIG="$bdbase/implementers-config.json" MULTIPI_BOARD_CHILD_BOUND_MIN=60
expect "board rc 0: the implementers.max census alone needs no human" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qE "in-flight: 1/5 implementers — #91 \([0-9]+m\)" && \
  pass "board: the census capacity follows implementers.max (5), not heavy.slots (2)" || \
  fail "board implementers.max: $(grep -F in-flight <<<"$BOARD_OUT" || echo '<none>')"
rm -f "$bddir_state/dispatch.json" "$bdbase/implementers-config.json"
kill "$BD_LIVE3" 2>/dev/null || true
wait "$BD_LIVE3" 2>/dev/null || true

# (e3) over-budget reports (ticket #208): the per-role count line from a seeded state
#      file. An explicit prose.report_words map REPLACES the default; a role the map does
#      not name has no budget; suppressed at zero, under `prose: false` and under an
#      absent or null block (#417: the off default grants no budget); the rc
#      contract is untouched.
BDGH="$bdbase/gh-budget"; mkdir -p "$BDGH"
printf '{"base_branch":"main","prose":{"report_words":{"implementer":10,"verifier":5}}}' >"$bdbase/budget-config.json"
printf '{"81":{"pid":1,"role":"implementer","worktree":"%s/wt-81","startedAt":1,"status":"done","endedAt":2,"reportWords":50},"82":{"pid":1,"role":"implementer","worktree":"%s/wt-82","startedAt":1,"status":"done","endedAt":2,"reportWords":11},"83":{"pid":1,"role":"verifier","worktree":"%s/wt-83","startedAt":1,"status":"done","endedAt":2,"reportWords":3},"84":{"pid":1,"role":"analyst","worktree":"%s/wt-84","startedAt":1,"status":"done","endedAt":2,"reportWords":9999}}' \
  "$bddir_state" "$bddir_state" "$bddir_state" "$bddir_state" >"$bddir_state/dispatch.json"
board MULTIPI_CONFIG="$bdbase/budget-config.json"
expect "board rc 0: over-budget reports alone need no human" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qxF "over-budget reports: 2 implementers" && \
  pass "board: the per-role count (explicit map; the unnamed analyst has no budget, the in-budget verifier does not count)" || \
  fail "board over-budget: $(grep -F over-budget <<<"$BOARD_OUT" || echo '<none>')"
board MULTIPI_CONFIG="$bdbase/budget-config.json" MULTIPI_NO_JQ=1
echo "$BOARD_OUT" | grep -qxF "over-budget reports: 2 implementers" && \
  pass "board: the python fallback backend renders the same count" || \
  fail "board over-budget (python): $(grep -F over-budget <<<"$BOARD_OUT" || echo '<none>')"
# #417: an absent prose block is OFF and grants NO budget. Stale counts from before the
# flip must never flag on an upgraded project. The board reads the RAW config. A missing
# or non-object prose value reads as {} budgets, mirroring the parsed config. Both
# backends carry the rule, so both legs pin them.
printf '{"base_branch":"main"}' >"$bdbase/budget-config.json"
printf '{"85":{"pid":1,"role":"implementer","worktree":"%s/wt-85","startedAt":1,"status":"done","endedAt":2,"reportWords":500},"86":{"pid":1,"role":"analyst","worktree":"%s/wt-86","startedAt":1,"status":"done","endedAt":2,"reportWords":800}}' \
  "$bddir_state" "$bddir_state" >"$bddir_state/dispatch.json"
board MULTIPI_CONFIG="$bdbase/budget-config.json"
echo "$BOARD_OUT" | grep -qF "over-budget reports" && \
  fail "board: an absent prose block grants no budget (#417)" || \
  pass "board: an absent prose block suppresses the line even with stale over-count entries"
board MULTIPI_CONFIG="$bdbase/budget-config.json" MULTIPI_NO_JQ=1
echo "$BOARD_OUT" | grep -qF "over-budget reports" && \
  fail "board (python): an absent prose block grants no budget (#417)" || \
  pass "board (python): the absent block reads as {} budgets too — the backends agree"
# A null prose block reads as OFF everywhere: the TS parse, the raw shell readers (the
# agreement pin lives in config.test.ts) and the board's budget display alike.
printf '{"base_branch":"main","prose":null}' >"$bdbase/budget-config.json"
board MULTIPI_CONFIG="$bdbase/budget-config.json"
echo "$BOARD_OUT" | grep -qF "over-budget reports" && \
  fail "board: a null prose block grants no budget (#417)" || \
  pass "board: a null prose block suppresses the count line"
board MULTIPI_CONFIG="$bdbase/budget-config.json" MULTIPI_NO_JQ=1
echo "$BOARD_OUT" | grep -qF "over-budget reports" && \
  fail "board (python): a null prose block grants no budget (#417)" || \
  pass "board (python): a null prose block suppresses the count line"
# Suppressed at zero: an all-in-budget history carries no line.
printf '{"base_branch":"main","prose":{"report_words":{"implementer":10,"verifier":5}}}' >"$bdbase/budget-config.json"
printf '{"87":{"pid":1,"role":"implementer","worktree":"%s/wt-87","startedAt":1,"status":"done","endedAt":2,"reportWords":9},"88":{"pid":1,"role":"verifier","worktree":"%s/wt-88","startedAt":1,"status":"done","endedAt":2,"reportWords":4}}' \
  "$bddir_state" "$bddir_state" >"$bddir_state/dispatch.json"
board MULTIPI_CONFIG="$bdbase/budget-config.json"
echo "$BOARD_OUT" | grep -qF "over-budget reports" && \
  fail "board: an all-in-budget history suppresses the count line" || pass "board: the count line is suppressed at zero"
# `prose: false` covers every part of the spec (DECISIONS 2026-12-15, #208 the count).
# The off-switch grants NO budget, so even an over-count history renders no line.
# Mutation-tested: dropping the prose-false branch in obrows turns this leg red.
printf '{"base_branch":"main","prose":false}' >"$bdbase/budget-config.json"
printf '{"89":{"pid":1,"role":"implementer","worktree":"%s/wt-89","startedAt":1,"status":"done","endedAt":2,"reportWords":9999}}' \
  "$bddir_state" >"$bddir_state/dispatch.json"
board MULTIPI_CONFIG="$bdbase/budget-config.json"
echo "$BOARD_OUT" | grep -qF "over-budget reports" && \
  fail "board: prose false suppresses the over-budget line even with an over-count entry" || \
  pass "board: prose false suppresses the count line with an over-budget entry present"
rm -f "$bddir_state/dispatch.json" "$bdbase/budget-config.json"

# (e5) the spec ledger surface (ticket #193): docs.prd set + a parseable ledger on disk
#      renders the per-section done/merged state and the gap count beside the tickets;
#      an absent ledger reads "not seeded yet" (the normal phase-0 state); an unparseable
#      one draws the parser's line-naming warning; docs.prd unset keeps the surface silent.
#      The rc contract is untouched by all of it — a red gate still drives rc 2 beside it.
BDGH="$bdbase/gh-ledger"; mkdir -p "$BDGH"
printf '{"base_branch":"main","docs":{"prd":["PRD.md"],"ledger":"docs/PROGRESS.md"}}' >"$bdbase/ledger-config.json"
mkdir -p "$work/project/docs"
cat >"$work/project/docs/PROGRESS.md" <<'LEDGER_EOF'
# Progress — PRD.md
<!-- multipi:ledger prd=PRD.md -->

## World generation
- [x] Terrain is generated from a seed — #12
- [ ] Caves appear below layer 10 — #13
- [ ] Ores are placed by depth

### Water
- [ ] Lakes form in low terrain — #15

## Inventory
- [ ] Items stack to 64 — #14
- [ ] (new) Sort the inventory by type

## Out of scope
- Multiplayer — PRD §9 "Future"
LEDGER_EOF
board MULTIPI_CONFIG="$bdbase/ledger-config.json"
expect "board rc 0: the ledger line alone needs no human" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qxF "ledger: docs/PROGRESS.md — gaps: 2" && \
  pass "board: the ledger line carries the path and the gap count" || \
  fail "board ledger: $(grep -F ledger <<<"$BOARD_OUT" || echo '<none>')"
echo "$BOARD_OUT" | grep -qxF "  World generation: 1/3 merged" && \
  pass "board: a partially merged section renders n/m merged" || \
  fail "board ledger sections: $(grep -E 'merged|done' <<<"$BOARD_OUT" || echo '<none>')"
echo "$BOARD_OUT" | grep -qxF "  Water: 0/1 merged" && \
  pass "board: the ### subsection renders its own state" || fail "board ledger subsection"
echo "$BOARD_OUT" | grep -qxF "  Inventory: 0/2 merged" && \
  pass "board: the gap-only section renders 0/m merged" || fail "board ledger inventory"
echo "$BOARD_OUT" | grep -qF "Out of scope" && \
  fail "board: the note-only section carries no state line" || pass "board: the note-only section stays out"
# A fully merged section renders done (the mutation arm: a done section downgraded to
# 2/2 merged by losing its done branch turns this leg red).
printf '## Engine\n- [x] Core runs — #1\n- [x] Core is tested — #2\n' >"$work/project/docs/PROGRESS.md"
board MULTIPI_CONFIG="$bdbase/ledger-config.json"
echo "$BOARD_OUT" | grep -qxF "  Engine: done" && \
  pass "board: a fully merged section renders done" || fail "board ledger done: $(grep -E 'Engine' <<<"$BOARD_OUT" || echo '<none>')"
# The python fallback backend agrees (the ledger parse is awk; the config read has both arms).
printf '# Progress — PRD.md\n<!-- multipi:ledger prd=PRD.md -->\n\n## World generation\n- [x] Terrain is generated from a seed — #12\n- [ ] Caves appear below layer 10 — #13\n- [ ] Ores are placed by depth\n' >"$work/project/docs/PROGRESS.md"
board MULTIPI_CONFIG="$bdbase/ledger-config.json" MULTIPI_NO_JQ=1
echo "$BOARD_OUT" | grep -qxF "ledger: docs/PROGRESS.md — gaps: 1" && \
  pass "board: the python fallback backend renders the same ledger line" || \
  fail "board ledger (python): $(grep -F ledger <<<"$BOARD_OUT" || echo '<none>')"
# The rc contract is untouched: a red gate still drives rc 2 with the ledger rendered.
printf 'result=red ts=%s detail=unit logdir=%s\n' "$(date +%s%3N)" "$bddir_state/logs" >"$bddir_state/gate-last.txt"
board MULTIPI_CONFIG="$bdbase/ledger-config.json"
expect "board rc 2: a red gate still drives rc 2 beside the ledger" "2" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qxF "ledger: docs/PROGRESS.md — gaps: 1" && \
  pass "board: the ledger renders beside the red gate" || fail "board ledger under red gate"
rm -f "$bddir_state/gate-last.txt"
# Degradations: absent (phase 0) and unparseable — both rc 0, one line each.
rm -f "$work/project/docs/PROGRESS.md"
board MULTIPI_CONFIG="$bdbase/ledger-config.json"
expect "board rc 0: an absent ledger degrades to a note" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qF "ledger: docs/PROGRESS.md — not seeded yet" && \
  pass "board: an absent ledger reads as not seeded yet" || \
  fail "board ledger absent: $(grep -F ledger <<<"$BOARD_OUT" || echo '<none>')"
printf 'prose only, no ledger structure\n' >"$work/project/docs/PROGRESS.md"
board MULTIPI_CONFIG="$bdbase/ledger-config.json"
expect "board rc 0: an unparseable ledger degrades to the parser warning" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qE "ledger: docs/PROGRESS\.md — unparseable at line 1:" && \
  pass "board: an unparseable ledger names the line" || \
  fail "board ledger malformed: $(grep -F ledger <<<"$BOARD_OUT" || echo '<none>')"
# docs.prd unset: the feature is dormant — no ledger line at all.
printf '{"base_branch":"main"}' >"$bdbase/ledger-config.json"
board MULTIPI_CONFIG="$bdbase/ledger-config.json"
echo "$BOARD_OUT" | grep -qF "ledger:" && \
  fail "board: docs.prd unset keeps the ledger surface silent" || pass "board: docs.prd unset renders no ledger line"
rm -f "$work/project/docs/PROGRESS.md" "$bdbase/ledger-config.json"

# (f) rc 1: a dl/blocked ticket renders FIRST with its question; the summary counts;
#     in-review gets its PR + head annotation; gated gets the mergeable note.
BDGH="$bdbase/gh-block"; mkdir -p "$BDGH"
FAKE_GH_DIR="$BDGH" gh issue create "Blocked ticket needs a call" "An implementer report with an open question.

## Questions
Should the loop keep or delete the old snapshots?" >/dev/null
FAKE_GH_DIR="$BDGH" gh issue create "Parser fix" "body two" >/dev/null
FAKE_GH_DIR="$BDGH" gh issue create "Gated and ready" "body three" >/dev/null
FAKE_GH_DIR="$BDGH" gh issue edit 1 --add-label dl/blocked >/dev/null
FAKE_GH_DIR="$BDGH" gh issue edit 2 --add-label dl/in-review >/dev/null
FAKE_GH_DIR="$BDGH" gh issue edit 3 --add-label dl/gated >/dev/null
# Ticket 2's PR branch — plus a DECOY branch of the same ticket with NO PR: the annotation
# must follow the branch that carries the open PR, not the alphabetical winner.
git -C "$work/project" branch -q feat/2-open origin/main && git -C "$work/project" push -q origin feat/2-open
git -C "$work/project" branch -q feat/2-parser origin/main && git -C "$work/project" push -q origin feat/2-parser
FAKE_GH_DIR="$BDGH" gh pr create --head feat/2-parser --title "feat: parser (2)" >/dev/null
# A dispatch record for the blocked ticket whose WORKTREE MTIME carries the blocked age.
printf '{"1":{"pid":1,"role":"implementer","worktree":"%s/wt1","startedAt":1,"status":"blocked"}}\n' "$bddir_state" >"$bddir_state/dispatch.json"
mkdir -p "$bddir_state/wt1" && : >"$bddir_state/wt1/anchor"
touch -d '2 days ago' "$bddir_state/wt1"
touch -d '2 days ago' "$bddir_state/wt1/anchor"
board
expect "board rc 1: a dl/blocked ticket is the bottleneck" "1" "$BOARD_RC"
ln_blocked=$(grep -nF "[dl/blocked]" <<<"$BOARD_OUT" | head -1 | cut -d: -f1)
ln_review=$(grep -nF "[dl/in-review]" <<<"$BOARD_OUT" | head -1 | cut -d: -f1)
[ -n "$ln_blocked" ] && [ -n "$ln_review" ] && [ "$ln_blocked" -lt "$ln_review" ] && \
  pass "board: the blocked ticket renders BEFORE the in-review one" || \
  fail "board ordering (blocked line ${ln_blocked:-?} vs review line ${ln_review:-?}): $(grep -E '^  #' <<<"$BOARD_OUT")"
echo "$BOARD_OUT" | grep -qF "tickets: 3 open" && \
  pass "board: the summary counts the open tickets" || fail "board summary: $(grep -F tickets <<<"$BOARD_OUT")"
echo "$BOARD_OUT" | grep -qF "1 awaiting YOUR decision, 1 in review, 1 gated" && \
  pass "board: the summary names blocked/in-review/gated" || fail "board summary: $(grep -F tickets <<<"$BOARD_OUT")"
echo "$BOARD_OUT" | grep -qF "└─ Q: Should the loop keep or delete the old snapshots?" && \
  pass "board: the blocked ticket carries its blocking question (from the body)" || \
  fail "board Q line: $(grep -F 'Q:' <<<"$BOARD_OUT" || echo '<none>')"
echo "$BOARD_OUT" | grep -qE "#2  \[dl/in-review\] Parser fix  \(PR #100, head " && \
  pass "board: the in-review ticket carries PR number + head (from the PR-bearing branch)" || \
  fail "board review line: $(grep -F 'in-review' <<<"$BOARD_OUT")"
echo "$BOARD_OUT" | grep -qF "(gate green — mergeable)" && \
  pass "board: the gated ticket notes mergeable" || fail "board gated line: $(grep -F 'gated' <<<"$BOARD_OUT")"
echo "$BOARD_OUT" | grep -qF "blocked age: #1 blocked 2d" && \
  pass "board: the blocked age is human (worktree mtime)" || fail "board blocked age: $(grep -F 'blocked age' <<<"$BOARD_OUT" || echo '<none>')"
# The question travels as a COMMENT too — a newer comment supersedes the body.
FAKE_GH_DIR="$BDGH" gh issue comment 1 --body "## Questions
Is the bound of 480 minutes right?" >/dev/null
board
expect "board rc 1 unchanged with the question moved to a comment" "1" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qF "└─ Q: Is the bound of 480 minutes right?" && \
  pass "board: the blocking question prefers the comment over the body" || \
  fail "board Q comment: $(grep -F 'Q:' <<<"$BOARD_OUT")"

# Ticket #183: a LATER comment with no question does not hide the question.
FAKE_GH_DIR="$BDGH" gh issue comment 1 --body "Orchestrator note: parked until the operator answers." >/dev/null
board
echo "$BOARD_OUT" | grep -qF "└─ Q: Is the bound of 480 minutes right?" && \
  pass "board (#183): a newer comment with no question does not hide the question of an older comment" || \
  fail "board Q thread: $(grep -F 'Q:' <<<"$BOARD_OUT" || echo '<none>')"
# The thread reader itself (the board and the watcher share it).
qthread() { bash -c '. "$1/scripts/lib/common.sh"; dl_blocked_question_thread "$2" "$3"' _ "$plugin" "$1" "$2"; }
expect "question thread (#183): the body question shows under a newer comment with no question" \
  "Keep the cache?" \
  "$(qthread '{"comments":[{"body":"A note. No question here."}]}' "$(printf 'Report.\n\n## Questions\nKeep the cache?')")"
expect "question thread (#183): two comments with a marker — the newer one wins" \
  "Second question?" \
  "$(qthread '{"comments":[{"body":"## Questions\nFirst question?"},{"body":"STATUS: BLOCKED — Second question?"}]}' "Body.")"
expect "question thread (#183): a newer plain '?' line does not hide an older marked question" \
  "Which port is correct?" \
  "$(qthread '{"comments":[{"body":"## Questions\nWhich port is correct?"},{"body":"Any news?"}]}' "Body.")"
expect "question thread (#183): no marker in any text — the newest line ending in '?' wins" \
  "Newer plain?" \
  "$(qthread '{"comments":[{"body":"Older plain?"},{"body":"Newer plain?"}]}' "Body?")"
expect "question thread (#183): no question in any text" \
  "(no question found in issue)" \
  "$(qthread '{"comments":[{"body":"A note."}]}' "A body.")"
expect "question thread (#183): no comment view (gh down) — the body decides" \
  "Body question?" "$(qthread '' "Body question?")"

# (g) precedence: blocked AND a red last gate ⇒ rc 2 (the red pipeline shadows the waiting)
printf 'result=red ts=%s detail=smoke logdir=%s\n' "$GLTS" "$bddir_state/logs" >"$bddir_state/gate-last.txt"
board
expect "board rc 2: a red gate shadows the blocked ticket (precedence 2 > 1)" "2" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qF "[dl/blocked]" && \
  pass "board: the blocked ticket still renders under rc 2" || fail "board: blocked line missing under rc 2"
rm -f "$bddir_state/gate-last.txt" "$bddir_state/dispatch.json"

# (h) graceful degradation: gh unauthenticated ⇒ LOCAL-ONLY, still rendered, never hard-fail
printf '#!/bin/sh\nexit 1\n' >"$bdbase/noxbin/gh"
chmod +x "$bdbase/noxbin/gh"
BDGH="$bdbase/gh-2"; mkdir -p "$BDGH"
board PATH="$bdbase/noxbin:$PATH"
expect "board rc 0: an unreachable gh is degraded, not fatal (nothing else needs the human)" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qF "gh unavailable" && \
  pass "board: the degraded render SAYS gh is unavailable" || fail "board degraded: $(head -3 <<<"$BOARD_OUT")"
echo "$BOARD_OUT" | grep -qF "in-flight: none" && echo "$BOARD_OUT" | grep -qF "gate: never run" && \
  pass "board: local facts (state, gate) still render when gh is down" || fail "board degraded locals: $BOARD_OUT"
rm -f "$bdbase/noxbin/gh"

# (i) corrupt dispatch state fails SOFT (the state file's own contract: history is lossy)
BDGH="$bdbase/gh-3"; mkdir -p "$BDGH"
printf 'not json at all\n' >"$bddir_state/dispatch.json"
board
expect "board rc 0: a corrupt dispatch.json degrades to no in-flight" "0" "$BOARD_RC"
echo "$BOARD_OUT" | grep -qF "in-flight: none" && \
  pass "board: the corrupt state reads as empty, not an error" || fail "board corrupt state: $BOARD_OUT"

rm -f "$bddir_state/dispatch.json"
rm -rf "$bdbase"
kill "$BD_LIVE" 2>/dev/null || true
wait "$BD_LIVE" 2>/dev/null || true

# Teardown: the decoy branches belong to this section only.
git -C "$work/project" push -q origin :feat/2-open :feat/2-parser 2>/dev/null || true
git -C "$work/project" branch -q -D feat/2-open feat/2-parser 2>/dev/null || true

# --- declared orchestrator holds (ticket #164): the stop-gate cycle + the board surface --
# The 2026-12-05 oneshot shape, end to end: the orchestrator legitimately withholds a
# startable hot-file ticket behind a blocker child; the gate settles ONCE (one
# informational line), and the moment the blocker's entry turns terminal the hold
# auto-expires and the nudge returns the SAME turn. Its OWN clean fixture repo (later
# sections leave untracked .pi//scripts/ in $work/project — the dirty clause would
# otherwise fire), own state home and tracker.
HOLDBASE="$work/hold"
HOLD_HOME="$HOLDBASE/home"
HOLD_GH="$HOLDBASE/gh"
HOLD_REPO="$HOLDBASE/repo"
HOLD_STATE="$HOLD_HOME/repo"   # resolveState keys on the repo basename ("repo")
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP hold section (node not found; evaluateSettle cannot be driven)"
else
  mkdir -p "$HOLD_STATE" "$HOLD_GH"
  git clone -q "$work/origin.git" "$HOLD_REPO"
  printf '{"base_branch":"main","fast_check":"true"}\n' >"$HOLD_REPO/.devloop.json"
  git -C "$HOLD_REPO" add .devloop.json &&
    git -C "$HOLD_REPO" -c user.email=smoke@test -c user.name=smoke commit -q -m "chore: hold fixture" &&
    pass "hold precondition: a clean fixture repo with a passing fast check" ||
    fail "hold precondition: the fixture repo did not commit"
  # The blocker is a REAL open ticket (the board's closed-blocker rule reads the tracker);
  # the held ticket is the second one.
  HOLD_B=$(cd "$HOLD_REPO" && FAKE_GH_DIR="$HOLD_GH" gh issue create "Blocker child" "the hold waits on this"); HOLD_B=${HOLD_B##*/}
  HOLD_N=$(cd "$HOLD_REPO" && FAKE_GH_DIR="$HOLD_GH" gh issue create "Hot-file hold target" "held behind the blocker"); HOLD_N=${HOLD_N##*/}
  holdplant() { # holdplant BLOCKER_STATUS HELD_AGO_MS [BLOCKER] — dispatch entry + hold registry
    local st=$1 ago=$2 blk=${3:-$HOLD_B}
    printf '{"%s":{"pid":%s,"role":"implementer","worktree":"%s/wt-%s","startedAt":%s,"status":"%s"}}\n' \
      "$blk" "$$" "$HOLD_STATE" "$HOLD_B" $(( $(date +%s%3N) - 600000 )) "$st" >"$HOLD_STATE/dispatch.json"
    printf '[{"tickets":[%s],"reason":"same-hot-file behind #%s","heldAt":%s,"blocker":%s}]\n' \
      "$HOLD_N" "$blk" $(( $(date +%s%3N) - ${ago:-0} )) "$blk" >"$HOLD_STATE/loop-holds.json"
  }
  holdsettle() { # holdsettle — evaluateSettle on the fixture repo, stdout+stderr (the info line rides stderr)
    # Hermetic: the runner may be a loop child — its env markers must not leak in; the
    # settle gate is orchestrator-only (#472).
    (cd "$HOLD_REPO" && env -u MULTIPI_CHILD -u MULTIPI_CHILD_ROLE \
      MULTIPI_HOME="$HOLD_HOME" FAKE_GH_DIR="$HOLD_GH" \
      MULTIPI_PLUGIN_DIR="$plugin" node --input-type=module -e '
const { evaluateSettle } = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/src/tools.ts");
const d = await evaluateSettle(process.cwd());
if (!d) console.log("SETTLE=pass");
else { console.log("SETTLE=block"); console.log(d.entries[0].content); }
' 2>&1)
  }
  holdboard() { # holdboard [nojq] — the board over the same fixture state; sets HOLD_BOARD_OUT/HOLD_BOARD_RC
    local nj=${1:-}
    HOLD_BOARD_OUT=$(cd "$HOLD_REPO" && env ${nj:+MULTIPI_NO_JQ=1} MULTIPI_HOME="$HOLD_HOME" FAKE_GH_DIR="$HOLD_GH" \
      bash "$plugin/scripts/multipi-board.sh" 2>&1)
    HOLD_BOARD_RC=$?
  }
  # 1) The declared hold withholds: the gate settles with ONE informational line.
  holdplant running 0
  holdsettle >"$HOLDBASE/s1.out"
  grep -qF "SETTLE=pass" "$HOLDBASE/s1.out" && \
    pass "hold gate: a declared hold settles the session — no repeat nudge (the #164 defect)" || \
    fail "hold settle: $(cat "$HOLDBASE/s1.out")"
  grep -qF "held" "$HOLDBASE/s1.out" && grep -qF "settling" "$HOLDBASE/s1.out" && \
    grep -qF "#$HOLD_N" "$HOLDBASE/s1.out" && grep -qF "same-hot-file behind #$HOLD_B" "$HOLDBASE/s1.out" && \
    pass "hold gate: the settle carries ONE held info line naming the ticket and the reason" || \
    fail "hold info line: $(cat "$HOLDBASE/s1.out")"
  # 2) The blocker's child turns terminal: the hold auto-expires, the nudge returns same turn.
  holdplant "done" 0
  holdsettle >"$HOLDBASE/s2.out"
  grep -qF "SETTLE=block" "$HOLDBASE/s2.out" && grep -qF "startable" "$HOLDBASE/s2.out" && \
    grep -qF "#$HOLD_N" "$HOLDBASE/s2.out" && \
    pass "hold gate: the terminal blocker expires the hold — the startable nudge returns the same turn (anti-masking)" || \
    fail "hold expiry: $(cat "$HOLDBASE/s2.out")"
  # 3) The board surfaces the active hold with its reason and age.
  holdplant running $(( 2 * 3600 * 1000 ))
  holdboard
  expect "board rc 0: an active hold alone needs no human (the rc contract is untouched)" "0" "$HOLD_BOARD_RC"
  # Slack: the board's `now` is captured AFTER the fixture write, so the age sinks a hair
  # below 2h (1h59m) — the same slack the other age pins carry; the match is [12]h.
  echo "$HOLD_BOARD_OUT" | grep -qE "holds: #$HOLD_N held [12]h.*same-hot-file behind #$HOLD_B \(blocker #$HOLD_B\)" && \
    pass "board: the active hold renders with ticket, age and reason" || \
    fail "board hold line: $(grep -F holds <<<"$HOLD_BOARD_OUT" || echo '<none>')"
  # 4) An aged hold (past MULTIPI_BOARD_HOLD_MS) renders as a question line.
  holdplant running $(( 6 * 3600 * 1000 ))
  holdboard
  expect "board rc 0: an aged hold still needs no human (visibility, not a gate)" "0" "$HOLD_BOARD_RC"
  echo "$HOLD_BOARD_OUT" | grep -qF "└─ Q: HOLD #$HOLD_N" && \
    pass "board: a hold older than MULTIPI_BOARD_HOLD_MS renders as a Q: HOLD line" || \
    fail "board stale hold: $(grep -F -e holds -e Q: <<<"$HOLD_BOARD_OUT")"
  # 5) The terminal blocker takes the hold OFF the board too (the same expiry rule).
  holdplant "done" $(( 6 * 3600 * 1000 ))
  holdboard
  if ! echo "$HOLD_BOARD_OUT" | grep -qF "holds:"; then
    pass "board: an expired hold (terminal blocker) does not render"
  else
    fail "board expired hold: $(grep -F holds <<<"$HOLD_BOARD_OUT")"
  fi
  # 5b) ticket #184: a hold `until: closed` stays on the board when the blocker's child
  # entry is terminal (jq and no-jq readers agree).
  holdplant "done" $(( 6 * 3600 * 1000 ))
  sed -i 's/}]$/,"until":"closed"}]/' "$HOLD_STATE/loop-holds.json"
  for nj in "" nojq; do
    holdboard $nj
    echo "$HOLD_BOARD_OUT" | grep -qE "holds: #$HOLD_N held .*\(blocker #$HOLD_B, until it is closed\)" && \
      pass "board (#184${nj:+, no jq}): a hold until closed renders with a terminal blocker entry" || \
      fail "board until-closed hold${nj:+ (no jq)}: $(grep -F -e holds -e Q: <<<"$HOLD_BOARD_OUT" || echo '<none>')"
  done
  sed -i 's/"until":"closed"/"until":"never"/' "$HOLD_STATE/loop-holds.json"
  holdboard
  if ! echo "$HOLD_BOARD_OUT" | grep -qF "holds:"; then
    pass "board (#184): a hold with an unknown until value is malformed and does not render"
  else
    fail "board malformed until: $(grep -F holds <<<"$HOLD_BOARD_OUT")"
  fi
  # 6) UNTRACKED blocker (review round 1 MUST FIX 1): a typo'd/deleted blocker, or a PR
  # number written as an issue number, is ABSENT from the open-issue list — and that set
  # is {closed} ∪ {untracked}. The gate expires only on positive closed knowledge, so the
  # hold stays ACTIVE there; the board must agree (an aged untracked-blocker hold renders,
  # Q: HOLD included — it is the only visible surface of a gate-settled hold).
  holdplant running $(( 6 * 3600 * 1000 )) 9999
  holdboard
  expect "board rc 0: an untracked blocker is not a human question (visibility, not a gate)" "0" "$HOLD_BOARD_RC"
  # Same slack as pin 3: the board's `now` sinks the age a hair below 6h.
  echo "$HOLD_BOARD_OUT" | grep -qE "holds: #$HOLD_N held [567]h.*same-hot-file behind #9999 \(blocker #9999\)" && \
    pass "board: an aged hold on an UNTRACKED blocker still renders (no closed-knowledge forgery)" || \
    fail "board untracked blocker: $(grep -F -e holds -e Q: <<<"$HOLD_BOARD_OUT")"
  echo "$HOLD_BOARD_OUT" | grep -qF "└─ Q: HOLD #$HOLD_N" && \
    pass "board: the untracked-blocker hold renders the aged Q: HOLD line (the anti-masking backstop)" || \
    fail "board untracked Q line: $(grep -F Q: <<<"$HOLD_BOARD_OUT")"
  # 7) POSITIVE closed knowledge expires the hold (the gate's expiry route, mirrored):
  # the blocker closes on the tracker while its dispatch entry still reads running.
  HOLD_C=$(cd "$HOLD_REPO" && FAKE_GH_DIR="$HOLD_GH" gh issue create "Will-close blocker" "closes while the hold stands"); HOLD_C=${HOLD_C##*/}
  holdplant running $(( 6 * 3600 * 1000 )) "$HOLD_C"
  (cd "$HOLD_REPO" && FAKE_GH_DIR="$HOLD_GH" gh issue close "$HOLD_C") >/dev/null
  holdboard
  if ! echo "$HOLD_BOARD_OUT" | grep -qF "holds:"; then
    pass "board: a positively-CLOSED blocker expires the hold even while its dispatch entry reads running"
  else
    fail "board closed blocker: $(grep -F holds <<<"$HOLD_BOARD_OUT")"
  fi
  # 8) Backend parity (review round 1 SHOULD FIX 1): both backends apply the GATE's exact
  # validity rule — a negative/float ticket refuses the entry WHOLESALE (the jq backend
  # once rendered `#-1, #2.5` the gate refuses) — so the board can never disagree with
  # the gate, or with itself, about what a hold is.
  printf '[{"tickets":[-1,2.5],"reason":"bad","heldAt":%s,"blocker":1},{"tickets":[%s],"reason":"ghost-serialised","heldAt":%s,"blocker":9999}]\n' \
    "$(date +%s%3N)" "$HOLD_N" $(( $(date +%s%3N) - 6 * 3600 * 1000 )) >"$HOLD_STATE/loop-holds.json"
  for bh_nj in "" 1; do
    holdboard "${bh_nj:+x}"
    bh_be=$([ -z "$bh_nj" ] && echo jq || echo python)
    expect "board ($bh_be backend): a refused hold entry (negative/float tickets) leaves exactly the valid one" "1" \
      "$(grep -c '^holds: ' <<<"$HOLD_BOARD_OUT")"
    if echo "$HOLD_BOARD_OUT" | grep -qF -e "#-1" -e "2.5"; then
      fail "board ($bh_be backend): a phantom field rendered from a refused entry"
    else
      pass "board ($bh_be backend): no phantom field leaks from a refused entry"
    fi
  done
  rm -rf "$HOLDBASE"
fi

# --- TRAIN state (ticket #176): stale-nudge suppression across the gate-red/fix/regate shape --
# The 2026-12-05 shape, end to end: a branch rode a train through gate-RED → fix → re-gate
# while its review verdict was already APPROVE, and the stop-gate kept emitting "N delivered
# branch(es) await the reviewer" — the gate's per-ticket view had no representation of the
# train state. A branch whose latest review verdict is APPROVE, or which rides the current/
# last train record, is IN THE GATE PIPELINE: the review clause stops claiming it and the
# settle passes with ONE informational line (the #164 held-line pattern). Its OWN fixture repo
# (same isolation reasoning as the hold section), own state home and tracker.
TRBASE="$work/train176"
TR_HOME="$TRBASE/home"
TR_GH="$TRBASE/gh"
TR_REPO="$TRBASE/repo"
TR_STATE="$TR_HOME/repo"   # resolveState keys on the repo basename ("repo")
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP train-state section (node not found; evaluateSettle cannot be driven)"
else
  mkdir -p "$TR_STATE/reports" "$TR_GH"
  git clone -q "$work/origin.git" "$TR_REPO"
  # Spacing off (nudge_interval_ms 0, #472): s4 re-fires the SAME review clause key as s1
  # inside the window — this section pins clause membership, not timing.
  printf '{"base_branch":"main","fast_check":"true","stop_gate":{"nudge_interval_ms":0}}\n' >"$TR_REPO/.devloop.json"
  git -C "$TR_REPO" add .devloop.json &&
    git -C "$TR_REPO" -c user.email=smoke@test -c user.name=smoke commit -q -m "chore: train-state fixture" &&
    pass "train-state precondition: a clean fixture repo with a passing fast check" ||
    fail "train-state precondition: the fixture repo did not commit"
  # One delivered ticket — the branch that rides the train.
  TR_N=$(cd "$TR_REPO" && FAKE_GH_DIR="$TR_GH" gh issue create "Rides the train" "delivered, review landed"); TR_N=${TR_N##*/}
  TR_BRANCH="feat/$TR_N-train-rider"
  tr_plant() { # tr_plant [REPORT_VERDICT] — the delivered dispatch entry + clean train artifacts [+ a review report]
    printf '{"%s":{"pid":%s,"role":"implementer","worktree":"%s/wt-%s","startedAt":%s,"status":"done"}}\n' \
      "$TR_N" "$$" "$TR_STATE" "$TR_N" "$(date +%s%3N)" >"$TR_STATE/dispatch.json"
    rm -f "$TR_STATE/gate-last.txt" "$TR_STATE/train-green.txt" "$TR_STATE/reports/review-$TR_N.md"
    if [ -n "${1:-}" ]; then
      printf 'review report\nVERDICT: %s\n' "$1" >"$TR_STATE/reports/review-$TR_N.md"
    fi
    return 0
  }
  tr_records() { # tr_records RESULT BRANCHES — the last-gate artifact exactly as gate-train.sh writes it
    printf 'result=%s ts=%s detail=%s logdir=%s branches=%s\n' "$1" "$(date +%s%3N)" "$([ "$1" = red ] && echo chk || echo -)" "-" "$2" >"$TR_STATE/gate-last.txt"
  }
  tr_settle() { # tr_settle — evaluateSettle on the fixture repo; stdout+stderr (the info line rides stderr)
    # Hermetic: the runner may be a loop child — its env markers must not leak in; the
    # settle gate is orchestrator-only (#472).
    (cd "$TR_REPO" && env -u MULTIPI_CHILD -u MULTIPI_CHILD_ROLE \
      MULTIPI_HOME="$TR_HOME" FAKE_GH_DIR="$TR_GH" \
      MULTIPI_PLUGIN_DIR="$plugin" node --input-type=module -e '
const { evaluateSettle } = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/src/tools.ts");
const d = await evaluateSettle(process.cwd());
if (!d) console.log("SETTLE=pass");
else { console.log("SETTLE=block"); console.log(d.entries[0].content); }
' 2>&1)
  }
  tr_board() { # tr_board — the board over the same fixture state; sets TR_BOARD_OUT
    TR_BOARD_OUT=$(cd "$TR_REPO" && env MULTIPI_HOME="$TR_HOME" FAKE_GH_DIR="$TR_GH" \
      bash "$plugin/scripts/multipi-board.sh" 2>&1)
  }
  # 1) Control: no train artifacts — the delivered branch drives the review clause.
  tr_plant
  tr_settle >"$TRBASE/s1.out"
  grep -qF "SETTLE=block" "$TRBASE/s1.out" && grep -qF "await the reviewer" "$TRBASE/s1.out" && grep -qF "#$TR_N" "$TRBASE/s1.out" &&
    pass "train state: without pipeline facts the delivered branch still drives the review clause (control)" ||
    fail "train-state control: $(cat "$TRBASE/s1.out")"
  # 2) The RED train: the branch rides a red train record — the stale nudge is suppressed and
  #    the settle passes with ONE info line naming the ticket (the #176 defect).
  tr_plant
  tr_records red "$TR_BRANCH"
  tr_settle >"$TRBASE/s2.out"
  grep -qF "SETTLE=pass" "$TRBASE/s2.out" &&
    grep -qF "in gate pipeline" "$TRBASE/s2.out" && grep -qF "#$TR_N" "$TRBASE/s2.out" && grep -qF "settling" "$TRBASE/s2.out" &&
    pass "train state: a branch riding a RED train settles with ONE info line — no stale 'awaiting reviewer' nudge" ||
    fail "train-state red settle: $(cat "$TRBASE/s2.out")"
  # 3) The APPROVE ledger: no train artifacts, but the stored review verdict is APPROVE —
  #    the observed two-APPROVEs shape: the review landed, the label simply never moved.
  tr_plant APPROVE
  tr_settle >"$TRBASE/s3.out"
  grep -qF "SETTLE=pass" "$TRBASE/s3.out" && grep -qF "in gate pipeline" "$TRBASE/s3.out" && grep -qF "#$TR_N" "$TRBASE/s3.out" &&
    pass "train state: an APPROVE'd review lands the ticket in the pipeline — the settle carries the info line" ||
    fail "train-state approve settle: $(cat "$TRBASE/s3.out")"
  # 4) Anti-masking: an OUTSTANDING verdict (CHANGES REQUIRED) with no train record is not
  #    pipeline work — the review clause claims it the same turn.
  tr_plant "CHANGES REQUIRED"
  tr_settle >"$TRBASE/s4.out"
  grep -qF "SETTLE=block" "$TRBASE/s4.out" && grep -qF "await the reviewer" "$TRBASE/s4.out" &&
    pass "train state: an outstanding verdict with no train record drives the review clause (no permanent mask)" ||
    fail "train-state anti-masking: $(cat "$TRBASE/s4.out")"
  # 5) The board: the gate line names the train's branches and their stage (#176).
  tr_plant
  tr_records red "$TR_BRANCH"
  tr_board
  echo "$TR_BOARD_OUT" | grep -qF "train: $TR_BRANCH=red" &&
    pass "board: a red gate record renders the train stage line naming the branch" ||
    fail "board red train line: $(grep -F 'gate:' <<<"$TR_BOARD_OUT")"
  printf 'result=green ts=%s detail=- logdir=%s branches=%s\n' "$(date +%s%3N)" "$TR_STATE/logs" "$TR_BRANCH" >"$TR_STATE/gate-last.txt"
  printf '%s abc123 def456 merged\n' "$TR_BRANCH" >"$TR_STATE/train-green.txt"
  tr_board
  echo "$TR_BOARD_OUT" | grep -qF "train: $TR_BRANCH=merged" &&
    pass "board: a green train whose row is merged renders =merged" ||
    fail "board green train line: $(grep -F 'gate:' <<<"$TR_BOARD_OUT")"
  # 6) Post-merge staleness (review-176 round 2 should-fix): merge-train.sh deletes
  #    train-green.txt when the FULL merge completes, but the green gate-last.txt with its
  #    branches= field persists — the stage must still read =merged, not the stale =green.
  #    The branch is NOT on origin here (its remote ref never existed): merge-train.sh
  #    deletes the remote branch after the squash, so the absent ref IS the merged signal.
  rm -f "$TR_STATE/train-green.txt"
  tr_board
  echo "$TR_BOARD_OUT" | grep -qF "train: $TR_BRANCH=merged" &&
    pass "board: after the full merge deleted the train record the stage renders =merged, not stale =green" ||
    fail "board post-merge train line: $(grep -F 'gate:' <<<"$TR_BOARD_OUT")"
  # 7) Killed-gate hole (review-176 round 3 should-fix): a gate that dies after
  #    gate-train.sh's start-time train-record deletion leaves the SAME artifacts as a
  #    full merge — except the branch is still on origin (delete_branch). The surviving
  #    local remote-tracking ref must discriminate: still resolving ⇒ NOT merged ⇒ the
  #    stage renders =green, never a false =merged. Regression prevented: the killed
  #    mid-run gate rendering every unmerged branch as squashed.
  git -C "$TR_REPO" update-ref "refs/remotes/origin/$TR_BRANCH" "$(git -C "$TR_REPO" rev-parse HEAD)"
  tr_plant
  tr_records green "$TR_BRANCH"
  tr_board
  echo "$TR_BOARD_OUT" | grep -qF "train: $TR_BRANCH=green" &&
    ! echo "$TR_BOARD_OUT" | grep -qF "train: $TR_BRANCH=merged" &&
    pass "board: a killed mid-run gate (train record deleted, remote ref alive) stages =green, not false =merged" ||
    fail "board killed-gate train line: $(grep -F 'gate:' <<<"$TR_BOARD_OUT")"
  git -C "$TR_REPO" update-ref -d "refs/remotes/origin/$TR_BRANCH"
  # 8) Partial-merge window (#266): the merge wrote branch 1's progress on the train's
  #    LEDGER entry (<state>/trains/, ticket #251) while the global slot still carries the
  #    gate-time pending rows — the stage must read the entry, not the slot. Regression
  #    prevented: a merged branch staged "awaiting merge" during the multi-branch window.
  tr_plant
  printf 'result=green ts=%s detail=- logdir=%s branches=%s,%s\n' \
    "$(date +%s%3N)" "$TR_STATE/logs" "$TR_BRANCH" "${TR_BRANCH}-2" >"$TR_STATE/gate-last.txt"
  printf '%s abc123 def456 pending\n%s ghi789 jkl012 pending\n' "$TR_BRANCH" "${TR_BRANCH}-2" >"$TR_STATE/train-green.txt"
  mkdir -p "$TR_STATE/trains"
  printf '%s abc123 def456 merged deadbeef\n%s ghi789 jkl012 pending deadbeef\n' "$TR_BRANCH" "${TR_BRANCH}-2" >"$TR_STATE/trains/1700000000000-key.txt"
  tr_board
  echo "$TR_BOARD_OUT" | grep -qF "train: $TR_BRANCH=merged, ${TR_BRANCH}-2=green" &&
    pass "board: a partial-merge window stages the merged branch from the ledger entry, not the pending slot" ||
    fail "board partial-merge train line: $(grep -F 'gate:' <<<"$TR_BOARD_OUT")"
  # 8b) Non-matching entry ignored (#266 fold, review SHOULD FIX): a foreign train's
  #     ledger entry shares a branch name with the displayed train, but its branch SET
  #     differs — the set equality must reject it and the slot stages. Regression
  #     prevented: a weakened match (shared-branch or substring) bleeding a foreign
  #     train's entry into the train line, staging a branch that never merged.
  printf '%s abc123 def456 merged deadbeef\nforeign-train xyz789 uvw012 pending deadbeef\n' \
    "$TR_BRANCH" >"$TR_STATE/trains/1700000000000-key.txt"
  tr_board
  echo "$TR_BOARD_OUT" | grep -qF "train: $TR_BRANCH=green, ${TR_BRANCH}-2=green" &&
    pass "board: a non-matching ledger entry is ignored — the slot stages the pending shape" ||
    fail "board foreign-entry train line: $(grep -F 'gate:' <<<"$TR_BOARD_OUT")"
  rm -rf "$TR_STATE/trains"
  rm -rf "$TRBASE"
fi

# --- the unified operator entry point (ticket #109: scripts/multipi) -------------
# The dispatcher is PURE: every subcommand EXECs the sibling script and passes its rc
# through, so these pins run it against a FAKE scripts/ dir — stub siblings print their
# own name and argv, then exit DV_STUB_RC. That proves exec-target, arg-forwarding and
# rc-passthrough for all five mappings without running the real scripts (their own pins
# stand untouched elsewhere in this suite).
DISP_FIX="$work/disp"
mkdir -p "$DISP_FIX"
cp -f "$plugin/scripts/multipi" "$DISP_FIX/multipi"
for dl_stub in multipi-status.sh multipi-board.sh multipi-interrupt.sh multipi-watch.sh doctor.sh; do
  {
    echo '#!/usr/bin/env bash'
    echo 'echo "STUB=$(basename "$0" .sh) argc=$#"'
    echo 'printf "ARG=%s\n" "$@"'
    echo 'exit "${DV_STUB_RC:-0}"'
  } >"$DISP_FIX/$dl_stub"
done

# Each subcommand execs its own script and passes the rc through (distinct non-zero
# values keep a swapped mapping red in both directions; SUB:UNDERLYING_BARENAME:RC).
for dl_pair in status:multipi-status:7 board:multipi-board:8 interrupt:multipi-interrupt:11 watch:multipi-watch:13 doctor:doctor:17; do
  dl_sub=${dl_pair%%:*}
  dl_rest=${dl_pair#*:}
  dl_stubname=${dl_rest%%:*}
  dl_rc=${dl_rest##*:}
  dl_out=$(env DV_STUB_RC="$dl_rc" bash "$DISP_FIX/multipi" "$dl_sub" 2>&1); dl_r=$?
  expect "multipi $dl_sub: passes the underlying script's rc through" "$dl_rc" "$dl_r"
  expect "multipi $dl_sub: execs $dl_stubname.sh with no extra args" "STUB=$dl_stubname argc=0" "$(head -n 1 <<<"$dl_out")"
done

# Argument forwarding: what follows the subcommand reaches the script verbatim.
dl_out=$(bash "$DISP_FIX/multipi" interrupt --dry-run "hello world" 2>&1); dl_r=$?
expect "multipi interrupt: forwards its args verbatim (rc 0)" "0" "$dl_r"
expect "multipi interrupt: argv intact" "$(printf 'STUB=multipi-interrupt argc=2\nARG=--dry-run\nARG=hello world')" "$dl_out"
dl_out=$(bash "$DISP_FIX/multipi" watch --daemon --interval 5 2>&1); dl_r=$?
expect "multipi watch: forwards its flags verbatim (rc 0)" "0" "$dl_r"
expect "multipi watch: argv intact" "$(printf 'STUB=multipi-watch argc=3\nARG=--daemon\nARG=--interval\nARG=5')" "$dl_out"

# Zero-arg default: the board when present, the status when not (the ticket's
# recommendation — DECISIONS.md 2026-11-21, #109).
dl_out=$(bash "$DISP_FIX/multipi" 2>&1); dl_r=$?
expect "bare multipi: defaults to the board (rc 0)" "0" "$dl_r"
expect "bare multipi: the board is what runs" "STUB=multipi-board argc=0" "$(head -n 1 <<<"$dl_out")"
rm -f "$DISP_FIX/multipi-board.sh"
dl_out=$(bash "$DISP_FIX/multipi" 2>&1); dl_r=$?
expect "bare multipi: falls back to status when the board is absent (rc 0)" "0" "$dl_r"
expect "bare multipi: the fallback runs status" "STUB=multipi-status argc=0" "$(head -n 1 <<<"$dl_out")"

# A NAMED subcommand whose sibling script is missing gets the dispatcher's own
# explicit refusal (rc 2 + the broken-install line), never bash's raw 127 (the
# #109 review's asymmetry, folded in #126).
dl_out=$(bash "$DISP_FIX/multipi" board 2>&1); dl_r=$?
expect "multipi board: a missing sibling is an explicit refusal (rc 2, not 127)" "2" "$dl_r"
echo "$dl_out" | grep -qF "multipi-board.sh is not present" && pass "multipi board: names the missing sibling" || fail "multipi board: no missing-sibling line: $dl_out"

# Bare multipi with NEITHER sibling present: the broken-install refusal the #109
# review verified only manually gets its pin (rc 2 + the neither-present line).
rm -f "$DISP_FIX/multipi-status.sh"
dl_out=$(bash "$DISP_FIX/multipi" 2>&1); dl_r=$?
expect "bare multipi: neither board nor status present is a broken install (rc 2)" "2" "$dl_r"
echo "$dl_out" | grep -qF "neither multipi-board.sh nor multipi-status.sh present" && pass "bare multipi: the broken-install line is printed" || fail "bare multipi: no broken-install line: $dl_out"

# Bad usage is the dispatcher's own error (rc 2 + a usage line on the offender).
dl_out=$(bash "$DISP_FIX/multipi" bogus 2>&1); dl_r=$?
expect "multipi bogus: unknown subcommand is dispatcher usage error rc 2" "2" "$dl_r"
echo "$dl_out" | grep -qF "unknown subcommand" && pass "multipi bogus: names the offence" || fail "multipi bogus: no offence line: $dl_out"

# The help: every sibling named, each with its rc contract — the discoverability win.
# The per-script rc summaries are the one duplication the dispatcher mandately carries;
# they can drift from the script headers (the source of truth), so EVERY line is pinned,
# not just the names and a bare "rc 0" (the #109 review's finding, folded in #126).
dl_out=$(bash "$DISP_FIX/multipi" help 2>&1); dl_r=$?
expect "multipi help: exits 0" "0" "$dl_r"
dl_helpok=1
for dl_tok in multipi-status.sh multipi-board.sh multipi-interrupt.sh multipi-watch.sh doctor.sh \
  "rc 0 live · 1 idle · 2 STALE/wedge · 3 dead · 4 bad usage" \
  "rc 0 clear · 1 ≥1 dl/blocked · 2 over-bound child, red gate or past-grace wake inbox · 4 usage/state" \
  "rc 0 queued · 4 bad usage · 5 no live session · 6 no live session to target (prints the fallback)" \
  "rc 0 healthy · 4 bad usage/clock · 5 nothing to wake · 6 no live session to target" \
  "rc 0 ready · 1 ≥1 problem"; do
  echo "$dl_out" | grep -qF "$dl_tok" || { dl_helpok=0; echo "help missing: $dl_tok"; }
done
[ "$dl_helpok" -eq 1 ] && pass "multipi help: names all five scripts and pins each script's rc contract line" || fail "multipi help: incomplete (see 'help missing' above)"

# The SHIPPED dispatcher (not just the fixture): help exits 0, usage error exits 2.
dl_out=$(bash "$plugin/scripts/multipi" help 2>&1); dl_r=$?
expect "real multipi: help exits 0" "0" "$dl_r"
dl_out=$(bash "$plugin/scripts/multipi" nope 2>&1); dl_r=$?
expect "real multipi: unknown subcommand is rc 2" "2" "$dl_r"

# install.sh lays the dispatcher down on the same path surface as the other scripts.
DISP_INST="$work/dispinstall"
git init -q "$DISP_INST"
bash "$plugin/scripts/install.sh" "$DISP_INST" >/dev/null 2>&1
[ -x "$DISP_INST/scripts/multipi" ] && pass "install: scripts/multipi is installed and executable" || fail "install: scripts/multipi missing or not executable"
cmp -s "$plugin/scripts/multipi" "$DISP_INST/scripts/multipi" && pass "install: the dispatcher is a faithful copy" || fail "install: the dispatcher copy differs"

smoke_part_done
