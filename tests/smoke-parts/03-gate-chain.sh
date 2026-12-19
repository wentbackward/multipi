#!/usr/bin/env bash
# tests/smoke-parts/03-gate-chain.sh — the gate-train chain: trains, conflict resolution, the policy-shim scrub, scenario stages, prose and decisions checks, compaction, open-pr, polish-tail and merge-train.
# Migrated verbatim from the tests/smoke.sh monolith by #308; the legs are unchanged.
# One chained block: the merge-train legs consume the gate section's stacked trains and $gate, so the whole chain stays ordered inside this part.
# $plugin / $work / $smoke_real_git are set by smoke_part_init (smoke-lib.sh); the checker
# cannot see assignments across the source boundary — the SC2154 wiki's own remedy applies.
# shellcheck disable=SC2154
set -u
. "${BASH_SOURCE[0]%/*}/../smoke-lib.sh"
smoke_part_init "03-gate-chain"
smoke_seed_project

# --- gate-train.sh ------------------------------------------------------------
git checkout -q -b feat/1-first
echo "line two" >>src.txt && git commit -q -am "feat: second line (Refs #1)" && git push -q -u origin feat/1-first
git checkout -q -b feat/2-second
echo "other" >other.txt && git add other.txt && git commit -q -m "feat: other file (Refs #2)" && git push -q -u origin feat/2-second
git checkout -q main
echo "README" >README && git add README && git commit -q -m "docs: readme" && git push -q origin main
notes_dir=$("$plugin/scripts/paths.sh" notes-dir)
mkdir -p "$notes_dir"
printf '# feat: second line (#1)\n\n## Summary\n- adds a line\n\nCloses #1\n' >"$("$plugin/scripts/paths.sh" notes feat/1-first)"
printf 'feat: other file (#2)\n\nCloses #2\n' >"$("$plugin/scripts/paths.sh" notes feat/2-second)"

out=$(bash "$plugin/scripts/gate-train.sh" 2>&1)
expect "gate-train with no branches is a usage error" "2" "$?"
echo "$out" | grep -q "usage: gate-train.sh" && pass "usage message printed" || fail "no usage message"

out=$(bash "$plugin/scripts/gate-train.sh" feat/1-first feat/2-second 2>&1)
rc=$?
echo "$out"
expect "gate-train is green for two good branches" "0" "$rc"
gate=$(bash "$plugin/scripts/paths.sh" gate)
expect "train-feat/2-second carries exactly the two branch commits on main" "2" \
  "$(git -C "$gate" rev-list --count origin/main..train-feat/2-second)"
echo "$out" | grep -q "^3 passed" && pass "gate prints the check summary" || fail "no check summary"
expect "the green train record was written" "2" "$(wc -l <"$work/home/project/train-green.txt" | tr -d ' ')"
# The last-gate artifact names the train's branches (ticket #176: the stop-gate and the board
# read the TRAIN state off this field — the record is WRITTEN by the gate, not hand-planted).
grep -qF "branches=feat/1-first,feat/2-second" "$work/home/project/gate-last.txt" &&
  pass "the green last-gate record names the train's branches (branches= field, #176)" ||
  fail "green gate-last lacks branches=: $(cat "$work/home/project/gate-last.txt")"

# A red train: a branch whose content fails the check.
git checkout -q -B feat/3-broken origin/main
echo BROKEN >>src.txt && git commit -q -am "feat: break it (Refs #3)" && git push -q -u origin feat/3-broken
printf 'feat: break it (#3)\n\nCloses #3\n' >"$("$plugin/scripts/paths.sh" notes feat/3-broken)"
out=$(bash "$plugin/scripts/gate-train.sh" feat/3-broken 2>&1)
rc=$?
echo "$out"
expect "gate-train is red for a failing check" "1" "$rc"
echo "$out" | grep -q "TRAIN RED" && pass "red train announced" || fail "no TRAIN RED line"
[ ! -f "$work/home/project/train-green.txt" ] && pass "red train leaves no green record" ||
  fail "red train left a green record"
# The RED record still names the branches (ticket #176): the stale-nudge suppression reads
# the TRAIN state off a RED train exactly as much as a green one.
grep -qF "branches=feat/3-broken" "$work/home/project/gate-last.txt" &&
  pass "the red last-gate record names the branches too (#176)" ||
  fail "red gate-last lacks branches=: $(cat "$work/home/project/gate-last.txt")"
[ -f "$work/home/project/logs/train-0-unit.log" ] && pass "red train kept the check log" ||
  fail "red train lost the check log"

# A rebase conflict names the branch: two branches editing the same line.
git checkout -q -B feat/4-conflict origin/main
echo alpha >same.txt && git add same.txt && git commit -q -m "feat: alpha (Refs #4)" && git push -q -u origin feat/4-conflict
git checkout -q -B feat/5-conflict origin/main
echo beta >same.txt && git add same.txt && git commit -q -m "feat: beta (Refs #5)" && git push -q -u origin feat/5-conflict
out=$(bash "$plugin/scripts/gate-train.sh" feat/4-conflict feat/5-conflict 2>&1)
rc=$?
echo "$out"
expect "gate-train stops on a conflict and names the branch" "3 TRAIN rebase conflict at feat/5-conflict" \
  "$rc $(echo "$out" | tail -1)"

git checkout -q main

# --- gate-train.sh x parallel checks (ticket #288) -------------------------------
# The configured checks of a train run in parallel: every non-serial check launches at
# once, heavy checks still take their slot through heavy.sh, and `serial: true` keeps a
# check out of the parallel set (it runs alone). The pins prove the behaviours with LOG
# TIMESTAMPS: two checks overlap, a red check reddens the train while the others finish,
# and a serial check runs alone. A stalled check (stall_minutes) is stopped without
# stopping the others. tstamp.sh stamps begin/end monotonic millis around a sleep; it rides
# the fixture branch, so the stacked train top carries it. The stamp source is
# /proc/uptime, not date: wall-clock stamps inverted under CPU load (#327) and reddened
# serialized runs. The pin compares intervals, so the source is transparent to it.
git checkout -q -B feat/288-parallel origin/main
echo parallel-fixture >>src.txt && git commit -q -am "feat: parallel-gate fixture (Refs #288)"
cat >tstamp.sh <<'EOF'
#!/usr/bin/env bash
# tstamp.sh LABEL SECONDS — begin/end stamps around a sleep (the overlap proof).
# Stamps are CLOCK_BOOTTIME millis from /proc/uptime: kernel-formatted, monotonic.
# date +%s%3N read a clock that could run backwards under load — a later stamp up to
# ~900 ms behind an earlier one (#327). Resolution 10 ms, ample for 2 s windows.
stamp() { awk '{ printf "%d", $1 * 1000; exit }' /proc/uptime; }
echo "begin $1 $(stamp)"
sleep "$2"
echo "end $1 $(stamp)"
EOF
# The stall victim's sleeper: a UNIQUE script name, so the orphan check below can
# match the fixture's own processes and never a foreign sleep on a shared box.
cat >p288-stallsleep.sh <<'EOF'
#!/usr/bin/env bash
sleep "$1"
EOF
chmod +x tstamp.sh p288-stallsleep.sh
logs288="$work/home/project/logs"
# The overlap pin is shared with the stress fixture (ticket #340): one copy, sourced.
# shellcheck disable=SC1091 # the sourced snippet is its own checked input under the
# Makefile's pinned scripts/ CWD; this part reaches it through $plugin at run time.
. "$plugin/tests/fixtures/serial-overlap-pin.sh"

# (a) OVERLAP — two light checks run at the same time. The stall-bounded partner proves
# a generous stall_minutes never fires on a healthy check.
git add -A && git commit -q -m "test: parallel-gate helper (Refs #288)"
cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "checks": [
    {"name": "ov-a", "command": "./tstamp.sh a 2", "heavy": false},
    {"name": "ov-b", "command": "./tstamp.sh b 2", "heavy": false, "stall_minutes": 5}
  ],
  "heavy": {"slots": 2, "poll_seconds": 1}
}
EOF
git add -A && git commit -q -m "test: parallel-gate config (Refs #288)" && git push -q -u origin feat/288-parallel
rm -f "$logs288/train-0-ov-a.log" "$logs288/train-1-ov-b.log"
out=$(bash "$plugin/scripts/gate-train.sh" feat/288-parallel 2>&1)
rc=$?
expect "parallel gate: two light checks gate the train green" "0" "$rc"
ob=$(ts_begin "$logs288/train-0-ov-a.log" a); oe=$(ts_end "$logs288/train-0-ov-a.log" a)
bb=$(ts_begin "$logs288/train-1-ov-b.log" b); be=$(ts_end "$logs288/train-1-ov-b.log" b)
if ts_all_numeric "$ob" "$oe" "$bb" "$be" && [ "$bb" -lt "$oe" ] && [ "$ob" -lt "$be" ]; then
  pass "the two parallel checks run at the same time (overlapping timestamps in their logs)"
else
  fail "the parallel checks did not overlap: a=[$ob,$oe] b=[$bb,$be]"
fi
grep -q "^ov-b rc=0" <<<"$out" &&
  pass "a healthy check with stall_minutes 5 was not stopped" ||
  fail "the stall-bounded check died or never ran: $out"

# (b) RED WHILE THE OTHERS FINISH — the report lines keep the config order even when the
# completion order differs, and the failing list names the first failing check first.
cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "checks": [
    {"name": "rb-slow-red", "command": "./tstamp.sh r1 3; exit 1", "heavy": false},
    {"name": "gb-mid", "command": "./tstamp.sh g1 4", "heavy": false},
    {"name": "rb-fast-red", "command": "exit 1", "heavy": false}
  ],
  "heavy": {"slots": 2, "poll_seconds": 1}
}
EOF
git add -A && git commit -q -m "test: red-while-others-finish config (Refs #288)" && git push -q -u origin feat/288-parallel
rm -f "$logs288/train-0-rb-slow-red.log" "$logs288/train-1-gb-mid.log" "$logs288/train-2-rb-fast-red.log"
out=$(bash "$plugin/scripts/gate-train.sh" feat/288-parallel 2>&1)
rc=$?
expect "a red check reddens the train" "1" "$rc"
la=$(grep -n "^rb-slow-red rc=" <<<"$out" | cut -d: -f1)
lb=$(grep -n "^gb-mid rc=" <<<"$out" | cut -d: -f1)
lc=$(grep -n "^rb-fast-red rc=" <<<"$out" | cut -d: -f1)
if [ -n "$la" ] && [ -n "$lb" ] && [ -n "$lc" ] && [ "$la" -lt "$lb" ] && [ "$lb" -lt "$lc" ]; then
  pass "the check report lines keep the config order under parallel execution"
else
  fail "report lines lost the config order: $la/$lb/$lc"
fi
grep -qF "detail=rb-slow-red,rb-fast-red" "$work/home/project/gate-last.txt" &&
  pass "the failing list names the first failing check in config order first" ||
  fail "failing list wrong: $(cat "$work/home/project/gate-last.txt")"
grep -q "^end r1" "$logs288/train-0-rb-slow-red.log" &&
  pass "the slow red check ran to its end" ||
  fail "the slow red check was cut short"
grep -q "^end g1" "$logs288/train-1-gb-mid.log" &&
  pass "a green check finished while the train went red" ||
  fail "the green check did not finish beside the red one"

# (c) SERIAL ALONE — serial checks never share the machine with any other check.
# The stamps are monotonic (#327): date-based stamps inverted under load and reddened
# correct serialized runs; the launch path was never the racer.
cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "checks": [
    {"name": "sp-par", "command": "./tstamp.sh p1 2", "heavy": false},
    {"name": "sp-ser1", "command": "./tstamp.sh s1 2", "heavy": false, "serial": true},
    {"name": "sp-ser2", "command": "./tstamp.sh s2 2", "heavy": false, "serial": true}
  ],
  "heavy": {"slots": 2, "poll_seconds": 1}
}
EOF
git add -A && git commit -q -m "test: serial-alone config (Refs #288)" && git push -q -u origin feat/288-parallel
rm -f "$logs288/train-0-sp-par.log" "$logs288/train-1-sp-ser1.log" "$logs288/train-2-sp-ser2.log"
out=$(bash "$plugin/scripts/gate-train.sh" feat/288-parallel 2>&1)
rc=$?
expect "the serial fixture gates green" "0" "$rc"
# The shared pin judges the three windows; an empty flag means the serial check ran alone.
flag288=$(pin_flag "$logs288")
if [ -z "$flag288" ]; then
  pass "a serial check runs alone: no other check overlaps its timestamps"
else
  fail "a serial check shared the machine: $flag288"
fi

# (d) STALL STOP — a check silent for its stall_minutes is stopped, and the stop leaves
# the other checks alone. 0.05 minutes = a 3 s bound; the sleep is 60 s, so only the
# guard can end it. The bound is 6 s here (0.1) to absorb a loaded box's slow spawn.
cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "checks": [
    {"name": "st-victim", "command": "echo begin-quiet; ./p288-stallsleep.sh 60", "heavy": false, "stall_minutes": 0.1},
    {"name": "st-witness", "command": "./tstamp.sh w1 2", "heavy": false}
  ],
  "heavy": {"slots": 2, "poll_seconds": 1}
}
EOF
git add -A && git commit -q -m "test: stall-stop config (Refs #288)" && git push -q -u origin feat/288-parallel
rm -f "$logs288/train-0-st-victim.log" "$logs288/train-1-st-witness.log"
start288=$(date +%s)
out=$(bash "$plugin/scripts/gate-train.sh" feat/288-parallel 2>&1)
rc=$?
dur288=$(( $(date +%s) - start288 ))
expect "the stalled check reddens the train" "1" "$rc"
grep -q "^begin-quiet" "$logs288/train-0-st-victim.log" &&
  pass "the stalled check ran until the stall guard fired" ||
  fail "the stalled check never started"
grep -qi "stalled" "$logs288/train-0-st-victim.log" &&
  pass "the stall is recorded in the check's log" ||
  fail "the stall left no trace in the log"
grep -q "^end w1" "$logs288/train-1-st-witness.log" &&
  pass "the stopped check did not stop the other checks" ||
  fail "the other checks did not finish beside the stopped one"
if pgrep -f "p288-stallsleep" >/dev/null 2>&1; then
  fail "the stopped check left a live process behind"
else
  pass "the stopped check left no live process behind"
fi
[ "$dur288" -lt 40 ] &&
  pass "the gate stopped the stalled check near its bound (${dur288}s)" ||
  fail "the gate took ${dur288}s — the stall guard did not fire near the bound"

# (e) HEAVY SLOTS HOLD — two heavy checks on ONE slot serialize through heavy.sh: the
# two runs NEVER OVERLAP (the lock, not luck, orders them). Which run takes the slot first
# is a race — under load hv-b can grab it first (#323, the #313 gate reddened a correct
# run this way). Acquisition order is not the contract; non-overlap is. The assertion
# accepts EITHER order; the slot-line greps below prove the lock path order-independently.
cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "checks": [
    {"name": "hv-a", "command": "./tstamp.sh h1 2"},
    {"name": "hv-b", "command": "./tstamp.sh h2 2"}
  ],
  "heavy": {"slots": 2, "poll_seconds": 1}
}
EOF
git add -A && git commit -q -m "test: heavy-serialization config (Refs #288)" && git push -q -u origin feat/288-parallel
rm -f "$logs288/train-0-hv-a.log" "$logs288/train-1-hv-b.log"
out=$(MULTIPI_HEAVY_SLOTS=1 bash "$plugin/scripts/gate-train.sh" feat/288-parallel 2>&1)
rc=$?
expect "the heavy fixture gates green on one slot" "0" "$rc"
h1b=$(ts_begin "$logs288/train-0-hv-a.log" h1); h1e=$(ts_end "$logs288/train-0-hv-a.log" h1)
h2b=$(ts_begin "$logs288/train-1-hv-b.log" h2); h2e=$(ts_end "$logs288/train-1-hv-b.log" h2)
if ts_all_numeric "$h1b" "$h1e" "$h2b" "$h2e" &&
  { [ "$h2b" -ge "$h1e" ] || [ "$h1b" -ge "$h2e" ]; }; then
  pass "heavy checks serialize through the slot (one slot: the two runs never overlap, either order)"
else
  fail "heavy checks overlapped on one slot: a=[$h1b,$h1e] b=[$h2b,$h2e]"
fi
grep -qF "slot 1/1 acquired" "$logs288/train-0-hv-a.log" &&
  pass "the first heavy check took its slot through heavy.sh" ||
  fail "no slot line in the first heavy log"
grep -qF "slot 1/1 acquired" "$logs288/train-1-hv-b.log" &&
  pass "the second heavy check took its slot through heavy.sh" ||
  fail "no slot line in the second heavy log"

# Return to a clean main for the next section. A local change to .devloop.json blocks
# a checkout. The suite would stay on the fixture branch, and the next section's
# commit-to-main would land on the wrong branch. Discard any local config change, then
# switch — each leg's config is committed on the fixture branch, and main's committed
# config arrives with the checkout.
git checkout -q -- .devloop.json
git checkout -q main

# --- gate-train.sh: check-name uniqueness + stall-bound rendering (ticket #309) -----
# (a) DUPLICATE NAMES REFUSED AT LOAD — a config with two same-named checks never
# reaches the parallel runner: the gate dies rc 2 (the config-error code) naming the
# duplicate and the positions of both offenders. Pre-#309 the two same-named checks
# wrote one log at the same time — interleaved lines, a verdict that could be wrong.
git checkout -q -B feat/309-dup origin/main
echo dup-fixture >>src.txt && git commit -q -am "feat: dup-name fixture (Refs #309)"
cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "checks": [
    {"name": "same", "command": "echo one", "heavy": false},
    {"name": "other", "command": "echo two", "heavy": false},
    {"name": "same", "command": "echo three", "heavy": false}
  ]
}
EOF
git add -A && git commit -q -m "test: duplicate-check-names config (Refs #309)" && git push -q -u origin feat/309-dup
out=$(bash "$plugin/scripts/gate-train.sh" feat/309-dup 2>&1)
rc=$?
expect "a duplicate check name is refused at load (rc 2)" "2" "$rc"
grep -qF 'duplicate check name "same" at positions 1, 3' <<<"$out" &&
  pass "the refusal names the duplicate and both offender positions" ||
  fail "the refusal did not name the duplicate: $out"

# (b) STALL BOUND IN EXPONENTIAL RENDERING — stall_minutes 0.0000001 renders
# exponentially on BOTH json backends (jq: 1E-7, python3: 1e-07 — each switches to
# exponential below its own decimal threshold). The stall parser must accept either
# rendering: the bound floors at 1 s, the silent check is stopped (rc 124) and the
# train reddens. Pre-#309 the regex read 1E-7 as malformed and dropped the guard —
# the check ran its full sleep and the train went green. One backend's pin hides the
# other: an [E]-only regex passes the jq leg and drops the guard on python3-only
# boxes (#328). So the leg runs BOTH: the default backend, then MULTIPI_NO_JQ=1.
# The log path is read off the report line, so the pin does not depend on the
# log-naming of the same ticket.
git checkout -q -B feat/309-stall origin/main
echo stall-fixture >>src.txt && git commit -q -am "feat: stall-render fixture (Refs #309)"
cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "checks": [
    {"name": "ex-victim", "command": "echo begin-quiet; sleep 10", "heavy": false, "stall_minutes": 0.0000001},
    {"name": "ex-witness", "command": "echo witness-done", "heavy": false}
  ]
}
EOF
git add -A && git commit -q -m "test: exponential stall-bound config (Refs #309)" && git push -q -u origin feat/309-stall
stall_render_leg() { # stall_render_leg LABEL [ENV=VALUE...] — one gate run, the four pins
  local label=$1
  shift
  local out rc vlog
  out=$(env "$@" bash "$plugin/scripts/gate-train.sh" feat/309-stall 2>&1)
  rc=$?
  expect "the exponent-rendered stall bound reddens the train ($label)" "1" "$rc"
  vlog=$(sed -n 's/^ex-victim rc=[0-9]* (log: \(.*\))$/\1/p' <<<"$out")
  if [ -n "$vlog" ] && grep -qi "stalled" "$vlog"; then
    pass "the guard armed on the exponential rendering and recorded the stop ($label)"
  else
    fail "the exponent stall bound left no stop trace (log: '$vlog') [$label]"
  fi
  grep -q "^ex-victim rc=124" <<<"$out" &&
    pass "the stopped check reports rc 124 ($label)" ||
    fail "the stalled check did not report rc 124: $out [$label]"
  grep -q "^ex-witness rc=0" <<<"$out" &&
    pass "the stop left the other check alone ($label)" ||
    fail "the stalled check stopped the other checks: $out [$label]"
}
# First run: the backend this box HAS (jq here, rendering 1E-7).
# Second run: MULTIPI_NO_JQ=1 forces python3, rendering 1e-07.
stall_render_leg "default backend"
stall_render_leg "python3 backend" MULTIPI_NO_JQ=1
git checkout -q -- .devloop.json
git checkout -q main

# --- gate-train.sh: codified conflict auto-resolution (ticket #134) ------------
# The gate's rebase step applies deterministic rules BEFORE escalating, but only when
# EVERY conflicted file is rule-covered: docs/DECISIONS.md = chronological-union (keep
# both additions, ordered by date line, the lower train branch breaking ties),
# tests/smoke.sh = additive-both (an additive hunk on either side survives). Each
# resolution is logged `auto-resolved: <rule> on <file>` and the train proceeds; a
# semantic conflict still refuses with the named branch (exit 3, unchanged).
# The fixture project gains the three files the rules key off; they are inert for the
# checks (the unit check only greps src.txt).
mkdir -p docs tests extension/src
cat >docs/DECISIONS.md <<'EOF'
# Decisions
- 2026-01-01 — base entry
EOF
cat >tests/smoke.sh <<'EOF'
# fixture smoke
section one
EOF
printf 'const one = 1;\n' >extension/src/tools.ts
git add . && git commit -q -m "chore: area files for the conflict-rule pins (Refs #134)" && git push -q origin main

# DECISIONS chronological union: interleaved dates end up sorted by DATE LINE, not by
# arrival order (branch A's 01-05 lands between branch B's 01-03 and 01-07).
git checkout -q -B feat/134-dec-a origin/main
printf -- '- 2026-01-05 — branch A entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: A entry (Refs #134)" && git push -q -u origin feat/134-dec-a
git checkout -q -B feat/134-dec-b origin/main
printf -- '- 2026-01-03 — branch B early entry\n- 2026-01-07 — branch B late entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: B entries (Refs #134)" && git push -q -u origin feat/134-dec-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/134-dec-a feat/134-dec-b 2>&1)
rc=$?
echo "$out"
expect "a DECISIONS collision auto-resolves and the train proceeds" "0" "$rc"
echo "$out" | grep -qF 'auto-resolved: decisions-chronological-union on docs/DECISIONS.md' &&
  pass "the DECISIONS auto-resolution is logged with rule and file" ||
  fail "no auto-resolved line for docs/DECISIONS.md"
expect "the resolved DECISIONS file is the chronological union" \
'# Decisions
- 2026-01-01 — base entry
- 2026-01-03 — branch B early entry
- 2026-01-05 — branch A entry
- 2026-01-07 — branch B late entry' \
"$(git -C "$gate" show train-feat/134-dec-b:docs/DECISIONS.md)"

# smoke.sh additive-both: each branch appends its own section; both survive,
# the lower train branch first (file order under the union rule).
git checkout -q -B feat/134-smk-a origin/main
echo "section A" >>tests/smoke.sh
git commit -q -am "test: section A (Refs #134)" && git push -q -u origin feat/134-smk-a
git checkout -q -B feat/134-smk-b origin/main
echo "section B" >>tests/smoke.sh
git commit -q -am "test: section B (Refs #134)" && git push -q -u origin feat/134-smk-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/134-smk-a feat/134-smk-b 2>&1)
rc=$?
echo "$out"
expect "an additive smoke.sh collision auto-resolves and the train proceeds" "0" "$rc"
echo "$out" | grep -qF 'auto-resolved: smoke-additive-both on tests/smoke.sh' &&
  pass "the smoke.sh auto-resolution is logged with rule and file" ||
  fail "no auto-resolved line for tests/smoke.sh"
expect "the resolved smoke file keeps BOTH sections, lower branch first" \
'# fixture smoke
section one
section A
section B' \
"$(git -C "$gate" show train-feat/134-smk-b:tests/smoke.sh)"

# smoke-parts additive-both (#326): the codified smoke rule covers the part directory
# too — the split's own shape. Two branches each ADD a part file and append a manifest
# line: the manifest is the collision (both appended at the tail), the part files stack
# cleanly on their own paths. The union keeps both manifest lines and the train proceeds;
# two smoke-area branches no longer escalate to an exit-3 semantic conflict.
git checkout -q main
mkdir -p tests/smoke-parts
printf '# fixture manifest\n' >tests/smoke-parts/manifest
git add tests/smoke-parts && git commit -q -m "chore: smoke-parts fixture (Refs #326)" && git push -q origin main
git checkout -q -B feat/326-parts-a origin/main
mkdir -p tests/smoke-parts
printf '01-fixture-a 1\n' >>tests/smoke-parts/manifest
printf '#!/usr/bin/env bash\npass "a leg"\n' >tests/smoke-parts/13-fixture-a.sh
git add tests/smoke-parts && git commit -q -m "test: part A (Refs #326)" && git push -q -u origin feat/326-parts-a
git checkout -q -B feat/326-parts-b origin/main
mkdir -p tests/smoke-parts
printf '01-fixture-b 1\n' >>tests/smoke-parts/manifest
printf '#!/usr/bin/env bash\npass "b leg"\n' >tests/smoke-parts/14-fixture-b.sh
git add tests/smoke-parts && git commit -q -m "test: part B (Refs #326)" && git push -q -u origin feat/326-parts-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/326-parts-a feat/326-parts-b 2>&1)
rc=$?
echo "$out"
expect "a two-branches-adding-parts collision auto-resolves and the train proceeds" "0" "$rc"
echo "$out" | grep -qF 'auto-resolved: smoke-additive-both on tests/smoke-parts/manifest' &&
  pass "the smoke-parts manifest auto-resolution is logged with rule and file" ||
  fail "no auto-resolved line for tests/smoke-parts/manifest"
expect "the resolved manifest keeps BOTH added lines, lower branch first" \
'# fixture manifest
01-fixture-a 1
01-fixture-b 1' \
"$(git -C "$gate" show train-feat/326-parts-b:tests/smoke-parts/manifest)"

# Duplicate DECISIONS entry (the second branch re-logs what the first landed, plus
# its own): a genuine three-way tail collision whose only resolution is the rule's
# dedup — the identical line lands once, each distinct line once, the train green.
git checkout -q -B feat/134-dup-a origin/main
printf -- '- 2026-01-09 — shared entry\n- 2026-01-10 — A distinct entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: shared + A distinct entry (Refs #134)" && git push -q -u origin feat/134-dup-a
git checkout -q -B feat/134-dup-b origin/main
printf -- '- 2026-01-09 — shared entry\n- 2026-01-11 — B distinct entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: shared + B distinct entry (Refs #134)" && git push -q -u origin feat/134-dup-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/134-dup-a feat/134-dup-b 2>&1)
rc=$?
echo "$out"
expect "a duplicate-plus-distinct DECISIONS collision auto-resolves and the train proceeds" "0" "$rc"
echo "$out" | grep -qF 'auto-resolved: decisions-chronological-union on docs/DECISIONS.md' &&
  pass "the dedup collision is logged with rule and file" ||
  fail "no auto-resolved line for the duplicate-plus-distinct replay"
expect "the shared entry lands once, the distinct entries keep their order" \
'# Decisions
- 2026-01-01 — base entry
- 2026-01-09 — shared entry
- 2026-01-10 — A distinct entry
- 2026-01-11 — B distinct entry' \
"$(git -C "$gate" show train-feat/134-dup-b:docs/DECISIONS.md)"
expect "both branches still ride the green train record" "2" \
"$(wc -l <"$work/home/project/train-green.txt" | tr -d ' ')"

# Add/add conflict shape (both branches CREATE docs/DECISIONS.md — the shared base
# stage does not exist): the rule still applies (an empty base IS the add/add base)
# and the gate output must not leak a `git cat-file` fatal for the missing stage-1 blob.
git checkout -q main
git rm -q docs/DECISIONS.md
git commit -q -m "chore: drop the decisions fixture for the add/add pin (Refs #134)"
git push -q origin main
git checkout -q -B feat/134-add-a origin/main
mkdir -p docs
printf '# Decisions\n- 2026-01-15 — A only entry\n- 2026-01-16 — shared add/add entry\n' >docs/DECISIONS.md
git add docs/DECISIONS.md && git commit -q -m "docs: create decisions A (Refs #134)" && git push -q -u origin feat/134-add-a
git checkout -q -B feat/134-add-b origin/main
mkdir -p docs
printf '# Decisions\n- 2026-01-16 — shared add/add entry\n- 2026-01-17 — B only entry\n' >docs/DECISIONS.md
git add docs/DECISIONS.md && git commit -q -m "docs: create decisions B (Refs #134)" && git push -q -u origin feat/134-add-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/134-add-a feat/134-add-b 2>&1)
rc=$?
echo "$out"
expect "an add/add DECISIONS collision auto-resolves (missing base stage) and the train proceeds" "0" "$rc"
echo "$out" | grep -qF 'auto-resolved: decisions-chronological-union on docs/DECISIONS.md' &&
  pass "the add/add resolution is logged with rule and file" ||
  fail "no auto-resolved line for the add/add replay"
expect "the add/add union keeps both branches' entries, the shared one once" \
'# Decisions
- 2026-01-15 — A only entry
- 2026-01-16 — shared add/add entry
- 2026-01-17 — B only entry' \
"$(git -C "$gate" show train-feat/134-add-b:docs/DECISIONS.md)"
echo "$out" | grep -q '^fatal:' &&
  fail "the add/add resolution leaked a cat-file fatal into the gate output" ||
  pass "the add/add resolution leaks no fatal into the gate output"
# Restore the fixture (byte-identical tree) so the later pins branch from the same tree.
# Explicit add: the file is UNTRACKED after the drop commit, so -am would not stage it.
git checkout -q main
mkdir -p docs
printf '# Decisions\n- 2026-01-01 — base entry\n' >docs/DECISIONS.md
git add docs/DECISIONS.md
git commit -q -m "chore: restore the decisions fixture (Refs #134)"
git push -q origin main

# Modify-vs-append (ticket #145 folded into #134): the lower branch appends a dated
# entry; the upper branch appends the SAME entry, and a fix commit amends that very
# line. Replaying the fix must keep the amended line and drop the stale original —
# never a stale duplicate beside its own fix.
git checkout -q -B feat/134-mva-a origin/main
printf -- '- 2026-01-11 — branch A entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: A entry (Refs #134)" && git push -q -u origin feat/134-mva-a
git checkout -q -B feat/134-mva-b origin/main
printf -- '- 2026-01-12 — branch B entry\n' >>docs/DECISIONS.md
git add docs/DECISIONS.md && git commit -q -m "docs: B entry (Refs #134)"
# The fix commit MODIFIES (not appends) the line its predecessor appended.
{
  head -n -1 docs/DECISIONS.md
  printf -- '- 2026-01-12 — branch B entry (amended)\n'
} >docs/DECISIONS.md.new && mv docs/DECISIONS.md.new docs/DECISIONS.md
git commit -q -am "docs: B entry fix (Refs #134)" && git push -q -u origin feat/134-mva-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/134-mva-a feat/134-mva-b 2>&1)
rc=$?
echo "$out"
expect "a modify-vs-append DECISIONS collision auto-resolves and the train proceeds" "0" "$rc"
expect "the amended line survives and the stale duplicate is dropped" \
'# Decisions
- 2026-01-01 — base entry
- 2026-01-11 — branch A entry
- 2026-01-12 — branch B entry (amended)' \
"$(git -C "$gate" show train-feat/134-mva-b:docs/DECISIONS.md)"
echo "$out" | grep -qF 'auto-resolved: decisions-chronological-union on docs/DECISIONS.md' &&
  pass "the modify-vs-append resolution is logged with rule and file" ||
  fail "no auto-resolved line for the modify-vs-append replay"
grep -qF '— branch B entry (amended)' \
  "$work/home/project/logs/rebase-auto-feat%2F134-mva-b-docs%2FDECISIONS%2Emd.txt" &&
  pass "the keep-beside-logs artifact carries the amended line" ||
  fail "the auto-resolution artifact lacks the amended line"

# Semantic collision (the ticket's tools.ts case): still refuses, branch named,
# exit 3 — the refusal contract is untouched.
git checkout -q -B feat/134-sem-a origin/main
printf 'const one = 10;\n' >extension/src/tools.ts
git commit -q -am "feat: ten (Refs #134)" && git push -q -u origin feat/134-sem-a
git checkout -q -B feat/134-sem-b origin/main
printf 'const one = 20;\n' >extension/src/tools.ts
git commit -q -am "feat: twenty (Refs #134)" && git push -q -u origin feat/134-sem-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/134-sem-a feat/134-sem-b 2>&1)
rc=$?
echo "$out"
expect "a semantic tools.ts collision still refuses and names the branch" \
  "3 TRAIN rebase conflict at feat/134-sem-b" "$rc $(echo "$out" | tail -1)"
echo "$out" | grep -q "auto-resolved" &&
  fail "a refused train logged an auto-resolution" ||
  pass "a refused train logs no auto-resolution"

# Mixed conflict (one covered file + one uncovered): the rules need FULL coverage —
# a rule-covered file never resolves when a sibling file has no rule.
git checkout -q -B feat/134-mix-a origin/main
echo "section M-A" >>tests/smoke.sh
printf 'const one = 11;\n' >extension/src/tools.ts
git commit -q -am "feat: mix A (Refs #134)" && git push -q -u origin feat/134-mix-a
git checkout -q -B feat/134-mix-b origin/main
echo "section M-B" >>tests/smoke.sh
printf 'const one = 12;\n' >extension/src/tools.ts
git commit -q -am "feat: mix B (Refs #134)" && git push -q -u origin feat/134-mix-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/134-mix-a feat/134-mix-b 2>&1)
rc=$?
echo "$out"
expect "a mixed covered+uncovered conflict refuses (full coverage required)" \
  "3 TRAIN rebase conflict at feat/134-mix-b" "$rc $(echo "$out" | tail -1)"
echo "$out" | grep -q "auto-resolved" &&
  fail "a partially covered refusal logged an auto-resolution" ||
  pass "a partially covered refusal logs no auto-resolution"

# Shared-context dedup (review round 2, must-fix 1): an entry the SHARED CONTEXT
# already carries in the head is not re-appended — the dedup map is seeded from
# the shared head. The re-logged line must land ONCE; without the seed this pin
# is red (the re-logged head line prints beside its head copy).
git checkout -q -B feat/134-dctx-a origin/main
printf -- '- 2026-01-02 — A dedup entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: A dedup entry (Refs #134)" && git push -q -u origin feat/134-dctx-a
git checkout -q -B feat/134-dctx-b origin/main
printf -- '- 2026-01-01 — base entry\n- 2026-01-04 — B dedup entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: re-log base + B dedup entry (Refs #134)" && git push -q -u origin feat/134-dctx-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/134-dctx-a feat/134-dctx-b 2>&1)
rc=$?
echo "$out"
expect "a re-logged shared-context entry auto-resolves and the train proceeds" "0" "$rc"
echo "$out" | grep -qF 'auto-resolved: decisions-chronological-union on docs/DECISIONS.md' &&
  pass "the shared-context dedup is logged with rule and file" ||
  fail "no auto-resolved line for the shared-context replay"
expect "the re-logged head entry lands ONCE (dedup against the shared context)" \
'# Decisions
- 2026-01-01 — base entry
- 2026-01-02 — A dedup entry
- 2026-01-04 — B dedup entry' \
"$(git -C "$gate" show train-feat/134-dctx-b:docs/DECISIONS.md)"

# Same-date tie (unpinned clause): all date keys equal — the LOWER (earlier-stacked)
# train branch's entry precedes the upper branch's. Every earlier pin uses distinct
# dates, so a flip of the rank key would pass them all.
git checkout -q -B feat/134-tie-a origin/main
printf -- '- 2026-03-01 — A tie entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: A tie entry (Refs #134)" && git push -q -u origin feat/134-tie-a
git checkout -q -B feat/134-tie-b origin/main
printf -- '- 2026-03-01 — B tie entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: B tie entry (Refs #134)" && git push -q -u origin feat/134-tie-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/134-tie-a feat/134-tie-b 2>&1)
rc=$?
echo "$out"
expect "a same-date tie auto-resolves and the train proceeds" "0" "$rc"
expect "a same-date tie keeps the LOWER train branch first" \
'# Decisions
- 2026-01-01 — base entry
- 2026-03-01 — A tie entry
- 2026-03-01 — B tie entry' \
"$(git -C "$gate" show train-feat/134-tie-b:docs/DECISIONS.md)"

# Mid-file divergence (ticket #154): a rule-covered file is only tail-class when
# NEITHER side deviates from BASE above the base's last dated-entry line. Here both
# branches rewrite the top entry, ABove the "## Artifacts" header and the entry
# below it — the resolver would sort the dated entries and re-emit the non-entry
# remainder LAST (the header lands at the tail), exit 0. Refuse it exactly like an
# uncovered file: exit 3, branch named, no auto-resolution.
git checkout -q main
cat >docs/DECISIONS.md <<'EOF'
# Decisions
- 2026-01-01 — base entry
## Artifacts
- 2026-04-01 — artifact entry
EOF
git commit -q -am "chore: mid-file fixture for the #154 pin (Refs #154)" && git push -q origin main
git checkout -q -B feat/154-mid-a origin/main
cat >docs/DECISIONS.md <<'EOF'
# Decisions
- 2026-01-01 — base entry (rewritten by a)
## Artifacts
- 2026-04-01 — artifact entry
EOF
git commit -q -am "docs: mid rewrite by a (Refs #154)" && git push -q -u origin feat/154-mid-a
git checkout -q -B feat/154-mid-b origin/main
cat >docs/DECISIONS.md <<'EOF'
# Decisions
- 2026-01-01 — base entry (rewritten by b)
## Artifacts
- 2026-04-01 — artifact entry
EOF
git commit -q -am "docs: mid rewrite by b (Refs #154)" && git push -q -u origin feat/154-mid-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/154-mid-a feat/154-mid-b 2>&1)
rc=$?
echo "$out"
expect "a mid-file divergence in a covered DECISIONS file refuses and names the branch" \
  "3 TRAIN rebase conflict at feat/154-mid-b" "$rc $(echo "$out" | tail -1)"
echo "$out" | grep -q "auto-resolved" &&
  fail "a mid-file divergence refusal logged an auto-resolution" ||
  pass "a mid-file divergence refusal logs no auto-resolution"
# Pre-fix the resolved file was written and kept beside the gate logs; a refusal
# must leave no such artifact behind.
[ ! -e "$work/home/project/logs/rebase-auto-feat%2F154-mid-b-docs%2FDECISIONS%2Emd.txt" ] &&
  pass "a mid-file divergence refusal writes no keep-beside-logs artifact" ||
  fail "a mid-file divergence refusal wrote a keep-beside-logs artifact"
git checkout -q main
printf '# Decisions\n- 2026-01-01 — base entry\n' >docs/DECISIONS.md
git commit -q -am "chore: restore the decisions fixture (Refs #154)" && git push -q origin main

# Empty-commit skip (unpinned clause): a resolution byte-identical to the current
# state is SKIPPED, not applied and not refused. The lower branch appends W + Y;
# the upper appends only Y — a genuine tail collision whose rule resolution equals
# the context (the duplicate Y dedups, W is untouched), so the replayed commit
# lands nowhere (the auto-resolved line proves the rule RAN — a clean merge that
# silently drops the duplicate would print none).
git checkout -q -B feat/134-skip-a origin/main
printf -- '- 2026-02-02 — W entry\n- 2026-02-03 — Y entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: W + Y (Refs #134)" && git push -q -u origin feat/134-skip-a
git checkout -q -B feat/134-skip-b origin/main
printf -- '- 2026-02-03 — Y entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: Y duplicate (Refs #134)" && git push -q -u origin feat/134-skip-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/134-skip-a feat/134-skip-b 2>&1)
rc=$?
echo "$out"
expect "a current-state-reproducing resolution auto-resolves and the train proceeds" "0" "$rc"
echo "$out" | grep -qF 'auto-resolved: decisions-chronological-union on docs/DECISIONS.md' &&
  pass "the empty-commit-skip replay logged its auto-resolution (the rule ran)" ||
  fail "the empty-commit-skip replay logged no auto-resolution"
expect "the skipped replay leaves the file with W and Y once each" \
'# Decisions
- 2026-01-01 — base entry
- 2026-02-02 — W entry
- 2026-02-03 — Y entry' \
"$(git -C "$gate" show train-feat/134-skip-b:docs/DECISIONS.md)"
expect "the skipped commit leaves the lower branch's single commit on the train" "1" \
"$(git -C "$gate" rev-list --count origin/main..train-feat/134-skip-b)"

# Deletion shapes on a rule-covered file (review round 2, must-fix 2): a missing
# STAGE 2 or STAGE 3 is a deletion (delete/modify, modify/delete) — the rule never
# swallows one. Both flavours refuse exactly as an uncovered file: exit 3, branch
# named, no auto-resolution. Only a missing STAGE 1 (add/add) resolves against the
# empty side.
git checkout -q -B feat/134-delmod-a origin/main
git rm -q docs/DECISIONS.md
git commit -q -m "chore: drop decisions (Refs #134)" && git push -q -u origin feat/134-delmod-a
git checkout -q -B feat/134-delmod-b origin/main
printf -- '- 2026-01-05 — B modify entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: B modify entry (Refs #134)" && git push -q -u origin feat/134-delmod-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/134-delmod-a feat/134-delmod-b 2>&1)
rc=$?
echo "$out"
expect "a delete/modify collision on a covered file refuses and names the branch" \
  "3 TRAIN rebase conflict at feat/134-delmod-b" "$rc $(echo "$out" | tail -1)"
echo "$out" | grep -q "auto-resolved" &&
  fail "a delete/modify refusal logged an auto-resolution" ||
  pass "a delete/modify refusal logs no auto-resolution"
git checkout -q -B feat/134-moddel-a origin/main
printf -- '- 2026-01-06 — A modify entry\n' >>docs/DECISIONS.md
git commit -q -am "docs: A modify entry (Refs #134)" && git push -q -u origin feat/134-moddel-a
git checkout -q -B feat/134-moddel-b origin/main
git rm -q docs/DECISIONS.md
git commit -q -m "chore: drop decisions (Refs #134)" && git push -q -u origin feat/134-moddel-b
out=$(bash "$plugin/scripts/gate-train.sh" feat/134-moddel-a feat/134-moddel-b 2>&1)
rc=$?
echo "$out"
expect "a modify/delete collision on a covered file refuses and names the branch" \
  "3 TRAIN rebase conflict at feat/134-moddel-b" "$rc $(echo "$out" | tail -1)"
echo "$out" | grep -q "auto-resolved" &&
  fail "a modify/delete refusal logged an auto-resolution" ||
  pass "a modify/delete refusal logs no auto-resolution"

# The two policy halves of #134, pinned like the other skill doctrine: the
# rebase-on-approval step (who performs it + the standing instruction) and the
# area-aware scheduling rule (label vocabulary + serialization of critical areas).
for sk in "$plugin/skills/devloop/SKILL.md" "$plugin/.pi/skills/devloop/SKILL.md"; do
  grep -qiF "rebase-on-approval" "$sk" && grep -qiF "standing rebase instruction" "$sk" &&
    pass "the skill documents rebase-on-approval (${sk#$plugin/})" ||
    fail "the skill lacks the rebase-on-approval step (${sk#$plugin/})"
  grep -qiF "area-aware scheduling" "$sk" && grep -qF "dl/area/extension" "$sk" &&
    grep -qF "dl/area/smoke" "$sk" && grep -qF "dl/area/skills" "$sk" && grep -qiF "serializ" "$sk" &&
    pass "the skill documents area-aware scheduling (${sk#$plugin/})" ||
    fail "the skill lacks the area-aware scheduling rule (${sk#$plugin/})"
done

git checkout -q main

# --- gate-train.sh x policy-shim PATH scrub (ticket #70) ---------------------------
# Authority separation: the dogfood policy-shims protect the loop's SESSIONS; they must
# never veto the loop's own verification. A wrapper dir whose git and gh are INTERPRETED
# scripts (2-byte #! magic — the shim signature) stands in for the armed
# scripts/policy-shims dir. The gate (the loop's arbiter) runs with those dirs scrubbed
# from PATH by default; MULTIPI_GATE_SCRUB_POLICY_SHIMS=0 restores the armed PATH.
# #308: the section snapshots the fixture config ONCE at entry and restores from THAT
# snapshot at exit. The monolith restored from "$work/.smoke-devloop-backup" — a file an
# EARLIER section had consumed with mv — so the restore's cp wrote nothing and the section
# survived by luck (the branch checkout happened to leave the config clean). The pair is
# the lib's smoke_cfg_snapshot/smoke_cfg_restore: a restore that cannot be performed fails
# loudly, and the exit leg verifies the restored bytes.
smoke_cfg_snapshot "$work/.smoke-scrub-cfg-snapshot" ||
  fail "the scrub section could not snapshot the entry config"
scrub() { bash -c ". \"$plugin/scripts/lib/common.sh\" && dl_scrub_policy_shims \"$*\"" 2>/dev/null; }
scrubbin="$work/scrubbin"
mkdir -p "$scrubbin/git-script" "$scrubbin/gh-script" "$scrubbin/real-bin" "$scrubbin/linkdir"
printf '#!/bin/bash\nexit 1\n' >"$scrubbin/git-script/git"; chmod +x "$scrubbin/git-script/git"
printf '#!/bin/bash\nexit 1\n' >"$scrubbin/gh-script/gh"; chmod +x "$scrubbin/gh-script/gh"
printf 'MZ' >"$scrubbin/real-bin/git"     # compiled stand-in: its first two bytes are not #!
ln -s "$scrubbin/git-script/git" "$scrubbin/linkdir/git"
expect "scrub drops an entry whose git is an interpreted script" "/usr/bin" \
  "$(scrub "/usr/bin:$scrubbin/git-script")"
expect "scrub drops an entry whose gh (alone) is an interpreted script" "/usr/bin" \
  "$(scrub "/usr/bin:$scrubbin/gh-script")"
expect "scrub drops an entry reaching the interpreted git through a symlink" "/usr/bin" \
  "$(scrub "/usr/bin:$scrubbin/linkdir")"
expect "scrub keeps an entry whose git is compiled" "/usr/bin:$scrubbin/real-bin" \
  "$(scrub "/usr/bin:$scrubbin/real-bin")"
expect "scrub keeps an entry with neither git nor gh" "/usr/bin:$scrubbin" "$(scrub "/usr/bin:$scrubbin")"
expect "scrub drops every shim entry and keeps the rest in order" "/usr/bin" \
  "$(scrub "$scrubbin/gh-script:/usr/bin:$scrubbin/git-script")"
expect "scrub tolerates an empty PATH" "" "$(scrub "")"
expect "scrub tolerates empty PATH entries" "/usr/bin" "$(scrub ":/usr/bin:")"

# #70 review r1: a PATH the scrub empties ENTIRELY (every entry carries an interpreted
# git or gh) must be a loud, named error at the scrub point — not an undiagnosable
# command-not-found cascade one call later.
emptbin="$work/emptbin"
mkdir -p "$emptbin/gitshim" "$emptbin/ghshim"
printf '#!/bin/bash\nexit 1\n' >"$emptbin/gitshim/git"; chmod +x "$emptbin/gitshim/git"
printf '#!/bin/bash\nexit 1\n' >"$emptbin/ghshim/gh";    chmod +x "$emptbin/ghshim/gh"
# env resolves the command with the NEW PATH (assignments first), so the interpreter
# is named by absolute path — the outer PATH is intact here, this line runs before it isn't.
abs_bash=$(command -v bash)
out=$(env PATH="$emptbin/gitshim:$emptbin/ghshim" "$abs_bash" "$plugin/scripts/gate-train.sh" feat/1-first 2>&1)
rc=$?
expect "gate-train: a PATH the scrub empties entirely is the named error" "2" "$rc"
echo "$out" | grep -qF "policy-shim scrub emptied PATH" && pass "the named scrub-emptied-PATH error is printed" ||
  fail "no named scrub-emptied-PATH error: $out"

# End-to-end: the gate-train invoked with the wrapper dir PREPENDED to PATH. The probe
# check records the CHECK ENVIRONMENT's git (checks run from the gate worktree cwd, so
# gitprobe.txt lands in the gate dir); the wrapper git marks itself and execs the real
# git, so an armed run still completes — the marker proves WHO served the git calls.
realgit=$(command -v git)
shimbin="$work/shimbin"
mkdir -p "$shimbin"
printf '#!/bin/bash\ntouch "%s/shim-git-hit"\nexec "%s" "$@"\n' "$work" "$realgit" >"$shimbin/git"
printf '#!/bin/bash\ntouch "%s/shim-gh-hit"\nexit 127\n' "$work" >"$shimbin/gh"
chmod +x "$shimbin/git" "$shimbin/gh"
git checkout -q -B feat/20-scrub origin/main
cat >.devloop.json <<EOF
{
  "base_branch": "main",
  "fast_check": "test ! -e fast-fail",
  "checks": [
    {"name": "unit", "command": "./check.sh", "summary": "passed|failed"},
    {"name": "gitprobe", "command": "type -P git > gitprobe.txt && head -c 2 gitprobe.txt", "heavy": false}
  ],
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1}
}
EOF
git add -A && git commit -q -m "test: gate git-probe check (Refs #20)" && git push -q -u origin feat/20-scrub
rm -f "$work/shim-git-hit" "$work/shim-gh-hit" "$work/home/project/train-green.txt" "$gate/gitprobe.txt"
out=$(PATH="$shimbin:$PATH" bash "$plugin/scripts/gate-train.sh" feat/20-scrub 2>&1)
rc=$?
echo "$out"
expect "wrapper-shim PATH prepended: the default (scrubbed) gate still gates green" "0" "$rc"
expect "the check's environment sees the COMPILED git, not the armed wrapper" "$realgit" \
  "$(cat "$gate/gitprobe.txt" 2>/dev/null)"
[ ! -e "$work/shim-git-hit" ] && pass "the armed wrapper git was never executed" ||
  fail "the armed wrapper git executed despite the default scrub"
[ -f "$work/home/project/train-green.txt" ] &&
  pass "the scrubbed green train wrote its record" || fail "the scrubbed train wrote no green record"

# Seam off (0): the armed PATH is honored end to end — the check's git IS the wrapper,
# and the wrapper DID serve the gate's own git calls (scrub point precedes them all).
rm -f "$work/shim-git-hit" "$work/shim-gh-hit" "$work/home/project/train-green.txt" "$gate/gitprobe.txt"
out=$(PATH="$shimbin:$PATH" MULTIPI_GATE_SCRUB_POLICY_SHIMS=0 bash "$plugin/scripts/gate-train.sh" feat/20-scrub 2>&1)
rc=$?
echo "$out"
expect "seam-off: the armed posture is honored and the train still gates green" "0" "$rc"
expect "seam-off: the check's git IS the armed wrapper" "$shimbin/git" \
  "$(cat "$gate/gitprobe.txt" 2>/dev/null)"
[ -e "$work/shim-git-hit" ] && pass "seam-off: the armed wrapper served the gate's git calls" ||
  fail "seam-off: the armed wrapper never ran"
rm -f "$work/shim-git-hit" "$work/shim-gh-hit"

# Restore the fixture config (the gate reads the main-root config from disk) and the branch.
# Branch first, THEN the config: the section's own gitprobe config is committed on
# feat/20-scrub, so restoring the entry bytes while HEAD still names that branch would
# make the checkout refuse ("local changes would be overwritten") — the monolith's broken
# cp hid this by leaving the config identical to HEAD. From THIS section's entry snapshot
# (#308), verified byte-for-byte: a restore that writes nothing looks identical to one
# that works until the config matters downstream.
git checkout -q main
smoke_cfg_restore "$work/.smoke-scrub-cfg-snapshot" ||
  fail "the scrub section could not restore the entry config"
cmp -s .devloop.json "$work/.smoke-scrub-cfg-snapshot" &&
  pass "the scrub section restores its entry config byte-for-byte" ||
  fail "the scrub section left the config different from its entry snapshot"
rm -f "$work/.smoke-scrub-cfg-snapshot"

# --- gate-train.sh x scenario stage (dark-factory spec §5) ----------------------
# Store OFF: the train behaves exactly as before and the stage is never invoked.
[ ! -f "$work/home/project/logs/train-scenarios.log" ] &&
  pass "a store-off train produces no stage log (stage not invoked)" ||
  fail "a store-off train produced a stage log"

# The stage config must be COMMITTED on the gated branch: all three config readers (the
# gate's on/off call, the stage, the doctor) resolve .devloop.json from the MAIN
# worktree — the same single main-root config, whatever is checked out at the train top —
# and the fixture checks the gated branch out in the main worktree. The store (outside
# the repo) is seeded once; a canned bash judge decides, as in the stage section below.
gate_store="$work/home/project/scenarios"
rm -rf "$gate_store" && mkdir -p "$gate_store" "$work/gate-rules"
printf -- '---\nid: t10-a\ntitle: Gate stage scenario\nrequired: true\n---\n## Steps\ndo the SENTINEL-SCENE-13 thing\n' >"$gate_store/t10-a.md"
cat >"$work/grun.sh" <<'EOF'
#!/bin/sh
echo "target-gate-13"
exec sleep 30
EOF
cat >"$work/gjudge.sh" <<EOF
#!/bin/sh
touch "$work/gjudge-ran"
rule=\$(cat "$work/gate-rules/t10-a" 2>/dev/null || echo pass)
case "\$rule" in
  fail) printf '{"id":"t10-a","satisfied":0.2,"required":true,"evidence":"SENTINEL-EVID-13","missing":"the gate scenario did not fire"}\n' ;;
  *)    printf '{"id":"t10-a","satisfied":0.95,"required":true,"evidence":"SENTINEL-EVID-13 ok","missing":""}\n' ;;
esac
exit 0
EOF
chmod +x "$work/grun.sh" "$work/gjudge.sh"
gate_store_cfg() { # store-on project config, the base unit check kept
  cat >.devloop.json <<EOF
{
  "base_branch": "main",
  "fast_check": "test ! -e fast-fail",
  "checks": [{"name": "unit", "command": "./check.sh", "summary": "passed|failed"}],
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1},
  "scenarios": {"run_seconds": 5, "judge_seconds": 5, "pass": 0.8, "min_satisfaction": 0.9, "sealed": 0, "run": "$work/grun.sh", "judge": "bash $work/gjudge.sh"}
}
EOF
}

# The candidate probe must check the SAME three files the stage requires (config.ts +
# scenarios.ts + scenario-run.ts). Run the gate from a SCRIPTS COPY whose fallback
# candidate ($scripts_dir/../extension/src) is absent, leaving one INCOMPLETE candidate
# (config.ts only) in the project: a probe that accepts config.ts alone reads it as
# runnable and dies inside the stage (exit 2); the symmetric probe degrades to
# pre-stage behaviour and the train still gates green. The incomplete candidate ALSO
# carries the modules the gate's BUILT-IN checks resolve (ticket #206: vars-cli.ts
# anchors dl_ext_src; prose-gate.ts and its import closure feed the prose selector;
# ticket #274: sessionpaths.ts and liveness.ts are the decisions resolver's import
# closure behind vars-cli.ts; ticket #408: compaction.ts is config.ts's import
# closure behind vars-cli.ts) —
# in the wild the extension source is always present, so the built-in checks find
# their engine even while the stage probe degrades. What the candidate must NOT carry
# is the stage's scenarios.ts / scenario-run.ts: those are what keep it incomplete.
git checkout -q -B feat/11-probe origin/main
gate_store_cfg
git add -A && git commit -q -m "feat: store on, probe pin (Refs #11)" && git push -q -u origin feat/11-probe
rm -rf "$work/scriptscopy" && cp -r "$plugin/scripts" "$work/scriptscopy"
probe_ext="$work/project/.pi/extensions/multipi-devloop/src"
mkdir -p "$probe_ext"
for f in vars-cli.ts prose-gate.ts config.ts vars.ts prose.ts stages.ts state.ts sessionpaths.ts liveness.ts compaction.ts; do
  cp "$plugin/extension/src/$f" "$probe_ext/$f"
done
rm -f "$work/gjudge-ran" "$work/home/project/train-green.txt"
out=$(bash "$work/scriptscopy/gate-train.sh" feat/11-probe 2>&1)
rc=$?
echo "$out"
expect "the gate candidate probe requires all three stage modules" "0" "$rc"
[ ! -f "$work/home/project/logs/train-scenarios.log" ] &&
  pass "an incomplete candidate never runs the stage" || fail "the incomplete candidate ran the stage"
printf '%s' "$out" | grep -qi "scenario" &&
  fail "the degraded probe leaked scenario talk onto the gate output" ||
  pass "the degraded probe keeps the exact pre-stage output"
git -C "$gate" branch -q -D train-feat/11-probe
rm -rf "$work/scriptscopy" "$work/project/.pi" "$work/home/project/train-green.txt"

# Store on + failing check: scenarios skipped + TRAIN RED, exit 1, the stage never runs.
git checkout -q -B feat/12-redcheck origin/main
echo BROKEN >>src.txt
gate_store_cfg
git add -A && git commit -q -m "feat: broken content, store on (Refs #12)" && git push -q -u origin feat/12-redcheck
rm -f "$work/gjudge-ran"
out=$(bash "$plugin/scripts/gate-train.sh" feat/12-redcheck 2>&1)
rc=$?
echo "$out"
expect "store-on train with a failing check is red" "1" "$rc"
echo "$out" | grep -q "TRAIN RED" && pass "red train announced (failed check)" || fail "no TRAIN RED line"
echo "$out" | grep -q "scenarios skipped" &&
  pass "a failing check prints scenarios skipped" || fail "no scenarios skipped line"
[ ! -f "$work/gjudge-ran" ] && pass "the stage was not invoked (the judge never ran)" ||
  fail "the stage ran despite the failing check"
[ ! -f "$work/home/project/logs/train-scenarios.log" ] &&
  pass "the stage left no stage log" || fail "a stage log exists although the check failed"

# Store on + green checks + red stage: TRAIN RED, exit 1, NO train record; the gate's
# red output carries only the stage's safe lines (leak sentinels never appear).
git checkout -q -B feat/13-redstage origin/main
gate_store_cfg
git add -A && git commit -q -m "feat: store on, healthy content (Refs #13)" && git push -q -u origin feat/13-redstage
echo fail >"$work/gate-rules/t10-a"
rm -f "$work/gjudge-ran" "$work/home/project/train-green.txt"
out=$(bash "$plugin/scripts/gate-train.sh" feat/13-redstage 2>&1)
rc=$?
echo "$out"
expect "store-on train with a red scenario stage is red" "1" "$rc"
echo "$out" | grep -q "TRAIN RED" && pass "red train announced (red stage)" || fail "no TRAIN RED line"
[ -f "$work/gjudge-ran" ] && pass "the stage ran after the green checks" || fail "the stage did not run"
[ ! -f "$work/home/project/train-green.txt" ] &&
  pass "a red stage leaves no train record" || fail "a red stage wrote the train record"
echo "$out" | grep -qF "scenario t10-a unsatisfied (0.20, required): the gate scenario did not fire" &&
  pass "the unsatisfied line is relayed into the gate output" || fail "no unsatisfied line in the gate output"
echo "$out" | grep -q "^scenarios red: mean" &&
  pass "the red aggregate line is relayed" || fail "no red aggregate line"
printf '%s' "$out" | grep -q "SENTINEL-SCENE-13" &&
  fail "scenario text leaked onto the gate output" || pass "no scenario text on the gate output"
printf '%s' "$out" | grep -q "SENTINEL-EVID-13" &&
  fail "judge evidence leaked onto the gate output" || pass "no judge evidence on the gate output"
printf '%s' "$out" | grep -qF "$gate_store" &&
  fail "the store path leaked onto the gate output" || pass "no store path on the gate output"

# Store on + green checks + green stage: TRAIN GREEN, exit 0, the record IS written.
echo pass >"$work/gate-rules/t10-a"
rm -f "$work/gjudge-ran" "$work/home/project/train-green.txt"
out=$(bash "$plugin/scripts/gate-train.sh" feat/13-redstage 2>&1)
rc=$?
echo "$out"
expect "store-on train with a green scenario stage is green" "0" "$rc"
expect "the stage's green line is relayed" "scenarios green: mean 0.95 (1 judged, 0 unsatisfied)" \
  "$(printf '%s\n' "$out" | grep 'scenarios green')"
[ -f "$work/home/project/train-green.txt" ] &&
  pass "the green train record was written" || fail "no train record after a green stage"
# The merge-train cases below expect no gated train: clear BOTH record surfaces — the
# global slot and the per-train ledger (ticket #251).
rm -f "$work/home/project/train-green.txt"
rm -rf "$work/home/project/trains"
git checkout -q main # the merge-train cases expect the main checkout on main

# Leave the doctor/stage sections their pristine expectations: no store dir, no rules.
rm -rf "$gate_store" "$work/gate-rules"

# The co-train #32 probe pin (gate candidate-probe symmetry) leaves its feat/11-probe
# fixture branch behind (local + origin): sweep both copies at the end of the section
# so the fixture never accumulates, and pin the absence.
git branch -q -D feat/11-probe >/dev/null 2>&1 || true
git push -q origin --delete feat/11-probe >/dev/null 2>&1 || true
[ -z "$(git branch --list feat/11-probe)" ] &&
  pass "the probe pin's feat/11-probe fixture is swept (local)" ||
  fail "the probe pin's feat/11-probe fixture survives locally"
git ls-remote --exit-code origin feat/11-probe >/dev/null 2>&1 &&
  fail "the probe pin's feat/11-probe fixture survives on origin" ||
  pass "the probe pin's feat/11-probe fixture is swept (origin)"

# --- gate-train.sh x the built-in prose check (ticket #206) -----------------------
# The gate runs `prose` as a BUILT-IN check only when the config carries an explicit
# `prose` block (plain-language spec §4.2; #417: an absent block or `null` is OFF too):
# `scripts/prose-lint.sh --diff <base>` on the prose.paths files the train changes —
# one finding line per output in $logs/train-prose.log, `prose` joining the failing
# list exactly like a configured check, run DIRECTLY (never through heavy.sh). An
# absent block, `null` or `prose: false` removes the check ENTIRELY: no line, no log
# file. Six legs on a fake train:
# red on an over-limit sentence added to a tracked markdown file, green on a clean change
# outside prose.paths, absent when the config sets `prose: false`, a crashing
# selector that still reddens fail-closed while naming its captured stderr, and the
# two ticket #213 legs pinning the docs/archive/ skip: green on a train whose only
# prose.paths file is the compaction archive, red on the SAME text at a non-archive
# docs/ path, and the skip under an UNDETERMINABLE journal path (#294); plus the
# doubly-broken-config leg naming the resolver cause, never the fallback warning
# (review-292 folded into #294). The first two
# legs run on the fixture config's explicit `prose: {}` opt-in — #417 flipped the
# default to OFF, so an absent block no longer carries the check the legs pin; the
# off leg commits its own config on its branch (the fixture
# checks the gated branch out in the main worktree — the config readers resolve the
# main-root working tree, the scenario section's rule).
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP the built-in prose check section (node not found; the engine cannot run)"
else
  # The tracked markdown file the legs lint. Its base text holds ONE STALE bad sentence
  # (over the buffered word limit) that NO branch below touches: against
  # the base it is untouched text, so the gate must stay silent about it even though a
  # branch edits the same file — the --diff new-text-only contract at the gate level.
  cat >docs/GUIDE.md <<'EOF'
# Guide

The guide is clean. Old bad sentence with enough filler words to push the count well past the buffered sentence limit that the linter enforces yes ok indeed it keeps going and going far beyond the buffer indeed.
EOF
  git add docs/GUIDE.md && git commit -q -m "docs: the prose gate fixture (Refs #206)" && git push -q origin main

  # Leg 1 — RED: an over-limit sentence added to a tracked markdown file inside prose.paths.
  git checkout -q -B feat/206-buffered origin/main
  printf 'The new train must carry a sentence that runs well past the buffered sentence limit so the prose check reddens this train and proves the check still bites after the banned list left the engine for good.\n' >>docs/GUIDE.md
  git commit -q -am "docs: an over-limit sentence rides in (Refs #206)" && git push -q -u origin feat/206-buffered
  out=$(bash "$plugin/scripts/gate-train.sh" feat/206-buffered 2>&1)
  rc=$?
  echo "$out"
  expect "the prose check reddens a train that adds an over-limit sentence" "1" "$rc"
  echo "$out" | grep -q "TRAIN RED" && pass "red train announced (prose finding)" || fail "no TRAIN RED line"
  echo "$out" | grep -q "prose rc=1" && pass "the prose check reports its rc like a configured check" ||
    fail "no prose rc line on the gate output: $out"
  prose_log="$work/home/project/logs/train-prose.log"
  [ -f "$prose_log" ] && pass "the prose check has its own log file" ||
    fail "no train-prose.log (the check log is missing)"
  # Exactly ONE finding line: the appended sentence. The stale bad sentence in the base
  # text is untouched against the base and stays silent (--diff, the #204 contract).
  expect "the check log carries exactly one finding (the stale base sentence stays silent)" "1" \
    "$(grep -c ': long-sentence: ' "$prose_log" 2>/dev/null)"
  grep -qE '^docs/GUIDE.md:[0-9]+: long-sentence: ' "$prose_log" &&
    pass "the finding line names file, line and rule" ||
    fail "no <file>:<line>: long-sentence: finding in the log: $(cat "$prose_log" 2>/dev/null)"
  echo "$out" | grep -qE '^docs/GUIDE.md:[0-9]+: long-sentence: ' &&
    pass "the finding line also reaches the gate output" ||
    fail "the finding line is missing from the gate output"
  grep -qF "detail=prose" "$work/home/project/gate-last.txt" &&
    pass "the red record names prose in the failing list" ||
    fail "gate-last lacks detail=prose: $(cat "$work/home/project/gate-last.txt")"

  # Leg 2 — GREEN: a clean change outside prose.paths. The check is present (named,
  # logged, rc 0) and the train stays green — a train that changes no prose.paths file
  # leaves the check green.
  git checkout -q -B feat/206-clean origin/main
  echo "clean line" >>src.txt
  git commit -q -am "feat: a clean change outside prose.paths (Refs #206)" && git push -q -u origin feat/206-clean
  rm -f "$prose_log"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/206-clean 2>&1)
  rc=$?
  echo "$out"
  expect "a clean change outside prose.paths keeps the train green" "0" "$rc"
  echo "$out" | grep -q "TRAIN GREEN" && pass "green train announced (prose check green)" || fail "no TRAIN GREEN line"
  echo "$out" | grep -q "prose rc=0" && pass "the prose check is present and green on an untouched train" ||
    fail "no prose rc=0 line on the gate output: $out"
  [ -f "$prose_log" ] && grep -q "no prose.paths file changed" "$prose_log" &&
    pass "the green log says no prose.paths file changed" ||
    fail "the green prose log is missing or silent: $(cat "$prose_log" 2>/dev/null)"

  # Leg 3 — ABSENT: `prose: false` on the config. No prose line in the gate output,
  # no log file — the check does not exist at all.
  git checkout -q -B feat/206-off origin/main
  cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "fast_check": "test ! -e fast-fail",
  "checks": [{"name": "unit", "command": "./check.sh", "summary": "passed|failed"}],
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1},
  "prose": false
}
EOF
  git add .devloop.json && git commit -q -m "chore: the prose off-switch (Refs #206)" && git push -q -u origin feat/206-off
  rm -f "$prose_log"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/206-off 2>&1)
  rc=$?
  echo "$out"
  expect "the off-switch config still gates green" "0" "$rc"
  printf '%s' "$out" | grep -q "prose" &&
    fail "the off-switch config leaked a prose check onto the gate output" ||
    pass "prose: false carries no prose check at all"
  [ ! -f "$prose_log" ] && pass "the off-switch config leaves no prose log" ||
    fail "the off-switch config wrote a prose log"

  # Leg 4 — CRASH: the installed selector crashes (the stale/corrupt prose-gate.ts shape,
  # review-206 round 2). Fail-closed holds — rc 1, prose in the failing list — AND the
  # gate reason carries the crash's captured stderr, not the generic malformed wording.
  # The crashing stub rides the candidate dir dl_ext_src reads FIRST (the probe section's
  # mechanism): vars-cli.ts anchors it, prose-gate.ts is the stub that dies on stderr.
  git checkout -q -B feat/206-crash origin/main
  echo "a clean change for the crash leg" >>src.txt
  git commit -q -am "chore: ride the crash leg (Refs #206)" && git push -q -u origin feat/206-crash
  mkdir -p "$work/project/.pi/extensions/multipi-devloop/src"
  cp "$plugin/extension/src/vars-cli.ts" "$work/project/.pi/extensions/multipi-devloop/src/"
  cat >"$work/project/.pi/extensions/multipi-devloop/src/prose-gate.ts" <<'EOF'
console.error("STUB-SELECTOR-CRASH corrupted installed selector");
process.exit(2);
EOF
  rm -f "$prose_log"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/206-crash 2>&1)
  rc=$?
  echo "$out"
  expect "a crashing selector still reddens the train (fail-closed)" "1" "$rc"
  echo "$out" | grep -q "prose rc=1" &&
    pass "the crashed selector reports its rc like a configured check" ||
    fail "no prose rc=1 line on the gate output: $out"
  echo "$out" | grep -qF "STUB-SELECTOR-CRASH" &&
    pass "the crash's stderr text reaches the gate reason" ||
    fail "the crash reason is missing from the gate output: $out"
  echo "$out" | grep -qF "empty or malformed output" &&
    fail "the generic malformed wording replaced the captured crash reason" ||
    pass "the captured crash reason replaced the generic malformed wording"
  rm -rf "$work/project/.pi"

  # Leg 5 — GREEN: the compaction archive (ticket #213). docs-archive.sh moves the
  # OLDEST journal entries verbatim to docs/archive/DECISIONS-*.md, and the old text
  # carries over-limit sentences — the prose check skips every file
  # under docs/archive/, so a train whose only prose.paths file IS the archive stays
  # green. Leg 6 pins the skip to docs/archive/ specifically: the same text anywhere
  # else is linted prose.
  git checkout -q -B feat/213-archive-skip origin/main
  mkdir -p docs/archive
  cat >docs/archive/DECISIONS-2020-01-01--2020-06-30.md <<'EOF'
# Archived decisions (verbatim old text)

- 2020-01-01 — An archived entry that utilizes the robust vocabulary of its era, and it runs on and on past the word ceiling because nobody enforced the limit back then and the entry never stops to split itself.
- 2020-06-30 — Another verbatim entry from the archive era, which leverages the comprehensive wording of its age across one long unbroken sentence that refuses to stop before the ceiling forces a split at last.
EOF
  git add docs/archive && git commit -q -m "docs: the compaction archive rides in (Refs #213)" &&
    git push -q -u origin feat/213-archive-skip
  rm -f "$prose_log"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/213-archive-skip 2>&1)
  rc=$?
  echo "$out"
  expect "a train whose only prose.paths file is the compaction archive gates green" "0" "$rc"
  echo "$out" | grep -q "prose rc=0" &&
    pass "the prose check is present and green on the archive-only train" ||
    fail "no prose rc=0 line on the archive train: $out"
  echo "$out" | grep -q "TRAIN GREEN" &&
    pass "the archive-only train stays green" ||
    fail "the archive-only train went red: $out"
  [ -f "$prose_log" ] && grep -q "docs/archive/" "$prose_log" &&
    pass "the green prose log names the skipped archive files" ||
    fail "the green prose log lacks the skip wording: $(cat "$prose_log" 2>/dev/null)"

  # Leg 6 — RED pin: the SAME verbatim old text OUTSIDE docs/archive/ is linted
  # prose. A skip widened to all of docs/ (or a selector change that drops the file)
  # reddens here — the skip is docs/archive/ and nothing else.
  git checkout -q -B feat/213-archive-red origin/main
  cat >docs/OLD-DECISIONS-TEXT.md <<'EOF'
# Old decision text (not an archive)

- 2020-01-01 — An archived entry that utilizes the robust vocabulary of its era, and it runs on and on past the word ceiling because nobody enforced the limit back then and the entry never stops to split itself.
- 2020-06-30 — Another verbatim entry from the archive era, which leverages the comprehensive wording of its age across one long unbroken sentence that refuses to stop before the ceiling forces a split at last.
EOF
  git add docs/OLD-DECISIONS-TEXT.md &&
    git commit -q -m "docs: the same old text outside the archive (Refs #213)" &&
    git push -q -u origin feat/213-archive-red
  rm -f "$prose_log"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/213-archive-red 2>&1)
  rc=$?
  echo "$out"
  expect "the same old text outside docs/archive still reddens the prose check" "1" "$rc"
  echo "$out" | grep -q "prose rc=1" &&
    pass "the non-archive path reports its rc like a configured check" ||
    fail "no prose rc=1 line on the non-archive train: $out"
  grep -qE '^docs/OLD-DECISIONS-TEXT.md:[0-9]+: long-sentence: ' "$prose_log" &&
    pass "the finding names the non-archive file" ||
    fail "no long-sentence finding for the non-archive path: $(cat "$prose_log" 2>/dev/null)"
  echo "$out" | grep -q "TRAIN RED" &&
    pass "the non-archive train goes red" ||
    fail "the non-archive train stayed green: $out"

  # Leg 7 — the archive skip under an UNDETERMINABLE journal path (ticket #294):
  # docs.decisions cannot resolve (an unresolvable placeholder), so DECISIONS_MODE=error
  # and the archive dir is unknown. The decisions check is red fail-closed naming the
  # resolver cause — never the config's fallback warning (the #292 idiom, refined).
  # The prose check STILL skips the verbatim archive: the default archive dir is the one
  # location the loop can name without the resolver, so the old text rides no finding.
  git checkout -q -B feat/213-archive-error origin/main
  cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "fast_check": "test ! -e fast-fail",
  "checks": [{"name": "unit", "command": "./check.sh", "summary": "passed|failed"}],
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1},
  "prose": {"decision_entries": "009"},
  "docs": {"decisions": "docs/{{nope}}.md"}
}
EOF
  mkdir -p docs/archive
  cat >docs/archive/DECISIONS-2021-01-01--2021-06-30.md <<'EOF'
- 2021-01-01 — An archived entry that utilizes the robust vocabulary of its era, and it runs on and on past the word ceiling because nobody enforced the limit back then and the entry never stops to split itself.
- 2021-06-30 — Another verbatim entry from the archive era, which leverages the comprehensive wording of its age across one long unbroken sentence that refuses to stop before the ceiling forces a split at last.
EOF
  git add -A .devloop.json docs/archive &&
    git commit -q -m "chore: the undeterminable journal plus its archive (Refs #294)" &&
    git push -q -u origin feat/213-archive-error
  rm -f "$prose_log" "$work/home/project/logs/train-decisions.log" "$work/home/project/gate-last.txt"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/213-archive-error 2>&1)
  rc=$?
  echo "$out"
  expect "the undeterminable-journal train is red" "1" "$rc"
  echo "$out" | grep -q "decisions rc=1" &&
    pass "the decisions check reports its rc on the error-mode train" ||
    fail "no decisions rc=1 line on the error-mode train: $out"
  echo "$out" | grep -qF "decisions: docs.decisions: cannot resolve" &&
    pass "the decisions check names the resolver cause" ||
    fail "the decisions check did not name the resolver cause: $out"
  echo "$out" | grep -qE "^decisions: .*falling back" &&
    fail "the config fallback warning masqueraded as the named cause: $out" ||
    pass "the named cause is the resolver error, never the fallback warning"
  echo "$out" | grep -q "prose rc=0" &&
    pass "the prose check stays green on the error-mode train" ||
    fail "no prose rc=0 line on the error-mode train: $out"
  echo "$out" | grep -qF "docs/archive/ file(s) skipped" &&
    pass "the archive skip holds under error mode (the default archive dir)" ||
    fail "the error-mode train did not skip the archive: $out"

  # Leg 8 — the doubly-broken config names the resolver cause, not the fallback warning
  # (review-292, folded into #294 — the gate-train ledger captures): docs.prd cannot
  # resolve AND the prose knob warns at load. The ledger check is red naming
  # `cannot resolve`; the warning never masquerades as the cause. Same idiom as leg 7's
  # decisions capture — #292's unify mandate covers BOTH resolver captures in BOTH scripts.
  git checkout -q -B feat/292-double-broken origin/main
  cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "fast_check": "test ! -e fast-fail",
  "checks": [{"name": "unit", "command": "./check.sh", "summary": "passed|failed"}],
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1},
  "prose": {"decision_entries": "009"},
  "docs": {"prd": "docs/{{nope}}.md"}
}
EOF
  echo "a clean change for the ledger leg" >>src.txt
  git add -A .devloop.json src.txt &&
    git commit -q -m "chore: the doubly-broken docs.prd config (Refs #294)" &&
    git push -q -u origin feat/292-double-broken
  rm -f "$work/home/project/logs/train-ledger.log" "$work/home/project/gate-last.txt"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/292-double-broken 2>&1)
  rc=$?
  echo "$out"
  expect "the doubly-broken config still reddens the train (fail-closed)" "1" "$rc"
  echo "$out" | grep -q "ledger rc=1" &&
    pass "the ledger check reports its rc on the error config" ||
    fail "no ledger rc=1 line on the doubly-broken train: $out"
  echo "$out" | grep -qF "ledger: docs.prd: cannot resolve" &&
    pass "the ledger check names the resolver cause" ||
    fail "the ledger check did not name the resolver cause: $out"
  echo "$out" | grep -qE "^ledger: .*falling back" &&
    fail "the config fallback warning masqueraded as the named cause: $out" ||
    pass "the named cause is the resolver error, never the fallback warning"

  # Leave the fixture as the sections below expect it: the main checkout back on main
  # (the config readers resolve the main-root working tree) and no gated train record
  # (the merge-train cases below expect none).
  git checkout -q main
  rm -f "$work/home/project/train-green.txt"
fi

# --- gate-train.sh x the built-in decisions check (ticket #211) -----------------
# The journal is append-only: the built-in `decisions` check rides the prose selector's
# on/off and is green exactly when the train's change to docs/DECISIONS.md only adds
# lines at the end. Six legs on the #134 fixture (main carries the one-entry journal):
# green on an appended entry, red naming the first changed old line on a mid-file
# reword, absent when the config sets `prose: false`, green on an EMPTY base journal
# (review-211 finding 1), green on an ABSENT base journal and red on an UNDETERMINABLE
# base (review-211 round 2 finding 2 — the latter through a selective git wrapper under
# the armed seam). The appended and reworked lines
# are lint-clean, so the prose check stays green and the legs isolate the decisions
# verdict.
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP the built-in decisions check section (node not found; the engine cannot run)"
else
  dec_log="$work/home/project/logs/train-decisions.log"

  # Leg 1 — GREEN: an entry appended at the end of the fixture journal.
  git checkout -q -B feat/211-append origin/main
  printf -- '- 2026-01-02 — a clean appended entry for the gate pin.\n' >>docs/DECISIONS.md
  git commit -q -am "docs: an appended entry (Refs #211)" && git push -q -u origin feat/211-append
  rm -f "$dec_log"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/211-append 2>&1)
  rc=$?
  echo "$out"
  expect "an appended journal entry keeps the train green" "0" "$rc"
  echo "$out" | grep -q "decisions rc=0" &&
    pass "the decisions check is present and green on an append-only train" ||
    fail "no decisions rc=0 line on the gate output: $out"
  [ -f "$dec_log" ] && grep -q "only appends" "$dec_log" &&
    pass "the green decisions log says the train only appends" ||
    fail "the green decisions log is missing or silent: $(cat "$dec_log" 2>/dev/null)"

  # Leg 2 — RED: a mid-file reword of the base entry. The check reddens naming the
  # first changed old line (line 2 of the fixture journal); `decisions` joins the
  # failing list like any configured check.
  git checkout -q -B feat/211-midfile origin/main
  sed -i '2s/base entry/the base entry reworked/' docs/DECISIONS.md
  git commit -q -am "docs: a mid-file reword (Refs #211)" && git push -q -u origin feat/211-midfile
  rm -f "$dec_log" "$work/home/project/gate-last.txt"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/211-midfile 2>&1)
  rc=$?
  echo "$out"
  expect "a mid-file journal reword reddens the train" "1" "$rc"
  echo "$out" | grep -q "decisions rc=1" &&
    pass "the decisions check reports its rc like a configured check" ||
    fail "no decisions rc=1 line on the gate output: $out"
  echo "$out" | grep -qF "old line 2" &&
    pass "the red names the first changed old line" ||
    fail "the red does not name the changed line: $out"
  [ -f "$dec_log" ] && grep -q "old line 2" "$dec_log" &&
    pass "the decisions log carries the named line" ||
    fail "the decisions log lacks the named line: $(cat "$dec_log" 2>/dev/null)"
  grep -qF "decisions" "$work/home/project/gate-last.txt" &&
    pass "the red record names decisions in the failing list" ||
    fail "gate-last lacks decisions: $(cat "$work/home/project/gate-last.txt" 2>/dev/null)"

  # Leg 3 — ABSENT: `prose: false` on the config removes the check entirely — no line,
  # no log file (the same off-switch as the prose check).
  git checkout -q -B feat/211-off origin/main
  cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "fast_check": "test ! -e fast-fail",
  "checks": [{"name": "unit", "command": "./check.sh", "summary": "passed|failed"}],
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1},
  "prose": false
}
EOF
  git add .devloop.json && git commit -q -m "chore: the off-switch for the decisions pin (Refs #211)" && git push -q -u origin feat/211-off
  rm -f "$dec_log"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/211-off 2>&1)
  rc=$?
  echo "$out"
  expect "the off-switch config still gates green" "0" "$rc"
  printf '%s' "$out" | grep -q "decisions" &&
    fail "the off-switch config leaked a decisions check onto the gate output" ||
    pass "prose: false carries no decisions check at all"
  [ ! -f "$dec_log" ] && pass "the off-switch config leaves no decisions log" ||
    fail "the off-switch config wrote a decisions log"

  # Leg 4 — GREEN on an EMPTY base journal (review-211 finding 1, the reviewer's exact
  # repro): a hand-made empty docs/DECISIONS.md on the base once reddened an
  # append-only train — the awk FNR==NR idiom misroutes every head line when the base
  # contributes no record ("1 r" = "removed old line 1"). The check treats an empty
  # base like the absent case; this leg pins the repro green and never "removed".
  git checkout -q main
  : >docs/DECISIONS.md
  git commit -q -am "chore: empty the decisions fixture for the empty-base pin (Refs #211)" &&
    git push -q origin main
  git checkout -q -B feat/211-emptybase origin/main
  printf -- '- 2026-01-02 — first appended entry.\n- 2026-01-03 — second appended entry.\n- 2026-01-04 — third appended entry.\n' >>docs/DECISIONS.md
  git commit -q -am "docs: appends onto an empty base journal (Refs #211)" &&
    git push -q -u origin feat/211-emptybase
  rm -f "$dec_log" "$work/home/project/gate-last.txt"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/211-emptybase 2>&1)
  rc=$?
  echo "$out"
  expect "an append-only train on an empty base journal is green" "0" "$rc"
  echo "$out" | grep -q "decisions rc=0" &&
    pass "the decisions check is green on the empty-base repro" ||
    fail "no decisions rc=0 line on the empty-base run: $out"
  echo "$out" | grep -qF "decisions: the train removed" &&
    fail "the empty-base repro reddens with a removal claim" ||
    pass "the empty-base repro never claims a removed line"
  [ -f "$dec_log" ] && grep -q "every line is an append" "$dec_log" &&
    pass "the green log names the every-line-is-an-append path" ||
    fail "the green log lacks the append-path wording: $(cat "$dec_log" 2>/dev/null)"
  # Restore the fixture journal for the sections below.
  git checkout -q main
  printf '# Decisions\n- 2026-01-01 — base entry\n' >docs/DECISIONS.md
  git commit -q -am "chore: restore the decisions fixture (Refs #211)" && git push -q origin main

  # Leg 5 — GREEN on an ABSENT base journal (review-211 round 2 finding 2): the
  # check settles existence with `git cat-file -e` FIRST, so "path absent" stays
  # green — every line of the train is an append — and only a PRESENT-but-
  # unreadable path can redden (leg 6). The log names the absent path.
  git checkout -q main
  git rm -q docs/DECISIONS.md
  git commit -q -am "chore: drop the decisions fixture for the absent-base pin (Refs #211)" && git push -q origin main
  git checkout -q -B feat/211-absentbase origin/main
  printf '# Decisions\n- 2026-01-01 — first entry under the absent-base pin.\n' >docs/DECISIONS.md
  git add docs/DECISIONS.md && git commit -q -m "docs: create the journal on an absent base (Refs #211)" && git push -q -u origin feat/211-absentbase
  rm -f "$dec_log" "$work/home/project/gate-last.txt"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/211-absentbase 2>&1)
  rc=$?
  echo "$out"
  expect "a train that creates an absent base journal is green" "0" "$rc"
  echo "$out" | grep -q "decisions rc=0" &&
    pass "the decisions check is green on the absent-base train" ||
    fail "no decisions rc=0 line on the absent-base run: $out"
  [ -f "$dec_log" ] && grep -q "is new on the base" "$dec_log" &&
    pass "the absent-base green names the new-on-base path" ||
    fail "the absent-base green lacks the new-on-base wording: $(cat "$dec_log" 2>/dev/null)"
  # Restore the fixture journal for the sections below (the file is ABSENT on main:
  # the recreation is untracked, so the add is explicit — `commit -am` cannot see it).
  git checkout -q main
  printf '# Decisions\n- 2026-01-01 — base entry\n' >docs/DECISIONS.md
  git add docs/DECISIONS.md && git commit -q -m "chore: restore the decisions fixture (Refs #211)" && git push -q origin main

  # Leg 6 — RED on an UNDETERMINABLE base journal (review-211 round 2 finding 2):
  # a selective git wrapper fails ONLY the journal `git show` — the object-store
  # crash shape — while `git cat-file -e` succeeds (the path IS present). The old
  # code folded the show failure into the absent-base green; the check must now
  # redden, fail-closed. Seam 0 honors the armed PATH (the leg-20 precedent): the
  # wrapper serves the gate's own git calls and passes everything else through.
  crashbin="$work/crashbin"
  mkdir -p "$crashbin"
  printf '#!/bin/bash\nif [ "$1" = show ] && [ "$2" = "origin/main:docs/DECISIONS.md" ]; then exit 128; fi\nexec "%s" "$@"\n' "$smoke_real_git" >"$crashbin/git"
  chmod +x "$crashbin/git"
  git checkout -q -B feat/211-crashbase origin/main
  printf -- '- 2026-01-02 — an appended entry under the crashing show.\n' >>docs/DECISIONS.md
  git commit -q -am "docs: an append under the undeterminable-base pin (Refs #211)" && git push -q -u origin feat/211-crashbase
  rm -f "$dec_log" "$work/home/project/gate-last.txt"
  out=$(PATH="$crashbin:$PATH" MULTIPI_GATE_SCRUB_POLICY_SHIMS=0 bash "$plugin/scripts/gate-train.sh" feat/211-crashbase 2>&1)
  rc=$?
  echo "$out"
  expect "an undeterminable base journal reddens the train (fail-closed)" "1" "$rc"
  echo "$out" | grep -q "decisions rc=1" &&
    pass "the undeterminable base reports its rc like a configured check" ||
    fail "no decisions rc=1 line on the crash-base run: $out"
  echo "$out" | grep -qF "undeterminable" &&
    pass "the red names the undeterminable cause" ||
    fail "the red does not name the cause: $out"
  echo "$out" | grep -qF "decisions ok" &&
    fail "the crash-base run folded the failure into a green claim" ||
    pass "the crash-base run never claims green"
  # No gated train record survives this section (the invariant the cleanup below states).
  rm -f "$work/home/project/gate-last.txt" "$work/home/project/train-green.txt"

  # Leave the fixture as the sections below expect it (the same cleanup the prose
  # section performs: main checked out, no gated train record).
  git checkout -q main
  rm -f "$work/home/project/train-green.txt"
fi

# --- gate-train.sh x the built-in decisions check on a resolved journal (ticket #274) ---
# docs.decisions (default docs/DECISIONS.md) resolves through the ONE resolver, and the
# built-in decisions check reads the RESOLVED path: the journal is no longer pinned to
# docs/DECISIONS.md. The legs run on the oneshot shape — "models/{{sandbox}}/docs/
# DECISIONS.md" with a project variable — via the MULTIPI_CONFIG seam (the fixture main
# keeps its default config; the journal FILE is the only main-side change): green on an
# append naming the custom journal, red on a mid-file reword naming it, the conflict rule
# covering the custom journal as a chronological union, and a verified compaction
# accepted through the archive dir BESIDE the journal (the default path keeps
# docs/archive/; a custom journal archives to <journal-dir>/archive/).
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP the resolved-decisions-path section (node not found; the resolver cannot run)"
else
  dec274_log="$work/home/project/logs/train-decisions.log"
  dec274_cfg="$work/dec274.json"
  cat >"$dec274_cfg" <<'EOF'
{
  "base_branch": "main",
  "remote": "origin",
  "fast_check": "test ! -e fast-fail",
  "checks": [
    {"name": "unit", "command": "./check.sh", "summary": "passed|failed"},
    {"name": "lint", "command": "test -x check.sh", "heavy": false}
  ],
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1},
  "vars": {"sandbox": "alpha"},
  "docs": {"decisions": "models/{{sandbox}}/docs/DECISIONS.md"},
  "prose": {}
}
EOF
  # The custom journal on main (the base blob the check reads): two clean entries.
  git checkout -q main
  mkdir -p models/alpha/docs
  printf '# Decisions\n- 2026-01-01 — base entry one.\n- 2026-01-02 — base entry two.\n' >models/alpha/docs/DECISIONS.md
  git add models/alpha/docs/DECISIONS.md && git commit -q -m "chore: the resolved-path decisions fixture (Refs #274)" && git push -q origin main

  # Leg 1 — GREEN: an append at the end of the custom journal.
  git checkout -q -B feat/274-append origin/main
  printf -- '- 2026-01-03 — an appended entry under the resolved path.\n' >>models/alpha/docs/DECISIONS.md
  git commit -qam "docs: an append under the resolved path (Refs #274)" && git push -q -u origin feat/274-append
  rm -f "$dec274_log" "$work/home/project/gate-last.txt" "$work/home/project/train-green.txt"
  out=$(MULTIPI_CONFIG="$dec274_cfg" bash "$plugin/scripts/gate-train.sh" feat/274-append 2>&1)
  rc=$?
  echo "$out"
  expect "an append to the resolved journal is green" "0" "$rc"
  echo "$out" | grep -qF "decisions ok (the train only appends to models/alpha/docs/DECISIONS.md)" &&
    pass "the green verdict names the resolved journal" ||
    fail "the green verdict does not name the resolved journal: $out"

  # Leg 2 — RED: a mid-file reword of the custom journal, naming the path and the line.
  git checkout -q -B feat/274-midfile origin/main
  sed -i '2s/base entry one/base entry one reworked/' models/alpha/docs/DECISIONS.md
  git commit -qam "docs: a mid-file reword under the resolved path (Refs #274)" && git push -q -u origin feat/274-midfile
  rm -f "$dec274_log" "$work/home/project/gate-last.txt"
  out=$(MULTIPI_CONFIG="$dec274_cfg" bash "$plugin/scripts/gate-train.sh" feat/274-midfile 2>&1)
  rc=$?
  echo "$out"
  expect "a mid-file reword of the resolved journal reddens the train" "1" "$rc"
  echo "$out" | grep -qF "decisions: the train changed models/alpha/docs/DECISIONS.md at old line 2" &&
    pass "the red names the resolved journal and the first changed old line" ||
    fail "the red does not name the resolved journal or the line: $out"

  # Leg 3 — the conflict rule rides the resolved path: two branches appending the custom
  # journal auto-resolve as a chronological union (the default path's rule, #134).
  git checkout -q -B feat/274-colA origin/main
  printf -- '- 2026-01-05 — branch A entry\n' >>models/alpha/docs/DECISIONS.md
  git commit -qam "docs: A entry (Refs #274)" && git push -q -u origin feat/274-colA
  git checkout -q -B feat/274-colB origin/main
  printf -- '- 2026-01-03 — branch B entry\n' >>models/alpha/docs/DECISIONS.md
  git commit -qam "docs: B entry (Refs #274)" && git push -q -u origin feat/274-colB
  rm -f "$work/home/project/gate-last.txt" "$work/home/project/train-green.txt"
  out=$(MULTIPI_CONFIG="$dec274_cfg" bash "$plugin/scripts/gate-train.sh" feat/274-colA feat/274-colB 2>&1)
  rc=$?
  echo "$out"
  expect "an appending collision on the resolved journal auto-resolves and the train proceeds" "0" "$rc"
  echo "$out" | grep -qF "auto-resolved: decisions-chronological-union on models/alpha/docs/DECISIONS.md" &&
    pass "the resolved journal is rule-covered by the chronological union" ||
    fail "no auto-resolved line for the resolved journal: $out"

  # Leg 4 — the compaction leg: budget 1, the oldest entries move to the archive dir
  # BESIDE the journal, and the gate accepts the verified compaction.
  dec274_lowcfg="$work/dec274-low.json"
  cat >"$dec274_lowcfg" <<'EOF'
{
  "base_branch": "main",
  "remote": "origin",
  "fast_check": "test ! -e fast-fail",
  "checks": [
    {"name": "unit", "command": "./check.sh", "summary": "passed|failed"},
    {"name": "lint", "command": "test -x check.sh", "heavy": false}
  ],
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1},
  "vars": {"sandbox": "alpha"},
  "docs": {"decisions": "models/{{sandbox}}/docs/DECISIONS.md"},
  "prose": {"decision_entries": 1, "decision_keep": 1}
}
EOF
  git checkout -q -B feat/274-compact origin/main
  printf -- '- 2026-01-03 — a fresh entry after compaction.\n' >>models/alpha/docs/DECISIONS.md
  MULTIPI_CONFIG="$dec274_lowcfg" bash "$plugin/scripts/docs-archive.sh" journal --apply
  git add -A && git commit -q -m "docs: compact and append under the resolved path (Refs #274)" && git push -q -u origin feat/274-compact
  rm -f "$dec274_log" "$work/home/project/gate-last.txt"
  out=$(MULTIPI_CONFIG="$dec274_lowcfg" bash "$plugin/scripts/gate-train.sh" feat/274-compact 2>&1)
  rc=$?
  echo "$out"
  expect "a verified compaction of the resolved journal is accepted" "0" "$rc"
  echo "$out" | grep -qF "decisions ok (the train compacted models/alpha/docs/DECISIONS.md" &&
    pass "the compaction verdict names the resolved journal" ||
    fail "the compaction verdict does not name the resolved journal: $out"

  # Leg 5 — a config that WARNS (a fallback-able bad value: "009") must not poison the
  # resolution: the resolver's stderr warning rides a SEPARATE stream, and the append
  # on the resolved journal still gates green (the capture-pollution shape both the
  # gate's decisions check and docs-archive.sh guard with the dec_err tempfile).
  dec274_warncfg="$work/dec274-warn.json"
  cat >"$dec274_warncfg" <<'EOF'
{
  "base_branch": "main",
  "remote": "origin",
  "fast_check": "test ! -e fast-fail",
  "checks": [
    {"name": "unit", "command": "./check.sh", "summary": "passed|failed"},
    {"name": "lint", "command": "test -x check.sh", "heavy": false}
  ],
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1},
  "vars": {"sandbox": "alpha"},
  "docs": {"decisions": "models/{{sandbox}}/docs/DECISIONS.md"},
  "prose": {"decision_entries": "009"}
}
EOF
  git checkout -q -B feat/274-warn origin/main
  printf -- '- 2026-01-04 — an append under a warning-riding config.\n' >>models/alpha/docs/DECISIONS.md
  git commit -qam "docs: an append under a warning config (Refs #274)" && git push -q -u origin feat/274-warn
  rm -f "$dec274_log" "$work/home/project/gate-last.txt" "$work/home/project/train-green.txt"
  out=$(MULTIPI_CONFIG="$dec274_warncfg" bash "$plugin/scripts/gate-train.sh" feat/274-warn 2>&1)
  rc=$?
  echo "$out"
  expect "a warning-riding config still gates an append on the resolved journal green" "0" "$rc"
  echo "$out" | grep -qF "decisions ok (the train only appends to models/alpha/docs/DECISIONS.md)" &&
    pass "the warning-riding config's verdict names the resolved journal" ||
    fail "the warning-riding config broke the verdict: $out"

  # Leave the fixture as the sections below expect it: main checked out, the custom
  # journal gone (the default-path fixture is untouched), no gated train record.
  git checkout -q main
  git rm -q models/alpha/docs/DECISIONS.md
  git commit -q -m "chore: drop the resolved-path decisions fixture (Refs #274)" && git push -q origin main
  rm -rf models
  rm -f "$work/home/project/gate-last.txt" "$work/home/project/train-green.txt"
fi

# --- decisions journal compaction (ticket #212) ----------------------------------
# scripts/docs-archive.sh journal: dry run default, --apply writes, rc 0 done /
# 2 usage-config / 3 verification-failed. The pair rides the documented MULTIPI_CONFIG
# seam (prose.decision_entries = 3 the trigger, prose.decision_keep = 3 the floor — the
# fixture pins the move mechanics, not the hysteresis window; the #280 section pins that).
# The fixture journal: a 4-line preamble + 8 one-line entries (2026-01-01..08), so a
# compaction moves entries 01-05 to DECISIONS-2026-01-01--2026-01-05.md and keeps 06-08.
# Legs: the dry run moves nothing; the apply writes a verbatim archive and leaves the
# journal within budget (rerun idempotent); the corrupt hook reddens the verification
# at rc 3 with nothing written; a newest-first journal is refused at rc 2; a taken
# archive name suffixes -2; usage errors and `prose: false` exit 2; a CRLF journal
# keeps its Standing section home (the review-212 pin); a mid-journal Standing section
# clamps the move to the pre-section entries (the clamp pin); a leading-zero budget
# is refused at rc 2, naming the knob (the canonical-digit pin); an unwritable
# journal directory is refused with nothing written (the atomic-write pin). Then the gate's
# compaction leg: green when the train's added archives reconstruct every base entry
# in order (a Standing decisions section inserted on the way is tolerated; a tail
# append rides the prefix surplus), red when an old entry is dropped without an
# archive. Finally the doctor's informational
# `decisions: compact` line: over budget it prints, within budget, at prose: false and
# over an unreadable journal it stays silent (no line, no stderr), and the doctor rc
# never moves.
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP the decisions compaction section (node not found; the engine cannot run)"
else
  node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.prose={decision_entries:3,decision_keep:3};fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/dec212-small-cfg.json"
  node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.prose=false;fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/dec212-off-cfg.json"
  node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.prose={decision_entries:"009"};fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/dec212-leadingzero-cfg.json"
  dec212_arch="docs/archive/DECISIONS-2026-01-01--2026-01-05.md"
  dec212_clamp_arch="docs/archive/DECISIONS-2026-01-01--2026-01-02.md"
  dec212_journal() { # the 8-entry fixture journal: 4 preamble lines, then the entries
    printf '# Decisions\n\nDecisions the dev loop made. Newest last.\n\n'
    local d
    for d in 01 02 03 04 05 06 07 08; do
      printf -- '- 2026-01-%s — entry %s of the compaction fixture.\n' "$d" "$d"
    done
  }
  dec212_archive_is_verbatim() { # the archive holds fixture-journal lines 5-9 verbatim
    sed -n '5,9p' "$work/dec212-orig.md" | cmp -s - "$dec212_arch"
  }

  # Script legs — one branch, the journal rewritten in the working tree per leg.
  git checkout -q -B feat/212-script origin/main
  dec212_journal >docs/DECISIONS.md
  cp docs/DECISIONS.md "$work/dec212-orig.md"

  # Leg A — DRY RUN: rc 0, says what would move, writes nothing.
  out=$(MULTIPI_CONFIG="$work/dec212-small-cfg.json" bash "$plugin/scripts/docs-archive.sh" journal 2>&1); rc=$?
  echo "$out"
  expect "the dry run exits 0" "0" "$rc"
  echo "$out" | grep -qF "would move" && pass "the dry run says what would move" ||
    fail "the dry run does not announce the move: $out"
  cmp -s docs/DECISIONS.md "$work/dec212-orig.md" &&
    pass "the dry run leaves the journal byte-identical" ||
    fail "the dry run touched the journal"
  [ ! -e "$dec212_arch" ] && pass "the dry run writes no archive" ||
    fail "the dry run wrote $dec212_arch"

  # Leg B — APPLY: rc 0, verbatim archive, journal within budget, rerun idempotent.
  out=$(MULTIPI_CONFIG="$work/dec212-small-cfg.json" bash "$plugin/scripts/docs-archive.sh" journal --apply 2>&1); rc=$?
  echo "$out"
  expect "the apply exits 0" "0" "$rc"
  [ -f "$dec212_arch" ] && pass "the apply writes the dated archive" ||
    fail "no archive at $dec212_arch"
  dec212_archive_is_verbatim && pass "the archive holds the moved entries verbatim" ||
    fail "the archive is not the verbatim span of the original journal"
  { head -4 "$work/dec212-orig.md"; tail -n +10 "$work/dec212-orig.md"; } | cmp -s - docs/DECISIONS.md &&
    pass "the live journal keeps the preamble and the three newest entries, nothing else" ||
    fail "the compacted journal is not preamble + the last three entries"
  grep -c '^- 2026-01-' docs/DECISIONS.md | grep -qx 3 &&
    pass "the live journal holds exactly the budget of entries" ||
    fail "the live journal holds != 3 entries"
  cp docs/DECISIONS.md "$work/dec212-after.md"
  out=$(MULTIPI_CONFIG="$work/dec212-small-cfg.json" bash "$plugin/scripts/docs-archive.sh" journal --apply 2>&1); rc=$?
  echo "$out"
  expect "the rerun after the apply exits 0 (idempotent)" "0" "$rc"
  echo "$out" | grep -qF "nothing to move" && pass "the rerun names the within-budget path" ||
    fail "the rerun does not report nothing-to-move: $out"
  cmp -s docs/DECISIONS.md "$work/dec212-after.md" &&
    pass "the idempotent rerun leaves the journal byte-identical" ||
    fail "the rerun touched the journal"

  # Leg C — the corrupt hook: rc 3, verification failed, NOTHING written.
  cp "$work/dec212-orig.md" docs/DECISIONS.md
  rm -rf docs/archive
  out=$(MULTIPI_CONFIG="$work/dec212-small-cfg.json" MULTIPI_DOCS_ARCHIVE_TEST_CORRUPT=1 bash "$plugin/scripts/docs-archive.sh" journal --apply 2>&1); rc=$?
  echo "$out"
  expect "the corrupt hook reddens the verification at rc 3" "3" "$rc"
  echo "$out" | grep -qF "verification" && pass "the rc 3 names the verification failure" ||
    fail "the rc 3 output does not name the verification: $out"
  cmp -s docs/DECISIONS.md "$work/dec212-orig.md" &&
    pass "the refused run leaves the journal byte-identical" ||
    fail "the refused run touched the journal"
  [ ! -e docs/archive ] && pass "the refused run writes no archive directory" ||
    fail "the refused run wrote an archive"

  # Leg D — newest-first journal: refused at rc 2, nothing written.
  { printf '# Decisions\n\nDecisions the dev loop made. Newest last.\n\n';
    for d in 08 07 06 05 04 03 02 01; do
      printf -- '- 2026-01-%s — entry %s of the compaction fixture.\n' "$d" "$d"
    done; } >docs/DECISIONS.md
  cp docs/DECISIONS.md "$work/dec212-reversed.md"
  out=$(MULTIPI_CONFIG="$work/dec212-small-cfg.json" bash "$plugin/scripts/docs-archive.sh" journal --apply 2>&1); rc=$?
  echo "$out"
  expect "a newest-first journal is refused at rc 2" "2" "$rc"
  echo "$out" | grep -qF "newest last" && pass "the refusal names the newest-last rule" ||
    fail "the refusal does not name the newest-last rule: $out"
  cmp -s docs/DECISIONS.md "$work/dec212-reversed.md" &&
    pass "the refused newest-first run leaves the journal byte-identical" ||
    fail "the refused run touched the journal"

  # Leg E — a taken archive name suffixes -2 (the reference's proven handling).
  cp "$work/dec212-orig.md" docs/DECISIONS.md
  mkdir -p docs/archive
  printf 'taken\n' >"$dec212_arch"
  out=$(MULTIPI_CONFIG="$work/dec212-small-cfg.json" bash "$plugin/scripts/docs-archive.sh" journal --apply 2>&1); rc=$?
  echo "$out"
  expect "the collision apply exits 0" "0" "$rc"
  [ -f "${dec212_arch%.md}-2.md" ] && pass "the taken name suffixes the archive -2" ||
    fail "no -2 archive beside the taken $dec212_arch"
  sed -n '5,9p' "$work/dec212-orig.md" | cmp -s - "${dec212_arch%.md}-2.md" &&
    pass "the -2 archive holds the moved entries verbatim" ||
    fail "the -2 archive is not the verbatim span"
  printf 'taken\n' | cmp -s - "$dec212_arch" &&
    pass "the taken archive file is never edited" ||
    fail "the run edited the taken archive file"

  # Leg F — usage and the off-switch: rc 2, nothing written.
  cp "$work/dec212-orig.md" docs/DECISIONS.md
  rm -rf docs/archive
  bash "$plugin/scripts/docs-archive.sh" >/dev/null 2>&1; rc=$?
  expect "no subcommand is a usage error" "2" "$rc"
  bash "$plugin/scripts/docs-archive.sh" bogus >/dev/null 2>&1; rc=$?
  expect "an unknown subcommand is a usage error" "2" "$rc"
  bash "$plugin/scripts/docs-archive.sh" journal --keep 3 >/dev/null 2>&1; rc=$?
  expect "an unknown option is a usage error" "2" "$rc"
  out=$(MULTIPI_CONFIG="$work/dec212-off-cfg.json" bash "$plugin/scripts/docs-archive.sh" journal --apply 2>&1); rc=$?
  echo "$out"
  expect "prose false refuses the compaction at rc 2" "2" "$rc"
  cmp -s docs/DECISIONS.md "$work/dec212-orig.md" &&
    pass "the off-switch refusal leaves the journal byte-identical" ||
    fail "the off-switch run touched the journal"

  # Leg F2 — CRLF journal (review-212 MUST FIX pin): the awk readers strip a trailing
  # CR before any test, as the TS mirror does. Pre-fix the Standing section was
  # invisible: its lines counted as entries and moved into the archive. Post-fix the
  # section stays home and only the eight real entries count.
  { printf '# Decisions\r\n\r\nDecisions the dev loop made. Newest last.\r\n\r\n'
    printf '## Standing decisions\r\n- 2020-01-01 — #212 standing line one stays home.\r\n- 2020-01-02 — #212 standing line two stays home.\r\n\r\n'
    for d in 01 02 03 04 05 06 07 08; do
      printf -- '- 2026-01-%s — entry %s of the compaction fixture.\r\n' "$d" "$d"
    done; } >docs/DECISIONS.md
  cp docs/DECISIONS.md "$work/dec212-crlf.md"
  # The archive path is $dec212_arch: the moved entries carry the same 2026-01-01..05 dates.
  out=$(MULTIPI_CONFIG="$work/dec212-small-cfg.json" bash "$plugin/scripts/docs-archive.sh" journal --apply 2>&1); rc=$?
  echo "$out"
  expect "the CRLF apply exits 0" "0" "$rc"
  echo "$out" | grep -qF "has 8 entries" && pass "the CRLF journal counts its eight real entries" ||
    fail "the CRLF run miscounts the entries: $out"
  echo "$out" | grep -qF "moving 5 entries (lines 9-13)" && pass "the CRLF move spans exactly the five oldest entries" ||
    fail "the CRLF move is not the expected span: $out"
  sed -n '9,13p' "$work/dec212-crlf.md" | cmp -s - "$dec212_arch" &&
    pass "the CRLF archive holds the moved entries verbatim" ||
    fail "the CRLF archive is not the verbatim span"
  grep -q '^- 2020-01-' "$dec212_arch" &&
    fail "the CRLF archive swallowed the standing lines" ||
    pass "the CRLF archive holds no standing line"
  grep -c '^- 2020-01-' docs/DECISIONS.md | grep -qx 2 &&
    pass "the CRLF journal keeps both standing lines" ||
    fail "the CRLF journal lost its standing lines"
  grep -c '^- 2026-01-' docs/DECISIONS.md | grep -qx 3 &&
    pass "the CRLF journal keeps the three newest entries" ||
    fail "the CRLF journal holds != 3 entries"
  out=$(MULTIPI_CONFIG="$work/dec212-small-cfg.json" bash "$plugin/scripts/docs-archive.sh" journal 2>&1); rc=$?
  expect "the rerun on the compacted CRLF journal exits 0" "0" "$rc"
  echo "$out" | grep -qF "nothing to move" && pass "the compacted CRLF journal re-reads within budget" ||
    fail "the CRLF rerun does not report nothing-to-move: $out"

  # Leg F3 — the clamp (review-212 should-fix #1): a mid-journal Standing section
  # stops the move. Entries sit before AND after the section; the trigger (3) forces a
  # 5-entry span that crosses the heading. The clamp moves only the pre-section
  # entries: the section stays home verbatim, the archive holds only entries 01-02,
  # and the journal stays over the trigger. A future off-by-one here would archive the
  # Standing lines with byte-identity intact and the gate green — this leg reddens.
  rm -rf docs/archive
  { printf '# Decisions\n\nDecisions the dev loop made. Newest last.\n\n'
    printf -- '- 2026-01-01 — entry 01 of the clamp fixture.\n- 2026-01-02 — entry 02 of the clamp fixture.\n'
    printf '## Standing decisions\n- 2020-01-01 — #212 clamp standing line one stays home.\n- 2020-01-02 — #212 clamp standing line two stays home.\n\n'
    for d in 03 04 05 06 07 08; do
      printf -- '- 2026-01-%s — entry %s of the clamp fixture.\n' "$d" "$d"
    done; } >docs/DECISIONS.md
  cp docs/DECISIONS.md "$work/dec212-clamp.md"
  out=$(MULTIPI_CONFIG="$work/dec212-small-cfg.json" bash "$plugin/scripts/docs-archive.sh" journal --apply 2>&1); rc=$?
  echo "$out"
  expect "the clamp apply exits 0" "0" "$rc"
  echo "$out" | grep -qF "moving 2 entries (lines 5-6)" && pass "the clamp moves only the two pre-section entries" ||
    fail "the clamp did not move the expected span: $out"
  [ -f "$dec212_clamp_arch" ] && pass "the clamp writes the pre-section archive" ||
    fail "no archive at $dec212_clamp_arch"
  sed -n '5,6p' "$work/dec212-clamp.md" | cmp -s - "$dec212_clamp_arch" &&
    pass "the clamp archive holds exactly the two pre-section entries" ||
    fail "the clamp archive is not the pre-section span"
  grep -qE '^## Standing|^- 2020-' "$dec212_clamp_arch" &&
    fail "the clamp archive swallowed the Standing section" ||
    pass "the clamp archive holds no Standing line"
  { head -4 "$work/dec212-clamp.md"; sed -n '7,16p' "$work/dec212-clamp.md"; } | cmp -s - docs/DECISIONS.md &&
    pass "the Standing section stays home verbatim after the clamp" ||
    fail "the clamped journal is not preamble + section + the six newest entries"
  grep -c '^- 2020-' docs/DECISIONS.md | grep -qx 2 &&
    pass "the clamped journal keeps both Standing lines" ||
    fail "the clamped journal lost its Standing lines"
  echo "$out" | grep -qF "stays over the trigger 3" && pass "the clamp warns the journal stays over the trigger" ||
    fail "the clamp does not warn about the standing overage: $out"

  # Leg F4 — a leading-zero budget (review-212 round 3 #1): "009" passes a digit
  # test, reads decimal 9 in `[ -le ]` but OCTAL in arithmetic — pre-fix the run died
  # "value too great for base" at rc 1, unpinned. Post-fix the guard refuses at rc 2,
  # naming the knob, and writes nothing. The 12-entry journal keeps the pre-fix path
  # alive: 12 > 9, so the old code reached the arithmetic death.
  rm -rf docs/archive
  { printf '# Decisions\n\nDecisions the dev loop made. Newest last.\n\n'
    for d in 01 02 03 04 05 06 07 08 09 10 11 12; do
      printf -- '- 2026-01-%s — entry %s of the leading-zero fixture.\n' "$d" "$d"
    done; } >docs/DECISIONS.md
  cp docs/DECISIONS.md "$work/dec212-lz.md"
  out=$(MULTIPI_CONFIG="$work/dec212-leadingzero-cfg.json" bash "$plugin/scripts/docs-archive.sh" journal --apply 2>&1); rc=$?
  echo "$out"
  expect "a leading-zero budget is refused at rc 2" "2" "$rc"
  echo "$out" | grep -qF "prose.decision_entries" && pass "the leading-zero refusal names the knob" ||
    fail "the leading-zero refusal does not name the knob: $out"
  echo "$out" | grep -qF "leading zeros" && pass "the leading-zero refusal names the fault" ||
    fail "the leading-zero refusal does not explain the fault: $out"
  cmp -s docs/DECISIONS.md "$work/dec212-lz.md" &&
    pass "the refused leading-zero run leaves the journal byte-identical" ||
    fail "the leading-zero run touched the journal"
  [ ! -e docs/archive ] && pass "the refused leading-zero run writes no archive" ||
    fail "the leading-zero run wrote an archive"

  # Leg F5 — the atomic write phase (review-212 round 3 #3): the live journal's
  # directory is unwritable while docs/archive stays writable. Pre-fix the direct
  # writes SUCCEEDED anyway (the journal file itself was writable — a directory
  # bit never blocks a write to an existing file), non-atomically. Post-fix the
  # live temp stages INSIDE docs/ before any rename: rc 2, nothing written, no
  # temp residue. The half-written window (archive written, journal not) stays shut.
  cp "$work/dec212-orig.md" docs/DECISIONS.md
  rm -rf docs/archive && mkdir -p docs/archive
  chmod 555 docs
  out=$(MULTIPI_CONFIG="$work/dec212-small-cfg.json" bash "$plugin/scripts/docs-archive.sh" journal --apply 2>&1); rc=$?
  chmod 755 docs
  echo "$out"
  expect "an unwritable journal directory is refused at rc 2" "2" "$rc"
  echo "$out" | grep -qF "cannot write docs/DECISIONS.md" && pass "the unwritable-directory refusal names the journal" ||
    fail "the unwritable-directory refusal does not name the journal: $out"
  cmp -s docs/DECISIONS.md "$work/dec212-orig.md" &&
    pass "the unwritable-directory refusal leaves the journal byte-identical" ||
    fail "the unwritable-directory run touched the journal"
  [ -z "$(ls -A docs/archive)" ] && pass "the unwritable-directory run writes no archive file" ||
    fail "the unwritable-directory run wrote an archive: $(ls -A docs/archive)"
# shellcheck disable=SC2010 # suite-owned fixture dir — no hostile filenames; the glob rewrite risks an unexpanded-pattern false pass
  ls -A docs | grep -q '^\.DECISIONS' && fail "the refused run left a temp file in docs/" ||
    pass "the refused run leaves no temp file behind"

  # Gate legs — the base journal grows to the 8-entry fixture (the #211 section's
  # restore-then-push precedent), then a compaction train and a dropped-entry train.
  git checkout -q -- docs/DECISIONS.md
  rm -rf docs/archive
  git checkout -q main
  dec212_journal >docs/DECISIONS.md
  git commit -q -am "chore: the compaction fixture journal on the base (Refs #212)" && git push -q origin main

  # Leg G — GREEN: the train compacts through the script, inserts the Standing
  # decisions section (tolerated), appends one entry at the tail (the prefix-surplus
  # path, review-212 should-fix #2) and gates; the log names the compaction leg.
  git checkout -q -B feat/212-gate origin/main
  MULTIPI_CONFIG="$work/dec212-small-cfg.json" bash "$plugin/scripts/docs-archive.sh" journal --apply >/dev/null 2>&1
  # The Standing decisions section inserted after the preamble (line 5): the gate's
  # compaction leg tolerates it — the entry grammar never counts its lines.
  node -e 'const fs=require("fs");const f="docs/DECISIONS.md";const L=fs.readFileSync(f,"utf8").split("\n");L.splice(4,0,"## Standing decisions","- 2026-01-01 — #212 the standing line the compaction writes.","");fs.writeFileSync(f,L.join("\n"))'
  # The tail append: the reconstruction carries the base entries as a prefix; the
  # appended entry rides along as an extra. Green must hold (the prefix-surplus path).
  printf -- '- 2026-02-01 — #212 the appended entry rides the prefix surplus.\n' >>docs/DECISIONS.md
  git add -A docs/ && git commit -q -m "docs: compact the journal through the verified script (Refs #212)" &&
    git push -q -u origin feat/212-gate
  rm -f "$work/home/project/logs/train-decisions.log" "$work/home/project/gate-last.txt"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/212-gate 2>&1); rc=$?
  echo "$out"
  expect "the compaction train gates green" "0" "$rc"
  echo "$out" | grep -q "decisions rc=0" &&
    pass "the decisions check accepts the verified compaction" ||
    fail "no decisions rc=0 line on the compaction train: $out"
  grep -qF "compacted" "$work/home/project/logs/train-decisions.log" &&
    pass "the decisions log names the compaction leg" ||
    fail "the decisions log lacks the compaction wording: $(cat "$work/home/project/logs/train-decisions.log" 2>/dev/null)"

  # Leg H — RED: an old entry dropped with no archive stays red (the compaction leg
  # needs the added archives; a bare deletion is the append-only rule's business).
  git checkout -q -B feat/212-red origin/main
  head -9 docs/DECISIONS.md >"$work/dec212-trunc.md" # preamble + entries 01-05; 06-08 dropped
  cp "$work/dec212-trunc.md" docs/DECISIONS.md
  git commit -q -am "docs: drop three old entries without archiving (Refs #212)" && git push -q -u origin feat/212-red
  rm -f "$work/home/project/logs/train-decisions.log"
  out=$(bash "$plugin/scripts/gate-train.sh" feat/212-red 2>&1); rc=$?
  echo "$out"
  expect "a dropped old entry without an archive reddens the train" "1" "$rc"
  echo "$out" | grep -q "decisions rc=1" &&
    pass "the decisions check reports its rc like a configured check" ||
    fail "no decisions rc=1 line on the dropped-entry train: $out"
  echo "$out" | grep -qF "decisions ok" &&
    fail "the dropped-entry train folded the deletion into a green claim" ||
    pass "the dropped-entry train never claims green"

  # Doctor legs — the informational compact line over budget, silent within budget
  # and silent at prose: false; the doctor rc never moves.
  git checkout -q main
  out=$(MULTIPI_CONFIG="$work/dec212-small-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
  expect "the compact line keeps the doctor ready" "0" "$rc"
  echo "$out" | grep -qF "decisions: compact" &&
    pass "doctor reports decisions: compact over the entry budget" ||
    fail "no decisions: compact line over budget: $(echo "$out" | grep '^info decisions' || echo '<no line>')"
  out=$(bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
  echo "$out" | grep -qF "decisions: compact" &&
    fail "doctor printed the compact line within budget" ||
    pass "doctor stays silent within the entry budget"
  out=$(MULTIPI_CONFIG="$work/dec212-off-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
  echo "$out" | grep -qF "decisions: compact" &&
    fail "doctor printed the compact line under prose: false" ||
    pass "prose false prints no decisions: compact line"
  # The unreadable journal (review-212 deferred #4): no line AND no stderr. The -r
  # guard skips the count before the grammar reader ever opens it; pre-guard the
  # reader wrote its "Permission denied" open failure to stderr, and the review also
  # names an empty-count integer error — the guard closes the whole path.
  chmod 000 docs/DECISIONS.md
  out=$(MULTIPI_CONFIG="$work/dec212-small-cfg.json" bash "$plugin/scripts/doctor.sh" 2>"$work/dec212-doctor.err"); rc=$?
  chmod 644 docs/DECISIONS.md
  expect "the unreadable journal keeps the doctor ready" "0" "$rc"
  echo "$out" | grep -qF "decisions: compact" &&
    fail "doctor printed the compact line over an unreadable journal" ||
    pass "doctor stays silent over an unreadable journal"
  grep -qE 'integer expression|DECISIONS\.md' "$work/dec212-doctor.err" &&
    fail "the unreadable journal wrote stderr noise: $(cat "$work/dec212-doctor.err")" ||
    pass "the unreadable journal writes nothing on stderr"

  # Restore the fixture (the #211 section's one-entry journal on main, no gated train
  # record, no fixture branches or archives left behind).
  git checkout -q main
  printf '# Decisions\n- 2026-01-01 — base entry\n' >docs/DECISIONS.md
  git commit -q -am "chore: restore the decisions fixture (Refs #212)" && git push -q origin main
  rm -rf docs/archive
  git branch -q -D feat/212-script feat/212-gate feat/212-red
  rm -f "$work/home/project/gate-last.txt" "$work/home/project/train-green.txt" \
    "$work/home/project/logs/train-decisions.log" \
    "$work/dec212-small-cfg.json" "$work/dec212-off-cfg.json" \
    "$work/dec212-orig.md" "$work/dec212-after.md" "$work/dec212-reversed.md" "$work/dec212-trunc.md" \
    "$work/dec212-crlf.md" "$work/dec212-clamp.md" "$work/dec212-doctor.err"
fi

# --- the in-gate journal compaction step (ticket #280) --------------------------------
# The hysteresis at the gate: an OVER-trigger journal is compacted BY the gate — ONE
# extra commit on the stacked train (the record's gated head and the train ref follow
# it, so the merge carries it) — and the decisions leg verifies the reconstruction
# (the #212 contract). An UNDER-trigger train is untouched. A malformed trigger
# suspends the step with a note (the train proceeds — the #292/#294 posture); a
# failed compaction reddens the train (fail closed).
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP the in-gate compaction section (node not found; the gate cannot run)"
else
  node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.prose={decision_entries:5,decision_keep:2};fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/dec280-low.json"
  node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.prose={decision_entries:10,decision_keep:2};fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/dec280-high.json"
  node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.prose={decision_entries:"009",decision_keep:2};fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/dec280-bad.json"
  dec280_journal() { # the fixture journal: 4 preamble lines, then one line per given day
    printf '# Decisions\n\nDecisions the dev loop made. Newest last.\n\n'
    local d
    for d in "$@"; do
      printf -- '- 2026-01-%s — entry %s of the compaction fixture.\n' "$d" "$d"
    done
  }

  git checkout -q main
  dec280_journal 01 02 03 04 05 06 07 08 >docs/DECISIONS.md
  git commit -q -am "chore: the 8-entry journal base for the in-gate compaction legs (Refs #280)" && git push -q origin main

  # Leg 1 — OVER the trigger (8 entries, trigger 5): the gate compacts to the keep
  # floor as ONE commit on the train; the record and the train ref carry it; the
  # decisions leg verifies the reconstruction.
  git checkout -q -B feat/280-over origin/main
  echo "an unrelated change" >>src.txt && git commit -q -am "feat: unrelated work (Refs #280)" && git push -q -u origin feat/280-over
  rm -f "$work/home/project/train-green.txt" "$work/home/project/gate-last.txt" \
    "$work/home/project/logs/train-compact.log" "$work/home/project/logs/train-decisions.log"
  out=$(MULTIPI_CONFIG="$work/dec280-low.json" bash "$plugin/scripts/gate-train.sh" feat/280-over 2>&1)
  rc=$?
  echo "$out"
  expect "the over-trigger train gates green" "0" "$rc"
  echo "$out" | grep -qF "compacting to the keep floor" && pass "the gate names the over-trigger compaction" ||
    fail "the gate did not name the compaction: $out"
  echo "$out" | grep -qF "compact: committed" && pass "the gate reports the compaction commit" ||
    fail "no compaction commit line: $out"
  echo "$out" | grep -q "compact rc=0" && pass "the compact step reports its rc" ||
    fail "no compact rc line: $out"
  echo "$out" | grep -qF "decisions ok (the train compacted docs/DECISIONS.md" &&
    pass "the decisions leg verifies the gate's compaction" ||
    fail "the decisions leg did not verify the gate's compaction: $out"
  expect "the train carries the branch plus ONE compaction commit" "2" \
    "$(git -C "$gate" rev-list --count origin/main..train-feat/280-over)"
  expect "the record's gated head is the compaction commit" \
    "$(git -C "$gate" rev-parse train-feat/280-over)" \
    "$(awk '$1 == "feat/280-over" {print $3}' "$work/home/project/train-green.txt")"
  expect "the stacked journal sits at the keep floor" "2" \
    "$(git -C "$gate" show train-feat/280-over:docs/DECISIONS.md | grep -c '^- 2026-01-')"
  git -C "$gate" cat-file -e "train-feat/280-over:docs/archive/DECISIONS-2026-01-01--2026-01-06.md" &&
    pass "the archive rides the compaction commit" ||
    fail "no archive in the compaction commit"

  # Leg 2 — UNDER the trigger (8 entries, trigger 10): untouched — one commit on the
  # train (the branch's net delta), the record's gated head is the stacked head.
  git checkout -q -B feat/280-under origin/main
  echo "another unrelated change" >>src.txt && git commit -q -am "feat: unrelated work (Refs #280)" && git push -q -u origin feat/280-under
  rm -f "$work/home/project/train-green.txt" "$work/home/project/gate-last.txt" \
    "$work/home/project/logs/train-compact.log"
  out=$(MULTIPI_CONFIG="$work/dec280-high.json" bash "$plugin/scripts/gate-train.sh" feat/280-under 2>&1)
  rc=$?
  echo "$out"
  expect "the under-trigger train gates green" "0" "$rc"
  echo "$out" | grep -qF "within the trigger 10" && pass "the gate reports the under-trigger journal" ||
    fail "the gate did not report the under-trigger state: $out"
  expect "the under-trigger train carries exactly the branch commit" "1" \
    "$(git -C "$gate" rev-list --count origin/main..train-feat/280-under)"
  # The gated head is the STACKED head: #425 folds every branch in as one synthesized
  # net-delta commit, so it is never the remote branch head — the record's field 2 is
  # the source head, field 3 the stacked head, and the two now always differ.
  expect "the under-trigger record's gated head is the stacked train head" \
    "$(git -C "$gate" rev-parse train-feat/280-under)" \
    "$(awk '$1 == "feat/280-under" {print $3}' "$work/home/project/train-green.txt")"

  # Leg 3 — a MALFORMED trigger suspends the step with a note; the train proceeds.
  rm -f "$work/home/project/train-green.txt" "$work/home/project/gate-last.txt" \
    "$work/home/project/logs/train-compact.log"
  out=$(MULTIPI_CONFIG="$work/dec280-bad.json" bash "$plugin/scripts/gate-train.sh" feat/280-under 2>&1)
  rc=$?
  echo "$out"
  expect "the malformed-trigger train still gates green" "0" "$rc"
  echo "$out" | grep -qF "gate compaction suspended" && pass "the malformed trigger suspends the step with a note" ||
    fail "no suspension note: $out"
  expect "the suspended step leaves the train untouched" "1" \
    "$(git -C "$gate" rev-list --count origin/main..train-feat/280-under)"

  # Leg 4 — a FAILED compaction reddens the train (fail closed): a newest-first
  # journal over the trigger — the carrier refuses, nothing is committed.
  git checkout -q -B feat/280-reversed origin/main
  dec280_journal 08 07 06 05 04 03 02 01 >docs/DECISIONS.md
  git commit -q -am "docs: a newest-first journal (Refs #280)" && git push -q -u origin feat/280-reversed
  rm -f "$work/home/project/train-green.txt" "$work/home/project/gate-last.txt" \
    "$work/home/project/logs/train-compact.log"
  out=$(MULTIPI_CONFIG="$work/dec280-low.json" bash "$plugin/scripts/gate-train.sh" feat/280-reversed 2>&1)
  rc=$?
  echo "$out"
  expect "a failed compaction reddens the train" "1" "$rc"
  echo "$out" | grep -q "compact rc=1" && pass "the compact step reports its rc when it failed" ||
    fail "no compact rc line on the failed train: $out"
  echo "$out" | grep -qF "the compaction failed" && pass "the failure names the compaction" ||
    fail "the failed train does not name the compaction: $out"

  # Restore the fixture (the one-entry journal on main, no gated train record, no
  # fixture branches left behind).
  git checkout -q main
  printf '# Decisions\n- 2026-01-01 — base entry\n' >docs/DECISIONS.md
  git commit -q -am "chore: restore the decisions fixture (Refs #280)" && git push -q origin main
  rm -rf docs/archive
  git branch -q -D feat/280-over feat/280-under feat/280-reversed
  rm -f "$work/home/project/gate-last.txt" "$work/home/project/train-green.txt" \
    "$work/home/project/logs/train-compact.log" "$work/home/project/logs/train-decisions.log" \
    "$work/dec280-low.json" "$work/dec280-high.json" "$work/dec280-bad.json"
fi

# --- fake-gh + open-pr.sh -----------------------------------------------------
out=$(bash "$plugin/scripts/open-pr.sh" 2>&1)
expect "open-pr with no branch is a usage error" "2" "$?"
rm -f "$notes_dir/pr-feat_1-first.md"
out=$(bash "$plugin/scripts/open-pr.sh" feat/1-first 2>&1)
expect "open-pr without notes file (and no PR) exits 5" "5" "$?"
printf '# feat: second line (#1)\n\n## Summary\n- adds a line\n\nCloses #1\n' >"$("$plugin/scripts/paths.sh" notes feat/1-first)"
out=$(bash "$plugin/scripts/open-pr.sh" feat/1-first 2>&1)
expect "open-pr opens the PR from the notes file" "0" "$?"
expect "PR title has the leading '#' stripped" "feat: second line (#1)" \
  "$(cat "$FAKE_GH_DIR/feat_1-first.title")"
grep -q "Closes #1" "$FAKE_GH_DIR/feat_1-first.body" && pass "PR body is the rest of the notes file" ||
  fail "PR body missing Closes #1"
expect "open-pr is idempotent when the PR exists" "0" \
  "$(bash "$plugin/scripts/open-pr.sh" feat/1-first >/dev/null 2>&1; echo $?)"

# --- polish-tail.sh: the accept-tail brake (ticket #105) -----------------------
# review.max_followup_depth defaults to 2: a ticket with TWO "should-fix follow-up"
# comments is AT the cap — the next should-fix tail is accepted (findings parked
# verbatim AS A COMMENT ON THE REVIEWED TICKET — the ticket's own comment thread is
# the record, no polish-backlog ticket is ever created — verdict commented, ticket
# labelled dl/approved) instead of re-dispatching. Below the cap the script exits 10
# and changes nothing. fake-gh offline; node runs the pure decision modules.
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP polish-tail section (node not found; the decision modules cannot run)"
else
  printf 'rename the hot path\nassert the eviction order\n' >"$work/findings-105.txt"
  pt_n=$(gh issue create "Cache layer" "acceptance body" | sed 's|.*/issues/||')
  gh issue comment "$pt_n" --body "should-fix follow-up: round 1 finding"
  gh issue comment "$pt_n" --body "should-fix follow-up: round 2 finding"
  out=$(bash "$plugin/scripts/polish-tail.sh" "$pt_n" cache "$work/findings-105.txt" 2>&1); rc=$?
  echo "$out"
  expect "accept-tail at the cap parks the tail and approves (rc 0)" "0" "$rc"
  echo "$out" | grep -qF "ACCEPT-TAIL" && pass "the accept-tail verdict is announced" ||
    fail "no ACCEPT-TAIL line: $out"
  echo "$out" | grep -qF "parked as a comment on the reviewed ticket" &&
    pass "the announcement names the parking target (the reviewed ticket's own comment thread)" ||
    fail "parking target missing from the announcement: $out"
  gh issue view "$pt_n" --json title,comments | grep -oF "rename the hot path" | wc -l | tr -d ' ' |
    grep -qx 1 && pass "the findings comment is on the reviewed ticket (exactly once)" ||
    fail "findings entry not exactly once on the reviewed ticket"
  expect "no polish-backlog ticket was created (vehicle retired)" "0" \
    "$(gh issue list --state open --json title | grep -oF "Polish backlog —" | wc -l | tr -d ' ')"
  gh issue view "$pt_n" --json title,comments | grep -qF "accept-tail" &&
    pass "the verdict was commented on the ticket" || fail "no verdict comment on the ticket"
  gh issue list --state open --json number,labels | grep -F "\"number\":$pt_n," | grep -qF '"dl/approved"' &&
    pass "the ticket is dl/approved (gate-ready)" || fail "dl/approved not applied"
  # A re-run with the SAME findings at an explicit smaller cap (the ticket now carries
  # three rounds) is a NO-OP: still accepted (rc 0), but the entry is posted exactly
  # ONCE — the entry is recognised by its own bytes, never parked twice.
  cp .devloop.json "$work/.smoke-pt-backup"
  printf '{"base_branch":"main","review":{"max_followup_depth":1},"fast_check":"test ! -e fast-fail"}' >.devloop.json
  out=$(bash "$plugin/scripts/polish-tail.sh" "$pt_n" cache "$work/findings-105.txt" 2>&1); rc=$?
  echo "$out"
  expect "an explicit cap of 1 trips at one round (rc 0)" "0" "$rc"
  gh issue view "$pt_n" --json title,comments | grep -oF "rename the hot path" | wc -l | tr -d ' ' |
    grep -qx 1 && pass "the second at-cap run is a no-op (the entry is still exactly once)" ||
    fail "the second at-cap run parked the entry again"
  gh issue view "$pt_n" --json title,comments | grep -oF "accept-tail" | wc -l | tr -d ' ' |
    grep -qx 1 && pass "the verdict comment is still exactly once" ||
    fail "the re-run double-posted the verdict"
  mv "$work/.smoke-pt-backup" .devloop.json
  # Below the cap: re-dispatch stands, nothing is parked, labelled or commented.
  pt_n2=$(gh issue create "Auth expiry" "acceptance body" | sed 's|.*/issues/||')
  gh issue comment "$pt_n2" --body "should-fix follow-up: only one round so far"
  out=$(bash "$plugin/scripts/polish-tail.sh" "$pt_n2" auth "$work/findings-105.txt" 2>&1); rc=$?
  echo "$out"
  expect "below the cap the script exits 10 (re-dispatch stands)" "10" "$rc"
  echo "$out" | grep -qF "BELOW-CAP" && pass "the below-cap verdict is announced" ||
    fail "no BELOW-CAP line: $out"
  gh issue view "$pt_n2" --json title,comments | grep -qF "accept-tail" &&
    fail "a verdict comment appeared on a below-cap ticket" || pass "no verdict comment below the cap"
  gh issue view "$pt_n2" --json title,comments | grep -qF "rename the hot path" &&
    fail "a findings entry was parked on a below-cap ticket" || pass "no findings entry below the cap"
  [ ! -f "$FAKE_GH_DIR/labels/$pt_n2" ] && pass "no label applied below the cap" ||
    fail "a label was applied below the cap"
  # Usage: no args is a named usage error (rc 2).
  out=$(bash "$plugin/scripts/polish-tail.sh" 2>&1); rc=$?
  expect "polish-tail with no args is a usage error" "2" "$rc"
  echo "$out" | grep -qF "usage: polish-tail.sh" && pass "the usage line is printed" ||
    fail "no usage line: $out"
  # Close the section's tickets: later sections count the OPEN issues (the worktree-cleanup
  # board expects exactly its own four), so this section must leave the tracker as it found it.
  gh issue close "$pt_n" >/dev/null
  gh issue close "$pt_n2" >/dev/null
fi

# --- merge-train.sh -----------------------------------------------------------
# Ticket #251: acceptance is PER TRAIN (<state>/trains/). feat/3-broken never went green —
# its gate ran RED — so its merge is refused with the pinned family, whatever records the
# interleaved gates above left standing.
out=$(bash "$plugin/scripts/merge-train.sh" feat/3-broken 2>&1)
expect "merge-train refuses a train that was not gated green" "8" "$?"
echo "$out" | grep -q "no green train recorded" && pass "the ledger refusal names the missing green record" ||
  fail "ledger refusal lacks the missing-record line: $out"
# The good pair was gated green in Task 5; the re-gate refreshes its ledger entry against
# the current base, so the merge below does not depend on main's drift since.
out=$(bash "$plugin/scripts/gate-train.sh" feat/1-first feat/2-second 2>&1)
rc=$?
expect "re-gate of the good pair is green" "0" "$rc"
out=$(bash "$plugin/scripts/merge-train.sh" feat/2-second 2>&1)
expect "merge-train refuses a subset of the pending train" "8" "$?"
echo "$out" | grep -q "still to merge" && pass "subset refusal names the pending train" ||
  fail "subset refusal has no pending-train message"

out=$(bash "$plugin/scripts/merge-train.sh" feat/1-first feat/2-second 2>&1)
rc=$?
echo "$out"
expect "merge-train merges the green train in order" "0" "$rc"
git fetch -q origin
expect "origin main has both squash commits, in order" \
  "feat: other file (#2) (#$(cat "$FAKE_GH_DIR/feat_2-second.number"))|feat: second line (#1) (#$(cat "$FAKE_GH_DIR/feat_1-first.number"))" \
  "$(git log --format=%s -2 origin/main | paste -sd'|')"
git ls-remote --exit-code origin feat/1-first >/dev/null 2>&1 && fail "merged branch not deleted" ||
  pass "merged branches are deleted on origin"
git ls-remote --exit-code origin feat/2-second >/dev/null 2>&1 && fail "merged branch 2 not deleted" ||
  pass "merged branch 2 deleted on origin"
[ ! -f "$work/home/project/train-green.txt" ] && pass "the green record is consumed" ||
  fail "green record still present after merge"
[ "$(git rev-parse main)" = "$(git rev-parse origin/main)" ] && pass "main checkout fast-forwarded" ||
  fail "main checkout not fast-forwarded"
expect "fake gh reports the PR MERGED" "MERGED" "$(cat "$FAKE_GH_DIR/feat_1-first.state")"

# Missing notes file (and no PR) for a fresh gated branch.
git checkout -q -B feat/6-no-notes origin/main
echo six >six.txt && git add six.txt && git commit -q -m "feat: six (Refs #6)" && git push -q -u origin feat/6-no-notes
bash "$plugin/scripts/gate-train.sh" feat/6-no-notes >/dev/null 2>&1
expect "fresh branch gates green" "0" "$?"
out=$(bash "$plugin/scripts/merge-train.sh" feat/6-no-notes 2>&1)
expect "merge-train exits 5 on a missing notes file" "5" "$?"

# The branch changed after the gate.
git checkout -q -B feat/7-moved origin/main
echo seven >seven.txt && git add seven.txt && git commit -q -m "feat: seven (Refs #7)" && git push -q -u origin feat/7-moved
printf 'feat: seven (#7)\n\nCloses #7\n' >"$("$plugin/scripts/paths.sh" notes feat/7-moved)"
bash "$plugin/scripts/gate-train.sh" feat/7-moved >/dev/null 2>&1
git checkout -q feat/7-moved && echo more >>seven.txt && git commit -q -am "feat: more (Refs #7)" && git push -q origin feat/7-moved
out=$(bash "$plugin/scripts/merge-train.sh" feat/7-moved 2>&1)
rc=$?
echo "$out"
expect "merge-train refuses a branch that changed since the gate" "6" "$rc"

# The base moved after the gate (no conflict) -> tree differs -> re-gate.
git checkout -q -B feat/8-ok origin/main
echo ok >ok.txt && git add ok.txt && git commit -q -m "feat: ok (Refs #8)" && git push -q -u origin feat/8-ok
printf 'feat: ok (#8)\n\nCloses #8\n' >"$("$plugin/scripts/paths.sh" notes feat/8-ok)"
bash "$plugin/scripts/gate-train.sh" feat/8-ok >/dev/null 2>&1
expect "feat/8-ok gates green" "0" "$?"
git checkout -q -B side origin/main
echo moved >moved.txt && git add moved.txt && git commit -q -m "chore: main moved" && git push -q origin side:main
out=$(bash "$plugin/scripts/merge-train.sh" feat/8-ok 2>&1)
rc=$?
echo "$out"
expect "merge-train refuses when the tree differs from the gated one" "4" "$rc"

# The base moved AND conflicts -> replay conflict.
git checkout -q -B feat/9-clash origin/main
echo clash >clash.txt && git add clash.txt && git commit -q -m "feat: clash (Refs #9)" && git push -q -u origin feat/9-clash
printf 'feat: clash (#9)\n\nCloses #9\n' >"$("$plugin/scripts/paths.sh" notes feat/9-clash)"
bash "$plugin/scripts/gate-train.sh" feat/9-clash >/dev/null 2>&1
git checkout -q -B side2 origin/main
echo other-clash >clash.txt && git add clash.txt && git commit -q -m "chore: clash on main" && git push -q origin side2:main
out=$(bash "$plugin/scripts/merge-train.sh" feat/9-clash 2>&1)
rc=$?
echo "$out"
expect "merge-train refuses a replay conflict" "3" "$rc"

# --- merge-train.sh: train-ref cleanup (#26) ----------------------------------
# The aborted gates above (feat/3..9) each left their train-<branch> ref behind:
# the cleanup below may only delete the refs of the train it just fully merged.
tref() { git -C "$gate" rev-parse -q --verify "refs/heads/train-$1" 2>/dev/null; }
stage_branch() { # stage_branch BRANCH FILE CONTENT: a branch on origin/main with one new file + notes
  git checkout -q -B "$1" origin/main
  echo "$3" >"$2" && git add "$2" && git commit -q -m "feat: $2 (Refs #10)" && git push -q -u origin "$1"
  printf 'feat: %s (#10)\n\nCloses #10\n' "$2" >"$("$plugin/scripts/paths.sh" notes "$1")"
}
stage_branch feat/10-a a10.txt alpha
stage_branch feat/10-b b10.txt bravo
bash "$plugin/scripts/gate-train.sh" feat/10-a feat/10-b >/dev/null 2>&1
expect "a two-branch train gates green" "0" "$?"

# Mid-train stop: the second PR is blocked (fake-gh merge hold) -> exit 7 with the
# first branch already merged; BOTH train refs must survive for the resume.
touch "$FAKE_GH_DIR/feat_10-b.merge-hold"
out=$(bash "$plugin/scripts/merge-train.sh" feat/10-a feat/10-b 2>&1)
rc=$?
echo "$out"
expect "merge-train stops at the blocked PR with exit 7" "7" "$rc"
echo "$out" | grep -q "PR for feat/10-b is OPEN" && pass "blocked PR is named with its state" ||
  fail "blocked PR state line missing"
# The merge writes progress on the train's LEDGER entry (ticket #251); the global slot
# keeps its gate-time rows until the train is fully merged.
entry10=$(grep -l "feat/10-b" "$work"/home/project/trains/*.txt)
expect "first row merged, second still pending" \
  "feat/10-a|merged;feat/10-b|pending" \
  "$(awk '{print $1"|"$4}' "$entry10" | paste -sd';')"
expect "the pending branch's train ref survived the interruption" \
  "$(awk '$1 == "feat/10-b" {print $3}' "$entry10")" "$(tref feat/10-b)"
[ -n "$(tref feat/10-a)" ] && pass "the lower branch's train ref is still load-bearing" ||
  fail "the lower branch's train ref was deleted although stacked branches were pending"
git fetch -q origin
expect "the first branch really reached origin/main" \
  "feat: a10.txt (#10) (#$(cat "$FAKE_GH_DIR/feat_10-a.number"))" \
  "$(git log --format=%s -1 origin/main)"

# Resume WITHOUT re-gating: only the pending branch, same order.
rm -f "$FAKE_GH_DIR/feat_10-b.merge-hold"
out=$(bash "$plugin/scripts/merge-train.sh" feat/10-b 2>&1)
rc=$?
echo "$out"
expect "an interrupted train resumes without re-gating" "0" "$rc"
expect "origin main carries both squashes, in gate order" \
  "feat: b10.txt (#10) (#$(cat "$FAKE_GH_DIR/feat_10-b.number"))|feat: a10.txt (#10) (#$(cat "$FAKE_GH_DIR/feat_10-a.number"))" \
  "$(git log --format=%s -2 origin/main | paste -sd'|')"
[ ! -f "$work/home/project/train-green.txt" ] && pass "the resume consumed the green record" ||
  fail "green record still present after the resumed merge"
expect "a fully merged train leaves no train refs" "" \
  "$(git -C "$gate" for-each-ref refs/heads/train-feat/10-a refs/heads/train-feat/10-b)"
[ -n "$(tref feat/6-no-notes)" ] && pass "foreign train refs (aborted gates) are untouched" ||
  fail "cleanup deleted train refs outside its own train"

# Same invariants for a straightforward single-branch train.
stage_branch feat/10-c c10.txt charlie
bash "$plugin/scripts/gate-train.sh" feat/10-c >/dev/null 2>&1
expect "a single-branch train gates green" "0" "$?"
bash "$plugin/scripts/merge-train.sh" feat/10-c >/dev/null 2>&1
expect "the single-branch train merges" "0" "$?"
expect "the single-branch train's ref is gone" "" "$(tref feat/10-c)"
out=$(bash "$plugin/scripts/merge-train.sh" feat/10-c 2>&1)
expect "re-running after the train is gone refuses with exit 8 (refs absent)" "8" "$?"
echo "$out" | grep -q "no green train recorded" && pass "the refusal names the missing green train" ||
  fail "refusal line missing"

# A recorded green train whose train ref vanished (manual deletion) still refuses,
# via the rev-parse fallback: exit 8, not a crash and not a proceed.
stage_branch feat/10-d d10.txt delta
bash "$plugin/scripts/gate-train.sh" feat/10-d >/dev/null 2>&1
expect "feat/10-d gates green" "0" "$?"
git -C "$gate" branch -q -D train-feat/10-d
out=$(bash "$plugin/scripts/merge-train.sh" feat/10-d 2>&1)
rc=$?
echo "$out"
expect "a vanished train ref is refused with exit 8" "8" "$rc"
echo "$out" | grep -q "not the gated head" && pass "the refusal names the vanished ref" ||
  fail "vanished-ref refusal line missing"

# A REFUSED train-ref delete (e.g. the ref is checked out elsewhere) is printed, not
# silently tolerated — the residue must be diagnosable, not a silent permanent leak.
# A git shim refuses only `branch -q -D train-*` deletions.
bdshim_dir="$work/git-bdshim"
# The #68 rule (shared helper, NOT command-v): under a dogfood-armed PATH `command -v git`
# is the policy shim itself — capturing it would route the fixture's simulated refusal
# through the shim's own policy (different refusal text) and, double-wrapped, mutual-exec
# itself forever. The helper's compiled-artifact rule skips every wrapper, wherever it is.
bdshim_real=$smoke_real_git
mkdir -p "$bdshim_dir"
cat >"$bdshim_dir/git" <<EOF
#!/usr/bin/env bash
args=("\$@")
bd=0
for a in "\${args[@]}"; do
  case "\$a" in
    branch) bd=1 ;;
    train-*) [ "\$bd" = 1 ] && { echo "error: simulated refusal to delete a train ref" >&2; exit 1; } ;;
  esac
done
exec "$bdshim_real" "\$@"
EOF
chmod +x "$bdshim_dir/git"
stage_branch feat/10-e e10.txt echo
bash "$plugin/scripts/gate-train.sh" feat/10-e >/dev/null 2>&1
expect "feat/10-e gates green" "0" "$?"
out=$(PATH="$bdshim_dir:$PATH" bash "$plugin/scripts/merge-train.sh" feat/10-e 2>&1)
rc=$?
echo "$out"
expect "a refused train-ref delete does not change the merge's exit" "0" "$rc"
printf '%s\n' "$out" | grep -qF "KEPT train-feat/10-e (delete refused: error: simulated refusal to delete a train ref)" &&
  pass "the refused train-ref delete is printed with its reason" ||
  fail "no KEPT line carrying the refusal reason (a silent residue?)"
[ -n "$(tref feat/10-e)" ] &&
  pass "the refused ref really survives the merge run" ||
  fail "the sim-refused ref vanished anyway"
git -C "$gate" branch -q -D train-feat/10-e

# --- #68: double-wrap regression (the 12-hour mutual-exec spin that wedged the #65 gate)
# Rebuild the incident geometry and pin it with a bounded timeout: the fixture wrapper
# layer (bdshim, on top) over a SECOND WRAPPER LAYER over the real git. Pre-#68, resolution
# was "first executable outside my own dir": bdshim exec'd the layer below, the layer
# below exec'd bdshim — one PID mutual-exec'ing at 53 % CPU for 12 h while holding a heavy
# slot. The fix makes resolution wrapper-agnostic (compiled artifact only) in BOTH layers,
# the merge terminates, and the refusal stays the fixture's own.
# Two runs, because the lower layer plays a different role in each (review round 1):
#  (1) INCIDENT ORDER (fixture wrapper on top): armed, the lower layer is the real dogfood
#      shim dir this smoke inherits (that inheritance IS the incident); unarmed, the
#      synthetic stand-in stands in for it. The fixed upper layer skips the non-compiled
#      lower layer BY DESIGN, so that layer carries no traffic in this run: it pins that
#      the incident's PATH terminates (the regression guard), it is not a geometry proof.
#  (2) STACKED GEOMETRY (stand-in on top): the stand-in is primary, so EVERY git call
#      enters it; it logs one line per exec (the measurement asserted below), then its
#      pre-#68 rule execs the next executable `git` on PATH — the fixture wrapper. Traffic
#      genuinely crosses the layer boundary (stand-in → bdshim → real git, one hop per
#      layer). The real dogfood layer cannot play this role: its own policy text would
#      replace the fixture's refusal.
# Hermeticity (review round 2): no pin hinges on the ambient session's posture. Armed,
# the dogfood shim dir ships a `gh` shim BESIDE its `git` shim; the runs' PATHs therefore
# put the fake-gh bin dir ($work/bin) AHEAD of the sim layer, so the merge's `gh` calls
# resolve to tests/fake-gh no matter how the surrounding session is armed. The git
# geometry is untouched: the git fixtures still sit first, and $work/bin carries no git
# (run (2)'s synthetic layers ship `git` only, so the same insulation is explicit, not
# structural). Trusted-dogfood-ancestor precondition: when armed, run (1)'s lower layer
# is a REAL installed policy layer inherited from this repo's own dogfood; the pin trusts
# it to be a benign forwarding-only wrapper under the incident's PATH and does not
# re-audit it.
standin_dir="$work/olddogfood"
dw_log="$work/dw-standin.log"
rm -f "$dw_log"
mkdir -p "$standin_dir"
cat >"$standin_dir/git" <<EOF
#!/usr/bin/env bash
# Synthetic stand-in for an installed dogfood policy shim running the PRE-#68 rule:
# skip own dir, exec the first other executable \`git\` on PATH (what the mutual exec
# rode). Logs one line per exec: the measurement run (2) asserts, proving the stacked
# geometry carries traffic rather than merely sitting on PATH.
printf 'standin-exec %s\n' "\$*" >>"$dw_log"
self=\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd -P)
IFS=':'
for d in \$PATH; do
  r=\$(cd "\$d" 2>/dev/null && pwd -P) || continue
  [ "\$r" = "\$self" ] && continue
  if [ -f "\$r/git" ] && [ -x "\$r/git" ]; then exec "\$r/git" "\$@"; fi
done
echo "olddogfood stand-in: no other git on PATH" >&2
exit 127
EOF
chmod +x "$standin_dir/git"
shim_layer="$standin_dir"
first_git=$(type -P git || true)
if [ -n "$first_git" ] && [[ "$(head -c 2 -- "$first_git" 2>/dev/null)" == "#!" ]]; then
  shim_layer=$(dirname "$first_git")   # armed: the incident's lower layer is the dogfood shim itself
fi
stage_branch feat/10-f f10.txt foxtrot
bash "$plugin/scripts/gate-train.sh" feat/10-f >/dev/null 2>&1
expect "feat/10-f gates green (double-wrap pin)" "0" "$?"
# Bounded: the fix resolves in milliseconds; the pre-fix spin ran 12 h (timeout ⇒ 124).
# $work/bin (fake-gh, no git) ahead of the sim layer: `gh` stays hermetic (see above).
expect "run (1) PATH insulates gh to fake-gh ahead of the sim layer" "$work/bin/gh" \
  "$( ( PATH="$bdshim_dir:$work/bin:$shim_layer:$PATH" type -P gh ) )"
out=$(PATH="$bdshim_dir:$work/bin:$shim_layer:$PATH" timeout 60 bash "$plugin/scripts/merge-train.sh" feat/10-f 2>&1)
rc=$?
if [ "$rc" -ne 0 ]; then pkill -f "$bdshim_dir/git" 2>/dev/null || true; fi   # failure path: reap a spinning wrapper
echo "$out"
expect "the double-wrapped merge TERMINATES under the bounded timeout (no mutual-exec spin)" "0" "$rc"
printf '%s\n' "$out" | grep -qF "KEPT train-feat/10-f (delete refused: error: simulated refusal to delete a train ref)" &&
  pass "the double-wrapped merge keeps the fixture's own refusal text (KEPT line)" ||
  fail "no KEPT line with the simulated refusal (did the shim layer answer instead?)"
[ -n "$(tref feat/10-f)" ] &&
  pass "the double-wrapped refused ref really survives the merge run" ||
  fail "the double-wrapped sim-refused ref vanished anyway"
git -C "$gate" branch -q -D train-feat/10-f
# Run (2): the stacked geometry with traffic across BOTH layers — the stand-in is primary
# (first on PATH) and its pre-#68 rule hands every call to the next executable `git`, the
# fixture wrapper: stand-in → bdshim → real git, one hop per layer. $work/bin is restated
# for the same hermeticity as run (1) (explicit insulation, not structural luck).
rm -f "$dw_log"
expect "run (2) PATH insulates gh to fake-gh ahead of the sim layers" "$work/bin/gh" \
  "$( ( PATH="$standin_dir:$bdshim_dir:$work/bin:$PATH" type -P gh ) )"
stage_branch feat/10-g g10.txt golf
bash "$plugin/scripts/gate-train.sh" feat/10-g >/dev/null 2>&1
expect "feat/10-g gates green (stacked-geometry pin)" "0" "$?"
out=$(PATH="$standin_dir:$bdshim_dir:$work/bin:$PATH" timeout 60 bash "$plugin/scripts/merge-train.sh" feat/10-g 2>&1)
rc=$?
if [ "$rc" -ne 0 ]; then
  pkill -f "$bdshim_dir/git" 2>/dev/null || true
  pkill -f "$standin_dir/git" 2>/dev/null || true
fi                                                        # failure path: reap a spinning wrapper
echo "$out"
expect "the stacked-geometry merge TERMINATES under the bounded timeout" "0" "$rc"
printf '%s\n' "$out" | grep -qF "KEPT train-feat/10-g (delete refused: error: simulated refusal to delete a train ref)" &&
  pass "the refusal survives the two-layer transit (KEPT line, fixture's own text)" ||
  fail "no KEPT line with the simulated refusal after the two-layer transit"
grep -qE "^standin-exec .*branch -q -D train-feat/10-g$" "$dw_log" 2>/dev/null &&
  pass "the lower layer REALLY CARRIED THE TRAFFIC (it logged the train-ref delete it forwarded)" ||
  fail "stand-in never logged the train-ref delete: the stacked geometry was not exercised"
[ -n "$(tref feat/10-g)" ] &&
  pass "the stacked-geometry refused ref really survives the merge run" ||
  fail "the stacked-geometry sim-refused ref vanished anyway"
git -C "$gate" branch -q -D train-feat/10-g
# --- merge-train.sh: fail-closed dirty probe (absorbed from the #32 review) ----
# A ticket worktree whose `git status` CANNOT RUN must be KEPT with a loud note —
# empty-on-failure is never read as clean (the merge-time analogue of
# cleanup-worktrees.sh's "status probe failed" rule). A git shim fails only `status`;
# the merge itself completes, and the worktree + branch must survive.
git checkout -q -B feat/16-mp origin/main
echo m16 >m16.txt && git add m16.txt && git commit -q -m "feat: m16 (Refs #16)" &&
  git push -q -u origin feat/16-mp
git checkout -q main
printf 'feat: m16 (#16)\n\nCloses #16\n' >"$("$plugin/scripts/paths.sh" notes feat/16-mp)"
bash "$plugin/scripts/gate-train.sh" feat/16-mp >/dev/null 2>&1
expect "the dirty-probe branch gates green" "0" "$?"
mwd="$work/home/project/worktrees/project"
git worktree add -q "$mwd/issue-16-mp" feat/16-mp
statusshim_dir="$work/git-status-shim"
statusshim_real=$smoke_real_git   # #68: same shared resolution as bdshim_real
mkdir -p "$statusshim_dir"
cat >"$statusshim_dir/git" <<EOF
#!/usr/bin/env bash
# Fail ONLY top-level git status (plain, or with a leading -C <dir> arg); every
# other invocation passes through to the real git, arguments untouched.
# (No command-substitution metachars in this comment: it lives in an unquoted
# heredoc, so they would be executed when the shim file is generated.)
args=("\$@")
subcmd="\${args[0]:-}"
[ "\$subcmd" = "-C" ] && subcmd="\${args[2]:-}"
if [ "\$subcmd" = "status" ]; then
  echo "fatal: simulated status probe failure" >&2
  exit 1
fi
exec "$statusshim_real" "\$@"
EOF
chmod +x "$statusshim_dir/git"
out=$(PATH="$statusshim_dir:$PATH" bash "$plugin/scripts/merge-train.sh" feat/16-mp 2>&1)
rc=$?
echo "$out"
expect "the merge completes despite a failing status probe" "0" "$rc"
printf '%s\n' "$out" | grep -qF "KEPT worktree $mwd/issue-16-mp — status probe failed" &&
  pass "a failing status probe keeps the worktree with a loud note" ||
  fail "no status-probe-failed keep line (the probe read the failure as clean?)"
[ -d "$mwd/issue-16-mp" ] &&
  pass "the unclassifiable worktree survives the merge" ||
  fail "the unclassifiable worktree was destroyed at merge time"
[ -n "$(git branch --list feat/16-mp)" ] &&
  pass "the unclassifiable worktree's branch survives" ||
  fail "the unclassifiable worktree's branch was deleted"
# Tidy the fixture (smoke's own worktree; this is test-cleanup, not a deletion of
# anything the script owns). No -q: git 2.53's `worktree remove` takes no -q, and the
# next section's kept-count pins would break on the leak.
git worktree remove "$mwd/issue-16-mp"
git branch -q -D feat/16-mp
git checkout -q main

# --- the maintenance lane (ticket #283) ---------------------------------------------------
# scripts/maint-branch.sh writes a dl/maint-* branch with no ticket: the gate trains it
# beside a ticket branch, and it refuses a hand-made one.
git checkout -q -b feat/20-lane origin/main
echo "lane partner" >lane-partner.txt && git add lane-partner.txt && git commit -q -m "feat: lane partner (Refs #20)" && git push -q -u origin feat/20-lane
git checkout -q main
printf 'feat: lane partner (#20)\n\nCloses #20\n' >"$("$plugin/scripts/paths.sh" notes feat/20-lane)"

# The writer: one commit with the trailer, the notes file, and the round.
out=$(bash "$plugin/scripts/maint-branch.sh" arch -- sh -c 'echo compacted > compacted.txt' 2>&1)
rc=$?
echo "$out"
expect "maint-branch.sh writes the branch (rc 0)" "0" "$rc"
git ls-remote --heads origin 'refs/heads/dl/maint-arch-*' | grep -q 'dl/maint-arch-1' &&
  pass "the lane branch dl/maint-arch-1 exists on origin" || fail "no lane branch on origin: $out"
expect "the lane branch carries exactly ONE commit on the base" "1" \
  "$(git rev-list --count origin/main..origin/dl/maint-arch-1)"
git log -1 --format=%B origin/dl/maint-arch-1 | grep -qF "Maintenance-Branch: dl/maint-arch-1" &&
  pass "the commit carries the writer trailer" || fail "no writer trailer on the lane commit"
[ -f "$("$plugin/scripts/paths.sh" notes dl/maint-arch-1)" ] &&
  pass "the writer wrote the PR notes file" || fail "no notes file for the lane branch"

# No change means no branch (exit 1).
out=$(bash "$plugin/scripts/maint-branch.sh" noop -- true 2>&1)
rc=$?
expect "maint-branch.sh exits 1 when the command changes nothing" "1" "$rc"
git ls-remote --heads origin 'refs/heads/dl/maint-noop-*' | grep -q . &&
  fail "a no-change run wrote a branch anyway" || pass "a no-change run leaves no branch"

# The gate trains the lane branch beside a ticket branch — green, then merged.
out=$(bash "$plugin/scripts/gate-train.sh" feat/20-lane dl/maint-arch-1 2>&1)
rc=$?
echo "$out"
expect "the mixed train (ticket + lane branch) gates green" "0" "$rc"
out=$(bash "$plugin/scripts/merge-train.sh" feat/20-lane dl/maint-arch-1 2>&1)
rc=$?
echo "$out"
expect "the mixed train merges" "0" "$rc"
git fetch -q origin
grep -q compacted <(git show origin/main:compacted.txt) &&
  pass "the lane commit reached main with no ticket" || fail "the lane change never reached main"

# A hand-made dl/maint-* branch refuses: no trailer, no train.
git checkout -q -b dl/maint-forged-1 origin/main
echo forged >forged.txt && git add forged.txt && git commit -q -m "chore: hand-made lane branch" && git push -q -u origin dl/maint-forged-1
git checkout -q main
out=$(bash "$plugin/scripts/gate-train.sh" dl/maint-forged-1 2>&1)
rc=$?
echo "$out"
expect "the gate refuses a dl/maint-* branch the writer did not write" "2" "$rc"
echo "$out" | grep -q "dl/maint-forged-1" && echo "$out" | grep -q "maint-branch.sh" &&
  pass "the refusal names the branch and the writer" || fail "the refusal does not name branch and writer: $out"

# --- net-delta stacking: the merge-commit fixture (ticket #425) ---------------------------
# The shape that burned #417 and #416: the branch merged the base to escape an earlier
# conflict, main did NOT move after the merge, and the old commit replay still met
# contradictory hunks (TRAIN rebase conflict). The stack folds each branch in as its
# NET delta — one merge-squash commit — so the merge commit is no obstacle.
git checkout -q -B feat/425-fixture origin/main
printf 'alpha\nbeta\ngamma\n' >merge-target.txt && git add merge-target.txt &&
  git commit -q -m "chore: merge-fixture target (Refs #425)" && git push -q -u origin feat/425-fixture
git checkout -q -b feat/425-merge origin/main
printf 'alpha\nbeta-b\ngamma\n' >merge-target.txt
git commit -q -am "feat: beta-b (Refs #425)"
git checkout -q main
printf 'alpha\nbeta-m\ngamma\n' >merge-target.txt
git commit -q -am "feat: beta-m on main" && git push -q origin main
git checkout -q feat/425-merge
git merge origin/main >/dev/null 2>&1
printf 'alpha\nbeta-bm\ngamma\n' >merge-target.txt
git add merge-target.txt && git commit -q -m "merge: resolve both sides (Refs #425)"
git push -q -u origin feat/425-merge
git checkout -q main
out=$(bash "$plugin/scripts/gate-train.sh" feat/425-merge 2>&1)
rc=$?
echo "$out"
expect "a branch carrying a merge commit of the base stacks green" "0" "$rc"
expect "the stacked tree carries the branch's merged resolution" \
'alpha
beta-bm
gamma' \
"$(git -C "$gate" show train-feat/425-merge:merge-target.txt)"
expect "the merge-commit branch stacks as ONE commit on the base" "1" \
"$(git -C "$gate" rev-list --count origin/main..train-feat/425-merge)"

# A plain stale-base branch (never merged the base) still stacks on the latest base.
git checkout -q -B feat/425-stale feat/425-fixture
echo "from the stale base" >stale-note.txt && git add stale-note.txt &&
  git commit -q -m "feat: stale-base work (Refs #425)" && git push -q -u origin feat/425-stale
git checkout -q main
out=$(bash "$plugin/scripts/gate-train.sh" feat/425-stale 2>&1)
rc=$?
echo "$out"
expect "a plain stale-base branch still stacks green" "0" "$rc"
expect "the stale-base branch's change rides the stacked train" "from the stale base" \
"$(git -C "$gate" show train-feat/425-stale:stale-note.txt)"

git checkout -q main
smoke_part_done
