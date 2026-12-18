#!/usr/bin/env bash
# tests/smoke-parts/10-verify-extension.sh — verify-brief.sh, the extension registration, the guard rule, the session folders and native ticket dependencies.
# Migrated verbatim from the tests/smoke.sh monolith by #308; the legs are unchanged.
# $plugin / $work / $smoke_real_git are set by smoke_part_init (smoke-lib.sh); the checker
# cannot see assignments across the source boundary — the SC2154 wiki's own remedy applies.
# shellcheck disable=SC2154
set -u
. "${BASH_SOURCE[0]%/*}/../smoke-lib.sh"
smoke_part_init "10-verify-extension"
smoke_seed_project
# $LV_NOW crossed a part boundary in the monolith (the liveness section pinned the watch
# clock with it). The session-folders fixture is SELF-CONSISTENT — the fabricated sidecar
# timestamps and the watch clock share this value — so any value inside the liveness
# clock's range behaves identically; pinned here for determinism.
LV_NOW=1000000000000

# --- verify-brief.sh: standard post-merge verification (ticket #108) ----------
# A merged train's diff is classified against the shared contracts: a
# contract-touching train renders the standard fresh-clone verifier brief (rc 0,
# VERIFY DISPATCH), a docs/test-only train skips (rc 10, VERIFY SKIP), and the
# report subcommand attaches the single verification comment to the train's
# tickets. Fixture: its own repo + bare origin; a "train" lands on main as the
# post-merge state the classifier sees.
vb="$work/vbrief"
git init -q --bare "$vb/origin.git"
git init -q -b main "$vb/repo"
git -C "$vb/repo" remote add origin "$vb/origin.git"
( cd "$vb/repo" && git commit -q --allow-empty -m "chore: base" && git push -q -u origin main )
cd "$vb/repo" || exit 1
vb_land() { # vb_land FILE CONTENT: land one file on main (the simulated squash merge)
  mkdir -p "$(dirname "$1")"
  printf '%s\n' "$2" >"$1" && git add "$1" && git commit -q -m "feat: $1" && git push -q origin main
}
# (a) contract-touching train: extension/, scripts/, agents/ all in the diff.
vb_pre=$(git rev-parse main)
vb_land extension/src/wire.ts "export const wire = 1;"
vb_land scripts/loop.sh "#!/usr/bin/env bash"
vb_land agents/verifier.md "verifier role"
vb_post=$(git rev-parse main)
out=$(bash "$plugin/scripts/verify-brief.sh" "$vb_pre..$vb_post" 2>&1); rc=$?
echo "$out"
expect "verify-brief dispatches on a contract-touching train (rc 0)" "0" "$rc"
echo "$out" | grep -q "VERIFY DISPATCH" && pass "the dispatch marker is printed" || fail "no VERIFY DISPATCH marker"
expect "the touched set is reported (pathsort order)" "touched: agents/, extension/, scripts/" "$(printf '%s\n' "$out" | grep '^touched:')"
expect "the range is named" "range: $vb_pre..$vb_post" "$(printf '%s\n' "$out" | grep '^range:')"
for vb_needle in "Fresh clone" "make check" "scripts/doctor.sh" "scripts/install.sh" "BYTE-IDENTICAL" "Scrub PATH" "mktemp -d" "npm ci" "tsc: not found"; do
  echo "$out" | grep -q "$vb_needle" && pass "the standard brief carries: $vb_needle" || fail "the standard brief lacks: $vb_needle"
done
echo "$out" | grep -qF "$vb/origin.git" && pass "the brief names the repo to clone (the origin url)" || fail "no repo url in the brief"
echo "$out" | grep -q '{{' && fail "an unsubstituted placeholder survived the render" || pass "no unsubstituted placeholders in the rendered brief"
echo "$out" | grep -q "none declared for this train" && pass "no exercise arg renders the no-exercise line" || fail "the no-exercise default line is missing"
# A train-specific contract exercise lands in the brief (the #55 case).
out=$(bash "$plugin/scripts/verify-brief.sh" "$vb_pre..$vb_post" "the #55 shell-mirror: cmp the shims against the TS engine" 2>&1)
echo "$out" | grep -qF "the #55 shell-mirror: cmp the shims against the TS engine" && pass "the exercise arg lands in the brief" || fail "the exercise arg is missing from the brief"
# (a2) de-dup: a train landing two files in the SAME category renders it exactly
# once (#129). The live #108 output (skills/, scripts/, skills/) is reproduced by
# interleaving a different category between the duplicates, so the repeated
# category was seen FIRST in pathsort order — the position whose repeat the
# missing-newline-sentinel accumulator never caught.
vb_pre=$(git rev-parse main)
vb_land .pi/skills/a.md "installed mirror skill"
vb_land scripts/other.sh "#!/usr/bin/env bash"
vb_land skills/b.md "source skill"
vb_post=$(git rev-parse main)
out=$(bash "$plugin/scripts/verify-brief.sh" "$vb_pre..$vb_post" 2>&1); rc=$?
echo "$out"
expect "a same-category duplicate after an intervening category still dispatches (rc 0)" "0" "$rc"
expect "the repeated-first category renders exactly once (pathsort order)" "touched: skills/, scripts/" "$(printf '%s\n' "$out" | grep '^touched:')"
# and the plain shape: two files, one category, no interleave.
vb_pre=$(git rev-parse main)
vb_land agents/reviewer.md "reviewer role"
vb_land .pi/agents/reviewer.md "installed mirror reviewer"
vb_post=$(git rev-parse main)
out=$(bash "$plugin/scripts/verify-brief.sh" "$vb_pre..$vb_post" 2>&1); rc=$?
echo "$out"
expect "two files in one category dispatch (rc 0)" "0" "$rc"
expect "a lone duplicated category renders exactly once" "touched: agents/" "$(printf '%s\n' "$out" | grep '^touched:')"
# (b) docs/test-only train: skip, no dispatch.
vb_pre=$(git rev-parse main)
vb_land docs/note.md "a doc"
vb_land tests/new.test.sh "test -t 1"
vb_land README.md "readme"
vb_post=$(git rev-parse main)
out=$(bash "$plugin/scripts/verify-brief.sh" "$vb_pre..$vb_post" 2>&1); rc=$?
echo "$out"
expect "verify-brief skips a docs/test-only train (rc 10)" "10" "$rc"
echo "$out" | grep -q "VERIFY SKIP" && pass "the skip marker is printed" || fail "no VERIFY SKIP marker"
echo "$out" | grep -q "VERIFY DISPATCH" && fail "a docs-only train must not dispatch" || pass "a docs-only train does not dispatch"
# (c) boundaries: lookalikes don't count, the schema and the specs do.
vb_pre=$(git rev-parse main)
vb_land myextension/a.ts "lookalike dir"
vb_land docs/extension-guide.md "lookalike doc"
vb_land oldscripts/x.sh "lookalike dir"
vb_post=$(git rev-parse main)
out=$(bash "$plugin/scripts/verify-brief.sh" "$vb_pre..$vb_post" 2>&1); rc=$?
expect "contract lookalikes (myextension/, oldscripts/, docs/extension-guide.md) do not count (rc 10)" "10" "$rc"
vb_pre=$(git rev-parse main)
vb_land .devloop.json '{"base_branch":"main"}'
vb_post=$(git rev-parse main)
out=$(bash "$plugin/scripts/verify-brief.sh" "$vb_pre..$vb_post" 2>&1); rc=$?
expect "a root .devloop.json change is the schema contract (rc 0)" "0" "$rc"
expect "the schema category is named" "touched: .devloop.json schema" "$(printf '%s\n' "$out" | grep '^touched:')"
vb_pre=$(git rev-parse main)
vb_land docs/superpowers/specs/new-spec.md "# a spec"
vb_post=$(git rev-parse main)
out=$(bash "$plugin/scripts/verify-brief.sh" "$vb_pre..$vb_post" 2>&1); rc=$?
expect "a spec doc change is contract-touching (rc 0)" "0" "$rc"
expect "the specs category is named" "touched: specs" "$(printf '%s\n' "$out" | grep '^touched:')"
out=$(bash "$plugin/scripts/verify-brief.sh" main..main 2>&1); rc=$?
expect "an empty range changes nothing — skip (rc 10)" "10" "$rc"
out=$(bash "$plugin/scripts/verify-brief.sh" nosuchrev..main 2>&1); rc=$?
expect "an unresolvable range is a usage error (rc 2)" "2" "$rc"
out=$(bash "$plugin/scripts/verify-brief.sh" 2>&1); rc=$?
expect "verify-brief with no args is a usage error (rc 2)" "2" "$rc"
echo "$out" | grep -qF "usage: verify-brief.sh" && pass "the usage line is printed" || fail "no usage line: $out"
# The brief's own template is a shared contract (the #108 review's #7, folded in
# #126): it prescribes every future verifier's behaviour and is mirrored
# byte-for-byte into every install — a train changing ONLY it dispatches.
vb_pre=$(git rev-parse main)
vb_land templates/verify-brief.md "an edited verifier brief"
vb_post=$(git rev-parse main)
out=$(bash "$plugin/scripts/verify-brief.sh" "$vb_pre..$vb_post" 2>&1); rc=$?
expect "a train changing ONLY templates/verify-brief.md dispatches (rc 0)" "0" "$rc"
expect "the template category is named" "touched: verify-brief template" "$(printf '%s\n' "$out" | grep '^touched:')"
# (c2) credential hygiene (the #108 review's sharpest finding, folded in #126):
# an origin whose URL embeds userinfo (https://user:token@…) must reach the
# brief WITHOUT the credentials — they would ride into the verifier session
# logs and the issue comment.
vb_cred="$work/vbrief-cred"
git init -q -b main "$vb_cred"
( cd "$vb_cred" && git commit -q --allow-empty -m "base" )
git -C "$vb_cred" remote add origin "https://ci-user:ci-token-abc123@github.example.invalid/fixture/repo.git"
cd "$vb_cred" || exit 1
vb_cpre=$(git rev-parse HEAD)
mkdir -p scripts && printf '#!/usr/bin/env bash\n' >scripts/credcheck.sh && git add scripts/credcheck.sh && git commit -q -m "feat: scripts/credcheck.sh"
vb_cpost=$(git rev-parse HEAD)
out=$(bash "$plugin/scripts/verify-brief.sh" "$vb_cpre..$vb_cpost" 2>&1); rc=$?
echo "$out"
expect "a contract-touching train dispatches from a credentialed origin (rc 0)" "0" "$rc"
echo "$out" | grep -qF "https://github.example.invalid/fixture/repo.git" && pass "the brief names the credential-free origin" || fail "the sanitized origin url is missing: $out"
echo "$out" | grep -q "ci-token-abc123\|ci-user@" && fail "embedded userinfo leaked into the brief" || pass "no userinfo@ credentials in the rendered brief"
# An RFC-INVALID userinfo containing a raw @ (git tolerates it, splits at the LAST @):
# strip to the last @, never half — the reviewer's exact reproduced case.
git -C "$vb_cred" remote set-url origin "https://u:p@ss@gitlab.example.invalid/group/proj.git"
out=$(bash "$plugin/scripts/verify-brief.sh" "$vb_cpre..$vb_cpost" 2>&1)
echo "$out" | grep -qF "https://gitlab.example.invalid/group/proj.git" && pass "the last-@ userinfo case strips whole (host intact)" || fail "last-@ userinfo case: host wrong: $out"
echo "$out" | grep -q "p@ss@\|:p@" && fail "an @-bearing userinfo fragment survived the strip" || pass "an @-bearing userinfo is stripped whole (no fragment survives)"
cd "$vb/repo" || exit 1
# (d) the installed twin: install.sh ships the template beside the scripts and
# the installed script resolves it (the target's templates/ dir carries no copy
# of the brief — #382; the dir itself exists, holding style.md).
vb_inst="$work/vbrief-install"
git init -q -b main "$vb_inst"
( cd "$vb_inst" && git commit -q --allow-empty -m "base" )
bash "$plugin/scripts/install.sh" "$vb_inst" >/dev/null 2>&1
[ -f "$vb_inst/scripts/verify-brief.template.md" ] && pass "install ships the brief template beside the scripts" || fail "no verify-brief.template.md in the installed scripts"
cmp -s "$vb_inst/scripts/verify-brief.template.md" "$plugin/templates/verify-brief.md" && pass "the installed template is a byte-identical copy" || fail "installed template drifts"
# #382: the brief's narrow claim is the installed layout's truth: the target's
# templates/ dir exists (install.sh ships style.md here, #207) but carries no copy
# of the brief. The old "no templates/ dir" wording was literally false; these two
# legs pin the true state so the sentence cannot be re-falsified silently.
[ ! -f "$vb_inst/templates/verify-brief.md" ] && pass "the installed target's templates/ dir carries no copy of the brief" || fail "the installed target's templates/ dir carries a copy of the brief"
[ -f "$vb_inst/templates/style.md" ] && pass "the target's templates/ dir exists with style.md — the falsifier of the old no-dir claim" || fail "the installed target's templates/ dir is missing style.md"
out=$(bash "$vb_inst/scripts/verify-brief.sh" "$vb_pre..$vb_post" 2>&1); rc=$?
expect "the installed verify-brief.sh resolves the installed template twin (rc 0)" "0" "$rc"
echo "$out" | grep -q "Fresh clone" && pass "the installed twin renders the full brief" || fail "installed twin rendered no brief"
# (e) report attachment: the single verification comment lands on the tickets.
printf '{}\n' >.devloop.json # report mode loads the project config (GH_REPO pin)
VB_T1=$(gh issue create "Contract train one" "acceptance" | sed 's|.*/issues/||')
VB_T2=$(gh issue create "Contract train two" "acceptance" | sed 's|.*/issues/||')
printf 'step 1 fresh clone rc 0\nstep 3 make check rc 0 (all green)\nstep 5 mirrors rc 0 (byte-identical)\nVERIFICATION: PASS\n\nSTATUS: DONE\n' >"$work/vb-report-pass.md"
out=$(bash "$plugin/scripts/verify-brief.sh" report "$VB_T1" "$VB_T2" <"$work/vb-report-pass.md" 2>&1); rc=$?
expect "report attaches to the train's tickets (rc 0)" "0" "$rc"
gh issue view "$VB_T1" --json comments | grep -q "Post-merge verification — PASS" && pass "the ticket carries the PASS verification comment" || fail "no PASS header comment on the ticket"
gh issue view "$VB_T1" --json comments | grep -q "VERIFICATION: PASS" && pass "the report rides the comment verbatim" || fail "report body missing from the comment"
gh issue view "$VB_T2" --json comments | grep -q "Post-merge verification — PASS" && pass "every train ticket carries the comment" || fail "the second ticket is missing the comment"
# A failing report rides a FAIL header onto its OWN ticket (VB_T1 is already
# verified above — one verification comment per ticket, the re-attach dedupe pin
# below relies on it).
VB_T3=$(gh issue create "Contract train three" "acceptance" | sed 's|.*/issues/||')
out=$(printf 'VERIFICATION: FAIL — make check red in the clone\n\nSTATUS: DONE\n' | bash "$plugin/scripts/verify-brief.sh" report "$VB_T3" 2>&1); rc=$?
expect "a failing report attaches too (rc 0)" "0" "$rc"
gh issue view "$VB_T3" --json comments | grep -q "Post-merge verification — FAIL" && pass "the FAIL verdict rides the header" || fail "no FAIL header on the ticket"
# Re-attach de-dupe (the #108 review's #6, folded in #126): a ticket already
# carrying the "Post-merge verification" header is skipped, never doubled — a
# retry after a partial attach (or a manual re-run) appends nothing.
out=$(printf 'VERIFICATION: PASS\n\nSTATUS: DONE\n' | bash "$plugin/scripts/verify-brief.sh" report "$VB_T1" 2>&1); rc=$?
expect "re-attaching to an already-verified ticket is a skip (rc 0)" "0" "$rc"
echo "$out" | grep -qF "already carries" && pass "the skip announces the verified ticket" || fail "no skip line: $out"
expect "the verified ticket keeps exactly one verification comment" "1" "$(gh issue view "$VB_T1" --json comments | grep -o 'Post-merge verification' | wc -l | tr -d '[:space:]')"
# Line-anchored verdict (the #108 review's #5, folded in #126): prose that merely
# MENTIONS the markers — quoted, mid-line, or PASSING — is not a verdict; the
# header stays plain.
VB_T4=$(gh issue create "Contract train four" "acceptance" | sed 's|.*/issues/||')
out=$(printf '> "VERIFICATION: PASSING — looked healthy at first glance"\nthe transcript ends with VERIFICATION: FAIL on its mid-line mention\n' | bash "$plugin/scripts/verify-brief.sh" report "$VB_T4" 2>&1); rc=$?
expect "marker mentions buried in prose leave the header plain (rc 0)" "0" "$rc"
vb_t4_json=$(gh issue view "$VB_T4" --json comments)
echo "$vb_t4_json" | grep -q "Post-merge verification — PASS" && fail "prose set the PASS header" || pass "no PASS header from a quoted PASSING mention"
echo "$vb_t4_json" | grep -q "Post-merge verification — FAIL" && fail "prose set the FAIL header" || pass "no FAIL header from a mid-line mention"
echo "$vb_t4_json" | grep -qF "## Post-merge verification" && pass "the plain header still rides" || fail "no plain header on the ticket"
# The attach-step warning (ticket #273, the Dec-16 regression): budget-compressed
# reports dropped the verdict line, and the bare header hid the absence silently.
# The attach step must NAME the defect and the template contract — and STILL
# attach (rc 0): the trail is never lost over a hygiene defect. A body WITH the
# line-anchored marker draws no warning.
VB_T5=$(gh issue create "Contract train five" "acceptance" | sed 's|.*/issues/||')
out=$(printf 'step 1 fresh clone rc 0\nstep 3 make check rc 0\n\nSTATUS: DONE\n' | bash "$plugin/scripts/verify-brief.sh" report "$VB_T5" 2>&1); rc=$?
expect "a marker-less report still attaches (rc 0)" "0" "$rc"
echo "$out" | grep -q "WARNING" && pass "the marker-less body draws the attach-step warning" || fail "no warning for the marker-less body: $out"
echo "$out" | grep -qF "VERIFICATION: PASS" && pass "the warning names the template contract" || fail "the warning does not quote the verdict-line contract: $out"
expect "the marker-less comment attaches exactly once" "1" "$(gh issue view "$VB_T5" --json comments | grep -o 'Post-merge verification' | wc -l | tr -d '[:space:]')"
vb_t5_json=$(gh issue view "$VB_T5" --json comments)
echo "$vb_t5_json" | grep -q "Post-merge verification — " && fail "the marker-less body set a verdict header" || pass "the marker-less comment carries the plain header"
VB_T6=$(gh issue create "Contract train six" "acceptance" | sed 's|.*/issues/||')
out=$(printf 'step 1 fresh clone rc 0\nVERIFICATION: PASS\n\nSTATUS: DONE\n' | bash "$plugin/scripts/verify-brief.sh" report "$VB_T6" 2>&1); rc=$?
expect "a marked report attaches with no warning (rc 0)" "0" "$rc"
echo "$out" | grep -q "WARNING" && fail "a marked body drew a warning: $out" || pass "the marked body carries no warning"
gh issue view "$VB_T6" --json comments | grep -q "Post-merge verification — PASS" && pass "the marked header carries the verdict" || fail "the marked header lost the verdict"
out=$(bash "$plugin/scripts/verify-brief.sh" report "$VB_T1" </dev/null 2>&1); rc=$?
expect "an empty report body is a usage error (rc 2)" "2" "$rc"
out=$(bash "$plugin/scripts/verify-brief.sh" report 2>&1); rc=$?
expect "report with no tickets is a usage error (rc 2)" "2" "$rc"
gh issue close "$VB_T1" >/dev/null
gh issue close "$VB_T2" >/dev/null
gh issue close "$VB_T3" >/dev/null
gh issue close "$VB_T4" >/dev/null
gh issue close "$VB_T5" >/dev/null
gh issue close "$VB_T6" >/dev/null
cd "$work/project" || exit 1

# --- extension: registration + hook wiring (stub ExtensionAPI, offline) ------
MULTIPI_PLUGIN_DIR="$plugin" env -u MULTIPI_CHILD node --input-type=module -e '
const pi = { registered: [], handlers: {}, commands: [], registerTool(t) { this.registered.push(t.name); }, registerCommand(n) { this.commands.push(n); }, on(ev, h) { this.handlers[ev] = h; } };
const mod = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/index.ts");
if (typeof mod.default !== "function") { console.error("extension default export is not a factory"); process.exit(1); }
mod.default(pi);
const want = ["devloop_dispatch", "devloop_cancel", "devloop_pause", "devloop_gate", "devloop_merge", "devloop_status", "devloop_overrule"].join(",");
if (pi.registered.join(",") !== want) { console.error("registered tools:", pi.registered.join(",")); process.exit(1); }
for (const ev of ["agent_before_settle", "tool_result", "session_start", "session_tree"]) {
  if (typeof pi.handlers[ev] !== "function") { console.error("missing hook:", ev); process.exit(1); }
}
if (pi.commands.join(",") !== "devloop-agents") { console.error("commands:", pi.commands.join(",")); process.exit(1); }
' >/dev/null 2>&1 && pass "extension registers the six devloop tools, hooks, and /devloop-agents" || fail "extension registration probe"

# --- extension: a child process (MULTIPI_CHILD) registers nothing -----------
MULTIPI_PLUGIN_DIR="$plugin" MULTIPI_CHILD=1 node --input-type=module -e '
const pi = { registered: [], handlers: {}, registerTool(t) { this.registered.push(t.name); }, on(ev, h) { this.handlers[ev] = h; } };
const mod = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/index.ts");
mod.default(pi);
if (pi.registered.length !== 0) { console.error("child registered tools:", pi.registered.join(",")); process.exit(1); }
if (Object.keys(pi.handlers).length !== 0) { console.error("child registered hooks:", Object.keys(pi.handlers).join(",")); process.exit(1); }
' >/dev/null 2>&1 && pass "a child process (MULTIPI_CHILD) registers no tools and no hooks" || fail "child extension guard"

# --- guard rule: a PROJECT role child cannot read the scenario store ---------
# (spec 2026-12-09 §1.5, M1 criterion 3) The guard is a rule — every role but the three
# store roles — so a role the loop has never heard of loads it; a store role does not.
prg="$work/project-role-guard"
mkdir -p "$prg/repo" "$prg/store"
git -C "$prg/repo" init -q
printf '{"factory":"dark","scenarios":{"dir":"%s"}}\n' "$prg/store" >"$prg/repo/.devloop.json"
prg_probe() { # prg_probe <role> -> prints "<hooks> <blocked-in-store> <blocked-elsewhere>"
  (cd "$prg/repo" && MULTIPI_PLUGIN_DIR="$plugin" MULTIPI_CHILD=1 MULTIPI_CHILD_ROLE="$1" PRG_STORE="$prg/store" node --input-type=module -e '
const pi = { registered: [], handlers: {}, registerTool(t) { this.registered.push(t.name); }, on(ev, h) { this.handlers[ev] = h; } };
const mod = await import(process.env.MULTIPI_PLUGIN_DIR + "/extension/index.ts");
mod.default(pi);
if (pi.registered.length !== 0) { console.error("child registered tools"); process.exit(1); }
const h = pi.handlers.tool_call;
const ask = async (input) => (h ? ((await h({ toolName: "read", input }, { cwd: process.cwd() }))?.block === true) : false);
console.log(Object.keys(pi.handlers).join(",") || "-", await ask({ path: process.env.PRG_STORE + "/t1-x.md" }), await ask({ path: "/etc/hosts" }));
' 2>/dev/null)
}
[ "$(prg_probe design-reviewer)" = "tool_call true false" ] &&
  pass "guard rule: a project role child is refused a scenario-store read (and nothing else)" ||
  fail "guard rule: a project role child was not guarded (got: $(prg_probe design-reviewer))"
[ "$(prg_probe scenario-writer)" = "- false false" ] &&
  pass "guard rule: a store role (scenario-writer) loads no guard" ||
  fail "guard rule: the scenario-writer was guarded (got: $(prg_probe scenario-writer))"

# --- the session folders (spec 2026-12-10-state-dir-variables) --------------------
# notes_dir and reports_dir expand project variables. The shell side of the ONE resolver
# (paths.sh, dl_notes_dir, dl_reports_dir) prints the live session's record, else the
# pure-node resolver's answer; an unresolved placeholder fails closed (rc 2, nothing
# printed). The watcher measures progress in the session's reports folder and prints
# the one line of a changed value; the doctor shows the folders and fails on {{spec}}.
sdhome="$work/sd/home"; sdrepo="$work/sd/project"; sdstate="$sdhome/project"
mkdir -p "$sdrepo" "$sdstate"
git -C "$sdrepo" init -q -b main
printf 'alpha\n' >"$sdrepo/ACTIVE_MODEL"
sd_cfg() { # sd_cfg NOTES REPORTS — write the fixture config
  printf '{"base_branch":"main","checks":[{"name":"unit","command":"true","heavy":false}],"vars":{"sandbox":{"file":"ACTIVE_MODEL"}},"notes_dir":"%s","reports_dir":"%s"}\n' "$1" "$2" >"$sdrepo/.devloop.json"
}
sd_paths() { (cd "$sdrepo" && env MULTIPI_HOME="$sdhome" bash "$plugin/scripts/paths.sh" "$@" 2>"$work/sd/err"); }
sd_cfg "$work/sd/out/notes/{{sandbox}}" "$work/sd/out/reports/{{sandbox}}"
expect "paths.sh notes-dir fills the variable (no session)" "$work/sd/out/notes/alpha" "$(sd_paths notes-dir)"
expect "paths.sh reports-dir fills the variable (no session)" "$work/sd/out/reports/alpha" "$(sd_paths reports-dir)"
expect "paths.sh notes <branch> is under the session's notes folder" "$work/sd/out/notes/alpha/pr-feat_1-x.md" "$(sd_paths notes feat/1-x)"
# A live session recorded alpha; the variable then moves to beta: the record wins.
sleep 300 & SDPID=$!
sd_sidecar() { # sd_sidecar STATE PID [CHANGED_JSON]
  printf '{"schema":1,"sessionId":"s","pid":%s,"state":"%s","tool":{"name":"bash","startedAt":%s,"seq":1},"lastEventAt":%s,"lastTickAt":%s,"lastWakeSeq":-1,"paths":{"notes":"%s","reports":"%s","vars":{"sandbox":"alpha"}%s}}\n' \
    "$2" "$1" "$LV_NOW" "$LV_NOW" "$LV_NOW" "$work/sd/out/notes/alpha" "$work/sd/out/reports/alpha" "${3:-}" >"$sdstate/orchestrator-state.json"
}
sd_sidecar active "$SDPID"
printf 'beta\n' >"$sdrepo/ACTIVE_MODEL"
expect "paths.sh prints the RECORDED notes folder during a session" "$work/sd/out/notes/alpha" "$(sd_paths notes-dir)"
expect "paths.sh prints the RECORDED reports folder during a session" "$work/sd/out/reports/alpha" "$(sd_paths reports-dir)"
# The watcher: progress is measured in the session's reports folder, and a changed value
# is reported in one line (ledgered once).
mkdir -p "$work/sd/out/reports/alpha"
printf '# r\n' >"$work/sd/out/reports/alpha/1.md"
# An mtime later than every other artifact (the folder itself is as new as this run).
touch -d "@4000000000" "$work/sd/out/reports/alpha/1.md"
sd_sidecar active "$SDPID" ',"changed":{"name":"sandbox","was":"alpha","now":"beta"}'
sd_watch() { (cd "$sdrepo" && env MULTIPI_HOME="$sdhome" MULTIPI_WATCH_NOW_MS="$LV_NOW" bash "$plugin/scripts/multipi-watch.sh" 2>&1); }
out=$(sd_watch); sd_watch >/dev/null
echo "$out" | grep -qF 'watch: variable `sandbox` changed during the session (was `alpha`, now `beta`): end the session and start a new one' &&
  pass "the watcher reports the changed variable in one line" || fail "no changed-variable line from the watcher: $out"
expect "the watcher ledgers the changed variable once" "1" "$(grep -c 'VARS-CHANGED session=' "$sdstate/watch.log" 2>/dev/null)"
grep -q "\"artifactMs\": *4000000000000" "$sdstate/watch-stall.json" 2>/dev/null &&
  pass "the watcher sees the progress in the session's reports folder" ||
  fail "the watcher did not read the session's reports folder: $(cat "$sdstate/watch-stall.json" 2>/dev/null)"
# The session ended (or its pid died): the record is not used; the current value applies.
sd_sidecar ended "$SDPID"
expect "an ended session's record is not used" "$work/sd/out/notes/beta" "$(sd_paths notes-dir)"
kill "$SDPID" 2>/dev/null; wait "$SDPID" 2>/dev/null
sd_sidecar active "$SDPID"
expect "a dead session's record is not used" "$work/sd/out/reports/beta" "$(sd_paths reports-dir)"
rm -f "$sdstate/orchestrator-state.json"
out=$(cd "$sdrepo" && MULTIPI_HOME="$sdhome" bash "$plugin/scripts/doctor.sh" 2>&1)
echo "$out" | grep -qF "session folders (current values: sandbox=beta): notes $work/sd/out/notes/beta, reports $work/sd/out/reports/beta" &&
  pass "doctor shows the resolved session folders" || fail "doctor shows no session folders line"
# Fail closed: a value that is not one path segment, then {{spec}} and an unknown name.
printf 'not a segment/x\n' >"$sdrepo/ACTIVE_MODEL"
out=$(sd_paths notes-dir); rc=$?
expect "an unset variable in notes_dir is rc 2" "2" "$rc"
expect "an unset variable prints no path" "" "$out"
grep -qF 'notes_dir: the variable {{sandbox}} has no value' "$work/sd/err" &&
  pass "the error names the key and the variable" || fail "paths.sh error: $(cat "$work/sd/err")"
printf 'alpha\n' >"$sdrepo/ACTIVE_MODEL"
sd_cfg "$work/sd/n/{{spec}}" "$work/sd/r/{{nope}}"
out=$(cd "$sdrepo" && MULTIPI_HOME="$sdhome" bash "$plugin/scripts/doctor.sh" 2>&1)
echo "$out" | grep -qF 'PROBLEM notes_dir: {{spec}} is not available in this key' &&
  pass "doctor fails on {{spec}} in notes_dir" || fail "no PROBLEM for {{spec}} in notes_dir"
echo "$out" | grep -qF 'PROBLEM reports_dir: {{nope}} names no variable of the `vars` block' &&
  pass "doctor fails on an unknown placeholder in reports_dir" || fail "no PROBLEM for the unknown placeholder in reports_dir"
sd_paths reports-dir >/dev/null; expect "{{spec}} / unknown placeholder: paths.sh is rc 2" "2" "$?"
# No placeholder: the plain shell path, and the new default <state>/reports.
printf '{"base_branch":"main","checks":[{"name":"unit","command":"true","heavy":false}]}\n' >"$sdrepo/.devloop.json"
expect "reports-dir defaults to <state>/reports" "$sdstate/reports" "$(sd_paths reports-dir)"
expect "notes-dir default is unchanged" "$sdstate/notes" "$(sd_paths notes-dir)"

# --- native ticket dependencies (ticket #182) ---------------------------------------
TDGH="$work/tdgh"; mkdir -p "$TDGH"
td() { (cd "$sdrepo" && MULTIPI_HOME="$sdhome" FAKE_GH_DIR="$TDGH" GH_REPO=owner/fixture bash "$plugin/scripts/ticket-deps.sh" "$@" 2>"$work/td.err"); }
FAKE_GH_DIR="$TDGH" gh issue create "Foundation" "the first ticket" >/dev/null
FAKE_GH_DIR="$TDGH" gh issue create "Second" "Depends on: #1" >/dev/null
FAKE_GH_DIR="$TDGH" gh issue create "Third" "Depends on: #1, #2" >/dev/null
out=$(td 2 3); rc=$?
expect "ticket-deps: rc 0" "0" "$rc"
expect "ticket-deps: one line per ticket, the edges added" "#2: added #1
#3: added #1 #2" "$out"
expect "ticket-deps: the edges are in the tracker" "1 2" "$(tr '\n' ' ' <"$TDGH/blocked-by/3" | sed 's/ $//')"
out=$(td 3); rc=$?
expect "ticket-deps: a second run adds nothing" "0|#3: already set #1 #2" "$rc|$out"
td 9 >/dev/null; expect "ticket-deps: a ticket that is not open is rc 7" "7" "$?"
td >/dev/null; expect "ticket-deps: no ticket is rc 2" "2" "$?"
td x >/dev/null; expect "ticket-deps: a non-number is rc 2" "2" "$?"
(cd "$sdrepo" && MULTIPI_HOME="$sdhome" FAKE_GH_DIR="$TDGH" FAKE_GH_FAIL_GRAPHQL=1 GH_REPO=owner/fixture bash "$plugin/scripts/ticket-deps.sh" 2 >/dev/null 2>&1)
expect "ticket-deps: a tracker without the dependency data is rc 7" "7" "$?"

smoke_part_done
