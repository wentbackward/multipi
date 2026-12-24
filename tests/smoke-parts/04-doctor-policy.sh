#!/usr/bin/env bash
# tests/smoke-parts/04-doctor-policy.sh — doctor.sh sections and the policy.sh surface.
# Migrated verbatim from the tests/smoke.sh monolith by #308; the legs are unchanged.
# mkcfg and write_scen live in tests/smoke-lib.sh; $store_dir is set by this part's first use.
# $plugin / $work / $smoke_real_git are set by smoke_part_init (smoke-lib.sh); the checker
# cannot see assignments across the source boundary — the SC2154 wiki's own remedy applies.
# shellcheck disable=SC2154
set -u
. "${BASH_SOURCE[0]%/*}/../smoke-lib.sh"
smoke_part_init "04-doctor-policy"
smoke_seed_project

# --- doctor.sh ----------------------------------------------------------------
out=$(bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
expect "doctor is ready in a healthy fixture" "0" "$rc"
echo "$out" | grep -q "doctor: ready" && pass "doctor prints ready" || fail "doctor did not print ready"
echo "$out" | grep -q "extension runtime" &&
  fail "doctor probed the extension runtime without an installed extension" ||
  pass "doctor silently skips the extension runtime check"

# --- doctor.sh: the role report (spec 2026-12-09 §1) -------------------------------
# The healthy fixture lists its roles; a `roles.<name>` override that names no role is a
# counted PROBLEM (a typo would silently pin nothing), a known one is an ok line.
echo "$out" | grep -qE "^ok      roles: [0-9]+ \(" &&
  pass "doctor lists the dispatchable roles" || fail "doctor printed no roles line"
node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.roles={nobody:{model:"x/y"},verifier:{model:"x/v",thinking:"high"}};fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/roles-cfg.json"
out=$(MULTIPI_CONFIG="$work/roles-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "a roles override for an unknown role is a problem" "1" "$rc"
echo "$out" | grep -qF "PROBLEM roles.nobody in the config names no role" &&
  pass "the PROBLEM names the unknown role override" || fail "no PROBLEM line for roles.nobody"
echo "$out" | grep -qF "ok      roles.verifier: model x/v, thinking high" &&
  pass "a known role override is reported with its model and thinking" || fail "no ok line for roles.verifier"

# --- doctor.sh: stages (spec 2026-12-09 §2) ----------------------------------------
# A stage whose role does not exist, and an entry the parser drops (invalid `at`), are
# counted PROBLEMs; a stage on a status-contract role is one too.
node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.stages=[{name:"design",role:"nobody",at:"review"},{name:"late",role:"verifier",at:"post-merge"},{name:"audit",role:"verifier",at:"review",prepare:"true"}];fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/stages-cfg.json"
out=$(MULTIPI_CONFIG="$work/stages-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "invalid stages make the doctor fail" "1" "$rc"
echo "$out" | grep -qF "PROBLEM stage design (review, role nobody, required): the role does not exist" &&
  pass "doctor names a stage whose role does not exist" || fail "no PROBLEM for the stage with an unknown role"
echo "$out" | grep -qF "PROBLEM 1 stages entry(ies) are invalid and were dropped" &&
  pass "doctor counts a dropped stage entry (invalid at)" || fail "no PROBLEM for the dropped stage entry"
echo "$out" | grep -qF "PROBLEM stage audit (review, role verifier, required): the role has contract status" &&
  pass "doctor refuses a stage on a status-contract role" || fail "no PROBLEM for the status-contract stage"
echo "$out" | grep -qF "plan loop: review on, max_rounds 15, design direction not set" &&
  pass "doctor reports the plan loop settings" || fail "no plan loop line"
echo "$out" | grep -qF "stage ticket-review (ticket, role plan-reviewer, required)" &&
  pass "doctor checks the built-in ticket-review stage" || fail "no line for the built-in ticket-review stage"
echo "$out" | grep -q "doctor: 3 problem(s)" &&
  pass "the three stage problems feed the ready count" || fail "stage problems were not counted (got: $(echo "$out" | tail -1))"

# --- doctor.sh: variables (spec 2026-12-09-config-variables) -----------------------
# A good variable is listed with its value; a missing file, a reserved name, an unknown
# placeholder in an expanding key are counted PROBLEMs; a placeholder in `prepare` is a note.
printf 'alpha\n' > "$work/vars-active"; cp "$work/vars-active" ./DOCTOR_VARS_ACTIVE
node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.vars={sandbox:{file:"DOCTOR_VARS_ACTIVE"},tier:"small",gone:{file:"no-such-file"},spec:"x"};c.plan={design_direction:"models/{{sandbox}}/{{nope}}.md"};c.stages=[{name:"audit",role:"code-reviewer",at:"review",paths:["models/{{sandbox}}/**"],prepare:"echo {{sandbox}}"}];fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/vars-cfg.json"
out=$(MULTIPI_CONFIG="$work/vars-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
rm -f ./DOCTOR_VARS_ACTIVE
expect "invalid variables make the doctor fail" "1" "$rc"
echo "$out" | grep -qF "vars.sandbox = alpha (first line of DOCTOR_VARS_ACTIVE)" &&
  pass "doctor lists a file variable with its current value" || fail "no ok line for vars.sandbox"
echo "$out" | grep -qF "vars.tier = small" &&
  pass "doctor lists a fixed variable" || fail "no ok line for vars.tier"
echo "$out" | grep -qF "PROBLEM vars.gone: the file is missing or unreadable" &&
  pass "doctor fails on a missing variable file" || fail "no PROBLEM for the missing variable file"
echo "$out" | grep -qF "PROBLEM vars.spec: the name is reserved" &&
  pass "doctor fails on the reserved variable name" || fail "no PROBLEM for the reserved name"
echo "$out" | grep -qF "PROBLEM plan.design_direction names {{nope}}, which is no known variable" &&
  pass "doctor fails on an unknown placeholder" || fail "no PROBLEM for the unknown placeholder"
echo "$out" | grep -q "stages\[0\].prepare holds a {{name}} placeholder, but this key does not expand variables" &&
  pass "doctor warns on a placeholder in a key that does not expand" || fail "no note for the placeholder in prepare"

# --- docs config keys and the ledger (spec 2026-12-12 §1–§2, ticket #187) ------------
# docs.prd / docs.ledger resolve through the ONE resolver (vars-cli path, the current
# project values): one resolved path per line in array order, nothing without docs.prd,
# rc 2 naming the key and the variable on an unresolved placeholder. The doctor checks the
# docs surface ONLY when docs.prd is set: a missing PRD file is a PROBLEM naming the file;
# the ledger ABSENT is the not-seeded note (the normal phase-0 state), never a PROBLEM; a
# ledger present but unparseable is a PROBLEM naming the line.
printf 'alpha\n' >"$work/project/DOCS_SANDBOX"
mkdir -p "$work/project/docs/alpha"
echo "# MINEWORLD.PRD.md" >"$work/project/docs/alpha/PRD.md"
docs_mkcfg() { # docs_mkcfg OUTPATH FRAGMENT — the project config with a JSON fragment merged in
  # node -e: argv[1] is the FIRST user argument ($1 = OUTPATH), argv[2] the fragment ($2):
  # the parse reads argv[2], the write targets argv[1]. (The gate round had them swapped:
  # JSON.parse of the PATH died "Unexpected token /" and no fixture config was ever written.)
  (cd "$work/project" && node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));Object.assign(c,JSON.parse(process.argv[2]));fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$1" "$2")
}
docs_cli() { # docs_cli CFG KEY... — the CLI in the project with the fixture config
  (cd "$work/project" && MULTIPI_CONFIG="$1" node "$plugin/extension/src/vars-cli.ts" "${@:2}" 2>"$work/docs-cli-err")
}
docs_mkcfg "$work/docs-multi-cfg.json" '{"vars":{"sandbox":{"file":"DOCS_SANDBOX"}},"docs":{"prd":["docs/{{sandbox}}/PRD.md","docs/OTHER.md"]}}'
out=$(docs_cli "$work/docs-multi-cfg.json" path docs.prd); rc=$?
expect "vars-cli path docs.prd is rc 0" "0" "$rc"
expect "vars-cli path prints one resolved line per docs.prd entry, in array order (a file-backed {{sandbox}} resolved)" \
  "$work/project/docs/alpha/PRD.md
$work/project/docs/OTHER.md" "$out"
docs_mkcfg "$work/docs-def-cfg.json" '{"docs":{"prd":"docs/alpha/PRD.md"}}'
out=$(docs_cli "$work/docs-def-cfg.json" path docs.ledger)
expect "vars-cli path docs.ledger defaults to docs/PROGRESS.md when docs.prd is set" "$work/project/docs/PROGRESS.md" "$out"
docs_mkcfg "$work/docs-ledgeronly-cfg.json" '{"docs":{"ledger":"docs/PROGRESS.md"}}'
out=$(docs_cli "$work/docs-ledgeronly-cfg.json" path docs.ledger); rc=$?
expect "an explicit docs.ledger without docs.prd stays dormant" "0|" "$rc|$out"
out=$(docs_cli "$work/project/.devloop.json" path docs.prd); rc=$?
expect "both docs keys stay undefined without docs.prd (no other behaviour changes)" "0|" "$rc|$out"
docs_mkcfg "$work/docs-nope-cfg.json" '{"docs":{"prd":"docs/{{nope}}/PRD.md"}}'
out=$(docs_cli "$work/docs-nope-cfg.json" path docs.prd); rc=$?
expect "vars-cli path is rc 2 on an unresolved placeholder" "2" "$rc"
grep -qF "docs.prd" "$work/docs-cli-err" && grep -qF '{{nope}}' "$work/docs-cli-err" &&
  pass "the CLI error names the key and the variable" || fail "CLI error: $(cat "$work/docs-cli-err")"
# The doctor legs: resolution happens BEFORE the exists/parse checks.
docs_mkcfg "$work/docs-missing-cfg.json" '{"docs":{"prd":"docs/nope.md"}}'
out=$(MULTIPI_CONFIG="$work/docs-missing-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "a missing docs.prd file makes the doctor fail" "1" "$rc"
echo "$out" | grep -qF "PROBLEM docs.prd: the file is missing: $work/project/docs/nope.md" &&
  pass "doctor names the missing PRD file" || fail "no PROBLEM for the missing PRD file"
printf '# Progress\n## S\n- [x] No ticket here\n' >"$work/project/docs/PROGRESS.md"
out=$(MULTIPI_CONFIG="$work/docs-def-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "an unparseable ledger makes the doctor fail" "1" "$rc"
echo "$out" | grep -qF "PROBLEM docs.ledger: line 3" &&
  pass "doctor names the malformed ledger line" || fail "no PROBLEM naming the ledger line"
rm -f "$work/project/docs/PROGRESS.md"
out=$(MULTIPI_CONFIG="$work/docs-def-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "an absent ledger keeps the doctor ready (the note, never a PROBLEM)" "0" "$rc"
echo "$out" | grep -qF "ledger not seeded yet: $work/project/docs/PROGRESS.md" &&
  pass "doctor notes the unseeded ledger" || fail "no not-seeded note for the absent ledger"
echo "$out" | grep -qF "PROBLEM docs.ledger" &&
  fail "the absent ledger drew a PROBLEM" || pass "the absent ledger draws no PROBLEM"
mkdir -p "$work/project/models/alpha/docs"
printf '# Progress\n## S\n- [ ] A — #1\n' >"$work/project/models/alpha/docs/PROGRESS.md"
docs_mkcfg "$work/docs-models-cfg.json" '{"vars":{"sandbox":{"file":"DOCS_SANDBOX"}},"docs":{"prd":"docs/alpha/PRD.md","ledger":"models/{{sandbox}}/docs/PROGRESS.md"}}'
out=$(MULTIPI_CONFIG="$work/docs-models-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "the doctor resolves docs.ledger through the variable before the checks" "0" "$rc"
echo "$out" | grep -qF "ledger $work/project/models/alpha/docs/PROGRESS.md" &&
  pass "doctor checks the variable-resolved ledger path" || fail "no line for the resolved ledger path"
echo "$out" | grep -qE "docs\.(prd|ledger)\[[0-9]*\]? holds a \{\{name\}\} placeholder" &&
  fail "an expanded docs key drew the literal note" || pass "the expanded docs keys draw no literal-note line"
docs_mkcfg "$work/docs-varnope-cfg.json" '{"docs":{"prd":"docs/alpha/PRD.md","ledger":"models/{{nope}}/docs/PROGRESS.md"}}'
out=$(MULTIPI_CONFIG="$work/docs-varnope-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "an unresolved variable in the docs keys makes the doctor fail" "1" "$rc"
echo "$out" | grep -qF '{{nope}}' &&
  pass "doctor names the unresolved variable" || fail "no variable named for the unresolved placeholder"
# The resolved decisions journal (ticket #274): the doctor's existence line, the compact
# line and the literal-key exemption follow docs.decisions — the journal is no longer
# pinned to docs/DECISIONS.md, and a placeholder in docs.decisions is NOT literal text.
docs_mkcfg "$work/docs-dec274-cfg.json" '{"vars":{"sandbox":"alpha"},"docs":{"decisions":"models/{{sandbox}}/docs/DECISIONS.md"},"prose":{"decision_entries":1}}'
mkdir -p "$work/project/models/alpha/docs"
printf '# Decisions\n- 2026-01-01 — one.\n- 2026-01-02 — two.\n' >"$work/project/models/alpha/docs/DECISIONS.md"
out=$(MULTIPI_CONFIG="$work/docs-dec274-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
echo "$out" | grep -qF "ok      decisions journal models/alpha/docs/DECISIONS.md" &&
  pass "the doctor names the resolved journal on the existence line" ||
  fail "no existence line for the resolved journal: $(echo "$out" | grep -i decisions)"
echo "$out" | grep -qF "info decisions: compact — 2 entries over the prose.decision_entries trigger (1)" &&
  pass "the doctor counts the resolved journal for the compact line" ||
  fail "no compact line counting the resolved journal: $(echo "$out" | grep -i decisions)"
echo "$out" | grep -qF "docs.decisions holds a {{name}} placeholder" &&
  fail "docs.decisions drew the literal-placeholder note" ||
  pass "docs.decisions is exempt from the literal-placeholder note"
rm -f "$work/project/models/alpha/docs/DECISIONS.md"
# A resolver that cannot RUN AT ALL (a broken extension copy under a foreign manifest —
# the #37 incident shape: type:commonjs forces CJS parsing of the ESM .ts sources) is
# the factory posture: a note carrying the reason, never a PROBLEM (the gate round's
# blanket rc≠0⇒problem mapping turned that note into doctor rc 1). The note rides only
# when docs.prd is set — a dormant config stays silent. The runtime probe needs its
# node_modules stub to stay quiet (the #37 pattern), or the leg would assert on the probe.
mkdir -p "$work/project/.pi/extensions/multipi-devloop" node_modules/typebox node_modules/@earendil-works/pi-coding-agent
cp -R "$plugin/extension/src" "$work/project/.pi/extensions/multipi-devloop/src"
printf '{"name":"multipi-devloop","type":"commonjs"}\n' >"$work/project/.pi/extensions/multipi-devloop/package.json"
printf '{"name":"typebox","version":"0.0.0","main":"index.js"}' >node_modules/typebox/package.json
echo 'module.exports = {}; ' >node_modules/typebox/index.js
printf '{"name":"@earendil-works/pi-coding-agent","version":"0.0.0","main":"index.js"}' >node_modules/@earendil-works/pi-coding-agent/package.json
echo 'module.exports = {}; ' >node_modules/@earendil-works/pi-coding-agent/index.js
out=$(MULTIPI_CONFIG="$work/docs-def-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "a docs resolver that cannot run keeps the doctor ready" "0" "$rc"
echo "$out" | grep -qF "docs report unavailable (resolver failed:" &&
  pass "the unavailable resolver is noted with its reason" ||
  fail "no reason-carrying note for the unavailable docs resolver (got: $(echo "$out" | grep -F "docs report" || echo "<no docs note>"))"
rm -rf "$work/project/.pi" "$work/project/node_modules"
out=$(bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "the doctor is unchanged without docs.prd" "0" "$rc"
echo "$out" | grep -qF "docs.prd" &&
  fail "the doctor mentioned the docs keys without docs.prd" || pass "the doctor is silent about the docs keys without docs.prd"
# The fixtures this section created (and only them): docs/ itself PRE-EXISTS — the
# gate-train fixture (#134) tracks docs/DECISIONS.md there — so removing the directory
# leaked a deleted tracked file into the reclaim/focused-render preconditions (gate round).
rm -f "$work/project/DOCS_SANDBOX" "$work/project/docs/PROGRESS.md"
rm -rf "$work/project/docs/alpha" "$work/project/models"

# --- doctor.sh: the prose trend line (plain-language spec §4.5, ticket #210) ---------
# ONE information line — never a PROBLEM, never counted: the ready count and the rc
# are untouched whatever the content (long text does not stop the loop). The share
# comes from the ONE engine over the WHOLE file (lintProseWithTotals — no second
# sentence splitter); a zero-sentence file prints the pinned `n/a` placeholder — never
# NaN or Infinity; the open-ticket count lints each open body with both rule ids
# (fake-gh offline); gh unusable degrades that part to an explicit unavailable note
# while the file shares still print; #417: prose off prints the off state line
# `info prose: off (default; opt in with a prose block)` instead of silence. Fixtures:
# prose-doctor/mixed.md = 3 sentences, 1 over the limit; prose-doctor/empty.md =
# heading + fence + separator structure ONLY (zero sentences). The two pinned issues
# ride the shared fake tracker and are dropped again below (the lc-section discipline).
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP doctor prose-trend section (node not found; the engine cannot run)"
else
  mkdir -p prose-doctor
  # The over-limit sentence rides the buffered contract (#414): the lint flags only
  # strictly past cap + buffer (25 + 5 = 30 words). It reuses the wording 12-gate-
  # ledger-prose-decision.sh pins as its BADLINE.
  pd_bad='Old bad sentence with enough filler words to push the count well past the buffered sentence limit that the linter enforces yes ok indeed it keeps going and going far beyond the buffer indeed.'
  printf 'Short one here. Another short one here.\n\n%s\n' "$pd_bad" >prose-doctor/mixed.md
  printf '# Only structure here\n\n```\ncode words are not prose.\n```\n\n| --- | --- |\n' >prose-doctor/empty.md
  node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.prose={paths:["prose-doctor/*.md"]};fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/prose-cfg.json"
  node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.prose=false;fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/prose-off-cfg.json"
  pd_pin=$(gh issue create --title "Prose doctor pin" --body "$(printf '%s\nSecond line stays clean indeed.' "$pd_bad")" | sed 's|.*/issues/||')
  pd_clean=$(gh issue create --title "Prose doctor clean" --body "Clean body with nothing to flag." | sed 's|.*/issues/||')
  out=$(MULTIPI_CONFIG="$work/prose-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
  expect "the prose trend line keeps the doctor ready (findings present, content never blocks)" "0" "$rc"
  echo "$out" | grep -qF "info prose: prose-doctor/empty.md n/a; prose-doctor/mixed.md 1/3 (33%); open tickets with findings: 1" &&
    pass "the info prose line pins the zero-sentence n/a, the 1/3 share and the findings-ticket count" ||
    fail "the info prose line is missing or misworded: $(echo "$out" | grep '^info prose:' || echo '<no line>')"
  echo "$out" | grep "^info prose:" | grep -qiE "nan|infinity" &&
    fail "the info prose line carries NaN or Infinity" || pass "the info prose line carries no NaN or Infinity"
  # gh unusable (the list query failing): the ticket part notes unavailable, the file
  # shares still print, and the rc is STILL untouched (the failure seam is fake-gh's
  # documented one; the stale-label scan above degrades silently on the same failure).
  out=$(FAKE_GH_FAIL_ISSUE_LIST=1 MULTIPI_CONFIG="$work/prose-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
  expect "an unusable tracker keeps the doctor ready" "0" "$rc"
  echo "$out" | grep -qF "info prose: prose-doctor/empty.md n/a; prose-doctor/mixed.md 1/3 (33%); open tickets: unavailable (gh)" &&
    pass "the unavailable tracker is noted while the file shares still print" ||
    fail "the gh-unavailable leg is missing or misworded: $(echo "$out" | grep '^info prose:' || echo '<no line>')"
  # The off state (#417): the default is visible — prose off prints ONE info line
  # naming the off state and the opt-in, whether the block is false or absent.
  out=$(MULTIPI_CONFIG="$work/prose-off-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
  expect "prose false keeps the doctor ready" "0" "$rc"
  echo "$out" | grep -qF "info prose: off (default; opt in with a prose block)" &&
    pass "prose false prints the off state with the default visible" ||
    fail "the off state line is missing or misworded: $(echo "$out" | grep '^info prose:' || echo '<no line>')"
  # Tidy the fixture (the section's own files and pinned issues only).
  rm -rf prose-doctor "$work/prose-cfg.json" "$work/prose-off-cfg.json"
  rm -f "$FAKE_GH_DIR/issues/$pd_pin" "$FAKE_GH_DIR/issues/$pd_clean"
fi

# --- doctor.sh: provider tool-name grammar probe (ticket #107) --------------------
# The static, OFFLINE operational half of the #99 pin: the registered control-plane
# tool names are validated against the strictest common provider grammar. The healthy
# fixture must carry the ok line; the deliberately-broken name RIDES the documented
# test seam (MULTIPI_PROBE_TOOL_NAMES — never a real rename) and must produce a
# PROBLEM naming provider, name and grammar, counted in the ready line.
out=$(bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "doctor stays ready with a passing tool-name probe" "0" "$rc"
echo "$out" | grep -qF "ok      provider tool-name grammar (7 tools)" &&
  pass "doctor reports the passing tool-name grammar probe" ||
  fail "no ok tool-name grammar line (want: 'ok      provider tool-name grammar (7 tools)')"

# A strict-grammar provider with passing names stays ready, naming the provider.
out=$(MULTIPI_PROVIDER=openai bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "a strict provider with passing names stays ready" "0" "$rc"
echo "$out" | grep -qF "provider      openai (grammar-strict)" &&
  pass "the strict provider is named in the probe context line" || fail "no strict-provider context line"

# The deliberately-broken name (via the seam): exactly one PROBLEM.
out=$(MULTIPI_PROVIDER=openai MULTIPI_PROBE_TOOL_NAMES="devloop_dispatch:devloop.bad" bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
expect "a grammar-breaking tool name is a named problem" "1" "$rc"
echo "$out" | grep -qF "PROBLEM provider openai (grammar-strict) rejects tool name devloop.bad (grammar ^[A-Za-z][A-Za-z0-9_-]*$)" &&
  pass "the PROBLEM names provider, offending name and grammar" || fail "PROBLEM line missing or misworded"
echo "$out" | grep -q "doctor: 1 problem(s)" &&
  pass "the probe problem feeds the ready count" || fail "the probe problem was not counted"

# An UNKNOWN provider with a bad name is STILL a problem (the static check is
# provider-agnostic; only the session_start warning seat is provider-gated).
# Clear the provider seams: pi injects PI_PROVIDER into every shell-tool command
# (this session included), so without clearing it doctor resolves the ambient
# provider (e.g. local-llm) instead of "unknown" and the pin reds — an ambient-env
# leak, not a product behaviour. MULTIPI_PROVIDER= forces the documented unknown.
out=$(MULTIPI_PROVIDER='' PI_PROVIDER='' MULTIPI_PROBE_TOOL_NAMES="devloop.bad" bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
expect "a bad name with an unknown provider is still a problem" "1" "$rc"
echo "$out" | grep -qF "PROBLEM provider unknown rejects tool name devloop.bad" &&
  pass "the unknown-provider PROBLEM is named" || fail "no unknown-provider PROBLEM line"

# Orphaned local branch (a failed `git branch -D` after a worktree removal): a NOTE that
# names the branch, never a problem count — the run stays ready.
git branch dl-orphan-pin
out=$(bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "doctor stays ready with an orphaned local branch" "0" "$rc"
echo "$out" | grep -q "note    orphaned local branch dl-orphan-pin" &&
  pass "orphaned local branch is noted" || fail "orphaned local branch not noted (want: 'note    orphaned local branch dl-orphan-pin')"
echo "$out" | grep -q "problem(s)" &&
  fail "the orphan note was counted as a problem" || pass "the orphan note is not a problem"

# An ABSENT remote must not read as "every branch not on origin": with no resolvable
# remote the orphan scan is skipped (it cannot classify), not faked.
git remote rename origin origin-moved
out=$(bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
echo "$out"
[ "$rc" -ne 0 ] && pass "an absent remote is still a named problem" ||
  fail "the absent remote went unnoticed"
printf '%s' "$out" | grep -q "orphaned local branch dl-orphan-pin" &&
  fail "an absent remote was read as 'every branch not on origin'" ||
  pass "the orphan scan is skipped when the remote is absent"
git remote rename origin-moved origin

git branch -q -D dl-orphan-pin

# Stale lifecycle labels (ticket #143): at most one lifecycle label (in-progress,
# in-review, approved, gated, merged) is the CURRENT state — each transition retires
# the previous (setLifecycleLabel). Doctor NOTES the stale accumulations (an open issue
# carrying >1, a closed issue carrying a non-merged one) and stays ready — the same
# collector-not-bulldozer stance as the orphan-branch scan; the repair is the operator's
# consent. Fixtures are planted in the shared fake tracker and dropped again below.
lc_open_pile=$(gh issue create "LC stale open pile" "pin body" | sed 's|.*/issues/||')
gh issue edit "$lc_open_pile" --add-label dl/in-progress
gh issue edit "$lc_open_pile" --add-label dl/in-review
gh issue edit "$lc_open_pile" --add-label dl/area/extension
lc_closed_stale=$(gh issue create "LC stale closed" "pin body" | sed 's|.*/issues/||')
gh issue edit "$lc_closed_stale" --add-label dl/gated
gh issue edit "$lc_closed_stale" --add-label dl/area/scripts
gh issue close "$lc_closed_stale" >/dev/null
lc_closed_ok=$(gh issue create "LC merged clean" "pin body" | sed 's|.*/issues/||')
gh issue edit "$lc_closed_ok" --add-label dl/merged
gh issue close "$lc_closed_ok" >/dev/null

out=$(bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "doctor stays ready with stale lifecycle accumulations" "0" "$rc"
echo "$out" | grep -q "note    stale lifecycle labels: open #$lc_open_pile carries dl/in-progress, dl/in-review" &&
  pass "the open pile-up is noted" || fail "open pile-up not noted (want: note stale lifecycle labels: open #$lc_open_pile carries dl/in-progress, dl/in-review)"
echo "$out" | grep -q "note    stale lifecycle labels: closed #$lc_closed_stale carries dl/gated" &&
  pass "the closed non-merged lifecycle label is noted" || fail "closed stale label not noted (want: note stale lifecycle labels: closed #$lc_closed_stale carries dl/gated)"
printf '%s\n' "$out" | grep -q "#$lc_closed_ok " &&
  fail "a clean closed issue (dl/merged only) was noted" || pass "the dl/merged-only closed issue stays silent"
echo "$out" | grep -q "problem(s)" &&
  fail "the lifecycle note was counted as a problem" || pass "lifecycle notes are not problems"

# A degraded tracker (the FAKE_GH_FAIL_ISSUE_LIST seam: simulated issue-list failure)
# is skipped SILENTLY — no notes, and no problem invented out of the outage.
out=$(FAKE_GH_FAIL_ISSUE_LIST=1 bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "the degraded tracker scan is a silent no-op" "0" "$rc"
printf '%s\n' "$out" | grep -q "stale lifecycle" &&
  fail "the degraded tracker produced lifecycle notes" || pass "no lifecycle notes from a degraded tracker"

# Tidy: the fake has no issue delete — drop the files this pin planted in its own
# tracker (test cleanup, not a deletion of anything the script owns).
rm -f "$FAKE_GH_DIR/issues/$lc_open_pile" "$FAKE_GH_DIR/issues-closed/$lc_closed_stale" "$FAKE_GH_DIR/issues-closed/$lc_closed_ok"
rm -f "$FAKE_GH_DIR/labels/$lc_open_pile" "$FAKE_GH_DIR/labels/$lc_closed_stale" "$FAKE_GH_DIR/labels/$lc_closed_ok"

mv .devloop.json .devloop.json.bak
out=$(bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
[ "$rc" -ne 0 ] && pass "doctor fails without config" || fail "doctor passed without config"
echo "$out" | grep -q "MISSING .*\.devloop.json" && pass "doctor names the missing config" ||
  fail "doctor did not name the missing config"
mv .devloop.json.bak .devloop.json

# --- doctor.sh: factory mode and store health (dark-factory spec §2) ---------
# Splice factory/scenarios keys into the fixture config (keeping checks/remote/
# AGENTS.md intact, so the assertions are about the factory lines alone).
store_dir="$work/home/project/scenarios"

# Collaborative with no keys: the default line, healthy, no store line.
out=$(doct); rc=$?
expect "collaborative default stays healthy" "0" "$rc"
echo "$out" | grep -qF "factory collaborative, scenarios off (default)" &&
  pass "doctor prints the default factory line" || fail "no default factory line"
echo "$out" | grep -q "store" &&
  fail "a store line was printed while scenarios are off" || pass "no store line while scenarios are off"

# "factory":"dark" alone: the preset turns the store on; a missing dir is a note, not a miss.
mkcfg '"factory": "dark"'
out=$(doct); rc=$?
expect "dark preset with a missing store dir stays healthy" "0" "$rc"
echo "$out" | grep -qF "factory dark, scenarios on (preset)" &&
  pass "doctor prints the dark preset line" || fail "no dark preset line"
echo "$out" | grep -qF "note    scenario store not created yet: $store_dir" &&
  pass "missing store dir is a note naming the resolved path" || fail "no note line for the missing store dir"
echo "$out" | grep -q "^MISSING" &&
  fail "a missing store dir was counted as a problem" || pass "missing store dir adds no problems"

# dark + explicit "scenarios": false: the explicit off wins even in a dark factory.
mkcfg '"factory": "dark", "scenarios": false'
out=$(doct); rc=$?
expect "dark with an explicit scenarios:false stays healthy" "0" "$rc"
echo "$out" | grep -qF "factory dark, scenarios off (explicit)" &&
  pass "doctor prints the explicit-off line" || fail "no explicit-off line"
echo "$out" | grep -q "store" &&
  fail "a store line was printed although scenarios are off" || pass "no store line for an explicit off"

# collaborative + a scenarios block: the block turns the store on in any mode.
mkcfg '"scenarios": {}'
out=$(doct); rc=$?
expect "collaborative with a scenarios block stays healthy" "0" "$rc"
echo "$out" | grep -qF "factory collaborative, scenarios on (explicit)" &&
  pass "doctor prints the collaborative explicit-on line" || fail "no collaborative explicit-on line"
echo "$out" | grep -qF "$store_dir (0 scenarios, 0 required)" &&
  pass "store line carries the resolved path and zero counts" || fail "store line missing or miscounted"

# Seeded store (3 valid: 2 required, 1 not), dark: path, counts, healthy.
mkdir -p "$store_dir"
write_scen t1-alpha.md t1-alpha "Alpha works" true
write_scen t2-beta.md t2-beta "Beta works" false
write_scen t3-gamma.md t3-gamma "Gamma works" true
mkcfg '"factory": "dark"'
out=$(doct); rc=$?
expect "doctor is healthy with a seeded store" "0" "$rc"
echo "$out" | grep -qF "$store_dir (3 scenarios, 2 required)" &&
  pass "doctor prints the store path with the scenario and required counts" ||
  fail "store counts line wrong (want: $store_dir (3 scenarios, 2 required))"

# One malformed file: exactly that file is named as a MISSING, exit 1.
printf -- '---\nid: t4-bad\n' >"$store_dir/t4-bad.md" # unclosed frontmatter
out=$(doct); rc=$?
expect "doctor fails on a malformed scenario file" "1" "$rc"
echo "$out" | grep -q "^MISSING scenario t4-bad.md: " &&
  pass "the malformed file is named with its reason" || fail "malformed file not named"
[ "$(echo "$out" | grep -c "^MISSING scenario")" = 1 ] &&
  pass "only the malformed file is named" || fail "more than one scenario file was named"
echo "$out" | grep -q "doctor: 1 problem(s)" &&
  pass "the malformed file counts in the problem tally" || fail "problem tally missed the malformed file"

# Dark with zero VALID REQUIRED scenarios: MISSING factory dark (plus the bad file).
rm -rf "$store_dir"
mkdir -p "$store_dir"
write_scen t5-nr.md t5-nr "Not required" false
printf -- '---\nid: t6-bad\n' >"$store_dir/t6-bad.md" # unclosed frontmatter
out=$(doct); rc=$?
expect "dark with zero valid required scenarios fails" "1" "$rc"
echo "$out" | grep -q "^MISSING factory dark:" &&
  pass "the unseeded dark factory is flagged MISSING" || fail "no MISSING factory dark line"
echo "$out" | grep -q "^MISSING scenario t6-bad.md: " &&
  pass "the malformed file is named beside the dark flag" || fail "malformed file lost beside the dark flag"
echo "$out" | grep -q "doctor: 2 problem(s)" &&
  pass "both problems are tallied" || fail "problem tally wrong for dark + malformed"

# Dark with an EMPTY store dir: the dark flag stands on its own.
rm -rf "$store_dir"
mkdir -p "$store_dir"
out=$(doct); rc=$?
expect "dark with an empty store dir fails" "1" "$rc"
echo "$out" | grep -q "^MISSING factory dark:" &&
  pass "empty store dir trips the dark flag" || fail "empty store dir did not trip the dark flag"
echo "$out" | grep -q "^MISSING scenario" &&
  fail "an empty store dir named phantom files" || pass "no phantom file lines for an empty store dir"

# Store path exists as a REGULAR FILE: the scan yields a named error, doctor reports a
# MISSING line (defect class + resolved path) — never a crash, never the "not created
# yet" note for a path that IS there.
rm -rf "$store_dir"
printf 'not a dir\n' >"$store_dir"
out=$(doct); rc=$?
expect "doctor fails when the store path is a regular file" "1" "$rc"
echo "$out" | grep -qF "MISSING scenario store: store path is not a directory (ENOTDIR) ($store_dir)" &&
  pass "the file-store is named with its defect class and resolved path" ||
  fail "file-store MISSING line wrong (want: MISSING scenario store: store path is not a directory (ENOTDIR) ($store_dir))"
echo "$out" | grep -q "not created yet" &&
  fail "a file store was misreported as not created yet" || pass "no not-created-yet note for a file store"
rm -f "$store_dir"

mkcfg '' # restore the base fixture config
rm -rf "$store_dir"

# --- doctor.sh: the factory one-shot names the import failure (#37) ---------
# Reproduces the incident: the INSTALLED extension dir with the real src copy
# and a stale type:commonjs manifest (an npm-init'd leftover to host the
# runtime probe's node_modules). The CJS declaration forces CJS parsing of the
# ESM .ts sources, the import rejects, and node prints the reason to stderr,
# which doctor used to swallow (2>/dev/null) — the failure surfaced as "import
# failed" with no reason. The note must carry the FIRST line of node's stderr.
# (Stub node_modules keep the runtime probe quiet, isolating the factory lines.)
BROKEN_EXT=".pi/extensions/multipi-devloop"
mkdir -p "$BROKEN_EXT" node_modules
cp -R "$plugin/extension/src" "$BROKEN_EXT/src"
printf '{\n  "name": "multipi-devloop",\n  "type": "commonjs"\n}\n' >"$BROKEN_EXT/package.json"
stub_runtime_deps() { # minimal importable stand-ins (pattern of the runtime section below)
  mkdir -p node_modules/typebox node_modules/@earendil-works/pi-coding-agent
  printf '{"name":"typebox","version":"0.0.0","main":"index.js"}' >node_modules/typebox/package.json
  echo 'module.exports = {}; ' >node_modules/typebox/index.js
  printf '{"name":"@earendil-works/pi-coding-agent","version":"0.0.0","main":"index.js"}' >node_modules/@earendil-works/pi-coding-agent/package.json
  echo 'module.exports = {}; ' >node_modules/@earendil-works/pi-coding-agent/index.js
}
stub_runtime_deps
out=$(doct); rc=$?
expect "a broken factory import stays a note, not a problem" "0" "$rc"
echo "$out" | grep -q "^note    factory report unavailable (node import failed: " &&
  pass "the broken import is noted WITH its reason" ||
  fail "no reason-carrying import-failed note (got: $(echo "$out" | grep -F 'factory report unavailable' || echo '<no factory note at all>'))"
echo "$out" | grep -q "Failed to load the ES module" &&
  pass "the note carries node's first error line (the module-type cause)" ||
  fail "node's error line is missing from the note (still the bare 'import failed'?"
echo "$out" | grep -qF "factory collaborative, scenarios off" &&
  fail "a factory line was printed although the import failed" ||
  pass "no factory line beside a failed import"
printf '{\n  "name": "multipi-devloop",\n  "type": "module"\n}\n' >"$BROKEN_EXT/package.json"
out=$(doct)
echo "$out" | grep -qF "factory collaborative, scenarios off (default)" &&
  pass "the factory line returns when the manifest is fixed" ||
  fail "factory line lost after fixing the manifest"
rm -rf "$BROKEN_EXT" node_modules

# --- doctor.sh: a refused config is a counted PROBLEM (ticket #328) ----------------
# loadConfig refuses a config with duplicate check names (ticket #309). Doctor already
# reddens on the resolvers' bare PROBLEM lines, but none names the config, and the
# factory surface blames "node import failed" — the import did not fail. The one-shot
# marks the refusal; doctor counts an attributed PROBLEM. The section above pins the
# other half: a genuine import failure stays a note carrying its reason.
node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.checks=[{name:"dup",command:"true"},{name:"dup",command:"true"}];fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/dup-cfg.json"
out=$(MULTIPI_CONFIG="$work/dup-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
expect "a refused config fails the doctor" "1" "$rc"
echo "$out" | grep -qE '^PROBLEM config .*duplicate check name "dup" at positions 1, 2' &&
  pass "the PROBLEM names the refused config and its duplicate" ||
  fail "no attributed PROBLEM line for the refused config: $out"

# --- policy: doctor section + policy.sh (permission-policy spec §8, #42) ------
# The doctor and policy.sh share ONE evaluator: both import loadPolicy/evaluate from
# the plugin's extension/src (doctor's second candidate), so the fixture needs no .pi
# install — only the config, a permissions.json, and FAITHFUL fake shims (forwarders
# that drop the shim dir from PATH, the P3 idiom) inside the fixture's own tree.
polcfg() { # fixture config WITH an explicit policy block
  cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "fast_check": "test ! -e fast-fail",
  "format": "echo formatted {file} >> fmt.log",
  "format_extensions": [".txt"],
  "checks": [
    {"name": "unit", "command": "./check.sh", "summary": "passed|failed"},
    {"name": "lint", "command": "test -x check.sh", "heavy": false}
  ],
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1},
  "policy": {"posture": "allow", "repos": ["self"], "secondaries": [], "token_ttl_minutes": 10}
}
EOF
}
seed_perms() { # one rule per class, so the counts and the explain pins are exact
  cat >permissions.json <<'EOF'
{
  "permissions": {
    "deny": ["Bash(sudo:*)"],
    "ask": ["Bash(gh pr merge:*)"],
    "allow": ["Bash(ls:*)"]
  }
}
EOF
}
shim_dir="$work/project/scripts/policy-shims"
mkfake_shims() { # faithful forwarders: the shim dir drops out of PATH for the exec
  mkdir -p "$shim_dir"
  local b
  for b in git gh; do
    cat >"$shim_dir/$b" <<EOS
#!/usr/bin/env bash
rest=\${PATH#"$shim_dir":}
exec env PATH="\$rest" $b "\$@"
EOS
    chmod +x "$shim_dir/$b"
  done
}
tok_dir="$work/home/project/dev-loop-tokens"
audit_log="$work/home/project/logs/policy-audit.jsonl"
POLS="$plugin/scripts/policy.sh"

# Absent by design (no policy block, no permissions.json): a NOTE, never a problem.
mkcfg ''
rm -f permissions.json
out=$(doct); rc=$?
expect "doctor stays ready with the policy absent by design" "0" "$rc"
echo "$out" | grep -qF "note    policy not configured (no policy block, no permissions.json — inactive by design)" &&
  pass "absent policy is noted as inactive by design" || fail "no absent-by-design note"
echo "$out" | grep -qF "scripts/policy.sh seed" &&
  pass "the absent-policy note points at the seed command" || fail "no seed pointer in the absent-policy note"
echo "$out" | grep -q "doctor: ready" && pass "the absent-policy note is not a problem" ||
  fail "the absent-policy note was counted as a problem"

# Present + valid + shims on PATH + no token dir yet: the healthy policy section.
polcfg; seed_perms; mkfake_shims
out=$(PATH="$shim_dir:$PATH" doct); rc=$?
expect "doctor is ready with a valid policy and shims on PATH" "0" "$rc"
echo "$out" | grep -qF "ok      policy loaded (posture allow; rules: 1 deny, 1 ask, 1 allow)" &&
  pass "doctor renders posture and the rule counts per verdict" ||
  fail "policy loaded line wrong (want: ok      policy loaded (posture allow; rules: 1 deny, 1 ask, 1 allow))"
echo "$out" | grep -qF "ok      policy shims on PATH (git, gh)" &&
  pass "shims on PATH are ok" || fail "no shims-ok line"
echo "$out" | grep -qF "note    policy token dir not created yet ($tok_dir — phase 2)" &&
  pass "the missing token dir is a phase-1 note" || fail "no token-dir note"

# Token dir present: loose perms are a NOTE (the 0700 pin lands in P6), tight is ok.
mkdir -p "$tok_dir" && chmod 0755 "$tok_dir"
out=$(PATH="$shim_dir:$PATH" doct); rc=$?
expect "doctor stays ready with a loose token dir" "0" "$rc"
echo "$out" | grep -qF "policy token dir is 755" &&
  pass "the loose token dir mode is noted" || fail "loose token dir not noted"
chmod 0700 "$tok_dir"
out=$(PATH="$shim_dir:$PATH" doct); rc=$?
expect "doctor is ready with a 0700 token dir" "0" "$rc"
echo "$out" | grep -qF "ok      policy token dir ($tok_dir, 0700)" &&
  pass "the tight token dir is ok" || fail "no token-dir ok line"

# Active policy but shims OFF PATH: MISSING, fail closed (spec §8), one problem.
out=$(doct); rc=$?
expect "doctor fails when the policy is active but the shims are off PATH" "1" "$rc"
echo "$out" | grep -qF "MISSING policy shims on PATH (git, gh) — policy is active but the Layer-2 guarantee is absent (rerun scripts/install.sh)" &&
  pass "the missing shims are MISSING with the repair line" ||
  fail "wrong shim-MISSING line (got: $(echo "$out" | grep -F 'policy shims' || echo '<none>'))"
echo "$out" | grep -qF "doctor: 1 problem(s)" && pass "the shim miss counts once" || fail "shim miss not tallied"

# Partial shim set: only the absent binary is named.
rm -f "$shim_dir/gh"
out=$(PATH="$shim_dir:$PATH" doct); rc=$?
expect "doctor fails with only the gh shim absent" "1" "$rc"
echo "$out" | grep -qF "MISSING policy shims on PATH (gh)" &&
  pass "only the absent shim is named" || fail "the absent shim is not named precisely"

# Broken PRESENT file: MISSING with the fail-closed repair line, exact load error.
printf 'not { json\n' >permissions.json
out=$(PATH="$shim_dir:$PATH" doct); rc=$?
expect "doctor fails on a broken present permissions.json" "1" "$rc"
echo "$out" | grep -qF "MISSING policy: permissions.json is not valid JSON" &&
  pass "the broken file is MISSING with the loader's error" ||
  fail "broken policy not MISSING (got: $(echo "$out" | grep -F 'MISSING policy' || echo '<none>'))"
echo "$out" | grep -qF "FAILS CLOSED" &&
  pass "the repair line says the policy fails closed" || fail "no fail-closed text on the broken-policy line"

# A valid JSON file with an invalid RULE is broken too — the rule is named.
printf '{"permissions":{"deny":["not-a-rule"]}}\n' >permissions.json
out=$(PATH="$shim_dir:$PATH" doct); rc=$?
expect "doctor fails on an invalid rule" "1" "$rc"
echo "$out" | grep -qF 'rule "not-a-rule" is not Tool(pattern)' &&
  pass "the invalid rule is named" || fail "invalid rule not named"

# Knobs only (explicit policy block, no permissions.json): posture-only policy —
# still ACTIVE (the block carries the structural repo rules), so shims are still required.
rm -f permissions.json
mkfake_shims # restore the full shim set (the partial-shim test removed the gh shim)
out=$(PATH="$shim_dir:$PATH" doct); rc=$?
expect "a knobs-only policy stays ready with the shims on PATH" "0" "$rc"
echo "$out" | grep -qF "ok      policy posture allow (knobs only — no permissions.json)" &&
  pass "the knobs-only policy is reported as posture-only" || fail "no knobs-only line"
out=$(doct); rc=$?
expect "the knobs-only policy still demands the shims (active means active)" "1" "$rc"
echo "$out" | grep -qF "MISSING policy shims on PATH (git, gh)" &&
  pass "a knobs-only policy still trips the shim MISSING" || fail "knobs-only skipped the shim check"

# --- policy.sh: usage pins ------------------------------------------------------
bash "$POLS" >/dev/null 2>&1;                  expect "policy.sh with no args exits 2 (usage)" "2" "$?"
bash "$POLS" bogus >/dev/null 2>&1;            expect "policy.sh bogus subcommand exits 2" "2" "$?"
bash "$POLS" show extra >/dev/null 2>&1;       expect "policy.sh show with extra args exits 2" "2" "$?"
bash "$POLS" explain >/dev/null 2>&1;          expect "policy.sh explain without a command exits 2" "2" "$?"
bash "$POLS" audit --since abc >/dev/null 2>&1; expect "policy.sh audit --since abc exits 2" "2" "$?"
bash "$POLS" audit --since >/dev/null 2>&1;    expect "policy.sh audit --since without a value exits 2" "2" "$?"
# "positive integer" in the header means strictly positive: 0 (and 00) is usage.
bash "$POLS" audit --since 0 >/dev/null 2>&1;    expect "policy.sh audit --since 0 exits 2 (not positive)" "2" "$?"
bash "$POLS" audit --since 00 >/dev/null 2>&1;   expect "policy.sh audit --since 00 exits 2 (not positive)" "2" "$?"

# Not a usable dev-loop project (no git repo here): dl_die's 2 — the header pins
# 2 as usage/config, the same convention as the sibling loop scripts.
out=$(cd "$work" && bash "$POLS" show 2>&1); rc=$?
expect "policy.sh outside a git repo exits 2 (usage/config)" "2" "$rc"
echo "$out" | grep -qF "multipi: not inside a git repository" &&
  pass "the no-project failure is named (dl_die), not swallowed" ||
  fail "no-project failure message wrong (got: $out)"

# --- policy.sh show --------------------------------------------------------------
seed_perms
out=$(bash "$POLS" show); rc=$?
expect "policy.sh show exits 0 on a valid policy" "0" "$rc"
echo "$out" | grep -qF "policy: loaded" && pass "show renders the loaded state" || fail "show does not render loaded"
echo "$out" | grep -qF "posture:         allow — unmatched calls pass" &&
  pass "show renders the posture with its plain-language meaning" || fail "posture line wrong"
echo "$out" | grep -qF 'repos:           ["self"]' && pass "show renders the repos knob" || fail "repos line wrong"
echo "$out" | grep -qF "token ttl:       10 minutes" && pass "show renders the token ttl" || fail "token ttl line wrong"
echo "$out" | grep -qF "additionalDirectories (computed from .devloop.json):" &&
  pass "show carries the additionalDirectories header" || fail "no additionalDirectories header"
for d in "$work/home/project/worktrees/project" "$work/home/project/notes" "$work/home/project/worktrees/project/gate"; do
  echo "$out" | grep -qF "$d" && pass "additionalDirectories carries $d" || fail "additionalDirectories missing $d"
done
for pair in "[deny]|Bash(sudo:*)" "[ask]|Bash(gh pr merge:*)" "[allow]|Bash(ls:*)"; do
  cls=${pair%%|*}; rul=${pair#*|}
  block=$(echo "$out" | grep -A1 -F "  $cls (")
  echo "$block" | grep -qF "$rul" && pass "show groups $rul under $cls" ||
    fail "show does not group $rul under $cls (rules section:) $(echo "$out" | sed -n '/^rules/,$p')"
done

# show on a BROKEN policy: renders the unusable state (this tool's job), exit 0.
printf 'not { json\n' >permissions.json
out=$(bash "$POLS" show); rc=$?
expect "policy.sh show exits 0 on a broken policy (rendering it is the job)" "0" "$rc"
echo "$out" | grep -qF "policy: UNUSABLE — permissions.json is not valid JSON" &&
  pass "show names the unusable policy with the loader's error" || fail "show hides the unusable state"
echo "$out" | grep -qF "FAILING CLOSED" &&
  pass "show says the hook is failing closed" || fail "show does not say fail-closed"
seed_perms # restore

# --- policy.sh explain: the tripwire made interactive -----------------------------
out=$(bash "$POLS" explain sudo reboot); rc=$?
expect "explain exits 0 on a denied command (it is a report, not an action)" "0" "$rc"
echo "$out" | grep -qF "explain: sudo reboot" && pass "explain echoes the command" || fail "no command echo"
echo "$out" | grep -qF "verdict: deny" && pass "explain renders the deny verdict" || fail "deny verdict wrong"
echo "$out" | grep -qF "rule:    Bash(sudo:*)" && pass "explain renders the deciding rule" || fail "deny rule id wrong"
echo "$out" | grep -qF "denied by rule: Bash(sudo:*)" && pass "explain renders the reason" || fail "deny reason wrong"

out=$(bash "$POLS" explain gh pr merge 12); rc=$?
expect "explain exits 0 on an ask command" "0" "$rc"
echo "$out" | grep -qF "verdict: ask" && pass "explain renders the ask verdict" || fail "ask verdict wrong"
echo "$out" | grep -qF "rule:    Bash(gh pr merge:*)" && pass "explain renders the ask rule" || fail "ask rule id wrong"

out=$(bash "$POLS" explain ls -la); rc=$?
expect "explain exits 0 on an allowed command" "0" "$rc"
echo "$out" | grep -qF "verdict: allow" && pass "explain renders the allow verdict" || fail "allow verdict wrong"
echo "$out" | grep -qF "rule:    Bash(ls:*)" && pass "explain renders the allow rule" || fail "allow rule id wrong"

out=$(bash "$POLS" explain make check); rc=$?
expect "explain exits 0 on a default-posture command" "0" "$rc"
echo "$out" | grep -qF "verdict: allow" && pass "unmatched falls to the posture" || fail "default verdict wrong"
echo "$out" | grep -qF "rule:    (none — posture default)" && pass "the default has no rule id" || fail "default rule line wrong"
echo "$out" | grep -qF "no rule matched — default posture allow" && pass "the default reason names the posture" || fail "default reason wrong"
echo "$out" | grep -qF "string layer only" &&
  pass "explain carries the honesty note" || fail "no honesty note on explain"

# explain on a BROKEN policy: the evaluator's fail-closed verdict, exit 0.
printf 'not { json\n' >permissions.json
out=$(bash "$POLS" explain ls); rc=$?
expect "explain exits 0 on a broken policy (the verdict is the report)" "0" "$rc"
echo "$out" | grep -qF "verdict: deny" && pass "broken policy explains as deny" || fail "broken policy did not explain as deny"
echo "$out" | grep -qF "rule:    policy:unusable" && pass "the unusable rule id is rendered" || fail "no unusable rule id"
seed_perms # restore

# --- policy.sh audit ---------------------------------------------------------------
out=$(bash "$POLS" audit); rc=$?
expect "audit exits 0 when the log is absent" "0" "$rc"
echo "$out" | grep -qF "audit: no events recorded yet ($audit_log absent)" &&
  pass "the absent log is named" || fail "absent log line wrong"

now_iso=$(date -u +%Y-%m-%dT%H:%M:%SZ)
old_iso=$(date -u -d '-600 seconds' +%Y-%m-%dT%H:%M:%SZ)
now_ms=$(($(date +%s) * 1000 + 500))
old_s=$(( $(date +%s) - 600 ))
mline() { # mline "TS" LAYER SUMMARY — one audit line (the P2 writer's field set)
  printf '{"ts":%s,"session":"sess-1","actor":"orchestrator","ruleId":"Bash(sudo:*)","verdict":"deny","actionSummary":"%s","layer":"%s"}\n' "$1" "$3" "$2"
}
mkdir -p "$(dirname "$audit_log")"
# Order: old first, recent after — the reader preserves file order.
mline "\"$old_iso\"" hook "sudo reboot (old)" >"$audit_log"
mline "\"$now_iso\"" hook "sudo reboot" >>"$audit_log"
out=$(bash "$POLS" audit); rc=$?
expect "audit exits 0 on a seeded log" "0" "$rc"
[ "$(echo "$out" | grep -c '"ts"')" = "2" ] &&
  pass "audit prints both seeded lines in file order" ||
  fail "audit line count wrong (want 2, got: $(echo "$out" | grep -c '"ts"'))"
echo "$out" | grep -qF '"actionSummary":"sudo reboot"' &&
  pass "audit lines are printed verbatim" || fail "audit line altered"

# --since 30 drops the 600-second-old line only.
out=$(bash "$POLS" audit --since 30); rc=$?
expect "audit --since exits 0" "0" "$rc"
[ "$(echo "$out" | grep -c '"ts"')" = "1" ] &&
  pass "--since 30 keeps only the recent line" ||
  fail "--since 30 wrong count (want 1, got: $(echo "$out" | grep -c '"ts"'))"
echo "$out" | grep -qF '"actionSummary":"sudo reboot"' &&
  pass "--since keeps the recent line" || fail "--since dropped the recent line"
# The trailing-s spelling is the same filter.
out=$(bash "$POLS" audit --since 30s); rc=$?
expect "audit --since 30s (trailing s) exits 0" "0" "$rc"
[ "$(echo "$out" | grep -c '"ts"')" = "1" ] &&
  pass "the trailing-s spelling filters identically" || fail "trailing-s spelling broken"

# Leading zeroes are decimal, not octal: --since 09 is 9 seconds, and must not hit
# the $(( now - 09 )) "value too great for base" crash (07 is a valid octal and
# would mask the bug; 09 is the discriminator).
printf '{"ts":"%s","session":"s6","actor":"orchestrator","ruleId":"Bash(sudo:*)","verdict":"deny","actionSummary":"lz-old","layer":"hook"}\n' "$old_iso" >"$audit_log"
printf '{"ts":"%s","session":"s6","actor":"orchestrator","ruleId":"Bash(sudo:*)","verdict":"deny","actionSummary":"lz-recent","layer":"hook"}\n' "$now_iso" >>"$audit_log"
out=$(bash "$POLS" audit --since 09); rc=$?
expect "audit --since 09 (leading zero) exits 0 (no octal crash)" "0" "$rc"
[ "$(echo "$out" | grep -c '"actionSummary"')" = "1" ] &&
  pass "--since 09 filters as plain 9 seconds" ||
  fail "--since 09 filtered wrong (want 1, got $(echo "$out" | grep -c '"actionSummary"'))"
echo "$out" | grep -qF '"actionSummary":"lz-recent"' &&
  pass "--since 09 keeps the recent line" || fail "--since 09 dropped the recent line"

# A TIME-ONLY ts is not a full date+time: GNU `date -d "00:00:00"` parses it as today
# (BSD rejects) — a platform coin-flip that must never reach date. Unparseable ⇒ KEPT,
# deterministically on every platform (00:00:00 has already passed by the time any
# test runs, so GNU pre-fix behaviour would DROP it — that is the discriminating bit).
printf '{"ts":"00:00:00","session":"s7","actor":"orchestrator","ruleId":"Bash(sudo:*)","verdict":"deny","actionSummary":"time-only","layer":"hook"}\n' >"$audit_log"
printf '{"ts":"12:00","session":"s7","actor":"orchestrator","ruleId":"Bash(sudo:*)","verdict":"deny","actionSummary":"hh-mm-only","layer":"hook"}\n' >>"$audit_log"
out=$(bash "$POLS" audit --since 1); rc=$?
expect "audit --since with time-only ts exits 0" "0" "$rc"
echo "$out" | grep -qF '"actionSummary":"time-only"' &&
  pass "a time-only ts is kept (never handed to date)" ||
  fail "the 00:00:00 ts was parsed or dropped (platform coin-flip)"
echo "$out" | grep -qF '"actionSummary":"hh-mm-only"' &&
  pass "the 12:00 ts is kept too (not handed to date)" ||
  fail "the 12:00 ts was parsed or dropped"

# The guard must not OVER-tighten: a full datetime WITH an offset is still understood
# (2001 is ancient regardless of the wall clock — deterministic).
printf '{"ts":"2001-01-01T00:00:00+02:00","session":"s7","actor":"orchestrator","ruleId":"Bash(sudo:*)","verdict":"deny","actionSummary":"offset-old","layer":"hook"}\n' >"$audit_log"
printf '{"ts":"%s","session":"s7","actor":"orchestrator","ruleId":"Bash(sudo:*)","verdict":"deny","actionSummary":"offset-recent","layer":"hook"}\n' "$now_iso" >>"$audit_log"
out=$(bash "$POLS" audit --since 30); rc=$?
expect "audit --since with offset datetimes exits 0" "0" "$rc"
echo "$out" | grep -qF '"actionSummary":"offset-old"' &&
  fail "the offset datetime was not parsed (guard over-tightened?)" ||
  pass "an offset datetime is understood by --since"
echo "$out" | grep -qF '"actionSummary":"offset-recent"' &&
  pass "the recent line survives alongside the offset parse" ||
  fail "the recent line was dropped in the offset test"

# Numeric ts: epoch milliseconds (recent) and epoch seconds (old) are both understood.
printf '{"ts":%s,"session":"s2","actor":"orchestrator","ruleId":"Bash(sudo:*)","verdict":"deny","actionSummary":"ms-recent","layer":"shim"}\n' "$now_ms" >"$audit_log"
printf '{"ts":%s,"session":"s2","actor":"orchestrator","ruleId":"Bash(sudo:*)","verdict":"deny","actionSummary":"s-old","layer":"shim"}\n' "$old_s" >>"$audit_log"
out=$(bash "$POLS" audit --since 30); rc=$?
[ "$(echo "$out" | grep -c '"ts"')" = "1" ] &&
  pass "numeric ts (ms and s) is understood by --since" ||
  fail "numeric ts wrong count (want 1, got: $(echo "$out" | grep -c '"ts"'))"
echo "$out" | grep -qF '"actionSummary":"ms-recent"' &&
  pass "the recent ms line survives --since" || fail "the recent ms line was dropped"

# An unparseable/missing ts is KEPT: the reader never drops evidence.
printf '{"ruleId":"Bash(sudo:*)","verdict":"deny","actionSummary":"no-ts","layer":"hook"}\n' >"$audit_log"
printf '{"ts":"garbage","session":"s3","actor":"orchestrator","ruleId":"Bash(sudo:*)","verdict":"deny","actionSummary":"bad-ts","layer":"hook"}\n' >>"$audit_log"
out=$(bash "$POLS" audit --since 1); rc=$?
[ "$(echo "$out" | grep -c '"actionSummary"')" = "2" ] &&
  pass "unparseable and missing ts are kept by --since" ||
  fail "unparseable ts lines were dropped"
echo "$out" | grep -qF '"actionSummary":"no-ts"' && pass "the no-ts line survives" || fail "no-ts line lost"
echo "$out" | grep -qF '"actionSummary":"bad-ts"' && pass "the bad-ts line survives" || fail "bad-ts line lost"

# Bounded output: only the newest AUDIT_TAIL (50) lines are ever printed.
: >"$audit_log"
i=1
while [ "$i" -le 52 ]; do
  printf '{"ts":"%s","session":"s4","actor":"orchestrator","ruleId":"Bash(sudo:*)","verdict":"deny","actionSummary":"line-%02d","layer":"hook"}\n' "$now_iso" "$i" >>"$audit_log"
  i=$((i + 1))
done
out=$(bash "$POLS" audit); rc=$?
expect "audit exits 0 on a long log" "0" "$rc"
[ "$(echo "$out" | grep -c '"actionSummary"')" = "50" ] &&
  pass "audit output is bounded to the newest 50 lines" ||
  fail "audit tail not bounded (want 50, got: $(echo "$out" | grep -c '"actionSummary"'))"
echo "$out" | grep -qF '"actionSummary":"line-01"' &&
  fail "the oldest line was kept (a head, not a tail?)" ||
  pass "the tail keeps the NEWEST lines"
echo "$out" | grep -qF '"actionSummary":"line-52"' &&
  pass "the last line survives the tail" || fail "the last line lost"

# run_eval's stderr scratch file: a TERM mid-import must leak NOTHING (the EXIT-trap
# ownership the doctor's policy report uses). A slow `node` stand-in holds the import
# open; the trap, not the normal path, must be the one that cleans up.
SLOW_NODE_DIR="$work/slownode"
mkdir -p "$SLOW_NODE_DIR"
printf '#!/bin/bash\nsleep 30\n' >"$SLOW_NODE_DIR/node" && chmod +x "$SLOW_NODE_DIR/node"
EVAL_SCRATCH="$work/evaltmp"
mkdir -p "$EVAL_SCRATCH"
scratch_before=$(ls -A "$EVAL_SCRATCH" | wc -l)
# shellcheck disable=SC2164 # suite-created fixture dirs; || exit would abort the run mid-suite and lose the summary
( cd "$work/project"
  # Background a SINGLE simple command, not the `cd && ...` list — backgrounding
  # the AND-list forks a wrapper subshell and $! would not be the policy.sh pid.
  TMPDIR="$EVAL_SCRATCH" PATH="$SLOW_NODE_DIR:$PATH" bash "$POLS" show &
  p=$!
  sleep 2
  kill -TERM "$p" 2>/dev/null
  wait "$p" 2>/dev/null )
scratch_after=$(ls -A "$EVAL_SCRATCH" | wc -l)
expect "a TERM mid-eval leaks no run_eval scratch file" "$scratch_before" "$scratch_after"
rm -rf "$SLOW_NODE_DIR" "$EVAL_SCRATCH"

# Tidy the fixture: no policy files, no shims, no token dir, no audit log, base config.
rm -f permissions.json
rm -rf "$shim_dir" "$tok_dir" "$audit_log"
mkcfg ''

smoke_part_done
