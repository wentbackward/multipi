#!/usr/bin/env bash
# tests/smoke-parts/01-infra.sh — scratch-root policy, the fixture project seed, the config layer, the fork-trap pin and paths.sh.
# Migrated verbatim from the tests/smoke.sh monolith by #308; the legs are unchanged.
# Starts at the repo root; smoke_seed_project cds into the fixture project (the monolith's config-layer fixture).
# $plugin / $work / $smoke_real_git are set by smoke_part_init (smoke-lib.sh); the checker
# cannot see assignments across the source boundary — the SC2154 wiki's own remedy applies.
# shellcheck disable=SC2154
set -u
. "${BASH_SOURCE[0]%/*}/../smoke-lib.sh"
smoke_part_init "01-infra"
# Hygiene: the dogfood extension mirror must track extension/ byte-for-byte (the unit
# installsync test asserts the same invariant; this line catches drift the instant the
# smoke runs instead of at review — the mirror IS what this repo's own sessions load).
for m in extension/src/*.ts extension/index.ts; do
  if ! cmp -s "$plugin/$m" "$plugin/${m/extension/.pi\/extensions\/multipi-devloop}"; then
    fail "dogfood mirror drift: .pi/extensions/multipi-devloop/${m#extension/} != $m"
  fi
done
pass "the dogfood extension mirror tracks extension/ byte-for-byte"

# --- scratch-root policy (#224): the sweep and the exit traps -----------------------
# The residue this pins: every smoke run used to LEAK its multipi-smoke.* workdir. The
# suite had NO cleanup at all, and ~270 dirs drove /tmp's inodes to 100% (ticket #224).
# The fixtures drive tests/smoke-scratch.sh — the SAME code path the suite's own init uses.
# The sweep fixture: old roots die; young roots, foreign prefixes and files live. The trap
# fixtures: a normally-exiting run AND a SIGTERM'd run both leave no root behind. The (c)
# fixtures extend the trap pins to the d3 leg's FOREIGN fixture (#227 review round 1). The
# (c2) fixture pins the teardown's self-retirement (#227 review round 2).

# (a) The sweep. Four fixtures: an old smoke root, a young smoke root, an old
# multipi-ledger.* root, and an OLD plain FILE named multipi-smoke.not-a-dir. The file is a
# candidate on name AND age. Only two type filters stand between it and rm -rf: `-type d` in
# the find, and the `[ -d ]` guard in smoke_scratch_rm. A pre-review fixture named not-a-dir
# matched no glob, so the leg could never fail (review-224, vacuous pin). The old smoke root's
# nested dir is READ-ONLY and holds a file. Git's 555 object dirs are that real-world case:
# a plain rm -rf fails on them (rc 1, tree left behind).
sweep_fixture="$work/sweep-fixture"
mkdir -p "$sweep_fixture/multipi-smoke.old111/nested" \
         "$sweep_fixture/multipi-smoke.young222" \
         "$sweep_fixture/multipi-ledger.old333"
printf 'blob' >"$sweep_fixture/multipi-smoke.old111/nested/blob"
touch "$sweep_fixture/multipi-smoke.not-a-dir"
chmod 555 "$sweep_fixture/multipi-smoke.old111/nested"
# The root's own mtime is what the age gate reads — stamp it LAST (creating the nested
# dir above bumped it to now). The fixture FILE gets the same stamp: age membership is what
# puts it in the sweep's candidate set, so only the type filters can spare it.
touch -d '25 hours ago' "$sweep_fixture/multipi-smoke.old111" "$sweep_fixture/multipi-ledger.old333" "$sweep_fixture/multipi-smoke.not-a-dir"
smoke_sweep_stale "$sweep_fixture"
[ ! -e "$sweep_fixture/multipi-smoke.old111" ] &&
  pass "the sweep removes a smoke root older than the age, read-only nesting included" ||
  fail "the sweep left an old smoke root behind (read-only nesting defeats rm?)"
[ -d "$sweep_fixture/multipi-smoke.young222" ] &&
  pass "the sweep never touches a root younger than the age" ||
  fail "the sweep deleted a YOUNG smoke root"
[ -d "$sweep_fixture/multipi-ledger.old333" ] &&
  pass "the sweep spares another tool's scratch (multipi-ledger.*)" ||
  fail "the sweep deleted a multipi-ledger root — the name match is too broad"
[ -f "$sweep_fixture/multipi-smoke.not-a-dir" ] &&
  pass "the sweep spares a name-matching FILE (non-directory)" ||
  fail "the sweep deleted the name-matching file — a type filter regressed"

# (b) The traps. A driver inits through the lib, then exits or spins until TERMed. It
# reports its root path OUTSIDE the root, so the path survives the cleanup it is about to
# undergo. Both fates must leave NO root behind. The TERM fate keeps the conventional exit
# 143 (128+15).
trap_driver="$work/trap-driver.sh"
cat >"$trap_driver" <<EOF
#!/usr/bin/env bash
. "$plugin/tests/smoke-scratch.sh"
smoke_scratch_init || exit 1
printf '%s\n' "\$SMOKE_WORK" >"$work/trap-driver-path.txt"
touch "\$SMOKE_WORK/ready"
[ "\$1" = term ] && { while :; do sleep 0.2; done; }
exit 0
EOF
chmod +x "$trap_driver"

mkdir -p "$work/trap-normal-tmp"
rm -f "$work/trap-driver-path.txt"
TMPDIR="$work/trap-normal-tmp" bash "$trap_driver" normal >/dev/null 2>&1; normal_rc=$?
normal_work=$(cat "$work/trap-driver-path.txt" 2>/dev/null)
expect "the trap driver exits 0 on the normal path" "0" "$normal_rc"
[ -n "$normal_work" ] && [ ! -e "$normal_work" ] &&
  pass "a normally-exiting run removes its own scratch root" ||
  fail "the scratch root survived a normal exit: $normal_work"

mkdir -p "$work/trap-term-tmp"
rm -f "$work/trap-driver-path.txt"
TMPDIR="$work/trap-term-tmp" bash "$trap_driver" term >/dev/null 2>&1 & term_pid=$!
wait_for 10000 test -f "$work/trap-driver-path.txt" || fail "the TERM driver never reported its root"
term_work=$(cat "$work/trap-driver-path.txt" 2>/dev/null)
kill -TERM "$term_pid" 2>/dev/null
wait "$term_pid"; term_rc=$?
expect "a SIGTERM'd run exits 143" "143" "$term_rc"
[ -n "$term_work" ] && [ ! -e "$term_work" ] &&
  pass "a SIGTERM'd run removes its own scratch root" ||
  fail "the scratch root survived SIGTERM: $term_work"

# (c) The foreign fixture's crash-path coverage (ticket #227, review round 1). The (d3)
# leg spawns a FOREIGN watch daemon and a fixture root OUTSIDE this run's scratch. A run
# that died between spawn and teardown leaked both forever: no trap covered them, and the
# sweep matches a different prefix. The fix publishes them as FOREIGN_WD / FOREIGN_HOME;
# the four traps tear them down. These fixtures drive that SAME public surface: a driver
# inits through the lib, publishes the foreign fixture like the leg does, then takes the
# suite's own SIGTERM. After the driver exits, the daemon must be dead and the root gone.
# LIMIT: a SIGKILLed suite runs NOTHING. Reclaiming after SIGKILL needs an init-time
# pidfile sweep — recorded future work, not built here.
foreign_pin_driver="$work/foreign-trap-driver.sh"
cat >"$foreign_pin_driver" <<EOF
#!/usr/bin/env bash
. "$plugin/tests/smoke-scratch.sh"
smoke_scratch_init || exit 1
FOREIGN_HOME="\$1"
mkdir -p "\$FOREIGN_HOME/project" || exit 1
# The daemon derives its state dir as MULTIPI_HOME/<repo basename of the cwd>, and it
# requires a git repo there — the (d3) leg spawns from \$work/project, so its pidfile
# lands at project/watch.pid. Mirror that geometry exactly.
git init -q "\$FOREIGN_HOME/project" || exit 1
cd "\$FOREIGN_HOME/project" || exit 1
env MULTIPI_HOME="\$FOREIGN_HOME" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 >/dev/null 2>&1 &
FOREIGN_WD=\$!
i=0
while [ "\$i" -lt 50 ] && [ ! -s "\$FOREIGN_HOME/project/watch.pid" ]; do sleep 0.1; i=\$((i + 1)); done
[ -s "\$FOREIGN_HOME/project/watch.pid" ] || exit 1
printf '%s\n' "\$SMOKE_WORK" >"\$3"
printf '%s\n' "\$FOREIGN_WD" >"\$2"
while :; do sleep 0.2; done
EOF

mkdir -p "$work/foreign-pin-tmp"
foreign_pin_home="$work/foreign-pin-tmp/foreign-home"
rm -f "$work/foreign-pin-wd.txt" "$work/foreign-pin-work.txt"
TMPDIR="$work/foreign-pin-tmp" bash "$foreign_pin_driver" "$foreign_pin_home" \
  "$work/foreign-pin-wd.txt" "$work/foreign-pin-work.txt" >/dev/null 2>&1 &
fpin_pid=$!
wait_for 10000 test -s "$work/foreign-pin-wd.txt" \
  || fail "the foreign-trap driver never reported its daemon pid"
fpin_wd=$(cat "$work/foreign-pin-wd.txt" 2>/dev/null)
fpin_work=$(cat "$work/foreign-pin-work.txt" 2>/dev/null)
kill -TERM "$fpin_pid" 2>/dev/null
wait "$fpin_pid"
_i=0
while [ "$_i" -lt 50 ] && [ -n "$fpin_wd" ] && kill -0 "$fpin_wd" 2>/dev/null; do sleep 0.1; _i=$((_i + 1)); done
[ -n "$fpin_work" ] && [ ! -e "$fpin_work" ] &&
  pass "the extended trap still removes the driver's OWN scratch root (the #224 body)" ||
  fail "the driver's own scratch root survived the extended trap: $fpin_work"
[ -n "$fpin_wd" ] && ! kill -0 "$fpin_wd" 2>/dev/null &&
  pass "the trap-driven teardown killed the FOREIGN watch daemon (review-227)" ||
  fail "the FOREIGN watch daemon survived the trap-driven teardown (the review-227 leak)"
[ ! -e "$foreign_pin_home" ] &&
  pass "the trap-driven teardown removed the FOREIGN fixture root" ||
  fail "the FOREIGN fixture root survived the trap-driven teardown: $foreign_pin_home"
# Backstop: a red run must not leak the very fixture it pins.
kill -9 "$fpin_wd" 2>/dev/null || true
rm -rf "$foreign_pin_home"

# The guard (review-227): a run that never published the fixture touches no stale path.
# A decoy wearing the fixture's NAME under TMPDIR must survive a TERM'd run that published
# nothing — the teardown acts only on this run's own published variables.
foreign_decoy="${TMPDIR:-/tmp}/multipi-foreign-fixture.decoy.$$"
mkdir -p "$foreign_decoy"
printf 'decoy' >"$foreign_decoy/marker"
cat >"$work/foreign-nospawn-driver.sh" <<EOF
#!/usr/bin/env bash
. "$plugin/tests/smoke-scratch.sh"
smoke_scratch_init || exit 1
printf '%s\n' "\$SMOKE_WORK" >"$work/foreign-nospawn-path.txt"
while :; do sleep 0.2; done
EOF
rm -f "$work/foreign-nospawn-path.txt"
bash "$work/foreign-nospawn-driver.sh" >/dev/null 2>&1 & fnsp_pid=$!
wait_for 10000 test -f "$work/foreign-nospawn-path.txt" \
  || fail "the never-spawn driver never started"
kill -TERM "$fnsp_pid" 2>/dev/null
wait "$fnsp_pid"
[ -f "$foreign_decoy/marker" ] &&
  pass "a run that published no fixture spares a stale foreign-named decoy (the tight guard)" ||
  fail "the TERM'd run touched the stale decoy — the guard regressed"
rm -rf "$foreign_decoy"

# (c2) The self-retiring teardown (ticket #227, review round 2). The leg's old shape was two
# statements: call the teardown, THEN unset the publication. A signal landing in that gap
# re-entered a trap with the just-retired pid still set. A reaped pid can be recycled onto an
# innocent process, which the trap would then TERM.
# The fix moves the unset INTO the function, as its last act: any later trap reads empty
# variables and the guard no-ops. This driver publishes a disposable fixture and calls the
# teardown directly — the leg's happy-path shape. It pins both sides of the invariant.
# The publication is UNSET after the call, and a teardown re-entered after retirement
# touches nothing — the decoy at the retired root survives the second call.
retire_driver="$work/foreign-retire-driver.sh"
cat >"$retire_driver" <<EOF
#!/usr/bin/env bash
# Publishes a disposable fixture shaped like the d3 leg's (a pid + a root), then calls
# the teardown directly. Reports the publication state as tokens, then re-enters the
# teardown with a decoy at the retired root. No daemon: a disposable sleep is the pid,
# and the teardown TERM-waits-KILLs and reaps it. The suite turns each token into a pin.
. "$plugin/tests/smoke-scratch.sh"
FOREIGN_HOME="\$1"
mkdir -p "\$FOREIGN_HOME" || exit 1
sleep 30 & FOREIGN_WD=\$!
smoke_scratch_foreign_teardown
[ -z "\${FOREIGN_WD+set}" ] && [ -z "\${FOREIGN_HOME+set}" ] && echo RETIRE=OK || echo RETIRE=LEAK
# The re-entry shape a late signal takes after retirement: both variables read empty, so the
# second call must be a silent no-op. The decoy sits at the retired root, addressed by the
# driver's own argument (the variable is gone by design). It must survive the second call.
mkdir -p "\$1/reentry"
printf 'decoy' >"\$1/reentry/marker"
smoke_scratch_foreign_teardown
[ -f "\$1/reentry/marker" ] && echo REENTRY=OK || echo REENTRY=HARM
EOF
rm -f "$work/retire-out.txt"
bash "$retire_driver" "$work/retire-home" >"$work/retire-out.txt" 2>&1
retire_got=$(cat "$work/retire-out.txt" 2>/dev/null | tr '\n' ' ')
[ "$(grep -c '^RETIRE=OK$' "$work/retire-out.txt" 2>/dev/null)" = 1 ] &&
  pass "the foreign teardown self-retires: both publication variables are UNSET after a direct call (review-227 r2)" ||
  fail "the foreign teardown left a publication variable set — the recycled-pid window (got: $retire_got)"
[ "$(grep -c '^REENTRY=OK$' "$work/retire-out.txt" 2>/dev/null)" = 1 ] &&
  pass "a teardown re-entered after retirement is a silent no-op: the decoy at the retired root survives (review-227 r2)" ||
  fail "a teardown re-entered after retirement acted on the fixture — the empty-guard regressed (got: $retire_got)"
# Backstop: a red run must not leak the decoy's parent root.
rm -rf "$work/retire-home"


smoke_seed_project

cfg_out() { # evaluate common.sh in the fixture repo; args = shell expression
  bash -c ". \"$plugin/scripts/lib/common.sh\" && dl_load_config required && $1"
}
expect "cfg reads a plain value" "main" "$(cfg_out 'printf %s "$DL_BASE"')"
expect "cfg falls back to the default" "fallback" "$(cfg_out 'cfg no.such.key fallback')"
expect "cfg_len counts the checks array" "2" "$(cfg_out 'cfg_len checks')"

# Worktrees: one consolidated dir per project (under state), gate inside it.
expect "worktree dir defaults under state, not beside the repo" \
  "$work/home/project/worktrees/project" "$(cfg_out 'dl_worktree_dir')"
expect "gate dir defaults inside the worktree dir" \
  "$work/home/project/worktrees/project/gate" "$(cfg_out 'dl_gate_dir')"
cp .devloop.json "$work/.smoke-devloop-backup"
printf '{"worktree_dir":"/tmp/elsewhere"}' > .devloop.json
expect "worktree dir honours an explicit worktree_dir" \
  "/tmp/elsewhere" "$(bash -c ". \"$plugin/scripts/lib/common.sh\" && dl_load_config required && dl_worktree_dir")"
printf '{"worktree_dir":"~/wt-home"}' > .devloop.json
expect "worktree dir ~/ expands against HOME" \
  "$work/home2/wt-home" "$(cd "$work/project" && HOME="$work/home2" bash -c ". \"$plugin/scripts/lib/common.sh\" && dl_load_config required && dl_worktree_dir")"
mv "$work/.smoke-devloop-backup" .devloop.json

# Scenario store (dark-factory spec §2): defaults under state, sibling of the worktrees dir.
expect "scenarios dir defaults under state, sibling of the worktrees dir" \
  "$work/home/project/scenarios" "$(cfg_out 'dl_scenarios_dir')"
cp .devloop.json "$work/.smoke-devloop-backup"
printf '{"scenarios":{"dir":"store-rel"}}' > .devloop.json
expect "scenarios dir relative resolves against the repo PARENT (worktree_dir rule)" \
  "$work/store-rel" "$(cfg_out 'dl_scenarios_dir')"
printf '{"scenarios":{"dir":"~/scen-home"}}' > .devloop.json
expect "scenarios dir ~/ expands against HOME" \
  "$work/home2/scen-home" "$(cd "$work/project" && HOME="$work/home2" bash -c ". \"$plugin/scripts/lib/common.sh\" && dl_load_config required && dl_scenarios_dir")"
mv "$work/.smoke-devloop-backup" .devloop.json
expect "json_get walks into an array object" "unit" "$(cfg_out 'json_get checks.0.name <"$DL_CONFIG"')"
expect "dl_note_file maps slashes to underscores" \
  "$work/home/project/notes/pr-feat_1-first.md" "$(cfg_out 'dl_note_file feat/1-first')"
expect "dl_gate_dir defaults inside the worktree dir" \
  "$work/home/project/worktrees/project/gate" "$(cfg_out 'dl_gate_dir')"
expect "dl_state is under MULTIPI_HOME/<repo>" \
  "$work/home/project" "$(cfg_out 'printf %s "$DL_STATE"')"
cfg_out 'dl_die boom' >/dev/null 2>&1
expect "dl_die exits 2 with a message" "2" "$?"

# --- dl_question_marked / dl_first_err: locale-safe extraction, named cause -----------
# Two pins from ticket #310. First: dl_question_marked's dash stripper must not lean on
# the ambient locale. Under LC_ALL=C the old bracket class matched ONE byte of each
# multi-byte dash. Bytes 0x80 0x94 and 0x80 0x93 then leaked into the output. The suite
# pins no locale, so an env -i runner trips this on a host that passes everything else.
# Second: dl_first_err must never name a config warning as the resolver's cause when the
# resolver crashed without a 'multipi: ' line (review-294's SHOULD FIX, folded into #310).
# It names the crash line, or says the capture holds only config warnings.
qmarked() { # qmarked LOCALE TEXT — the extractor under LOCALE ("" = the ambient one)
  if [ -z "$1" ]; then
    bash -c '. "$1/scripts/lib/common.sh" && dl_question_marked "$2"' _ "$plugin" "$2"
  else
    LC_ALL="$1" bash -c '. "$1/scripts/lib/common.sh" && dl_question_marked "$2"' _ "$plugin" "$2"
  fi
}
expect "dl_question_marked strips the em dash byte-clean under LC_ALL=C" \
  "need the target repo" "$(qmarked C 'STATUS: BLOCKED — need the target repo')"
expect "dl_question_marked strips the en dash byte-clean under LC_ALL=C" \
  "pick a base" "$(qmarked C 'STATUS: BLOCKED – pick a base')"
expect "dl_question_marked strips the em dash under the ambient locale" \
  "need the target repo" "$(qmarked '' 'STATUS: BLOCKED — need the target repo')"
fe() { # fe CAPTURE-FILE — dl_first_err against one captured stderr file
  bash -c '. "$1/scripts/lib/common.sh" && dl_first_err "$2"' _ "$plugin" "$1"
}
printf 'devloop config: prose decision_entries: "009" is not a number — falling back to 60\nnode: heap out of memory\n' >"$work/err-crash.txt"
expect "dl_first_err names the crash line, never the config warning before it" \
  "resolver produced no parsable line: node: heap out of memory" \
  "$(fe "$work/err-crash.txt")"
printf 'devloop config: gate.train_max: "x" is not a positive integer — falling back to 12\n' >"$work/err-warn.txt"
expect "dl_first_err says the capture holds only config warnings, not a cause" \
  "the resolver produced no parsable line — the captured stderr holds only config warnings" \
  "$(fe "$work/err-warn.txt")"
: >"$work/err-empty.txt"
expect "dl_first_err prints nothing for an empty capture (the caller's rc fallback stands)" \
  "" "$(fe "$work/err-empty.txt")"
# Ticket #343's tail: a blank line must not win the first-non-warning match. Under the
# old matcher the blank line below won the match. $line stayed empty. The function then
# claimed "only config warnings" — hiding the crash beneath it.
printf 'devloop config: gate.train_max: "x" is not a positive integer — falling back to 12\n\n   \nnode: heap out of memory\n' >"$work/err-blank-then-crash.txt"
expect "dl_first_err skips blank and whitespace-only lines between a warning and a crash" \
  "resolver produced no parsable line: node: heap out of memory" \
  "$(fe "$work/err-blank-then-crash.txt")"
# The unchanged happy path, pinned (ticket #343): a capture whose FIRST line is
# `multipi: `-prefixed names it verbatim. Without this leg, a future edit that breaks
# the prefix anchor passes every other dl_first_err leg.
printf 'multipi: resolver failed: cannot open config\nnode: secondary noise\n' >"$work/err-prefixed.txt"
expect "dl_first_err names a 'multipi: '-prefixed first line verbatim" \
  "multipi: resolver failed: cannot open config" \
  "$(fe "$work/err-prefixed.txt")"

# --- GH_REPO pin (fork trap): a fork-shaped fixture ------------------------------
# In a FORK the origin URL points at the fork, not the parent tracker, and a bare
# `gh` call guesses from the git remote — it can resolve against the parent.
# dl_load_config must pin GH_REPO to the configured origin (github.com URLs only,
# scp/https/ssh forms, .git stripped); a caller-exported GH_REPO wins (preset rule).
# fake-gh records the effective repo of every call in calls.log, so "the pin lands"
# is proved on the repo a bare gh call would actually hit.
github_repo_save="${GH_REPO+x}"; github_repo_val="${GH_REPO:-}"
unset GH_REPO
git init -q --bare "$work/fork-origin.git"
git clone -q "$work/fork-origin.git" "$work/forkproj" 2>/dev/null
( cd "$work/forkproj" && echo fork >fork.txt && git add . && git commit -qm "chore: start" && git push -q origin main )
echo '{}' >"$work/forkproj/.devloop.json"
fork_cfg() { bash -c "cd \"$work/forkproj\" && . \"$plugin/scripts/lib/common.sh\" && dl_load_config required && $1"; }
fork_gh() { FAKE_GH_DIR="$work/gh-fork" bash -c "cd \"$work/forkproj\" && . \"$plugin/scripts/lib/common.sh\" && dl_load_config required && $1"; }
set_fork_origin() { git -C "$work/forkproj" remote set-url origin "$1"; }
fork_form() { case $1 in http://*) echo http ;; https://*) echo https ;; ssh://*) echo ssh ;; git@*) echo "scp (git@)" ;; esac; }
set_fork_origin "https://github.com/example-owner/example-fork.git"
expect "a fork-shaped https origin pins GH_REPO to the fork slug (.git stripped)" \
  "example-owner/example-fork" "$(fork_cfg 'printf %s "${GH_REPO:-}"')"
for url in "git@github.com:example-owner/example-fork.git" \
           "ssh://git@github.com/example-owner/example-fork" \
           "http://github.com/example-owner/example-fork.git" \
           "ssh://git@github.com:22/example-owner/example-fork.git"; do
  set_fork_origin "$url"
  expect "GH_REPO derives from the $(fork_form "$url") origin form ($url)" \
    "example-owner/example-fork" "$(fork_cfg 'printf %s "${GH_REPO:-}"')"
done
set_fork_origin "https://git.example/group/project.git"
expect "GH_REPO is not pinned for a non-github.com origin" "" "$(fork_cfg 'printf %s "${GH_REPO:-}"')"
# Host-anchored negatives (the rationale the DECISIONS entry names): a lookalike
# host must not pin, and a github.com-suffix domain is not github.com.
set_fork_origin "git@notgithub.com:example-owner/example-fork"
expect "GH_REPO is not pinned for a git@notgithub.com origin" "" "$(fork_cfg 'printf %s "${GH_REPO:-}"')"
set_fork_origin "https://github.com.example.com/example-owner/example-fork"
expect "GH_REPO is not pinned for a github.com.example.com origin" "" "$(fork_cfg 'printf %s "${GH_REPO:-}"')"
set_fork_origin "https://github.com/example-owner/example-fork.git"
fork_gh 'gh issue list --state open --json number' >/dev/null
[ "$(tail -1 "$work/gh-fork/calls.log")" = "gh repo=example-owner/example-fork issue list --state open --json number" ] &&
  pass "a bare gh call after dl_load_config resolves against the fork, not the parent" ||
  fail "the pin did not land on the gh call (logged: $(tail -1 "$work/gh-fork/calls.log"))"
GH_REPO=example-owner/upstream fork_gh 'gh issue list --state open --json number' >/dev/null
[ "$(tail -1 "$work/gh-fork/calls.log")" = "gh repo=example-owner/upstream issue list --state open --json number" ] &&
  pass "an explicitly exported GH_REPO beats the derived pin (on the gh call)" ||
  fail "explicit GH_REPO lost to the derived pin (logged: $(tail -1 "$work/gh-fork/calls.log"))"
expect "an explicitly exported GH_REPO survives dl_load_config" "example-owner/upstream" \
  "$(GH_REPO=example-owner/upstream fork_cfg 'printf %s "${GH_REPO:-}"')"
grep -qF "GH_REPO" "$plugin/AGENTS.md" && grep -qFi "fork trap" "$plugin/AGENTS.md" &&
  pass "AGENTS.md documents the GH_REPO fork-trap pin" ||
  fail "AGENTS.md does not document the GH_REPO fork-trap pin"
if [ -n "$github_repo_save" ]; then export GH_REPO="$github_repo_val"; fi

# --- paths.sh -----------------------------------------------------------------
# shellcheck disable=SC2145 # "$@" in the quoted prefix is the intended script+arg split; ${*} would join it into one word
paths_run() { (cd "$work/project" && bash "$plugin/scripts/$@"); }
# shellcheck disable=SC2145 # "$@" in the quoted prefix is the intended script+arg split; ${*} would join it into one word
paths_run_rc() { (cd "$work/project" && bash "$plugin/scripts/$@" >/dev/null 2>&1); echo $?; }
expect "paths.sh root prints the main root" "$work/project" \
  "$(paths_run paths.sh root)"
expect "paths.sh config prints the config path" "$work/project/.devloop.json" \
  "$(paths_run paths.sh config)"
expect "paths.sh notes creates the notes dir and prints the file path" \
  "$work/home/project/notes/pr-feat_9-x.md" "$(paths_run paths.sh notes feat/9-x)"
[ -d "$work/home/project/notes" ] && pass "paths.sh notes created the notes directory" ||
  fail "paths.sh notes did not create the notes directory"
expect "paths.sh rejects a bad subcommand" "2" "$(paths_run_rc paths.sh bogus)"

smoke_part_done
