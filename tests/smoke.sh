#!/usr/bin/env bash
# Smoke test of the multipi scripts on a throwaway project with a local bare origin.
# No network, no real GitHub: `gh` is tests/fake-gh. Exception: the P3 doc-form passthrough pin
# observes forwarding at the shim boundary and so requires a COMPILED `gh` on PATH (bootstrap-box
# contract, ticket #68) — its absence is a "broken test environment" (the pin fails loudly), not a
# vacuous pass. Run: bash tests/smoke.sh
#
# Scratch-root policy (#224): the run's workdir is removed by traps on every exit path —
# normal exit, INT/TERM/HUP. Roots older than 24 h are swept at init; that is the SIGKILL
# backstop. TMPDIR relocates the whole scratch. See tests/smoke-scratch.sh.
#
# The suite scrubs the dogfood policy shims off its OWN PATH before the first git call (ticket
# #151, authority separation): it IS the loop's verification, and the shims deny the fixtures'
# throwaway (foreign) repo git ops. The P3 section re-arms explicitly, per invocation, on its
# own fixture's shim dir.
set -u
plugin=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# Scratch-root policy (#224): the lib sweeps stale roots, mktemps THIS run's root and arms
# the EXIT/INT/TERM/HUP cleanup traps. TMPDIR relocates the whole scratch (root + nested
# tool temps) — deliberately no root-only seam (docs/DECISIONS.md 2026-12-14).
. "$plugin/tests/smoke-scratch.sh"
smoke_scratch_init || exit 1
work="$SMOKE_WORK"
export MULTIPI_HOME="$work/home" MULTIPI_LOCK_DIR="$work/locks" MULTIPI_GH_SETTLE_SECONDS=0
export FAKE_GH_DIR="$work/gh" GIT_CONFIG_GLOBAL="$work/gitconfig"

# Authority separation (ticket #70, enforced for this suite by #151): a gate-driven run arrives
# already scrubbed by gate-train (MULTIPI_GATE_SCRUB_POLICY_SHIMS=1 default), but an ad-hoc run
# inherited from a dogfood loop session arrives ARMED — its PATH carries the policy-shims dir,
# and every fixture mutation died `DENIED oneshot:foreign-repo` (185+ pins, before the first
# section finished). Apply the SAME scrub rule as the gate here, before the first git call: the
# shims never adjudicate the loop's own verification. $work/bin (fake-gh) is prepended AFTERWARD,
# so it is never on PATH when the scrub runs; the shims' P3 area opts back in per invocation.
. "$plugin/scripts/lib/common.sh"
PATH="$(dl_scrub_policy_shims "$PATH")"
export PATH

git config --global user.name tester
git config --global user.email tester@example.invalid
git config --global init.defaultBranch main
mkdir -p "$work/bin" && ln -s "$plugin/tests/fake-gh" "$work/bin/gh"
export PATH="$work/bin:$PATH"

# Shared resolution rule from the policy shims (#68): its git fixtures must resolve the
# real git the same wrapper-agnostic way the shims do — never `command -v`. By the time we
# reach here the PATH has been self-scrubbed (ticket #151) — no interpreted git/gh wrapper
# stands on it — but the resolution is kept as the belt: it still refuses any wrapper that
# slipped in, and names the broken-environment case (no compiled git at all). Sourcing the
# library is side-effect free.
shim_dir="$plugin/scripts/policy-shims"
. "$shim_dir/lib/policyshim.sh"
# Consumed across the file boundary: the sourced shim_find_real reads SIM_SHIM_DIR to anchor
# its own-dir exclusion (shellcheck cannot see the use, cf. the shims' own suppression).
# shellcheck disable=SC2034
SIM_SHIM_DIR="$shim_dir"
# Resolve ONCE: every git fixture in this smoke execs the SAME real git the shims resolve
# to (a fixture that captures the wrapper it sits next to is the bug this ticket fixes).
smoke_real_git=$(shim_find_real git)
[ -n "$smoke_real_git" ] || { echo "smoke: no compiled git on PATH — broken test environment" >&2; exit 1; }

passed=0
failed=0
pass() { echo "PASS $*"; passed=$((passed + 1)); }
fail() { echo "FAIL $*"; failed=$((failed + 1)); }

# Hygiene: the dogfood extension mirror must track extension/ byte-for-byte (the unit
# installsync test asserts the same invariant; this line catches drift the instant the
# smoke runs instead of at review — the mirror IS what this repo's own sessions load).
for m in extension/src/*.ts extension/index.ts; do
  if ! cmp -s "$plugin/$m" "$plugin/${m/extension/.pi\/extensions\/multipi-devloop}"; then
    fail "dogfood mirror drift: .pi/extensions/multipi-devloop/${m#extension/} != $m"
  fi
done
pass "the dogfood extension mirror tracks extension/ byte-for-byte"
expect() { # expect DESCRIPTION EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}

# #82 — bounded-poll idiom: wait_for BOUND_MS CMD... runs CMD once, then re-runs it every
# 0.1 s until it returns 0 or BOUND_MS is exhausted; rc 0 = arrived, rc 1 = bound hit.
# A fixed sleep before an async assertion assumes COMPLETION WITHIN a wall-clock constant
# — the flake vector on a loaded gate box. The poll is the pin: load-independent (the
# condition may arrive any time inside the bound) and finite (the bound cannot hang the
# suite). The command is always tried at least once, even with a tiny bound.
wait_for() {
  local bound_ms=$1; shift
  local steps=$(( (bound_ms + 99) / 100 )) i=0
  [ "$steps" -lt 1 ] && steps=1
  while [ "$i" -lt "$steps" ]; do
    if "$@"; then return 0; fi
    sleep 0.1; i=$((i + 1))
  done
  return 1
}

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

# The project: one source file, a check that fails when the source contains BROKEN.
git init -q --bare "$work/origin.git"
git clone -q "$work/origin.git" "$work/project" 2>/dev/null
cd "$work/project" || exit 1
cat >check.sh <<'EOF'
#!/usr/bin/env bash
echo "port=${SMOKE_PORT:-unset} slot=${MULTIPI_SLOT:-unset}"
! grep -q BROKEN src.txt && echo "3 passed"
EOF
chmod +x check.sh
echo "line one" >src.txt
git add . && git commit -q -m "chore: start" && git push -q origin main

# --- config layer -------------------------------------------------------------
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
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1}
}
EOF
echo "project instructions" >AGENTS.md
printf 'fmt.log\nfast-fail\n' >.gitignore
git add . && git commit -q -m "chore: dev-loop config" && git push -q origin main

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

# --- heavy.sh -----------------------------------------------------------------
expect "heavy.sh exports the slot port (base + slot*step)" "9110" \
  "$(bash "$plugin/scripts/heavy.sh" bash -c 'echo $SMOKE_PORT' 2>/dev/null)"
expect "heavy.sh passes through a zero exit" "0" \
  "$(bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1; echo $?)"
expect "heavy.sh passes through a non-zero exit" "1" \
  "$(bash "$plugin/scripts/heavy.sh" false >/dev/null 2>&1; echo $?)"
# #76 bootstrap parity with gate-train (the #70/#76 pure-builtin form): a PATH that an
# upstream actor scrubbed or EMPTIED entirely carries no coreutils — the old
# dirname(1)-era bootstrap 127'd into a command-not-found cascade before the usage
# check ran. The usage path is builtin-reachable on ANY PATH (named error, rc 2).
heavy_abs_bash=$(command -v bash)
hout=$(env PATH= "$heavy_abs_bash" "$plugin/scripts/heavy.sh" 2>&1)
hrc=$?
expect "heavy.sh: an emptied PATH still reaches the named usage error (pure-builtin bootstrap)" "2" "$hrc"
echo "$hout" | grep -qF "usage: heavy.sh" && pass "heavy.sh: the usage line is printed under an empty PATH" ||
  fail "heavy.sh usage under an empty PATH: $hout"

# Three 3-second jobs on two slots: the third must wait for a slot to free.
start=$(date +%s)
for n in 1 2 3; do
  bash "$plugin/scripts/heavy.sh" bash -c "echo start $n \$(date +%s) slot \$MULTIPI_SLOT; sleep 3; echo end $n \$(date +%s)" \
    >"$work/heavy-$n.out" 2>"$work/heavy-$n.err" &
  sleep 0.3
done
wait
cat "$work"/heavy-*.out
grep -q "all 2 slots busy" "$work/heavy-3.err" && pass "third heavy job reports that it waits" ||
  fail "third heavy job did not wait"
third_start=$(awk '/^start 3/ {print $3}' "$work/heavy-3.out")
first_end=$(awk '/^end 1/ {print $3}' "$work/heavy-1.out")
[ -n "$third_start" ] && [ "$third_start" -ge "$first_end" ] &&
  pass "third heavy job starts only after a slot frees" ||
  fail "third heavy job started at ${third_start:-?} before the first ended at ${first_end:-?}"
echo "heavy: 3x3s jobs on 2 slots took $(($(date +%s) - start))s"

# --- heavy.sh: a dead holder's lock is FREE (ticket #68 secondary hygiene) ----------
# The incident's spin was killed mid-hold, leaving the slot lock on disk. (a) flock path:
# the kernel frees the flock when its last fd holder dies — a residual `slotN.lock` file
# occupies nothing, so a fresh job takes the slot at once. (b) mkdir path (no flock):
# a SIGKILLed holder skips its EXIT trap and leaves `slotN.d` with a dead pid — a WAITING
# instance must sweep it at acquisition, not poll forever on a ghost holder.
lockdir="$work/locks"
mkdir -p "$lockdir"
: >"$lockdir/slot1.lock"   # residual lock file of a dead (killed) holder
expect "heavy.sh takes a slot whose residual lock file was left by a dead holder" "0" \
  "$(bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1; echo $?)"
# #67 (review of #68 r1): a WORKING flock without --version (busybox-shaped) must take the
# FLOCK path — the old `flock --version` probe is a NAME check, not a capability check,
# and silently downgraded such a flock to the mkdir path. Emulate the profile: the
# fd-form `-n` acquisition works, everything else (`--version`, `-u`) fails.
rm -rf "$lockdir" && mkdir -p "$lockdir"   # fresh state: only this run's artifacts remain
bbflock="$work/bin-bbflock"
mkdir -p "$bbflock"
printf '#!/usr/bin/env bash\n[ "$1" = "-n" ] && exit 0\nexit 127\n' >"$bbflock/flock"
chmod +x "$bbflock/flock"
expect "heavy.sh (busybox-shaped flock: no --version, working -n) takes the FLOCK path" "0" \
  "$(PATH="$bbflock:$PATH" bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1; echo $?)"
[ -f "$lockdir/slot1.lock" ] && pass "the flock path's slot1.lock artifact was created" ||
  fail "no slot1.lock artifact — a working flock was downgraded to the mkdir path"
[ ! -d "$lockdir/slot1.d" ] && pass "no slot1.d: the mkdir path was not taken" ||
  fail "slot1.d exists — a working flock was downgraded to the mkdir path"
# Dead pid that is provably dead: spawn a process and reap it.
sleep 0.1 &
_reaped_pid=$!
wait "$_reaped_pid" 2>/dev/null
# No-flock environment for the mkdir path: a dead stub that answers `command -v` but
# fails a REAL non-blocking acquisition — heavy.sh's branch point is behavioural
# (have_flock performs an fd-form `-n` lock on a scratch file), so the stub emulates a
# flock-less (macOS-shaped) system honestly.
stubbin="$work/bin-noflock"
mkdir -p "$stubbin"
printf '#!/usr/bin/env bash\nexit 127\n' >"$stubbin/flock"
chmod +x "$stubbin/flock"
# Invocation with an ALREADY-AGED dead-owner dir: the sweep respects one poll tick of
# grace (#67) — a brand-new dir may belong to a holder between its mkdir and its pid
# write — so the plant is backdated; the pin stays on the dead-owner fact itself.
mkdir -p "$lockdir/slot1.d"
echo "$_reaped_pid" >"$lockdir/slot1.d/pid"
touch -t 202001010000.00 "$lockdir/slot1.d"
expect "heavy.sh (mkdir path) takes a slot whose owner pid is dead (swept at startup or acquisition)" "0" \
  "$(PATH="$stubbin:$PATH" bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1; echo $?)"
[ ! -d "$lockdir/slot1.d" ] && pass "the dead holder's slot dir is swept (startup or acquisition)" ||
  fail "dead holder's slot dir left in place: $lockdir/slot1.d"
# No pid file at all: a lock with no owner record must read as FREE, not alive.
# (The pre-fix fallback `kill -0 0` targets the CALLER'S own process group — it always
# answered "alive", so an ownerless dir was a permanent ghost.)
mkdir -p "$lockdir/slot1.d"
touch -t 202001010000.00 "$lockdir/slot1.d"
expect "heavy.sh (mkdir path) takes a slot whose holder left NO pid file (swept at startup or acquisition)" "0" \
  "$(PATH="$stubbin:$PATH" bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1; echo $?)"
[ ! -d "$lockdir/slot1.d" ] && pass "the ownerless slot dir is swept (startup or acquisition)" ||
  fail "ownerless slot dir left in place: $lockdir/slot1.d"
# A pid file containing 0: the old `^[0-9]+$` check admitted it, and `kill -0 0` answers
# for the CALLER'S own process group (always "alive") — exactly the fallback the function
# header forbids; the waiter spun on a ghost. Bounded: a regression must fail this pin
# fast, not hang the whole smoke on the spin.
mkdir -p "$lockdir/slot1.d"
echo 0 >"$lockdir/slot1.d/pid"
touch -t 202001010000.00 "$lockdir/slot1.d"   # backdated: the sweep grace tick (#67) must not slow the pin
# SLOTS=1: the ghosted slot is the ONLY slot, so acquisition (not a sibling slot) is what
# proves the pid-0 lock reads as FREE.
expect "heavy.sh (mkdir path) takes a slot whose pid file says 0" "0" \
  "$(MULTIPI_HEAVY_SLOTS=1 PATH="$stubbin:$PATH" timeout 30 bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1; echo $?)"
[ ! -d "$lockdir/slot1.d" ] && pass "the pid-0 slot dir is swept at acquisition" ||
  fail "pid-0 slot dir left in place: $lockdir/slot1.d"
# #67 (review of #68 r3): the ownerless=DEAD flip opened a sub-ms window — between a
# holder's mkdir and its pid write, a waiter's sweep saw the FRESH dir ownerless and
# could rm -rf it (two jobs, one slot). The sweep now respects ONE POLL TICK of grace:
# a fresh ownerless dir must SURVIVE the first tick and be swept once it has aged.
mkdir -p "$lockdir/slot1.d"
# BOUNDED (mirrors the pid-0 pin's rationale): an acquisition-regression spin would make the
# unbounded wait hang the whole smoke on the very class this pin exists to catch — 124 beats infinity.
MULTIPI_HEAVY_SLOTS=1 PATH="$stubbin:$PATH" timeout 30 bash "$plugin/scripts/heavy.sh" true >/dev/null 2>&1 &
_hgw=$!
# #84: the old fixed `sleep 0.3` + PRESENCE assert assumed the sweeper's first tick landed
# WITHIN the grace window — on a loaded box a slow spawn/first-tick delays that look past
# the 1 s grace and the pin flakes in both directions. Bounded-poll idiom (#82): poll for
# ABSENCE past the grace deadline instead (spawns + one busy tick + one aged sweep tick ≈ 3 s;
# 5 s mirrors the #82 bound). Load moves the arrival time, the poll absorbs it; a regression
# that stops the sweep exhausts the 5 s bound instead of hanging the suite.
# #86: the retired observation, named. The old presence assert directly observed the #67
# SURVIVAL property — a FRESH ownerless dir must ride out the first tick (sweeping it in the
# mkdir→pid-write window is the double-acquire the grace exists to prevent). The absence-poll
# below does NOT pin it: a deleted grace sweeps the fresh dir early, the job acquires early,
# rc 0, and all three asserts stay green — a grace regression would pass silently. The raced-
# window pin alternative is non-discriminating (the regressed window is sub-ms; DECISIONS
# 2026-11-18 #84, #86), so the one tick of coverage #84 surrendered is pinned directly
# below instead (ticket #88, the #86 review found NO test exercised the mtime grace at
# all): the fresh-dir not-sweepable pin drives slot_sweepable's extracted classifier —
# red against the pre-#67 classification (fresh ownerless read as dead → swept).
if wait_for 5000 [ ! -d "$lockdir/slot1.d" ]; then
  pass "the ownerless slot dir is swept once aged past its grace tick (sweep grace)"
else
  fail "the ownerless slot dir was neither swept nor freed within 5 s (stalled sweep or stalled tick loop?)"
fi
_hgw_rc=0; wait "$_hgw" || _hgw_rc=$?
expect "the aged ownerless dir is swept and the slot taken (grace, not a new ghost)" "0" "$_hgw_rc"
[ ! -d "$lockdir/slot1.d" ] && pass "the aged ownerless slot dir was swept" ||
  fail "the ownerless slot dir survived past its grace (a new permanent ghost?)"
# #88 (the #86 review tail): the FRESH direction, pinned directly. The pin above observes
# only the AGED direction (a deleted grace sweeps the fresh dir early, the job acquires
# early, rc 0 — still green: the note at the absence pin names this). Here the pin drives
# scripts/heavy.sh's ACTUAL classifier, extracted from the script rather than
# reimplemented (it must die if slot_sweepable's mtime contract changes): a FRESH
# (just-planted, mtime now) ownerless slotN.d is NOT sweepable at the fixture's 1 s poll,
# and its backdated twin is — the two edges of the one grace tick. Load-independent by
# construction: direct classification asserts, no tick to race, no fixed sleeps (#82).
_heavy_fns=$(sed -n -e '/^slot_holder_dead()/,/^}/p' -e '/^slot_sweepable()/,/^}/p' \
  "$plugin/scripts/heavy.sh")
_88_out=$(LOCKDIR="$lockdir" HEAVY_FNS="$_heavy_fns" bash -c '
  eval "$HEAVY_FNS"
  declare -F slot_holder_dead >/dev/null && declare -F slot_sweepable >/dev/null \
    || { echo fns-missing; exit 1; }   # an undefined function would return 127 and masquerade as not-sweepable
  echo declared
  poll_seconds=1                              # the fixture cadence (.devloop.json heavy.poll_seconds)
  # Phase-gate the planting (bounded spin, <= 0.6 s worst case): the classifier reads the
  # dir mtime truncated to WHOLE seconds, so a mkdir whose check crosses a second boundary
  # ages artificially and flips the classification (observed ~0.7% gate flake). Planting in
  # the early phase of the second keeps mkdir + check inside one second.
  while [ "$(date +%N)" -ge 400000000 ]; do :; done
  mkdir -p "$LOCKDIR/slot1.d"                 # fresh ownerless dir, mtime now
  slot_holder_dead "$LOCKDIR/slot1.d" \
    || { echo precond-not-dead; exit 1; }     # it is the MTIME gate that must keep it, not the pid logic
  slot_sweepable "$LOCKDIR/slot1.d" && echo FRESH-SWEEPABLE-BUG || echo fresh-not-sweepable
  touch -t 202001010000.00 "$LOCKDIR/slot1.d"  # the aged twin the aged-sweep pin plants
  slot_sweepable "$LOCKDIR/slot1.d" && echo aged-sweepable || echo AGED-NOT-SWEEPABLE-BUG
  rm -rf -- "$LOCKDIR/slot1.d"
')
echo "$_88_out" | grep -qx "fresh-not-sweepable" &&
  pass "a FRESH ownerless slot dir is NOT sweepable (the #67 survival direction, pinned directly)" ||
  fail "fresh ownerless slot dir classified sweepable (grace deleted?) or the #88 pin is broken: $_88_out"
echo "$_88_out" | grep -qx "aged-sweepable" &&
  pass "a backdated ownerless slot dir IS sweepable (the aged edge of the same grace tick)" ||
  fail "backdated ownerless slot dir not sweepable (the aged sweep would ghost?): $_88_out"
# WAITING instance: the only slot is held by a process that DIES while the waiter polls.
# Pre-fix the waiter's startup sweep already ran (holder was alive then) and it polled on
# the ghost forever; the fix sweeps the dead-owner dir at each acquisition attempt.
sleep 30 & _holder=$!
mkdir -p "$lockdir/slot1.d"
echo "$_holder" >"$lockdir/slot1.d/pid"
rm -f "$work/woke.flag"
MULTIPI_HEAVY_SLOTS=1 PATH="$stubbin:$PATH" bash "$plugin/scripts/heavy.sh" bash -c "sleep 2; echo woke >\"$work/woke.flag\"" &
_waiter=$!
sleep 1                          # the waiter is now polling on the (held) slot
kill -9 "$_holder" 2>/dev/null
wait "$_holder" 2>/dev/null      # reap: an unreaped zombie still answers kill -0 (looks alive)
deadline=$(( $(date +%s) + 15 ))
while [ ! -f "$work/woke.flag" ]; do
  [ "$(date +%s)" -ge "$deadline" ] && break
  sleep 0.5
done
[ -f "$work/woke.flag" ] && pass "a WAITING instance takes a slot whose holder dies mid-wait" || {
  fail "waiter never recovered from the dead holder (ghost slot)"
  kill "$_waiter" 2>/dev/null || true
}
wait "$_waiter" 2>/dev/null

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
[ -f "$work/home/project/logs/train-unit.log" ] && pass "red train kept the check log" ||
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
# stopping the others. tstamp.sh stamps begin/end epoch millis around a sleep; it rides
# the fixture branch, so the stacked train top carries it.
git checkout -q -B feat/288-parallel origin/main
echo parallel-fixture >>src.txt && git commit -q -am "feat: parallel-gate fixture (Refs #288)"
cat >tstamp.sh <<'EOF'
#!/usr/bin/env bash
# tstamp.sh LABEL SECONDS — begin/end epoch millis around a sleep (the overlap proof).
echo "begin $1 $(date +%s%3N)"
sleep "$2"
echo "end $1 $(date +%s%3N)"
EOF
# The stall victim's sleeper: a UNIQUE script name, so the orphan check below can
# match the fixture's own processes and never a foreign sleep on a shared box.
cat >p288-stallsleep.sh <<'EOF'
#!/usr/bin/env bash
sleep "$1"
EOF
chmod +x tstamp.sh p288-stallsleep.sh
logs288="$work/home/project/logs"
ts_begin() { awk -v k="$2" '$1 == "begin" && $2 == k { print $3; exit }' "$1"; }
ts_end() { awk -v k="$2" '$1 == "end" && $2 == k { print $3; exit }' "$1"; }
ts_all_numeric() { # every arg a non-empty decimal
  local v
  for v in "$@"; do [[ "$v" =~ ^[0-9]+$ ]] || return 1; done
  return 0
}
iv_overlaps() { # [a,b] vs [c,d] overlap: a<d && c<b
  [ "$1" -lt "$4" ] && [ "$3" -lt "$2" ]
}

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
rm -f "$logs288/train-ov-a.log" "$logs288/train-ov-b.log"
out=$(bash "$plugin/scripts/gate-train.sh" feat/288-parallel 2>&1)
rc=$?
expect "parallel gate: two light checks gate the train green" "0" "$rc"
ob=$(ts_begin "$logs288/train-ov-a.log" a); oe=$(ts_end "$logs288/train-ov-a.log" a)
bb=$(ts_begin "$logs288/train-ov-b.log" b); be=$(ts_end "$logs288/train-ov-b.log" b)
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
rm -f "$logs288/train-rb-slow-red.log" "$logs288/train-gb-mid.log" "$logs288/train-rb-fast-red.log"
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
grep -q "^end r1" "$logs288/train-rb-slow-red.log" &&
  pass "the slow red check ran to its end" ||
  fail "the slow red check was cut short"
grep -q "^end g1" "$logs288/train-gb-mid.log" &&
  pass "a green check finished while the train went red" ||
  fail "the green check did not finish beside the red one"

# (c) SERIAL ALONE — serial checks never share the machine with any other check.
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
rm -f "$logs288/train-sp-par.log" "$logs288/train-sp-ser1.log" "$logs288/train-sp-ser2.log"
out=$(bash "$plugin/scripts/gate-train.sh" feat/288-parallel 2>&1)
rc=$?
expect "the serial fixture gates green" "0" "$rc"
pb=$(ts_begin "$logs288/train-sp-par.log" p1); pe=$(ts_end "$logs288/train-sp-par.log" p1)
s1b=$(ts_begin "$logs288/train-sp-ser1.log" s1); s1e=$(ts_end "$logs288/train-sp-ser1.log" s1)
s2b=$(ts_begin "$logs288/train-sp-ser2.log" s2); s2e=$(ts_end "$logs288/train-sp-ser2.log" s2)
if ts_all_numeric "$pb" "$pe" "$s1b" "$s1e" "$s2b" "$s2e" \
  && ! iv_overlaps "$pb" "$pe" "$s1b" "$s1e" \
  && ! iv_overlaps "$pb" "$pe" "$s2b" "$s2e" \
  && ! iv_overlaps "$s1b" "$s1e" "$s2b" "$s2e"; then
  pass "a serial check runs alone: no other check overlaps its timestamps"
else
  fail "a serial check shared the machine: par=[$pb,$pe] ser1=[$s1b,$s1e] ser2=[$s2b,$s2e]"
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
rm -f "$logs288/train-st-victim.log" "$logs288/train-st-witness.log"
start288=$(date +%s)
out=$(bash "$plugin/scripts/gate-train.sh" feat/288-parallel 2>&1)
rc=$?
dur288=$(( $(date +%s) - start288 ))
expect "the stalled check reddens the train" "1" "$rc"
grep -q "^begin-quiet" "$logs288/train-st-victim.log" &&
  pass "the stalled check ran until the stall guard fired" ||
  fail "the stalled check never started"
grep -qi "stalled" "$logs288/train-st-victim.log" &&
  pass "the stall is recorded in the check's log" ||
  fail "the stall left no trace in the log"
grep -q "^end w1" "$logs288/train-st-witness.log" &&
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
# second cannot begin before the first ends (the lock, not luck, orders them).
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
rm -f "$logs288/train-hv-a.log" "$logs288/train-hv-b.log"
out=$(MULTIPI_HEAVY_SLOTS=1 bash "$plugin/scripts/gate-train.sh" feat/288-parallel 2>&1)
rc=$?
expect "the heavy fixture gates green on one slot" "0" "$rc"
h1b=$(ts_begin "$logs288/train-hv-a.log" h1); h1e=$(ts_end "$logs288/train-hv-a.log" h1)
h2b=$(ts_begin "$logs288/train-hv-b.log" h2); h2e=$(ts_end "$logs288/train-hv-b.log" h2)
if ts_all_numeric "$h1b" "$h1e" "$h2b" "$h2e" && [ "$h2b" -ge "$h1e" ]; then
  pass "heavy checks serialize through the slot (one slot: the second starts after the first ends)"
else
  fail "heavy checks did not serialize: a=[$h1b,$h1e] b=[$h2b,$h2e]"
fi
grep -qF "slot 1/1 acquired" "$logs288/train-hv-a.log" &&
  pass "the first heavy check took its slot through heavy.sh" ||
  fail "no slot line in the first heavy log"
grep -qF "slot 1/1 acquired" "$logs288/train-hv-b.log" &&
  pass "the second heavy check took its slot through heavy.sh" ||
  fail "no slot line in the second heavy log"

# Return to a clean main for the next section. A local change to .devloop.json blocks
# a checkout. The suite would stay on the fixture branch, and the next section's
# commit-to-main would land on the wrong branch. Discard any local config change, then
# switch — each leg's config is committed on the fixture branch, and main's committed
# config arrives with the checkout.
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
cp "$work/.smoke-devloop-backup" .devloop.json
git checkout -q main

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
for f in vars-cli.ts prose-gate.ts config.ts vars.ts prose.ts stages.ts state.ts sessionpaths.ts liveness.ts; do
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
# The gate runs `prose` as a BUILT-IN check whenever the config's `prose` block is not
# false (plain-language spec §4.2): `scripts/prose-lint.sh --diff <base>` on the
# prose.paths files the train changes — one finding line per output in
# $logs/train-prose.log, `prose` joining the failing list exactly like a configured
# check, run DIRECTLY (never through heavy.sh). `prose: false` is the only off-switch
# and it removes the check ENTIRELY: no line, no log file. Six legs on a fake train:
# red on a banned word added to a tracked markdown file, green on a clean change
# outside prose.paths, absent when the config sets `prose: false`, a crashing
# selector that still reddens fail-closed while naming its captured stderr, and the
# two ticket #213 legs pinning the docs/archive/ skip: green on a train whose only
# prose.paths file is the compaction archive, red on the SAME text at a non-archive
# docs/ path, and the skip under an UNDETERMINABLE journal path (#294); plus the
# doubly-broken-config leg naming the resolver cause, never the fallback warning
# (review-292 folded into #294). The first two
# legs run on the DEFAULT config (no `prose` key — spec §2's default is ON), the state the
# gate finds in the wild; the off leg commits its own config on its branch (the fixture
# checks the gated branch out in the main worktree — the config readers resolve the
# main-root working tree, the scenario section's rule).
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP the built-in prose check section (node not found; the engine cannot run)"
else
  # The tracked markdown file the legs lint. Its base text holds ONE STALE bad sentence
  # (over the word limit, a banned term inside) that NO branch below touches: against
  # the base it is untouched text, so the gate must stay silent about it even though a
  # branch edits the same file — the --diff new-text-only contract at the gate level.
  cat >docs/GUIDE.md <<'EOF'
# Guide

The guide is clean. Old bad sentence with actually a banned term inside and enough filler words to push the count well past twenty five total words yes ok indeed.
EOF
  git add docs/GUIDE.md && git commit -q -m "docs: the prose gate fixture (Refs #206)" && git push -q origin main

  # Leg 1 — RED: a banned word added to a tracked markdown file inside prose.paths.
  git checkout -q -B feat/206-banned origin/main
  printf 'The new train must utilize a banned term in its own prose.\n' >>docs/GUIDE.md
  git commit -q -am "docs: a banned word rides in (Refs #206)" && git push -q -u origin feat/206-banned
  out=$(bash "$plugin/scripts/gate-train.sh" feat/206-banned 2>&1)
  rc=$?
  echo "$out"
  expect "the prose check reddens a train that adds a banned word" "1" "$rc"
  echo "$out" | grep -q "TRAIN RED" && pass "red train announced (prose finding)" || fail "no TRAIN RED line"
  echo "$out" | grep -q "prose rc=1" && pass "the prose check reports its rc like a configured check" ||
    fail "no prose rc line on the gate output: $out"
  prose_log="$work/home/project/logs/train-prose.log"
  [ -f "$prose_log" ] && pass "the prose check has its own log file" ||
    fail "no train-prose.log (the check log is missing)"
  # Exactly ONE finding line: the appended sentence. The stale bad sentence in the base
  # text is untouched against the base and stays silent (--diff, the #204 contract).
  expect "the check log carries exactly one finding (the stale base sentence stays silent)" "1" \
    "$(grep -c ': banned-word: ' "$prose_log" 2>/dev/null)"
  grep -qE '^docs/GUIDE.md:[0-9]+: banned-word: ' "$prose_log" &&
    pass "the finding line names file, line and rule" ||
    fail "no <file>:<line>: banned-word: finding in the log: $(cat "$prose_log" 2>/dev/null)"
  echo "$out" | grep -qE '^docs/GUIDE.md:[0-9]+: banned-word: ' &&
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
  # carries banned words and over-limit sentences — the prose check skips every file
  # under docs/archive/, so a train whose only prose.paths file IS the archive stays
  # green. Leg 6 pins the skip to docs/archive/ specifically: the same text anywhere
  # else is linted prose.
  git checkout -q -B feat/213-archive-skip origin/main
  mkdir -p docs/archive
  cat >docs/archive/DECISIONS-2020-01-01--2020-06-30.md <<'EOF'
# Archived decisions (verbatim old text)

- 2020-01-01 — An archived entry that utilizes the robust banned vocabulary of its era, and it runs on and on past the twenty-five word ceiling because nobody enforced the limit back then.
- 2020-06-30 — Another verbatim entry from the archive era, which leverages comprehensive banned wording across its long unbroken sentence that refuses to stop before the ceiling forces a split.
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

- 2020-01-01 — An archived entry that utilizes the robust banned vocabulary of its era, and it runs on and on past the twenty-five word ceiling because nobody enforced the limit back then.
- 2020-06-30 — Another verbatim entry from the archive era, which leverages comprehensive banned wording across its long unbroken sentence that refuses to stop before the ceiling forces a split.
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
  grep -qE '^docs/OLD-DECISIONS-TEXT.md:[0-9]+: banned-word: ' "$prose_log" &&
    pass "the finding names the non-archive file" ||
    fail "no banned-word finding for the non-archive path: $(cat "$prose_log" 2>/dev/null)"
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
- 2021-01-01 — An archived entry that utilizes the robust banned vocabulary of its era, and it runs on and on past the twenty-five word ceiling because nobody enforced the limit back then.
- 2021-06-30 — Another verbatim entry from the archive era, which leverages comprehensive banned wording across its long unbroken sentence that refuses to stop before the ceiling forces a split.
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
  "docs": {"decisions": "models/{{sandbox}}/docs/DECISIONS.md"}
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
  "prose": {"decision_entries": 1}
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
# 2 usage-config / 3 verification-failed. The budget rides the documented MULTIPI_CONFIG
# seam (prose.decision_entries = 3; the fixture config carries no prose block). The
# fixture journal: a 4-line preamble + 8 one-line entries (2026-01-01..08), so a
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
  node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.prose={decision_entries:3};fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/dec212-small-cfg.json"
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
  # stops the move. Entries sit before AND after the section; the budget (3) forces a
  # 5-entry span that crosses the heading. The clamp moves only the pre-section
  # entries: the section stays home verbatim, the archive holds only entries 01-02,
  # and the journal stays over budget. A future off-by-one here would archive the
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
  echo "$out" | grep -qF "stays over 3" && pass "the clamp warns the journal stays over budget" ||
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
expect "origin main has both squash commits, in order" "feat: other file (#2)|feat: second line (#1)" \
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
expect "the first branch really reached origin/main" "feat: a10.txt (#10)" \
  "$(git log --format=%s -1 origin/main)"

# Resume WITHOUT re-gating: only the pending branch, same order.
rm -f "$FAKE_GH_DIR/feat_10-b.merge-hold"
out=$(bash "$plugin/scripts/merge-train.sh" feat/10-b 2>&1)
rc=$?
echo "$out"
expect "an interrupted train resumes without re-gating" "0" "$rc"
expect "origin main carries both squashes, in gate order" "feat: b10.txt (#10)|feat: a10.txt (#10)" \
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
echo "$out" | grep -qF "info decisions: compact — 2 entries over the prose.decision_entries budget (1)" &&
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
# NaN or Infinity; the open-ticket count lints each open body with all three rule ids
# (fake-gh offline); gh unusable degrades that part to an explicit unavailable note
# while the file shares still print; `prose: false` prints no line at all. Fixtures:
# prose-doctor/mixed.md = 3 sentences, 1 over the limit; prose-doctor/empty.md =
# heading + fence + separator structure ONLY (zero sentences). The two pinned issues
# ride the shared fake tracker and are dropped again below (the lc-section discipline).
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP doctor prose-trend section (node not found; the engine cannot run)"
else
  mkdir -p prose-doctor
  printf 'Short one here. Another short one here.\n\nOld bad sentence with actually a banned term inside and enough filler words to push the count well past twenty five total words yes ok indeed.\n' >prose-doctor/mixed.md
  printf '# Only structure here\n\n```\ncode words are not prose.\n```\n\n| --- | --- |\n' >prose-doctor/empty.md
  node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.prose={paths:["prose-doctor/*.md"]};fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/prose-cfg.json"
  node -e 'const fs=require("fs");const c=JSON.parse(fs.readFileSync(".devloop.json","utf8"));c.prose=false;fs.writeFileSync(process.argv[1],JSON.stringify(c))' "$work/prose-off-cfg.json"
  pd_pin=$(gh issue create --title "Prose doctor pin" --body "$(printf 'First line actually carries a banned term here.\nSecond line stays clean indeed.')" | sed 's|.*/issues/||')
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
  # The off-switch: `prose: false` prints no line at all.
  out=$(MULTIPI_CONFIG="$work/prose-off-cfg.json" bash "$plugin/scripts/doctor.sh" 2>&1); rc=$?
  expect "prose false keeps the doctor ready" "0" "$rc"
  echo "$out" | grep -q "info prose:" &&
    fail "prose false printed an info prose line" || pass "prose false prints no info prose line"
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
mkcfg() { # mkcfg [EXTRA-JSON]  — base fixture config plus EXTRA before the closing brace
  # The no-extra form must be byte-identical to the committed fixture config (a stray blank
  # line would leave `M .devloop.json` behind after every restore — tracked dirt).
  if [ -n "$1" ]; then
    cat >.devloop.json <<EOF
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
$1
}
EOF
  else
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
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1}
}
EOF
  fi
}
doct() { bash "$plugin/scripts/doctor.sh" 2>&1; }
store_dir="$work/home/project/scenarios"
write_scen() { # write_scen FILE ID TITLE REQUIRED
  printf -- '---\nid: %s\ntitle: %s\nrequired: %s\n---\n## User and goal\ndo it\n' "$2" "$3" "$4" >"$store_dir/$1"
}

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

# --- install.sh: the extension package.json is installer-owned (#37) --------
# A stale npm-init'd type:commonjs manifest in the target's extension dir used
# to SURVIVE the sync (the best-effort copy pointed at a source file that does
# not exist), forcing CJS parsing of the ESM .ts sources and silently disabling
# the factory report. The installer now OWNS the manifest: it rewrites it on
# every sync, fresh install and upgrade alike.
INSTALL_PROJ="$work/installproj"
git init -q "$INSTALL_PROJ"
mkdir -p "$INSTALL_PROJ/.pi/extensions/multipi-devloop"
printf '{\n  "name": "multipi-devloop",\n  "version": "0.0.1",\n  "type": "commonjs"\n}\n' \
  >"$INSTALL_PROJ/.pi/extensions/multipi-devloop/package.json"
bash "$plugin/scripts/install.sh" "$INSTALL_PROJ" >/dev/null 2>&1 &&
  pass "install runs over a target with a pre-existing extension dir" ||
  fail "install failed over a pre-existing extension dir"
MANIFEST="$INSTALL_PROJ/.pi/extensions/multipi-devloop/package.json"
grep -q '"type": "module"' "$MANIFEST" &&
  pass "a stale type:commonjs manifest is rewritten to type:module" ||
  fail "the stale type:commonjs manifest survived the install"
grep -q '"type": "commonjs"' "$MANIFEST" &&
  fail "a commonjs declaration survived the install" || pass "no commonjs declaration remains"
grep -q 'typebox' "$MANIFEST" && grep -q '@earendil-works/pi-coding-agent' "$MANIFEST" &&
  pass "the owned manifest carries the two extension deps" ||
  fail "the owned manifest is missing an extension dep"
# Fresh install (no pre-existing manifest) writes the same owned ESM bytes.
rm -rf "$INSTALL_PROJ"
git init -q "$INSTALL_PROJ"
bash "$plugin/scripts/install.sh" "$INSTALL_PROJ" >/dev/null 2>&1
grep -q '"type": "module"' "$MANIFEST" &&
  pass "a fresh install writes the ESM manifest" ||
  fail "a fresh install wrote no ESM manifest"
# doctor IN THE INSTALLED TARGET computes the factory report from the installed
# copy (candidate 1), so the owned manifest is what keeps the factory line alive.
cat >"$INSTALL_PROJ/.devloop.json" <<'EOF'
{
  "base_branch": "main",
  "checks": [{"name": "unit", "command": "true"}]
}
EOF
git -C "$INSTALL_PROJ" remote add origin "$work/origin.git"
# A git WORKTREE (a .git file, not a directory) is a valid target: the dogfood
# checkouts themselves are worktrees, and an installer that refuses them cannot
# upgrade its own instance.
( cd "$INSTALL_PROJ" && git add -A >/dev/null && git commit -qm "chore: installed" )
git -C "$INSTALL_PROJ" worktree add -q "$work/installwt"
bash "$plugin/scripts/install.sh" "$work/installwt" >/dev/null 2>&1 &&
  pass "install runs over a worktree target (.git file)" ||
  fail "install refused a worktree target"
grep -q '"type": "module"' "$work/installwt/.pi/extensions/multipi-devloop/package.json" &&
  pass "the worktree target receives the owned ESM manifest" ||
  fail "no owned ESM manifest in the worktree target"
git -C "$INSTALL_PROJ" worktree remove --force "$work/installwt"
out=$(cd "$INSTALL_PROJ" && bash "$plugin/scripts/doctor.sh" 2>&1)
echo "$out" | grep -qF "factory collaborative, scenarios off (default)" &&
  pass "doctor prints the factory line in the installed target" ||
  fail "no factory line in the installed target (got: $(echo "$out" | grep -F 'factory' || echo '<no factory line at all>'))"
rm -rf "$INSTALL_PROJ"

# --- doctor.sh: extension runtime -------------------------------------------
# Stub the installed extension and a stub node_modules (offline stand-ins for the
# real packages; doctor must only see that they resolve).
EXT=.pi/extensions/multipi-devloop
mkdir -p "$EXT" node_modules
echo 'export default function () {}; ' >"$EXT/index.ts"
stub_pkg() { # stub_pkg DIR: a minimal importable package
  local dir="node_modules$1"
  mkdir -p "$dir"
  printf '{"name":"%s","version":"0.0.0","main":"index.js"}' "$1" >"$dir/package.json"
  echo 'module.exports = {}; ' >"$dir/index.js"
}

# All present: one ok line (with the node version) and the run stays healthy.
stub_pkg /typebox
stub_pkg /@earendil-works/pi-coding-agent
out=$(bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
expect "doctor stays ready when the extension runtime is complete" "0" "$rc"
echo "$out" | grep -q "doctor: ready" && pass "extension runtime adds no problems" ||
  fail "doctor not ready with the extension runtime complete"
echo "$out" | grep -Eq "ok      extension runtime \(node v[^,]+, typebox, pi-coding-agent\)" &&
  pass "doctor prints the extension runtime ok line" ||
  fail "no extension runtime ok line (want: ok  extension runtime (node v..., typebox, pi-coding-agent))"

# One package missing: exactly that one is named, with the npm remedy, exit non-zero.
rm -rf node_modules/@earendil-works
out=$(bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
[ "$rc" -ne 0 ] && pass "doctor fails with one extension package missing" ||
  fail "doctor passed with one extension package missing"
[ "$(echo "$out" | grep -c '^MISSING')" = 1 ] && pass "only the missing package is flagged" ||
  fail "expected exactly one MISSING line"
echo "$out" | grep -q "^MISSING @earendil-works/pi-coding-agent" &&
  pass "doctor names the one missing package" || fail "the missing package was not named"
echo "$out" | grep -q "cannot be loaded from .pi/extensions/multipi-devloop" &&
  pass "missing package line carries the load wording" ||
  fail "missing package line lacks the load wording (want: 'cannot be loaded')"
echo "$out" | grep -q "cannot be resolved" &&
  fail "stale resolution wording in the missing package line" ||
  pass "no stale resolution wording in the missing package line"
echo "$out" | grep -q "npm i -D typebox @earendil-works/pi-coding-agent" &&
  pass "doctor offers the npm remedy" || fail "no npm remedy"

# Both packages missing: each gets its own MISSING line.
rm -rf node_modules
out=$(bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
[ "$rc" -ne 0 ] && pass "doctor fails when both extension packages are missing" ||
  fail "doctor passed with both extension packages missing"
[ "$(echo "$out" | grep -c '^MISSING')" = 2 ] && pass "each missing package gets its own MISSING line" ||
  fail "expected two MISSING lines"
echo "$out" | grep -q "^MISSING typebox" && pass "doctor names typebox (both missing)" ||
  fail "typebox not named (both missing)"
echo "$out" | grep -q "^MISSING @earendil-works/pi-coding-agent" &&
  pass "doctor names pi-coding-agent (both missing)" ||
  fail "pi-coding-agent not named (both missing)"
echo "$out" | grep -q "doctor: 2 problem(s)" && pass "problem tally counts the missing packages" ||
  fail "problem tally does not count the missing packages"

# A dependency that crashes the probe must not yield a false ok line: nothing was verified.
mkdir -p node_modules/typebox
printf '{"name":"typebox","version":"0.0.0","main":"index.js"}' >node_modules/typebox/package.json
echo 'process.exit(1); ' >node_modules/typebox/index.js
out=$(bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
[ "$rc" -ne 0 ] && pass "doctor fails when a dependency crashes the runtime probe" ||
  fail "doctor passed although a dependency crashed the probe"
echo "$out" | grep -q '^ok      extension runtime' &&
  fail "false ok line from a crashed probe" ||
  pass "no false ok line when the probe crashes"
echo "$out" | grep -q '^MISSING extension runtime' &&
  pass "crashed probe is reported as a MISSING line" ||
  fail "crashed probe was not reported as MISSING"

# A package that RESOLVES but throws at evaluation: the probe's import rejects,
# so the package is named — with the LOAD wording (resolution was not what failed).
mkdir -p node_modules/typebox
printf '{"name":"typebox","version":"0.0.0","main":"index.js"}' >node_modules/typebox/package.json
echo 'throw new Error("evaluation failed"); ' >node_modules/typebox/index.js
stub_pkg /@earendil-works/pi-coding-agent
out=$(bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
[ "$rc" -ne 0 ] && pass "doctor fails when a package throws at evaluation" ||
  fail "doctor passed although a package threw at evaluation"
[ "$(echo "$out" | grep -c '^MISSING')" = 1 ] &&
  pass "eval-time throw flags exactly one problem" ||
  fail "expected exactly one MISSING line for the eval-time throw"
echo "$out" | grep -q "^MISSING typebox" &&
  pass "eval-time throw names the throwing package" ||
  fail "eval-time throw did not name the package"
echo "$out" | grep -q "cannot be loaded from .pi/extensions/multipi-devloop" &&
  pass "eval-time failure carries the load wording" ||
  fail "eval-time failure missing the load wording (want: 'cannot be loaded')"
echo "$out" | grep -q "cannot be resolved" &&
  fail "stale resolution wording remains beside the eval-time throw" ||
  pass "no stale resolution wording beside the eval-time throw"
echo "$out" | grep -q '^ok      extension runtime' &&
  fail "false ok line when a package throws at evaluation" ||
  pass "no false ok line for the eval-time throw"

# A dependency that prints noise but resolves must stay healthy: doctor reads only its own
# verdict lines, not the imported package's side effects.
mkdir -p node_modules/typebox
printf '{"name":"typebox","version":"0.0.0","main":"index.js"}' >node_modules/typebox/package.json
echo 'console.log("hello"); module.exports = {}; ' >node_modules/typebox/index.js
stub_pkg /@earendil-works/pi-coding-agent
out=$(bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
expect "doctor stays ready when a dependency prints during import" "0" "$rc"
echo "$out" | grep -q "doctor: ready" && pass "noisy-but-resolving import adds no problems" ||
  fail "noisy-but-resolving import broke the run"
echo "$out" | grep -Eq "ok      extension runtime \(node v[^,]+, typebox, pi-coding-agent\)" &&
  pass "noisy-but-resolving import still yields the ok line" ||
  fail "no ok line although the import succeeded"
echo "$out" | grep -q '^MISSING' &&
  fail "noise from a successful import was flagged as MISSING" ||
  pass "no MISSING line from a noisy import"
echo "$out" | grep -q 'hello' &&
  fail "dependency noise leaked into doctor output" ||
  pass "dependency noise does not leak into doctor output"

# A dependency that prints then hard-crashes (unreachable even by try/catch) plus a genuinely
# missing package: doctor must name the real miss AND flag the probe, and must not mistake
# the crashed dependency's output for a missing package name.
rm -rf node_modules
mkdir -p node_modules/@earendil-works/pi-coding-agent
printf '{"name":"@earendil-works/pi-coding-agent","version":"0.0.0","main":"index.js"}' \
  >node_modules/@earendil-works/pi-coding-agent/package.json
echo 'console.log("boom"); process.exit(1); ' >node_modules/@earendil-works/pi-coding-agent/index.js
out=$(bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
[ "$rc" -ne 0 ] && pass "doctor fails when a dependency prints then hard-crashes" ||
  fail "doctor passed although a dependency crashed the probe mid-run"
echo "$out" | grep -q '^MISSING typebox' &&
  pass "genuinely missing package is still named beside the crashed probe" ||
  fail "genuinely missing package was lost when the probe crashed"
echo "$out" | grep -q '^MISSING extension runtime' &&
  pass "mid-run crash is reported as a probe MISSING line" ||
  fail "mid-run crash was not reported as a probe MISSING line"
echo "$out" | grep -q '^MISSING boom' &&
  fail "dependency output was mistaken for a missing package" ||
  pass "dependency output is not mistaken for a missing package"
echo "$out" | grep -q '^ok      extension runtime' &&
  fail "false ok line from a mid-run crashed probe" ||
  pass "no false ok line when the probe crashes mid-run"
[ "$(echo "$out" | grep -c '^MISSING')" = 2 ] &&
  pass "exactly two problems: the real miss and the probe" ||
  fail "expected exactly two MISSING lines (package + probe)"

# node not on PATH: named, and the run fails even with the packages present.
stub_pkg /typebox
stub_pkg /@earendil-works/pi-coding-agent
# Split PATH into dirs (quoted); collect the ones that put node on PATH.
IFS=: read -ra path_dirs <<<"$PATH"
node_dirs=()
for d in "${path_dirs[@]}"; do [ -x "$d/node" ] && node_dirs+=("$d"); done
[ "${#node_dirs[@]}" -gt 0 ] || { echo "smoke: no node on PATH; cannot test the node-missing case"; exit 1; }
# path_nonode: the same dirs minus the node-bearing ones.
path_nonode=""
for d in "${path_dirs[@]}"; do
  skip=0
  for nd in "${node_dirs[@]}"; do [ "$d" = "$nd" ] && skip=1; done
  [ "$skip" -ne 1 ] && path_nonode+="${path_nonode:+:}$d"
done
mkdir -p "$work/bin-nonode"
# Re-provide what doctor.sh, common.sh and fake-gh need under the filtered PATH, deriving
# each location from `command -v` (no hardcoded bin dirs); node itself is left out.
# #68: git comes from the shared resolution, NOT `command -v` — under a dogfood-armed PATH
# the latter is the shim itself, and the symlanted shim loses its lib (broken install).
for tool in env bash sh jq python3 cut dirname basename realpath mkdir; do
  d=$(command -v "$tool" 2>/dev/null) || continue
  ln -sf "$d" "$work/bin-nonode/$tool"
done
ln -sf "$smoke_real_git" "$work/bin-nonode/git"
ln -sf "$work/bin/gh" "$work/bin-nonode/gh"
out=$(PATH="$work/bin-nonode:$path_nonode" bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
[ "$rc" -ne 0 ] && pass "doctor fails when node is not on PATH" ||
  fail "doctor passed without node on PATH"
echo "$out" | grep -q "^MISSING node" && pass "doctor names the missing node" ||
  fail "node not named"
echo "$out" | grep -q "extension runtime" &&
  fail "doctor printed the runtime ok line without node" ||
  pass "no false ok line without node"

# A node on PATH that is itself broken (#!/bin/sh, exit 1): the probe cannot run,
# so no ok line, the probe problem line is present (reporting the node exit),
# and the run fails.
mkdir -p "$work/bin-badnode"
printf '#!/bin/sh\nexit 1\n' >"$work/bin-badnode/node"
chmod +x "$work/bin-badnode/node"
out=$(PATH="$work/bin-badnode:$PATH" bash "$plugin/scripts/doctor.sh" 2>&1)
rc=$?
echo "$out"
[ "$rc" -ne 0 ] && pass "doctor fails when node on PATH is broken" ||
  fail "doctor passed with a broken node on PATH"
echo "$out" | grep -q '^ok      extension runtime' &&
  fail "false ok line from a broken node" ||
  pass "no false ok line when node on PATH is broken"
echo "$out" | grep -q '^MISSING extension runtime probe (import check did not run cleanly; node exit 1)' &&
  pass "broken node yields the probe problem line" ||
  fail "broken node missing the probe problem line (want: MISSING extension runtime probe ... node exit 1)"

rm -rf "$EXT" node_modules "$work/bin-nonode" "$work/bin-badnode"

# --- scenario-stage.sh (dark-factory spec §5) ------------------------------------
# The stage is a script that decides green/red itself: run the system in its own process
# group (first line = target), judge every scenario with a CANNED bash judge (deterministic,
# no network), rejudge once (better run counts), seal, score. The leak sentinels in the
# scenario bodies and judge evidence must never reach the stage's stdout.
store_dir="$work/home/project/scenarios"
rm -rf "$store_dir" && mkdir -p "$store_dir" "$work/judge-rules"
ss_logs="$work/home/project/logs"

# write_ss FILE ID TITLE REQUIRED: a scenario file whose body carries the leak sentinel.
write_ss() {
  printf -- '---\nid: %s\ntitle: %s\nrequired: %s\n---\n## Steps\ndo the SENTINEL-SCENE-13 thing\n' "$2" "$3" "$4" >"$store_dir/$1"
}

# ss_cfg RUNCMD [JUDGECMD [JUDGE_SECS [RUN_SECS [SEALED]]]]: a project config whose scenarios
# block drives the stage. An empty JUDGECMD omits the judge key (default pi judge).
ss_cfg() {
  local js=${3:-5} rs=${4:-5} seal=${5:-0} judge_entry=""
  [ -n "${2:-}" ] && judge_entry=", \"judge\": \"$2\""
  cat >.devloop.json <<EOF
{
  "base_branch": "main",
  "fast_check": "test ! -e fast-fail",
  "checks": [{"name": "unit", "command": "./check.sh", "summary": "passed|failed"}],
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1},
  "scenarios": {"run_seconds": $rs, "judge_seconds": $js, "pass": 0.8, "min_satisfaction": 0.9, "sealed": $seal, "run": "$1"$judge_entry}
}
EOF
}

# Canned judge: deterministic verdicts keyed by $work/judge-rules/<id>; counts its own
# invocations per id; records the env seams it received. Evidence carries the leak sentinel.
cat >"$work/judge.sh" <<EOF
#!/bin/sh
WORK=$work
id="\$MULTIPI_SCENARIO_ID"
cnt="\$WORK/judge-count-\$id"; n=\$(cat "\$cnt" 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n >"\$cnt"
echo "\$id|\$MULTIPI_SCENARIO_TARGET|\$MULTIPI_SCENARIO_FILE" >"\$WORK/judge-seams-\$id"
rule=\$(cat "\$WORK/judge-rules/\$id" 2>/dev/null || echo pass)
case "\$rule" in
  rerun)   if [ "\$n" -ge 2 ]; then
             printf '{"id":"%s","satisfied":1.0,"required":true,"evidence":"second run ok SENTINEL-EVID-13","missing":""}\n' "\$id"
           else
             printf '{"id":"%s","satisfied":0.4,"required":true,"evidence":"SENTINEL-EVID-13","missing":"the alert stayed active"}\n' "\$id"
           fi ;;
  pass)    printf '{"id":"%s","satisfied":0.9,"required":true,"evidence":"SENTINEL-EVID-13 all fine","missing":""}\n' "\$id" ;;
  half)    printf '{"id":"%s","satisfied":0.8,"required":true,"evidence":"SENTINEL-EVID-13 marginal","missing":""}\n' "\$id" ;;
  full)    printf '{"id":"%s","satisfied":1.0,"required":true,"evidence":"SENTINEL-EVID-13 all fine","missing":""}\n' "\$id" ;;
  fail)    printf '{"id":"%s","satisfied":0.2,"required":true,"evidence":"SENTINEL-EVID-13","missing":"the alert stayed active"}\n' "\$id" ;;
  badjson) echo "the judge gave up, no verdict" ;;
  wrongid) printf '{"id":"some-other-scenario","satisfied":1.0,"required":true,"evidence":"e","missing":""}\n' ;;
  range)   printf '{"id":"%s","satisfied":1.5,"required":true,"evidence":"e","missing":""}\n' "\$id" ;;
  exit3)   echo "about to die" >&2; exit 3 ;;
esac
exit 0
EOF

# System-under-test stand-ins: cooperative and TERM-resistant sleepers, a silent and an
# immediate-exit run. The leader pid lands in a file so the "no sleeper survives" assertion
# can kill -0 the exact process.
cat >"$work/run-ok.sh" <<EOF
#!/bin/sh
echo "target-line-13"
echo \\$\$ >"$work/run-leader.pid"
exec sleep 30
EOF
cat >"$work/run-stubborn.sh" <<EOF
#!/bin/sh
echo "target-stubborn-13"
echo \\$\$ >"$work/run-leader.pid"
trap '' TERM
exec sleep 30
EOF
cat >"$work/run-silent.sh" <<EOF
#!/bin/sh
echo \\$\$ >"$work/run-leader.pid"
trap '' TERM
exec sleep 30
EOF
cat >"$work/run-exit.sh" <<EOF
#!/bin/sh
exit 9
EOF
# Contract-checking stand-in for the default judge's pi binary: verifies -p, the
# scenario-judge role flag and all three env seams, then emits one valid verdict.
cat >"$work/fakepi" <<'EOF'
#!/bin/sh
[ "$1" = "-p" ] || exit 7
prev=""; role=no
for a in "$@"; do
  [ "$prev" = "--append-system-prompt" ] && case "$a" in *scenario-judge.md) role=yes ;; esac
  prev="$a"
done
[ "$role" = "yes" ] || exit 8
[ -n "$MULTIPI_SCENARIO_ID" ] && [ -n "$MULTIPI_SCENARIO_FILE" ] && [ -n "$MULTIPI_SCENARIO_TARGET" ] || exit 9
printf '{"id":"%s","satisfied":0.95,"required":true,"evidence":"fake ok SENTINEL-EVID-13","missing":""}\n' "$MULTIPI_SCENARIO_ID"
exit 0
EOF
chmod +x "$work/fakepi" "$work/run-ok.sh" "$work/run-stubborn.sh" "$work/run-silent.sh" "$work/run-exit.sh"

stage() { bash "$plugin/scripts/scenario-stage.sh" 2>&1; }
reset_ss() { # fresh counters/seams/rules and store between cases
  rm -f "$work"/judge-count-* "$work"/judge-seams-* "$work"/judge-rules/* "$work/run-leader.pid" "$work/judge-cap.pid"
  rm -rf "$store_dir" && mkdir -p "$store_dir"
}

# Usage and config errors.
out=$(bash "$plugin/scripts/scenario-stage.sh" bogus 2>&1); rc=$?
expect "stage with an argument is a usage error" "2" "$rc"
echo "$out" | grep -q "usage: scenario-stage.sh" && pass "stage prints its usage" || fail "no stage usage message"
mv .devloop.json .devloop.json.ss-bak
out=$(stage); rc=$?
expect "stage without a config is a usage/config error" "2" "$rc"
mv .devloop.json.ss-bak .devloop.json

# Store off: skipped, exit 0, nothing started.
mkcfg ''
reset_ss
out=$(stage); rc=$?
expect "stage exits 0 when the store is off" "0" "$rc"
expect "store off prints the skipped line" "scenarios skipped" "$out"

# Store path exists as a REGULAR FILE: red at the named defect class (the symmetric stage
# pin for the doctor's file-store MISSING line) — exit 1, the exact red line, and the store
# path must not reach the stage's stdout (the no-leak rule).
reset_ss
ss_cfg "$work/run-ok.sh" "bash $work/judge.sh"
rm -rf "$store_dir" && printf 'not a dir\n' >"$store_dir"
out=$(stage); rc=$?
expect "a file store makes the stage red" "1" "$rc"
expect "the storeError red line is pinned" "scenarios red: cannot read the store (store path is not a directory (ENOTDIR))" "$out"
echo "$out" | grep -qF "$store_dir" &&
  fail "the store path leaked onto stage stdout for a file store" || pass "no store path on stage stdout for a file store"
rm -f "$store_dir"

# Green baseline: configured judge template (canned bash), TERM-resistant run proves the
# stage-end SIGKILL escalation, all seams and log files asserted, leak sentinels must not
# appear on the stage stdout.
reset_ss
ss_cfg "$work/run-stubborn.sh" "bash $work/judge.sh"
write_ss t1-a.md t1-a "Alpha works" true
write_ss t2-b.md t2-b "Beta works" false
echo pass >"$work/judge-rules/t1-a"; echo pass >"$work/judge-rules/t2-b"
out=$(stage); rc=$?
echo "$out"
expect "stage is green when all verdicts pass" "0" "$rc"
expect "green summary line is pinned" "scenarios green: mean 0.90 (2 judged, 0 unsatisfied)" "$out"
expect "the run's first line reaches the judges as MULTIPI_SCENARIO_TARGET" \
  "target-stubborn-13" "$(cut -d'|' -f2 "$work/judge-seams-t1-a")"
expect "the scenario file seam names the store file" \
  "$store_dir/t1-a.md" "$(cut -d'|' -f3 "$work/judge-seams-t1-a")"
grep -q "SENTINEL-EVID-13" "$ss_logs/train-scenario-judge/t1-a-1/transcript.log" &&
  pass "the configured judge template runs the canned script (transcript kept)" ||
  fail "no judge transcript from the canned judge"
expect "a passing scenario is judged exactly once" "1 1" \
  "$(cat "$work/judge-count-t1-a") $(cat "$work/judge-count-t2-b")"
[ -d "$ss_logs/train-scenario-judge/t1-a-1" ] && [ -f "$ss_logs/train-scenarios.log" ] &&
  [ -f "$ss_logs/train-scenario-results.jsonl" ] && [ -f "$ss_logs/train-scenarios-run.log" ] &&
  pass "all four stage logs exist in the logs dir" || fail "a stage log is missing"
grep -q "target-stubborn-13" "$ss_logs/train-scenarios-run.log" &&
  pass "the system output lands in train-scenarios-run.log" || fail "run log wrong"
grep -q '"scenario":"t1-a","run":1,"sealed":false' "$ss_logs/train-scenario-results.jsonl" &&
  grep '"scenario":"t1-a","run":1' "$ss_logs/train-scenario-results.jsonl" | grep -q '"valid":true' &&
  pass "results line carries scenario/run/sealed/valid/result" || fail "results line shape wrong"
leader=$(cat "$work/run-leader.pid" 2>/dev/null)
[ -n "$leader" ] && ! kill -0 "$leader" 2>/dev/null &&
  pass "no TERM-resistant sleeper survives stage end (kill -0 fails)" ||
  fail "the run's process group survived the stage"
printf '%s' "$out" | grep -q "SENTINEL-SCENE-13" &&
  fail "scenario text leaked onto stage stdout" || pass "no scenario text on stage stdout"
printf '%s' "$out" | grep -q "SENTINEL-EVID-13" &&
  fail "judge evidence leaked onto stage stdout" || pass "no judge evidence on stage stdout"
printf '%s' "$out" | grep -qF "$store_dir" &&
  fail "the store path leaked onto stage stdout" || pass "no store path on stage stdout"

# Rejudge-once: run 1 scores below pass, run 2 passes -> green, BETTER run counts, exactly
# two judge runs for that scenario, one for the already-passing one.
reset_ss
ss_cfg "$work/run-ok.sh" "bash $work/judge.sh"
write_ss t1-a.md t1-a "Alpha works" true
write_ss t2-b.md t2-b "Beta works" false
echo rerun >"$work/judge-rules/t1-a"; echo pass >"$work/judge-rules/t2-b"
out=$(stage); rc=$?
expect "rejudge once: better run counts -> green" "0" "$rc"
expect "the mean uses the better (second) run" "scenarios green: mean 0.95 (2 judged, 0 unsatisfied)" "$out"
expect "the below-pass scenario was judged exactly twice" "2" "$(cat "$work/judge-count-t1-a")"
expect "the passing scenario stayed at one judge run" "1" "$(cat "$work/judge-count-t2-b")"
[ "$(wc -l <"$ss_logs/train-scenario-results.jsonl" | tr -d ' ')" = 3 ] &&
  pass "results hold one line per judge run (2 + 1)" || fail "results line count wrong"
grep -q '"scenario":"t1-a","run":2' "$ss_logs/train-scenario-results.jsonl" &&
  pass "the second judge run is recorded" || fail "second run missing from results"

# The min_satisfaction floor as the DECIDING factor (not a co-factor of an unsatisfied
# scenario): every scenario at/above pass, mean below the floor -> red with ZERO
# per-scenario lines; the companion at mean exactly ON the floor -> green (inclusive),
# and its below-pass SCORED scenario is worded "below floor" so the green line cannot
# read contradictory.
reset_ss
ss_cfg "$work/run-ok.sh" "bash $work/judge.sh"
write_ss t1-a.md t1-a "Floor decider A" true
write_ss t2-b.md t2-b "Floor decider B" false
echo pass >"$work/judge-rules/t1-a"; echo half >"$work/judge-rules/t2-b"
out=$(stage); rc=$?
echo "$out"
expect "the min_satisfaction floor alone decides red (no scenario below pass)" "1" "$rc"
expect "the floor-red summary line is pinned" "scenarios red: mean 0.85 (2 judged, 0 unsatisfied)" \
  "$(printf '%s\n' "$out" | tail -1)"
[ "$(printf '%s\n' "$out" | grep -c '^scenario .* unsatisfied (')" = 0 ] &&
  pass "no per-scenario unsatisfied line (the floor, not a scenario, is red)" ||
  fail "an unsatisfied scenario line appeared although every scenario met pass"

reset_ss
ss_cfg "$work/run-ok.sh" "bash $work/judge.sh"
write_ss fl-00.md fl-00 "No verdict" false
echo badjson >"$work/judge-rules/fl-00"
for i in 01 02 03 04 05 06 07 08 09; do
  req=false; [ "$i" = 01 ] && req=true
  write_ss "fl-$i.md" "fl-$i" "Full $i" "$req"
  echo full >"$work/judge-rules/fl-$i"
done
out=$(stage); rc=$?
echo "$out"
expect "mean exactly on the floor is green (the comparison is inclusive)" "0" "$rc"
expect "the floor-green summary words a below-pass scored scenario 'below floor'" \
  "scenarios green: mean 0.90 (10 judged, 1 below floor)" "$(printf '%s\n' "$out" | tail -1)"

# Verdict failure handling: every bad shape scores 0 with its error in the results file,
# and each unsatisfied non-sealed scenario gets one red line.
reset_ss
ss_cfg "$work/run-ok.sh" "bash $work/judge.sh"
write_ss t1-a.md t1-a "Low score" true
write_ss t2-b.md t2-b "No JSON" false
write_ss t3-c.md t3-c "Wrong id" false
write_ss t4-d.md t4-d "Out of range" false
write_ss t5-e.md t5-e "Dies anyway" false
echo fail    >"$work/judge-rules/t1-a"
echo badjson >"$work/judge-rules/t2-b"
echo wrongid >"$work/judge-rules/t3-c"
echo range   >"$work/judge-rules/t4-d"
echo exit3   >"$work/judge-rules/t5-e"
out=$(stage); rc=$?
echo "$out"
expect "invalid and failing verdicts make the stage red" "1" "$rc"
expect "every unsatisfied scenario gets its own line" "5" \
  "$(printf '%s\n' "$out" | grep -c '^scenario .* unsatisfied (')"
printf '%s' "$out" | grep -qF "scenario t1-a unsatisfied (0.20, required): the alert stayed active" &&
  pass "low-score line carries score, tag and the missing text" || fail "low-score line wrong"
printf '%s' "$out" | grep -qF "scenario t2-b unsatisfied (0.00, scored): last line is not a JSON verdict" &&
  pass "non-JSON transcript is named with its parse error" || fail "non-JSON line wrong"
printf '%s' "$out" | grep -qF "scenario t4-d unsatisfied (0.00, scored): verdict satisfied out of range 0..1" &&
  pass "out-of-range score is rejected" || fail "range rejection missing"
grep '"scenario":"t3-c"' "$ss_logs/train-scenario-results.jsonl" | grep -q "id mismatch" &&
  pass "wrong-id verdict is rejected with its error" || fail "wrong-id not rejected"
grep '"scenario":"t5-e"' "$ss_logs/train-scenario-results.jsonl" | grep -q '"exitCode":3' &&
  pass "the non-zero judge exit is recorded" || fail "judge exit code not recorded"
grep '"scenario":"t5-e"' "$ss_logs/train-scenario-results.jsonl" | grep -q '"valid":false' &&
  pass "the dying judge's run is scored invalid" || fail "dying judge scored valid"
expect "red summary line is pinned" "scenarios red: mean 0.04 (5 judged, 5 unsatisfied)" \
  "$(printf '%s\n' "$out" | tail -1)"

# judge_seconds cap: a TERM-resistant judge is killed (kill -0 fails) and the run is red
# with the cap overrun recorded.
reset_ss
write_ss t1-a.md t1-a "Slow judge" true
echo pass >"$work/judge-rules/t1-a"
cat >"$work/judge-cap.sh" <<EOF
#!/bin/sh
echo \\$\$ >"$work/judge-cap.pid"
trap '' TERM
exec sleep 30
EOF
ss_cfg "$work/run-ok.sh" "bash $work/judge-cap.sh" 1
out=$(stage); rc=$?
expect "a judge cap overrun is red" "1" "$rc"
printf '%s' "$out" | grep -qF "scenario t1-a unsatisfied (0.00, required): judge_seconds cap (1s) exceeded" &&
  pass "the cap overrun is recorded as the scenario error" || fail "cap overrun not recorded"
cap_pid=$(cat "$work/judge-cap.pid" 2>/dev/null)
[ -n "$cap_pid" ] && ! kill -0 "$cap_pid" 2>/dev/null &&
  pass "no TERM-resistant judge survives the cap (kill -0 fails)" || fail "judge survived the cap"

# run failures: silence past run_seconds and exiting before printing are both red, and the
# run's group is stopped either way.
reset_ss
ss_cfg "$work/run-silent.sh" "bash $work/judge.sh" 5 1
write_ss t1-a.md t1-a "Never heard of it" true
out=$(stage); rc=$?
expect "a silent run is red" "1" "$rc"
expect "the silence reason is printed" \
  "scenarios red: system run failed (run silent for 1s past its first-line wait)" "$out"
sl_pid=$(cat "$work/run-leader.pid" 2>/dev/null)
[ -n "$sl_pid" ] && ! kill -0 "$sl_pid" 2>/dev/null &&
  pass "the silent run's sleeper was killed" || fail "silent run's group survived"

reset_ss
ss_cfg "$work/run-exit.sh" "bash $work/judge.sh"
write_ss t1-a.md t1-a "Dies on boot" true
out=$(stage); rc=$?
expect "a run that exits before printing is red" "1" "$rc"
expect "the early-exit reason is printed" \
  "scenarios red: system run failed (run exited before printing a target)" "$out"

# Invalid store files: red with the COUNT only — never a name, never the store path.
reset_ss
ss_cfg "$work/run-ok.sh" "bash $work/judge.sh"
write_ss t1-a.md t1-a "Valid one" true
printf -- '---\nid: t9-x\n' >"$store_dir/t9-x.md" # unclosed frontmatter
out=$(stage); rc=$?
expect "invalid store files are red" "1" "$rc"
expect "the invalid-file line carries the count, not names" \
  "scenarios red: 1 invalid scenario file(s)" "$out"
printf '%s' "$out" | grep -qF "t9-x" &&
  fail "an invalid file was named on stage stdout" || pass "invalid file not named"

# Sealed share 1.0: every scenario is sealed — judged and counted, never named.
reset_ss
ss_cfg "$work/run-ok.sh" "bash $work/judge.sh" 5 5 1.0
write_ss t1-a.md t1-a "Secret required" true
write_ss t2-b.md t2-b "Secret scored" false
echo fail >"$work/judge-rules/t1-a"; echo pass >"$work/judge-rules/t2-b"
out=$(stage); rc=$?
echo "$out"
expect "an unsatisfied sealed REQUIRED scenario is red" "1" "$rc"
printf '%s' "$out" | grep -qE 't1-a|t2-b' &&
  fail "a sealed scenario was named on stage stdout" || pass "sealed scenarios are never named"
expect "the sealed summary line is pinned" "scenarios sealed: 2 judged, 1 unsatisfied" \
  "$(printf '%s\n' "$out" | grep 'scenarios sealed')"
expect "the red summary counts sealed scenarios" "scenarios red: mean 0.55 (2 judged, 1 unsatisfied)" \
  "$(printf '%s\n' "$out" | tail -1)"

# Default judge: no judge key -> pi -p with the scenario-judge role, MULTIPI_PI_BIN honoured.
reset_ss
ss_cfg "$work/run-ok.sh" ""
write_ss t1-a.md t1-a "Fake-pi judged" true
echo pass >"$work/judge-rules/t1-a" # not read; fakepi ignores rules
out=$(MULTIPI_PI_BIN="$work/fakepi" bash "$plugin/scripts/scenario-stage.sh" 2>&1); rc=$?
expect "default judge runs pi -p (via MULTIPI_PI_BIN) with the scenario-judge role" "0" "$rc"
expect "the default judge's verdict scored green" "scenarios green: mean 0.95 (1 judged, 0 unsatisfied)" "$out"

# A store-on config without scenarios.run is a config error, not a red verdict.
mkcfg '"scenarios": {"judge": "bash '$work'/judge.sh"}'
reset_ss
out=$(stage); rc=$?
expect "a store without scenarios.run is a usage/config error" "2" "$rc"
echo "$out" | grep -q "scenarios.run is not configured" &&
  pass "the missing run command is named" || fail "missing-run message absent"
mkcfg '' # restore the base fixture config
rm -rf "$store_dir"

# --- cleanup-worktrees.sh (dark-factory spec §6/§7) --------------------------
# Consent semantics + fail-closed classification. WITHOUT --apply the script only
# lists removal candidates as DRYRUN and deletes nothing; WITH --apply it removes
# CLOSED worktrees (a PR is MERGED, or the branch's ticket is closed with no live
# PR) and STALE ones (no live PR, no open issue, last commit older than
# cleanup.stale_days). A branch NUMBER counts as a ticket only when that number
# is in the tracker's open+closed issue set — chore/2026-backup is a year, not
# ticket 2026, unless the tracker says otherwise, and is never ticket-protected.
# Every tracker query failure KEEPS the worktree ("cannot classify"); a failure
# is never read as "does not exist". Keep-invariants (gate/main kept, dirty kept,
# branch-still-on-remote kept, open issue kept) hold in both modes; the scenario
# store is owner data and survives.
mkcfg '"cleanup": {"stale_days": 2}'
cw() { bash "$plugin/scripts/cleanup-worktrees.sh" "$@" 2>&1; }
gt_dir="$work/home/project/worktrees/project/gate"
wt_base="$work/home/project/worktrees/project"

# Tracker fixtures: one closed ticket and three open ones. Deliberately NO issue
# 2026/2027/42 — those bare numbers must not count as tickets.
cl_n=$(gh issue create "closed ticket" "closed body" | sed -nE 's#.*/issues/([0-9]+)$#\1#p')
op_n=$(gh issue create "open ticket" "open body" | sed -nE 's#.*/issues/([0-9]+)$#\1#p')
op2_n=$(gh issue create "second open ticket" "open body 2" | sed -nE 's#.*/issues/([0-9]+)$#\1#p')
dt_n=$(gh issue create "dirty ticket" "dirty body" | sed -nE 's#.*/issues/([0-9]+)$#\1#p')
gh issue close "$cl_n" >/dev/null

# Candidates (all clean, branch off the remote): one CLOSED, three STALE (last
# commit years old via GIT_COMMITTER_DATE, far past the 2-day limit).
git worktree add -q "$wt_base/issue-$cl_n" -b "feat/$cl_n-closed" origin/main
git worktree add -q "$wt_base/issue-stale-old" -b feat/stale-old origin/main
GIT_COMMITTER_DATE="2020-01-05T00:00:00Z" \
  git -C "$wt_base/issue-stale-old" commit -q --allow-empty -m "chore: old commit"
# Numeric-looking branch whose number is ABSENT from the tracker: STALE.
git worktree add -q "$wt_base/issue-2026-backup" -b chore/2026-backup origin/main
GIT_COMMITTER_DATE="2020-01-05T00:00:00Z" \
  git -C "$wt_base/issue-2026-backup" commit -q --allow-empty -m "chore: old backup commit"
# Stale candidate whose WORKTREE PATH CONTAINS SPACES (porcelain parsing must be safe).
git worktree add -q "$wt_base/issue 42 spaced" -b feat/42-spaced-old origin/main
GIT_COMMITTER_DATE="2020-01-05T00:00:00Z" \
  git -C "$wt_base/issue 42 spaced" commit -q --allow-empty -m "chore: old spaced-path commit"
# Keep cases (all survive --apply):
git worktree add -q "$wt_base/issue-stale-young" -b feat/stale-young origin/main
GIT_COMMITTER_DATE="$(date -u -d '1 day ago' +%Y-%m-%dT%H:%M:%SZ)" \
  git -C "$wt_base/issue-stale-young" commit -q --allow-empty -m "chore: young commit"
git worktree add -q "$wt_base/issue-2027-backup" -b chore/2027-backup origin/main
GIT_COMMITTER_DATE="$(date -u -d '1 day ago' +%Y-%m-%dT%H:%M:%SZ)" \
  git -C "$wt_base/issue-2027-backup" commit -q --allow-empty -m "chore: young backup commit"
git worktree add -q "$wt_base/issue-$op_n" -b "feat/$op_n-open" origin/main
git worktree add -q "$wt_base/issue-$op2_n" -b "feat/$op2_n-open2" origin/main
git worktree add -q "$wt_base/issue-$dt_n" -b "feat/$dt_n-dirty" origin/main
echo scratch >"$wt_base/issue-$dt_n/scratch.txt"
git worktree add -q "$wt_base/issue-remote" -b feat/remote-kept origin/main
git push -q origin feat/remote-kept
# A merged PR whose issue is still OPEN (close lag): kept — "closed" means merged-and-CLOSED.
lag_n=$(gh issue create "merged but issue still open" "lag body" | sed -nE 's#.*/issues/([0-9]+)$#\1#p')
git worktree add -q "$wt_base/issue-$lag_n" -b "feat/$lag_n-merged" origin/main
gh pr create --head "feat/$lag_n-merged" --base main --title "feat: lag ($lag_n)" >/dev/null
echo MERGED >"$FAKE_GH_DIR/feat_${lag_n}-merged.state"
# A MERGED PR with no live issue is CLOSED immediately: FRESH last commit, which
# would keep the worktree "too young" if the merged arm were routed through the
# age gate (round-2 must-fix: gh pr list defaults to open without --state all).
git worktree add -q "$wt_base/issue-merged-now" -b feat/merged-now origin/main
gh pr create --head feat/merged-now --base main --title "feat: merged now" >/dev/null
echo MERGED >"$FAKE_GH_DIR/feat_merged-now.state"
# An OPEN PR keeps its worktree (the keep arm the reviewer found unpinned):
# branch numberless, so protection comes from the PR alone.
git worktree add -q "$wt_base/issue-pr-open" -b feat/pr-open-kept origin/main
gh pr create --head feat/pr-open-kept --base main --title "feat: open PR keeps its worktree" >/dev/null

# The tracker feed is ONE compact array line (real-CLI shape), and every open
# ticket in it protects its worktree. Four tickets are open right now.
raw_list=$(gh issue list --state open --json number)
expect "fake gh issue list is one compact line (real-CLI shape)" \
  "1" "$(printf '%s\n' "$raw_list" | wc -l | tr -d ' ')"
[ "${raw_list:0:1}" = "[" ] && [ "${raw_list: -1}" = "]" ] &&
  pass "the issue list is a single JSON array" || fail "the issue list is not one JSON array"
expect "the compact line carries all four open numbers" \
  "4" "$(printf '%s' "$raw_list" | grep -oE '"number"[[:space:]]*:[[:space:]]*[0-9]+' | wc -l | tr -d ' ')"

# DRYRUN mode: candidates listed, nothing deleted.
out=$(cw); rc=$?
echo "$out"
expect "cleanup without --apply exits 0" "0" "$rc"
printf '%s\n' "$out" | grep -q "^DRYRUN $wt_base/issue-$cl_n  (closed: no live PR" &&
  pass "the closed worktree is listed as DRYRUN with a closed reason" ||
  fail "no closed DRYRUN line (want: DRYRUN $wt_base/issue-$cl_n  (closed: no live PR))"
printf '%s\n' "$out" | grep -q "^DRYRUN $wt_base/issue-stale-old  (stale: " &&
  pass "the stale worktree is listed as DRYRUN with a stale reason" ||
  fail "no stale DRYRUN line"
printf '%s\n' "$out" | grep -q "^DRYRUN $wt_base/issue-2026-backup  (stale: " &&
  pass "chore/2026-backup with no tracker ticket 2026 is STALE, never ticket-protected" ||
  fail "the untracked number 2026 was treated as a ticket or dodged the age gate"
printf '%s\n' "$out" | grep -qF "DRYRUN $wt_base/issue 42 spaced  (stale:" &&
  pass "the spaced-path candidate is classified and listed" ||
  fail "the spaced-path worktree was not listed (porcelain parsing lost it)"
[ "$(printf '%s\n' "$out" | grep -c '^REMOVED')" = 0 ] &&
  pass "the dry run removes nothing" || fail "the dry run removed something"
[ "$(printf '%s\n' "$out" | grep -c '^DRYRUN')" = 5 ] &&
  pass "exactly the five candidates are listed" || fail "dry-run candidate count wrong"
printf '%s\n' "$out" | grep -qF "DRYRUN $wt_base/issue-merged-now  (closed: merged-and-closed)" &&
  pass "a merged-PR worktree with no live issue is a CLOSED candidate despite a fresh commit" ||
  fail "the merged-PR candidate was not closed immediately (routed through the age gate?)"
printf '%s\n' "$out" | grep -q "^KEPT  $gt_dir  (gate worktree)" &&
  pass "the gate worktree is kept" || fail "the gate worktree was not kept"
[ -n "$(printf '%s\n' "$out" | grep "^KEPT  $wt_base/issue-stale-young")" ] &&
  pass "a too-young worktree is kept (idle < stale_days)" || fail "the young worktree was not kept"
[ -n "$(printf '%s\n' "$out" | grep "^KEPT  $wt_base/issue-2027-backup")" ] &&
  pass "a too-young untracked-number worktree is kept (age-gated)" ||
  fail "the young untracked-number worktree was not kept"
printf '%s\n' "$out" | grep -q "^KEPT  $wt_base/issue-$op_n  (open issue #$op_n)" &&
  pass "a worktree whose branch has an open issue is kept" || fail "the open-issue worktree was not kept"
printf '%s\n' "$out" | grep -q "^KEPT  $wt_base/issue-$op2_n  (open issue #$op2_n)" &&
  pass "every open ticket in the compact list protects its worktree" ||
  fail "a second open ticket did not protect its worktree"
printf '%s\n' "$out" | grep -q "^KEPT  $wt_base/issue-$dt_n  (dirty" &&
  pass "a dirty worktree is kept" || fail "the dirty worktree was not kept"
printf '%s\n' "$out" | grep -q "^KEPT  $wt_base/issue-remote  (branch feat/remote-kept still on origin)" &&
  pass "a worktree whose branch is still on the remote is kept" || fail "the remote-branch worktree was not kept"
printf '%s\n' "$out" | grep -q "^KEPT  $wt_base/issue-$lag_n  (open issue #$lag_n)" &&
  pass "a merged-PR worktree with a still-open issue is kept (merged-and-closed only)" ||
  fail "the merged-but-open worktree was not kept"
printf '%s\n' "$out" | grep -q "^KEPT  $wt_base/issue-pr-open  (open PR for feat/pr-open-kept)" &&
  pass "a worktree with an open PR is kept" || fail "the open-PR worktree was not kept"
printf '%s' "$out" | grep -qF " $work/project" &&
  fail "the main worktree was listed" || pass "the main worktree is never listed"
[ -d "$wt_base/issue-$cl_n" ] && [ -d "$wt_base/issue-stale-old" ] &&
  [ -d "$wt_base/issue-2026-backup" ] && [ -d "$wt_base/issue 42 spaced" ] &&
  [ -d "$wt_base/issue-merged-now" ] && [ -d "$wt_base/issue-pr-open" ] &&
  pass "the dry run leaves the candidate worktrees in place" || fail "the dry run touched a candidate"
expect "the dry-run summary counts removed/dry-run/kept" \
  "cleanup: 0 removed, 5 dry-run, 9 kept" "$(printf '%s\n' "$out" | tail -1)"

# Fail-closed (review must-fix 1a): a FAILED issue-list fetch is read as
# "cannot classify", never as "the ticket does not exist" — no candidates arise.
export FAKE_GH_FAIL_ISSUE_LIST=1
out=$(cw)
echo "$out"
unset FAKE_GH_FAIL_ISSUE_LIST
[ "$(printf '%s\n' "$out" | grep -c '^DRYRUN')" = 0 ] &&
  [ "$(printf '%s\n' "$out" | grep -c '^REMOVED')" = 0 ] &&
  pass "an issue-list failure produces no removal candidates" ||
  fail "an issue-list failure produced candidates (fail-open!)"
printf '%s\n' "$out" | grep -qF "KEPT  $wt_base/issue-stale-old  (tracker unreachable — cannot classify)" &&
  pass "under an issue-list failure the stale candidate is KEPT (cannot classify)" ||
  fail "the stale candidate was not kept as unclassifiable"
printf '%s\n' "$out" | grep -qF "KEPT  $wt_base/issue-2026-backup  (tracker unreachable — cannot classify)" &&
  pass "under an issue-list failure the untracked-number candidate is KEPT" ||
  fail "the untracked-number candidate was not kept as unclassifiable"
printf '%s\n' "$out" | grep -qF "WARN  tracker fetch failed (issue list --state open): fake gh: simulated transient failure (issue list)" &&
  pass "a tracker fetch failure warns on one line carrying gh's stderr (diagnostics for the dark cycle)" ||
  fail "no one-line WARN carried gh's stderr on the tracker fetch failure"
expect "the issue-list-failure summary lists nothing for removal" \
  "cleanup: 0 removed, 0 dry-run, 14 kept" "$(printf '%s\n' "$out" | tail -1)"

# Fail-closed (review must-fix 1b): a FAILED pr query is not read as "no PR".
export FAKE_GH_FAIL_PR_LIST=1
out=$(cw)
unset FAKE_GH_FAIL_PR_LIST
[ "$(printf '%s\n' "$out" | grep -c '^DRYRUN')" = 0 ] &&
  [ "$(printf '%s\n' "$out" | grep -c '^REMOVED')" = 0 ] &&
  pass "a pr-query failure produces no removal candidates" ||
  fail "a pr-query failure produced candidates (fail-open!)"
printf '%s\n' "$out" | grep -qF "KEPT  $wt_base/issue-$cl_n  (pr query failed — cannot classify)" &&
  pass "under a pr-query failure the closed-ticket candidate is KEPT (cannot classify)" ||
  fail "the closed-ticket candidate was not kept as unclassifiable"
# Diagnostics (symmetric with the issue-list fetch WARN): every per-branch pr-query
# failure gets its own one-line WARN carrying gh's stderr — 8 worktrees reach the pr
# query in this fixture (open-issue/dirty/on-remote keeps all happen before it; the
# open-PR keep happens ON the pr query, so its worktree reaches it too).
[ "$(printf '%s\n' "$out" | grep -c '^WARN  pr query failed')" = 8 ] &&
  pass "every per-branch pr-query failure warns on its own line" ||
  fail "the pr-query failure WARN count is wrong (diagnostics lost?)"
printf '%s\n' "$out" | grep -qF "WARN  pr query failed (feat/stale-old): fake gh: simulated transient failure (pr list)" &&
  pass "the pr-query WARN carries gh's stderr" ||
  fail "the pr-query WARN is missing gh's stderr"
expect "the pr-query-failure summary lists nothing for removal" \
  "cleanup: 0 removed, 0 dry-run, 14 kept" "$(printf '%s\n' "$out" | tail -1)"

# Fail-closed (review round-3 must-fix): a FAILED local age probe is
# unclassifiable, NEVER "ancient" — a negative signal must not drive deletion,
# the same rule as the tracker. A git shim makes `log -1 --format=%ct` fail.
logshim_dir="$work/git-log-shim"
logshim_real=$smoke_real_git
mkdir -p "$logshim_dir"
cat >"$logshim_dir/git" <<EOF
#!/usr/bin/env bash
# Fail ONLY the age probe (git [-C <wt>] log ...); every other invocation
# passes through to the real git with its arguments untouched.
args=("\$@")
subcmd="\${args[0]:-}"
[ "\$subcmd" = "-C" ] && subcmd="\${args[2]:-}"
if [ "\$subcmd" = "log" ]; then
  echo "fatal: simulated unreadable history (log)" >&2
  exit 1
fi
exec "$logshim_real" "\$@"
EOF
chmod +x "$logshim_dir/git"
out=$(PATH="$logshim_dir:$PATH" cw)
echo "$out"
[ "$(printf '%s\n' "$out" | grep -c '^REMOVED')" = 0 ] &&
  [ "$(printf '%s\n' "$out" | grep -c '^DRYRUN')" = 2 ] &&
  pass "a failing age probe demotes exactly the age-gated candidates (closed classifications stay positive)" ||
  fail "the failing age probe leaked beyond the candidates whose age it could not read"
printf '%s\n' "$out" | grep -qF "KEPT  $wt_base/issue-stale-old  (commit age unreadable — cannot classify)" &&
  pass "under a failing age probe the stale candidate is KEPT (cannot classify)" ||
  fail "the stale candidate was not kept as unclassifiable under a failing age probe"
printf '%s\n' "$out" | grep -qF "KEPT  $wt_base/issue-2026-backup  (commit age unreadable — cannot classify)" &&
  pass "under a failing age probe the untracked-number candidate is KEPT" ||
  fail "the untracked-number candidate was not kept as unclassifiable under a failing age probe"
printf '%s\n' "$out" | grep -qF "KEPT  $wt_base/issue 42 spaced  (commit age unreadable — cannot classify)" &&
  pass "under a failing age probe the spaced-path candidate is KEPT" ||
  fail "the spaced-path candidate was not kept as unclassifiable under a failing age probe"
[ -n "$(printf '%s\n' "$out" | grep "^KEPT  $wt_base/issue-stale-young")" ] &&
  printf '%s\n' "$out" | grep "^KEPT  $wt_base/issue-stale-young" | grep -qF "commit age unreadable — cannot classify" &&
  pass "even the too-young worktree cannot prove its age, so it is kept (a negative signal never deletes)" ||
  fail "the young worktree was not kept as unclassifiable under a failing age probe"
printf '%s\n' "$out" | grep -qF "DRYRUN $wt_base/issue-$cl_n  (closed: no live PR" &&
  pass "a failing age probe does not demote the closed-ticket classification (the failure stays local)" ||
  fail "the failing age probe demoted an unrelated positive classification"
expect "the failing-age-probe summary lists nothing for removal" \
  "cleanup: 0 removed, 2 dry-run, 12 kept" "$(printf '%s\n' "$out" | tail -1)"

# A FAILED `git status --porcelain` probe is unclassifiable, NEVER "clean" (reading
# empty-on-failure as clean would let a negative signal drive deletion). A git shim
# makes status fail.
statshim_dir="$work/git-status-shim"
statshim_real=$smoke_real_git
mkdir -p "$statshim_dir"
cat >"$statshim_dir/git" <<EOF
#!/usr/bin/env bash
args=("\$@")
subcmd="\${args[0]:-}"
[ "\$subcmd" = "-C" ] && subcmd="\${args[2]:-}"
if [ "\$subcmd" = "status" ]; then
  echo "fatal: simulated status probe failure" >&2
  exit 1
fi
exec "$statshim_real" "\$@"
EOF
chmod +x "$statshim_dir/git"
out=$(PATH="$statshim_dir:$PATH" cw)
echo "$out"
[ "$(printf '%s\n' "$out" | grep -c '^DRYRUN')" = 0 ] &&
  [ "$(printf '%s\n' "$out" | grep -c '^REMOVED')" = 0 ] &&
  pass "a failing status probe produces no removal candidates" ||
  fail "a failing status probe produced candidates (fail-open!)"
printf '%s\n' "$out" | grep -qF "KEPT  $wt_base/issue-stale-old  (status probe failed — cannot classify)" &&
  pass "under a failing status probe the candidate is KEPT (cannot classify)" ||
  fail "the failing status probe was not read as unclassifiable"
printf '%s\n' "$out" | grep -qF "KEPT  $wt_base/issue-$dt_n  (status probe failed — cannot classify)" &&
  pass "even the dirty worktree reads unclassifiable when its status probe fails" ||
  fail "the dirty worktree was not kept as unclassifiable under a failing status probe"
printf '%s' "$out" | grep -q "dirty — uncommitted work" &&
  fail "a failing status probe was read as dirty (or clean)" ||
  pass "a failing status probe is neither clean nor dirty"
expect "the status-probe-failure summary lists nothing for removal" \
  "cleanup: 0 removed, 0 dry-run, 14 kept" "$(printf '%s\n' "$out" | tail -1)"

# The scenario store is owner data: populate it, then --apply must leave every file.
mkdir -p "$store_dir"
write_scen c1-delta.md c1-delta "Delta works" true
write_scen c2-omega.md c2-omega "Omega works" false
store_count_before=$(find "$store_dir" -mindepth 1 -maxdepth 1 -name '*.md' | wc -l | tr -d ' ')

# --apply mode: removes exactly the five candidates, keeps everything else.
out=$(cw --apply); rc=$?
echo "$out"
expect "cleanup --apply exits 0" "0" "$rc"
[ "$(printf '%s\n' "$out" | grep -c '^REMOVED')" = 5 ] &&
  pass "exactly the five candidates are removed" || fail "--apply removed the wrong set"
ok=1
for cand in "issue-$cl_n" "issue-stale-old" "issue-2026-backup" "issue 42 spaced" "issue-merged-now"; do
  printf '%s\n' "$out" | grep -qF "REMOVED $wt_base/$cand" || ok=0
done
[ "$ok" = 1 ] && pass "each candidate worktree got a REMOVED line" || fail "a candidate worktree has no REMOVED line"
printf '%s\n' "$out" | grep -qF "REMOVED $wt_base/issue-merged-now  (closed: merged-and-closed; branch feat/merged-now)" &&
  pass "the merged-PR worktree is removed as closed, not as stale" ||
  fail "the merged-PR worktree was not removed with the closed reason"
printf '%s\n' "$out" | grep -qF "REMOVED $wt_base/issue-$cl_n  (closed: no live PR; branch feat/$cl_n-closed)" &&
  pass "the closed-ticket worktree's reason names the no-live-PR logic" ||
  fail "the closed-ticket REMOVED line does not say no live PR"
[ -z "$(git branch --list "feat/$cl_n-closed" feat/stale-old chore/2026-backup feat/42-spaced-old feat/merged-now)" ] &&
  pass "the removed branches are deleted locally" || fail "a removed branch remains"
[ ! -d "$wt_base/issue-$cl_n" ] && [ ! -d "$wt_base/issue-stale-old" ] &&
  [ ! -d "$wt_base/issue-2026-backup" ] && [ ! -d "$wt_base/issue 42 spaced" ] &&
  [ ! -d "$wt_base/issue-merged-now" ] &&
  pass "the removed worktrees are gone from disk" || fail "a removed worktree dir remains"
[ -d "$wt_base/issue-$op_n" ] && [ -d "$wt_base/issue-$op2_n" ] && [ -d "$wt_base/issue-$dt_n" ] &&
  [ -d "$wt_base/issue-stale-young" ] && [ -d "$wt_base/issue-2027-backup" ] &&
  [ -d "$wt_base/issue-remote" ] && [ -d "$wt_base/issue-$lag_n" ] && [ -d "$wt_base/issue-pr-open" ] && [ -d "$gt_dir" ] &&
  pass "the kept worktrees survive --apply" || fail "--apply removed a kept worktree"
store_count_after=$(find "$store_dir" -mindepth 1 -maxdepth 1 -name '*.md' | wc -l | tr -d ' ')
[ "$store_count_before" = "$store_count_after" ] && [ -f "$store_dir/c1-delta.md" ] &&
  [ -f "$store_dir/c2-omega.md" ] &&
  pass "every scenario store file survives --apply" || fail "the scenario store was damaged"
expect "the applied summary counts removed/dry-run/kept" \
  "cleanup: 5 removed, 0 dry-run, 9 kept" "$(printf '%s\n' "$out" | tail -1)"

# Idempotent: a second --apply finds nothing to do.
out=$(cw --apply)
expect "a second --apply changes nothing (idempotent)" "cleanup: 0 removed, 0 dry-run, 9 kept" \
  "$(printf '%s\n' "$out" | tail -1)"

# Failed local branch delete (review folded 4): the worktree goes, and the
# SURVIVING BRANCH is reported — never swallowed.
real_git=$smoke_real_git
shim_dir="$work/git-shim"
mkdir -p "$shim_dir"
cat >"$shim_dir/git" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "branch" ] && [ "\${2:-}" = "-q" ] && [ "\${3:-}" = "-D" ]; then
  echo "fatal: simulated local branch delete failure" >&2
  exit 1
fi
exec "$real_git" "\$@"
EOF
chmod +x "$shim_dir/git"
git worktree add -q "$wt_base/issue-branchdel" -b feat/branchdel-old origin/main
GIT_COMMITTER_DATE="2020-01-05T00:00:00Z" \
  git -C "$wt_base/issue-branchdel" commit -q --allow-empty -m "chore: old commit"
out=$(PATH="$shim_dir:$PATH" cw --apply)
echo "$out"
printf '%s\n' "$out" | grep -qF "REMOVED $wt_base/issue-branchdel" &&
  pass "the stale worktree is still removed when the branch delete fails" ||
  fail "the worktree was not removed under the branch-delete failure"
printf '%s\n' "$out" | grep -qF "WARN  feat/branchdel-old: local branch delete FAILED" &&
  pass "the surviving branch is reported, not swallowed" ||
  fail "no WARN line for the surviving branch"
[ ! -d "$wt_base/issue-branchdel" ] &&
  pass "the worktree dir is gone despite the branch-delete failure" ||
  fail "the worktree dir remains"
[ -n "$(git branch --list feat/branchdel-old)" ] &&
  pass "the undeletable branch really survives" || fail "the branch vanished anyway"
expect "the branch-delete-failure summary" \
  "cleanup: 1 removed, 0 dry-run, 9 kept" "$(printf '%s\n' "$out" | tail -1)"
git branch -q -D feat/branchdel-old  # tidy the simulated survivor

# Abandoned-PR corner (review round-3 folded 3, pinned): a branch whose only PR
# is CLOSED (unmerged) has NO LIVE PR — it is not ticket-protected; after the
# idle window it is a plain STALE candidate (rationale: docs/DECISIONS.md).
git worktree add -q "$wt_base/issue-abandoned" -b feat/abandoned-old origin/main
GIT_COMMITTER_DATE="2020-01-05T00:00:00Z" \
  git -C "$wt_base/issue-abandoned" commit -q --allow-empty -m "chore: abandoned commit"
gh pr create --head feat/abandoned-old --base main --title "feat: abandoned" >/dev/null
echo CLOSED >"$FAKE_GH_DIR/feat_abandoned-old.state"
out=$(cw)
printf '%s\n' "$out" | grep -qE "DRYRUN $wt_base/issue-abandoned  \(stale: last commit [0-9]+d old \(> 2d limit\)\)" &&
  pass "a closed-unmerged PR does not protect: the branch falls into the STALE age gate" ||
  fail "the abandoned-PR branch was not classified as a stale candidate (protected by a dead PR?)"
expect "the abandoned-PR summary (only the new candidate)" \
  "cleanup: 0 removed, 1 dry-run, 9 kept" "$(printf '%s\n' "$out" | tail -1)"
out=$(cw --apply)
printf '%s\n' "$out" | grep -qF "REMOVED $wt_base/issue-abandoned  (stale:" &&
  pass "--apply removes the idle abandoned-PR branch as stale" ||
  fail "the idle abandoned-PR branch was not removed as stale"
[ ! -d "$wt_base/issue-abandoned" ] && [ -z "$(git branch --list feat/abandoned-old)" ] &&
  pass "the abandoned-PR worktree and its branch are gone" ||
  fail "the abandoned-PR worktree or branch remains"
expect "the abandoned-PR applied summary" "cleanup: 1 removed, 0 dry-run, 9 kept" \
  "$(printf '%s\n' "$out" | tail -1)"

# Default stale_days=14, config-FREE (review round-3 folded 2): with NO cleanup
# key at all the age gate must run at the 14-day default, not the 2-day override.
mkcfg ''
git worktree add -q "$wt_base/issue-default-3d" -b feat/default-3d origin/main
GIT_COMMITTER_DATE="$(date -u -d '3 days ago' +%Y-%m-%dT%H:%M:%SZ)" \
  git -C "$wt_base/issue-default-3d" commit -q --allow-empty -m "chore: three days old"
git worktree add -q "$wt_base/issue-default-30d" -b feat/default-30d origin/main
GIT_COMMITTER_DATE="2020-01-05T00:00:00Z" \
  git -C "$wt_base/issue-default-30d" commit -q --allow-empty -m "chore: thirty-plus days old"
out=$(cw)
printf '%s\n' "$out" | grep -qF "KEPT  $wt_base/issue-default-3d  (idle 3d within 14d — too young to be stale)" &&
  pass "without a config the age gate defaults to 14d: a 3-day-old branch is kept" ||
  fail "the age gate did not default to 14 days (a 3-day-old branch was stale-removable)"
printf '%s\n' "$out" | grep -qE "DRYRUN $wt_base/issue-default-30d  \(stale: last commit [0-9]+d old \(> 14d limit\)\)" &&
  pass "without a config the 14d default still bites: an ancient branch is a stale candidate" ||
  fail "an ancient branch was not stale-classified under the 14d default"
expect "the default-stale-days summary" "cleanup: 0 removed, 1 dry-run, 10 kept" \
  "$(printf '%s\n' "$out" | tail -1)"
git worktree remove -q "$wt_base/issue-default-3d"; git branch -q -D feat/default-3d
git worktree remove -q "$wt_base/issue-default-30d"; git branch -q -D feat/default-30d

# Operator errors: an unknown flag is a usage error.
cw --bogus >/dev/null 2>&1
expect "an unknown flag is a usage error" "2" "$?"

# Absorbed #32 should-fix: the tracker's gh-error temp file must not outlive the run.
# Scoping TMPDIR lands every mktemp of the script in an auditable dir (the normal
# path deletes it; an EXIT trap owns it against a mid-run death).
trap_line="trap 'rm -f \"\$gh_err_file\"' EXIT"
grep -qF "$trap_line" "$plugin/scripts/cleanup-worktrees.sh" &&
  pass "an EXIT trap owns the gh-error temp file (a mid-run death cannot leak it)" ||
  fail "no EXIT trap for the gh-error temp file in cleanup-worktrees.sh"
rm -rf "$work/ctmp" && mkdir -p "$work/ctmp"
out=$(TMPDIR="$work/ctmp" cw)
[ -z "$(ls -A "$work/ctmp" 2>/dev/null)" ] &&
  pass "the tracker temp file leaves no TMPDIR litter after a clean run" ||
  fail "the tracker temp file leaked into TMPDIR: $(ls -A "$work/ctmp" | tr '\n' ' ')"

# The per-cycle step is pinned in the devloop skill (both copies, in sync).
grep -q 'cleanup-worktrees.sh --apply' "$plugin/skills/devloop/SKILL.md" &&
  grep -qF '"dark"' "$plugin/skills/devloop/SKILL.md" &&
  pass "skills/devloop/SKILL.md pins the dark per-cycle cleanup step" ||
  fail "the source skill is missing the dark per-cycle cleanup step"
grep -q 'cleanup-worktrees.sh --apply' "$plugin/.pi/skills/devloop/SKILL.md" &&
  pass ".pi/skills/devloop/SKILL.md carries the dark per-cycle cleanup step" ||
  fail "the .pi skill copy is missing the dark per-cycle cleanup step"
diff -q "$plugin/skills/devloop/SKILL.md" "$plugin/.pi/skills/devloop/SKILL.md" >/dev/null &&
  pass "the skill copies stay in sync" || fail "the skill copies diverged"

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
grep -qiF "record the switch in docs/DECISIONS.md" "$skill_md" &&
  pass "the runbook records the switch in DECISIONS.md" ||
  fail "the runbook does not record the switch in DECISIONS.md"
grep -qiF "scenario-writer" "$skill_md" &&
  pass "the runbook dispatches the scenario-writer for the open tickets" ||
  fail "the runbook does not dispatch the scenario-writer"
grep -qiF "ordinary pipeline" "$skill_md" &&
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
ask_now_ms() { date +%s%3N; }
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
  grep -qF 'decisions: compact — 3 entries over the prose.decision_entries budget (2): raise one compaction ticket (scripts/docs-archive.sh journal)' "$SCBASE/compact.out" &&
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

# --- liveness operator scripts (spec 2026-11-15: status / interrupt / watch) -------
lvhome="$work/lv/home"
lvstate="$lvhome/project"
LVSC="$lvstate/orchestrator-state.json"
sleep 300 & LVPID=$!
sleep 0.2 & DPID=$!; wait "$DPID" 2>/dev/null || true   # a known-DEAD pid
printf 'MemTotal:       16777216 kB\nMemAvailable:     1048576 kB\nBuffers:               0 kB\nSwapTotal:        2097152 kB\nSwapFree:          524288 kB\n' >"$work/lv-meminfo"
# mkstate STATE HB_AGO_MS SEQ STARTED_AGO_MS [PID] — a fabricated sidecar (LV_NOW pins the clock, else wall)
mkstate() {
  local state=$1 hbag=$2 seq=$3 sag=$4 pid=${5:-$LVPID} now tool=null
  now=$(if [ -n "${LV_NOW:-}" ]; then printf '%s' "$LV_NOW"; else date +%s%3N; fi)
  mkdir -p "$lvstate"
  [ "$seq" -gt 0 ] && tool="{\"name\":\"devloop_gate\",\"startedAt\":$((now - sag)),\"seq\":$seq}"
  printf '{"schema":1,"sessionId":"smoke","pid":%s,"state":"%s","tool":%s,"lastEventAt":%s,"lastTickAt":%s,"lastWakeSeq":-1}\n' \
    "$pid" "$state" "$tool" "$((now - hbag))" "$((now - hbag))" >"$LVSC"
}
lvget() { # lvget FIELD — one dotted field of the sidecar
  if [ -z "${MULTIPI_NO_JQ:-}" ] && command -v jq >/dev/null 2>&1; then jq -r ".$1" "$LVSC" 2>/dev/null
  else python3 -I -c 'import json,sys
v=json.load(open(sys.argv[2]))
for k in sys.argv[1].split("."):
    v=v[int(k)] if isinstance(v,list) else v[k]
print(v if isinstance(v,str) else json.dumps(v))' "$1" "$LVSC" 2>/dev/null; fi
}
lvstatus() { # lvstatus [ENV_KV ...] — run in the fixture repo; sets LV_RC and LV_LINE
  local line rc
  line=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" "$@" bash "$plugin/scripts/multipi-status.sh" 2>&1); rc=$?
  LV_RC=$rc; LV_LINE=$line
}

# (a) status: the pinned rc matrix + the OOM addendum (meminfo figures, the journalctl hint)
LV_LINE=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-status.sh" --bogus 2>&1); LV_RC=$?
expect "status rc 4: bad usage (an argument)" "4" "$LV_RC"
mkdir -p "$lvstate"; printf 'not-json{' >"$LVSC"
lvstatus
expect "status rc 4: a present-but-unreadable sidecar" "4" "$LV_RC"
mkstate active 1000 1 30000
lvstatus MULTIPI_STATUS_MEMINFO="$work/lv-meminfo"
expect "status rc 0: live (tool in flight, fresh heartbeat, pid alive)" "0" "$LV_RC"
echo "$LV_LINE" | grep -qF "LIVE" && pass "status rc 0 line says LIVE" || fail "status rc 0 line: $LV_LINE"
echo "$LV_LINE" | grep -qF "ram=1.0G swapfree=512M" && \
  pass "status line carries the fabricated meminfo figures (MULTIPI_STATUS_MEMINFO)" || \
  fail "status line lacks the meminfo figures: $LV_LINE"
mkstate idle 1000 0 0
lvstatus MULTIPI_STATUS_MEMINFO="$work/lv-meminfo"
expect "status rc 1: alive but idle" "1" "$LV_RC"
echo "$LV_LINE" | grep -qF "IDLE" && pass "status rc 1 line says IDLE" || fail "status rc 1 line: $LV_LINE"
mkstate active 200000 0 0
lvstatus
expect "status rc 2: a 200 s-old heartbeat (default bound 120 s) is a suspected WEDGE" "2" "$LV_RC"
echo "$LV_LINE" | grep -qiF "wedge" && pass "status rc 2 line names the WEDGE" || fail "status rc 2 line: $LV_LINE"
mkstate idle 200000 0 0
lvstatus MULTIPI_STATUS_STALE_MS=999999
expect "status honours MULTIPI_STATUS_STALE_MS (200 s heartbeat under a 1000 s bound is not stale)" "1" "$LV_RC"
# #78 (the #76 canonical-form class, first sibling gate): a LEADING-ZERO bound passes the
# all-digit gate, then bash honours "09" as 9 ms — a fresh sidecar flips to WEDGE (rc 2)
# and the operator's typo never surfaces. Spec §1a pins the stance: malformed ⇒ rc 4.
# A leading zero IS malformed: refuse it; never silently honour bash's reading.
mkstate active 1000 0 0
lvstatus MULTIPI_STATUS_STALE_MS=09
expect "status rc 4: a leading-zero MULTIPI_STATUS_STALE_MS is refused (pre-fix '09' was honoured as 9 ms and this FRESH sidecar reported WEDGE)" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "MULTIPI_STATUS_STALE_MS" && pass "status rc 4 names the offending seam" || fail "status rc 4 line: $LV_LINE"
mkstate active 200000 0 0
lvstatus MULTIPI_STATUS_STALE_MS=09
expect "status rc 4: the stale-sidecar case is a refusal too (never a silent state claim)" "4" "$LV_RC"
# #80 (the #78 review tail): the refusal OVER-NAMEDED the leading-zero class — a decimal
# or a negative value gets blamed for a leading-zero typo that isn't there. The line must
# stay accurate for EVERY refused shape: neutral "canonical decimal integer ms", the seam
# name kept (the pins above key off it), no leading-zero blame for a non-leading-zero shape.
mkstate active 1000 0 0
lvstatus MULTIPI_STATUS_STALE_MS=1.5
expect "status rc 4: a decimal MULTIPI_STATUS_STALE_MS is refused" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "MULTIPI_STATUS_STALE_MS must be a canonical decimal integer ms" && \
  pass "status rc 4 (1.5): the refusal is shape-neutral (canonical decimal integer ms)" || \
  fail "status rc 4 (1.5) line: $LV_LINE"
echo "$LV_LINE" | grep -qF "no leading zeros" && fail "status rc 4 (1.5) blames a leading-zero typo a decimal is not" \
  || pass "status rc 4 (1.5): no leading-zero blame for a decimal"
lvstatus MULTIPI_STATUS_STALE_MS=-1
expect "status rc 4: a negative MULTIPI_STATUS_STALE_MS is refused" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "no leading zeros" && fail "status rc 4 (-1) blames a leading-zero typo a negative is not" \
  || pass "status rc 4 (-1): no leading-zero blame for a negative"
mkstate active 200000 0 0
lvstatus MULTIPI_STATUS_STALE_MS=0
expect "status honours the CANONICAL zero (the arm is 0[0-9]* — bare '0' stays legal)" "2" "$LV_RC"
mkstate ended 1000 0 0
lvstatus
expect "status rc 3: state ended is dead" "3" "$LV_RC"
mkstate active 1000 1 1000 "$DPID"
lvstatus
expect "status rc 3: the sidecar pid is gone" "3" "$LV_RC"
echo "$LV_LINE" | grep -qF 'journalctl --since <start> | grep oom-kill' && \
  pass "status rc 3 (vanished pid) names the oom-kill journal check (the confirmed root cause)" || \
  fail "status rc 3 line lacks the oom hint: $LV_LINE"
rm -f "$LVSC"
lvstatus MULTIPI_STATUS_PI_PAT='zz-zzygote-no-such-process'
expect "status rc 3: no sidecar and no matching process" "3" "$LV_RC"
bash -c 'exec -a fake-pi-coding-agent sleep 20' & FPID=$!
sleep 0.3
lvstatus
expect "status rc 1: no sidecar but a matching pi process runs" "1" "$LV_RC"
echo "$LV_LINE" | grep -qiF "no liveness sidecar" && pass "status rc 1 (no sidecar) makes no liveness claim" || fail "status no-sidecar line: $LV_LINE"
kill "$FPID" 2>/dev/null || true

LV_NOW=1000000000000
wl="$lvstate/watch.log"
lvwatch() { # lvwatch [ENV_KV ...] — one-shot in the fixture repo; sets LV_RC/LV_LINE
  local line rc
  line=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" MULTIPI_WATCH_NOW_MS="$LV_NOW" "$@" bash "$plugin/scripts/multipi-watch.sh" 2>&1); rc=$?
  LV_RC=$rc; LV_LINE=$line
}
lvfresh() { rm -f "$wl"; rm -rf "$lvstate/wake-inbox"; }
# --- the wake-inbox readers (ticket #163): the pending dir REPLACES the old TTY file
# sink as the observable — every wake assertion now reads the intent the daemon wrote.
wk_get() { # wk_get FILE FIELD — one scalar field of an intent file
  if [ -z "${MULTIPI_NO_JQ:-}" ] && command -v jq >/dev/null 2>&1; then
    jq -r ".$2" "$1" 2>/dev/null
  else
    python3 -I -c 'import json,sys
v=json.load(open(sys.argv[2])).get(sys.argv[1])
print(v if isinstance(v,str) else json.dumps(v))' "$2" "$1" 2>/dev/null
  fi
}
wklist() { # wklist — the pending intent paths, oldest-first (createAt asc: the consumer's order)
  local d="$lvstate/wake-inbox" f
  [ -d "$d" ] || return 0
  for f in "$d"/*.json; do
    [ -e "$f" ] || continue
    printf '%s\t%s\n' "$(wk_get "$f" createAt)" "$f"
  done | sort -t$'\t' -k1,1n | cut -f2-
}
wk_n() { # wk_n — the pending intent count
  local n=0
  while IFS= read -r _; do n=$((n + 1)); done < <(wklist)
  echo "$n"
}
wk_first_msg() { # wk_first_msg — the oldest pending intent's message ("" when none)
  local f
  f=$(wklist | sed -n 1p)
  [ -n "$f" ] && wk_get "$f" message
}
wk_msgs() { # wk_msgs — every pending message, oldest-first, one per line
  local f
  while IFS= read -r f; do
    [ -n "$f" ] && wk_get "$f" message
  done < <(wklist)
}
# wk_seqnorm (stdin -> stdout): every embedded [seq=…] replaced by the placeholder
# [seq=<seq>]. The intent seq is dynamic (clock.pid.n), so the exact-message legs pin
# the TEMPLATE around the seq instead of its value (#243: every daemon-composed wake
# carries its own seq; a message whose bracket is missing or malformed fails these
# legs — the expectation carries the placeholder, the substitution cannot produce it).
wk_seqnorm() {
  sed -E 's/\[seq=[^]]*\]/[seq=<seq>]/'
}
wk_kind_n() { # wk_kind_n KIND — the pending intents of one kind
  local n=0 f k
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    k=$(wk_get "$f" kind)
    [ "$k" = "$1" ] && n=$((n + 1))
  done < <(wklist)
  echo "$n"
}

# (b) interrupt: the pinned rc table + the inbox queue (ticket #163). The pty-listener
# fixtures that pinned the pts-paste channel are DELETED with it — a write to the pty
# SLAVE is output-direction (it renders on screen; the session's input queue never sees
# it), so the intent FILE is the delivery proof now: what a live session's extension
# consumes, asserted on the file, never on a screen.
lvintr() { # lvintr [DRY] MSG [ENV_KV ...] — run in the fixture repo; sets LV_RC/LV_LINE
  local dry=$1 msg=$2; shift 2
  local line rc
  local -a args=("$msg")
  [ "$dry" = 1 ] && args=(--dry-run "${args[@]}")
  line=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" "$@" bash "$plugin/scripts/multipi-interrupt.sh" "${args[@]}" 2>&1); rc=$?
  LV_RC=$rc; LV_LINE=$line
}
lvintr_raw() { # lvintr_raw ARGS... — exact argv (no message assembly); sets LV_RC/LV_LINE
  local line rc
  line=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-interrupt.sh" "$@" 2>&1); rc=$?
  LV_RC=$rc; LV_LINE=$line
}
rm -f "$lvstate/interrupts.log"
lvintr_raw ""
expect "interrupt rc 4: an empty message is refused" "4" "$LV_RC"
lvintr_raw
expect "interrupt rc 4: no message at all" "4" "$LV_RC"
lvintr_raw "a" "b"
expect "interrupt rc 4: two messages" "4" "$LV_RC"
rm -f "$LVSC"
lvintr 0 "msg"
expect "interrupt rc 5: no sidecar" "5" "$LV_RC"
mkstate ended 1000 0 0
lvintr 0 "msg"
expect "interrupt rc 5: state ended (nothing to queue into)" "5" "$LV_RC"
# The live-target queue: a dry-run verifies without writing; the real queue writes ONE
# intent ({kind: interrupt}, the message verbatim) — the observable a consuming session acts on.
rm -rf "$lvstate/wake-inbox"
mkstate active 1000 0 0
lvintr 1 "hello from interrupt"
expect "interrupt rc 0: a dry-run verifies it would queue" "0" "$LV_RC"
expect "interrupts.log: the dry-run is logged with dry=1" "1" "$(grep -cF 'dry=1' "$lvstate/interrupts.log" 2>/dev/null)"
expect "interrupt: the dry-run wrote NO intent" "0" "$(wk_n)"
lvintr 0 "hello from interrupt"
expect "interrupt rc 0: a real queue" "0" "$LV_RC"
expect "interrupt: exactly ONE intent queued" "1" "$(wk_n)"
INTFILE=$(wklist | sed -n 1p)
expect "interrupt: the intent carries the message verbatim" "hello from interrupt" "$(wk_get "$INTFILE" message)"
expect "interrupt: the intent's kind is interrupt" "interrupt" "$(wk_get "$INTFILE" kind)"
expect "interrupts.log: the real queue is logged with dry=0" "1" "$(grep -cF 'dry=0' "$lvstate/interrupts.log" 2>/dev/null)"
echo "$LV_LINE" | grep -qF "queued interrupt intent" && pass "interrupt: the queue announces the intent" || fail "queue announce: $LV_LINE"
# One line per event: a multiline + oversize message must stay ONE log line
# (flattened to spaces, capped at 4096 chars — the log's contract, pinned).
LV_BEFORE_LINES=$(wc -l <"$lvstate/interrupts.log")
LV_OVERRUN=$(printf 'x%.0s' $(seq 1 6000))
lvintr 1 "$(printf 'alpha\nbeta\tgamma\r\n%s' "$LV_OVERRUN")"
LV_AFTER_LINES=$(wc -l <"$lvstate/interrupts.log")
[ "$LV_AFTER_LINES" = "$((LV_BEFORE_LINES + 1))" ] && pass "interrupts.log: a multiline/oversize message appends exactly ONE line" || \
  fail "interrupts.log line growth: before=$LV_BEFORE_LINES after=$LV_AFTER_LINES"
tail -n1 "$lvstate/interrupts.log" | grep -qF "alpha beta gamma" && pass "interrupts.log: the message is flattened to a single line" || \
  fail "interrupts.log not flattened: $(tail -n1 "$lvstate/interrupts.log" | head -c 120)"
LV_MSGLEN=$(tail -n1 "$lvstate/interrupts.log" | sed 's/^.*msg=//' | wc -c)
[ "$LV_MSGLEN" -le 4097 ] && pass "interrupts.log: the message is capped at 4096 chars" || \
  fail "interrupts.log message too long: ${LV_MSGLEN} bytes"
# rc 6: NO LIVE SESSION TO TARGET — the sidecar's pid is dead and the registry names
# nothing live; the kill-and-resume fallback is printed and NO intent is written (the
# queue retries only when a live session exists — the pre-#163 channel pasted into a
# dead terminal's screen instead).
mkstate active 1000 0 0 "$DPID"
lvintr 0 "msg"
expect "interrupt rc 6: no live session to target" "6" "$LV_RC"
echo "$LV_LINE" | grep -qF "kill $DPID" && pass "interrupt rc 6 prints the kill-and-resume fallback (the pid named)" || fail "rc 6 fallback text: $LV_LINE"
expect "interrupt: the refused queue wrote NO intent" "1" "$(wk_n)"
rm -rf "$lvstate/wake-inbox"

# (c) watch one-shot: wake choice, BOTH dedupe axes, the wedge, the healthy no-op
# (all driven by the documented clock seam MULTIPI_WATCH_NOW_MS)
# Seam-name hygiene (round-3 fold 1): every MULTIPI_* token the script (and its pinned
# header) cites must be a REAL seam — the header once cited a phantom MULTIPI_TOOL_MS
# that operators and tests key off.
expect "watch script: every MULTIPI_* token cited is a real seam (no phantom names)" \
  "$(printf '%s\n' MULTIPI_APPROVE_NOW_MS MULTIPI_BOARD_CHILD_BOUND_MIN MULTIPI_STATUS_STALE_MS MULTIPI_WAKE_INBOX_GRACE_MS MULTIPI_WAKE_INBOX_TTL_MS MULTIPI_WATCH_BLOCKED_MS MULTIPI_WATCH_NOW_MS MULTIPI_WATCH_STALL_TICKS MULTIPI_WATCH_TOOL_MS MULTIPI_WATCH_UPGRADE_CAP_MS MULTIPI_WATCH_UPGRADE_STEP_MS | sort -u)" \
  "$(grep -oE 'MULTIPI_[A-Z0-9_]+' "$plugin/scripts/multipi-watch.sh" | sort -u)"
lvfresh
mkstate idle 1000 0 0
lvwatch
expect "watch rc 0: a healthy sidecar is a no-op" "0" "$LV_RC"
expect "watch log: the healthy no-op is recorded" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
[ "$(wk_n)" -gt 0 ] && fail "a healthy watch wrote a wake" || pass "a healthy watch wrote no wake"
lvfresh
mkstate active 1000 1 780000   # tool in flight 13 min — BEFORE the 45-min bound
LV_WAKE_OUT=$(lvwatch); rc=$LV_RC
expect "watch rc 0: a 13-min tool is woken (not left to the 45-min bound)" "0" "$LV_RC"
expect "watch: the exact WAKE line (the tool named, 13 min)" \
  "WAKE [seq=<seq>] (multipi-watch): devloop_gate has been in flight 13min. If it is wedged, say so and abort/retry; otherwise continue." \
  "$(wk_first_msg | wk_seqnorm)"
expect "watch log: the WAKE is recorded at the seam's clock" "1" "$(grep -c '^1000000000000 WAKE' "$wl" 2>/dev/null)"
TOOLINT=$(wklist | sed -n 1p)
expect "watch log: the intent is ledgered INBOX with its own seq (kind=tool)" "1" "$(grep -cF "INBOX kind=tool seq=$(wk_get "$TOOLINT" seq)" "$wl" 2>/dev/null)"
expect "watch: the sidecar's lastWakeSeq watermark moved to the woken seq" "1" "$(lvget lastWakeSeq)"
if [ "$(grep -c '^1000000000000 WAKE' "$wl" 2>/dev/null)" != "1" ] || [ "$(lvget lastWakeSeq)" != "1" ]; then
  ( echo "DIAG lvwatch-rc=$LV_RC out=$LV_WAKE_OUT"; echo "DIAG dir:"; ls -la "$lvstate" 2>&1; echo "DIAG wl-content:"; head -5 "$wl" 2>&1; echo "DIAG sidecar:"; cat "$LVSC" 2>&1; echo "DIAG DL_STATE probe:"; cd "$work/project" && env MULTIPI_HOME="$lvhome" bash -c ". '$plugin/scripts/lib/common.sh' && dl_load_config && echo DL_STATE=\$DL_STATE" 2>&1; ) >"$work/lv-diag.txt" 2>&1 || true
fi
lvwatch
expect "watch rc 0: re-checking the same tool.seq is a no-op" "0" "$LV_RC"
expect "watch dedupe: no second wake for the same seq" "1" "$(wk_n)"
expect "watch dedupe: the per-seq suppression is recorded with its reason" "1" "$(grep -cF ' SUPPRESSED:seq' "$wl" 2>/dev/null)"
mkstate active 1000 2 780000   # a NEW seq, but the last wake is < 3600 s (wall) old
lvwatch
expect "watch rc 0: a fresh seq inside the 3600 s wall window is still a no-op" "0" "$LV_RC"
expect "watch dedupe: the wall-clock axis suppresses it with its reason" "1" "$(grep -cF ' SUPPRESSED:recent' "$wl" 2>/dev/null)"
# Degraded bump (round-3 fold 3): a python3-less box (dead stub first on PATH — the
# established stub-idiom) must still deliver the wake with rc 0 and log the lost seq
# axis as BUMP-FAILED instead of dropping it silently. JSON parsing stays on jq.
LVPNOSTUB="$work/lv-nopy/bin"
mkdir -p "$LVPNOSTUB"
printf '#!/bin/sh\nexit 99\n' >"$LVPNOSTUB/python3"; chmod +x "$LVPNOSTUB/python3"
lvfresh
mkstate active 1000 4 780000
lvwatch PATH="$LVPNOSTUB:$PATH"
expect "watch rc 0: a failed lastWakeSeq bump does not fail the wake" "0" "$LV_RC"
expect "watch degraded bump: the wake intent still landed in the inbox" "1" "$(wk_kind_n tool)"
expect "watch log: the failed bump is logged as BUMP-FAILED (the degradation is visible)" "1" "$(grep -c ' BUMP-FAILED' "$wl" 2>/dev/null)"
expect "watch degraded bump: the watermark stayed put (the wall axis caps the damage)" "-1" "$(lvget lastWakeSeq)"
lvfresh
mkstate active 61000 0 0   # heartbeat 61 s old vs a 10 s stale bound (wedge threshold = 5x = 50 s)
lvwatch MULTIPI_STATUS_STALE_MS=10000
expect "watch rc 0: a 61 s-silent orchestrator (bound 10 s) gets the WEDGE wake" "0" "$LV_RC"
expect "watch: the exact WEDGE line (1 min, the recovery steps, the pid)" \
  "WEDGE SUSPECTED [seq=<seq>] (multipi-watch): no orchestrator heartbeat for 1min. Check scripts/multipi-status.sh; if dead, kill $LVPID and resume in a fresh session (step 0)." \
  "$(wk_first_msg | wk_seqnorm)"
lvfresh
mkstate active 61000 3 780000   # BOTH conditions true
lvwatch MULTIPI_STATUS_STALE_MS=10000
expect "watch: when both fire, the WEDGE (the stronger wake) is chosen" \
  "1" "$(wk_kind_n wedge)"
# #76 (the #67 canonical-form class, one consumer further in): a LEADING-ZERO seam value
# (08/09) passes int_or's all-digits gate but bash reads it as INVALID OCTAL — 09 died
# mid-check in $((stale * 5)) ("value too great for base"), 08 silently compared as the
# wrong number in the test builtin. The documented read: non-canonical decimal is
# GARBAGE → the documented DEFAULT, never bash's coincidental octal (09 as 9 ms would
# wedge a 61 s heartbeat; 08 read as a small number would wake a 1 min tool).
lvfresh
mkstate active 1000 5 60000   # tool in flight 1 min — healthy against the 12 min default
lvwatch MULTIPI_WATCH_TOOL_MS=08
expect "watch rc 0: MULTIPI_WATCH_TOOL_MS=08 does not corrupt the check (invalid octal)" "0" "$LV_RC"
expect "watch: 08 reads as the documented default (720000 ms) — the 1 min tool is HEALTHY" \
  "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
[ "$(wk_n)" -gt 0 ] && fail "a leading-zero tool bound woke anyway (08 was read as a tiny number)" \
  || pass "watch: a leading-zero tool bound fell back to the default (no wake)"
lvfresh
mkstate active 61000 0 0   # heartbeat 61 s old — healthy against the 10 min wedge threshold
lvwatch MULTIPI_STATUS_STALE_MS=09
expect "watch rc 0: MULTIPI_STATUS_STALE_MS=09 does not crash bash arithmetic (invalid octal)" "0" "$LV_RC"
expect "watch: 09 reads as the documented default (120000 ms) — the 61 s heartbeat is HEALTHY" \
  "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
[ "$(wk_n)" -gt 0 ] && fail "a leading-zero stale bound wedged anyway (09 was honoured as octal 9 ms)" \
  || pass "watch: a leading-zero stale bound fell back to the default (no wedge)"
# #78 (the #76 canonical-form class, second sibling gate): MULTIPI_WATCH_NOW_MS shares the
# hazard — "08" passes the all-digit gate, then $((now - hb)) crashes ("value too great
# for base") or reads as epoch 8 ms: EVERY heartbeat looks fresh, so a 200 s-silent
# orchestrator logs HEALTHY with the rc 0 success line hiding the corrupt clock. The
# issuing clock is the STRICT seam (spec §4: a wrong clock silently skews every
# comparison): a leading zero IS malformed → rc 4, never a silent corrupt clock.
lvfresh
mkstate active 200000 0 0
lvwatch MULTIPI_WATCH_NOW_MS=08
expect "watch rc 4: a leading-zero MULTIPI_WATCH_NOW_MS is refused (pre-fix '08' read as epoch 8 ms made the 200 s heartbeat look fresh)" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "MULTIPI_WATCH_NOW_MS" && pass "watch rc 4 names the offending seam" || fail "watch rc 4 line: $LV_LINE"
lvfresh
mkstate active 200000 0 0
lvwatch MULTIPI_WATCH_NOW_MS=09
expect "watch rc 4: MULTIPI_WATCH_NOW_MS=09 (invalid octal) is refused too — no mid-check arithmetic crash" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "value too great for base" && fail "the arithmetic crash noise leaked into the output" \
  || pass "watch rc 4 prints no 'value too great for base' crash noise"
lvfresh
mkstate active 200000 0 0
lvwatch MULTIPI_WATCH_NOW_MS=abc
expect "watch rc 4: a non-numeric MULTIPI_WATCH_NOW_MS is refused, not silently ignored (the seam's old exit ran inside \$() and never killed the check)" "4" "$LV_RC"
# #80 (the #78 review tail): the same over-named refusal — a decimal or a negative clock
# must get the shape-neutral line, seam name kept, no leading-zero blame.
lvwatch MULTIPI_WATCH_NOW_MS=1.5
expect "watch rc 4: a decimal MULTIPI_WATCH_NOW_MS is refused" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "MULTIPI_WATCH_NOW_MS must be a canonical decimal integer ms" && \
  pass "watch rc 4 (1.5): the refusal is shape-neutral (canonical decimal integer ms)" || \
  fail "watch rc 4 (1.5) line: $LV_LINE"
echo "$LV_LINE" | grep -qF "no leading zeros" && fail "watch rc 4 (1.5) blames a leading-zero typo a decimal is not" \
  || pass "watch rc 4 (1.5): no leading-zero blame for a decimal"
lvwatch MULTIPI_WATCH_NOW_MS=-1
expect "watch rc 4: a negative MULTIPI_WATCH_NOW_MS is refused" "4" "$LV_RC"
echo "$LV_LINE" | grep -qF "no leading zeros" && fail "watch rc 4 (-1) blames a leading-zero typo a negative is not" \
  || pass "watch rc 4 (-1): no leading-zero blame for a negative"
lvfresh
mkstate active 1000 0 0
lvwatch
expect "watch rc 0: after the refusals, a plain healthy check is a clean no-op (nothing poisoned)" "0" "$LV_RC"
rm -f "$LVSC"
lvwatch
expect "watch rc 5: no sidecar (the daemon self-idles)" "5" "$LV_RC"
lvfresh

# (c-z) zero-progress stall wake (ticket #157): the failure class the heartbeat and the
# tool-bound conditions both miss — the session is BUSY (a fresh heartbeat every tick) and
# no single tool is in flight long (each spin dies instantly), yet no loop-state artifact
# has moved. K consecutive such ticks (MULTIPI_WATCH_STALL_TICKS, canonical decimal,
# default 6, 0 = disabled, malformed ⇒ the silent default) wake the session once on the
# shared 3600 s wall axis; ANY triad miss resets the streak (an artifact mtime move — a
# child report landing among them — an over-bound child, a non-fresh heartbeat). The triad
# evaluates on ACTIVE ticks only — the sidecar's state is the authoritative busy/idle signal
# ("active" = a tool in flight): an idle session with an unchanged artifact set is the
# ordinary no-op (a HEALTHY line, never a stall), and an idle tick mid-spin FREEZES the
# streak (an intermittent idle sample must not reset an in-progress spin). The streak
# state is <state>/watch-stall.json (last observed artifact mtime + count, atomic;
# missing/corrupt ⇒ the baseline restarts).
stall_art() { # stall_art — create the loop-state artifacts, their mtimes pinned to NOW_ART (s)
  local f
  rm -rf "$lvstate/reports"
  rm -f "$lvstate/dispatch.json" "$lvstate/gate-last.txt" "$lvstate/train-green.txt"
  mkdir -p "$lvstate/reports"
  printf '{}' >"$lvstate/dispatch.json"
  printf 'result=green ts=%s detail= logdir=\n' "$LV_NOW" >"$lvstate/gate-last.txt"
  printf 'feat/x 1111111 2222222\n' >"$lvstate/train-green.txt"
  printf '# r1\n' >"$lvstate/reports/r1.md"
  NOW_ART=$((LV_NOW / 1000))
  for f in "$lvstate/dispatch.json" "$lvstate/gate-last.txt" "$lvstate/train-green.txt" "$lvstate/reports" "$lvstate/reports/r1.md"; do
    touch -d "@$NOW_ART" "$f"
  done
}
stallget() { # stallget FIELD — one field of the streak state file ("" when missing)
  if [ -z "${MULTIPI_NO_JQ:-}" ] && command -v jq >/dev/null 2>&1; then jq -r ".${1} // empty" "$lvstate/watch-stall.json" 2>/dev/null
  else python3 -I -c 'import json,sys
try:
    v=json.load(open(sys.argv[2])).get(sys.argv[1])
except Exception:
    v=""
print(v)' "$1" "$lvstate/watch-stall.json" 2>/dev/null; fi
}
sleep 300 & STPID=$!
sleep 0.2
LV_NOW=1000000000000
lvfresh; rm -f "$lvstate/watch-stall.json"
# The artifact baseline is set by the FIRST tick: a loop with state, but nothing moving.
stall_art
# A young in-flight child (1 min at the baseline; in bound for the whole section, 480 min).
printf '{"1":{"pid":%s,"role":"implementer","worktree":"/wt","startedAt":%s,"status":"running"}}\n' "$STPID" "$LV_NOW" >"$lvstate/dispatch.json"
touch -d "@$NOW_ART" "$lvstate/dispatch.json"
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall rc 0: the first tick establishes the artifact baseline (a healthy no-op)" "0" "$LV_RC"
expect "stall log: the baseline tick logs HEALTHY (the streak is zero)" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
expect "stall state: the baseline tick persists the artifact mtime and a zero streak" \
  "1000000000000 0" "$(printf '%s %s' "$(stallget artifactMs)" "$(stallget streak)")"
# No-move ticks: the streak accrues — no wake before K.
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall log: a no-move tick accrues streak 1 (below K — no wake)" "1" "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)"
[ "$(wk_n)" -gt 0 ] && fail "a wake fired below K ticks" || pass "stall: no wake below K ticks"
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall log: streak 2 accrues (still below K=3)" "1" "$(grep -cF ' STALL n=2' "$wl" 2>/dev/null)"
# K consecutive ticks: the stall is due — the exact wake line (ticks, last artifact move,
# children in flight; the singular "1 child" form pinned here).
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall rc 0: K consecutive no-move ticks wake the session" "0" "$LV_RC"
expect "stall: the exact wake line (3 ticks, artifact move 3m ago, a young child in flight)" \
  "ZERO-PROGRESS STALL [seq=<seq>] (multipi-watch): no loop state progress for 3 ticks — last artifact move 3m ago, 1 child in flight. If nothing is advancing, say so and break the stall (abort/retry or re-dispatch)." \
  "$(wk_first_msg | wk_seqnorm)"
expect "stall log: the delivered wake is ledgered as a WAKE line (the wall axis sees it)" \
  "1" "$(grep -cF ' WAKE stall ticks=3 kids=1' "$wl" 2>/dev/null)"
expect "stall: the wake does NOT bump the tool-seq axis (lastWakeSeq stays -1)" "-1" "$(lvget lastWakeSeq)"
# An artifact mtime move (dispatch.json touched — the child-report-landing shape) resets
# the streak: the accumulation restarts instead of continuing at n=4.
LV_NOW=$((LV_NOW + 60000))
touch -d "@$((LV_NOW / 1000))" "$lvstate/dispatch.json"
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall log: the reset tick is HEALTHY again (the streak does not continue at n=4)" "2" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
expect "stall: no second wake line (the reset restarted the accumulation)" "1" "$(wk_n)"
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall log: the restarted streak shows n=1 twice (it restarted, it did not continue)" "2" "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)"
expect "stall log: the restarted streak shows n=2 twice" "2" "$(grep -cF ' STALL n=2' "$wl" 2>/dev/null)"
# Third tick of the restarted streak: due AGAIN — but the 3600 s wall axis still holds
# (the last wake was 4 ticks * 60 s = 240 s ago).
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall log: a due repeat inside the 3600 s wall window is suppressed with its reason" \
  "1" "$(grep -cF ' STALL-SKIP recent ticks=3' "$wl" 2>/dev/null)"
expect "stall dedupe: the wall window held (still exactly one wake line)" "1" "$(wk_n)"
# Past the wall window: the still-progress-less streak wakes again — it reads 4, not 1:
# a suppression is NOT a reset.
LV_NOW=$((LV_NOW + 3600000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall: after the window the wake repeats (streak 4 — the count survived the suppression)" \
  "ZERO-PROGRESS STALL [seq=<seq>] (multipi-watch): no loop state progress for 4 ticks — last artifact move 1h3m ago, 1 child in flight. If nothing is advancing, say so and break the stall (abort/retry or re-dispatch)." \
  "$(wk_msgs | wk_seqnorm | tail -1)"
# An over-bound in-flight child blocks the triad (clause b): no accrual, no wake — a
# legitimately slow child never starts a streak.
LV_NOW=$((LV_NOW + 60000))
printf '{"2":{"pid":%s,"role":"implementer","worktree":"/wt","startedAt":%s,"status":"running"}}\n' "$STPID" "$((LV_NOW - 7200000))" >"$lvstate/dispatch.json"
touch -d "@$((LV_NOW / 1000))" "$lvstate/dispatch.json"
WK_PENDING=$(wk_n)          # the inbox accumulates: "no new wake" = the count stays flat
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2 MULTIPI_BOARD_CHILD_BOUND_MIN=1
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2 MULTIPI_BOARD_CHILD_BOUND_MIN=1
expect "stall: a child past its bound (2 h against a 1 min bound) queued no new wake" "$WK_PENDING" "$(wk_n)"
expect "stall: a second blocked tick accrues nothing (the STALL ledger did not grow)" "4" "$(grep -cF ' STALL n=' "$wl" 2>/dev/null)"
expect "stall state: a triad miss writes a zero streak (the artifact baseline still advanced)" "0" "$(stallget streak)"
# A non-fresh heartbeat is a triad miss: a WEDGE tick breaks the streak (dead/idle
# sessions are the existing conditions' business, not this one's).
lvfresh; rm -f "$lvstate/watch-stall.json"
stall_art   # no children in this cycle ({} dispatch)
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall: a clean baseline again (HEALTHY after the log and state were cleared)" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall log: one no-move tick accrues streak 1" "1" "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 60000 0 0   # heartbeat 60 s stale — past the 5 x 10 s wedge bound
lvwatch MULTIPI_STATUS_STALE_MS=10000 MULTIPI_WATCH_STALL_TICKS=2
expect "stall: the wedge tick is the WEDGE's business (the stronger wake wins the tick)" "1" "$(wk_kind_n wedge)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall log: after a wedge tick the streak restarts at n=1 (a non-fresh heartbeat is a miss)" "2" "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)"
expect "stall log: and never reached n=2 in this log (it would continue if un-reset)" "0" "$(grep -cF ' STALL n=2' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall log: the due repeat is suppressed by the shared wall axis (the WEDGE line started the window)" \
  "1" "$(grep -cF ' STALL-SKIP recent ticks=2' "$wl" 2>/dev/null)"
# A stall that cannot be delivered: no live session target → the existing rc 6 row, and
# the window does NOT start — the next tick retries into a live target.
lvfresh; rm -f "$lvstate/watch-stall.json"
stall_art
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2            # baseline
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2            # n=1
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0 "$DPID"          # a dead pid: no live session to target
lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall rc 6: a due stall with no live session target (the kill-and-resume fallback is printed)" "6" "$LV_RC"
expect "stall log: the undelivered stall is logged (the window does NOT start)" \
  "1" "$(grep -cF ' STALL-NO-TARGET ticks=2' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall: the retry delivers once a target returns (streak 3 — no restart)" \
  "ZERO-PROGRESS STALL [seq=<seq>] (multipi-watch): no loop state progress for 3 ticks — last artifact move 4m ago, 0 children in flight. If nothing is advancing, say so and break the stall (abort/retry or re-dispatch)." \
  "$(wk_first_msg | wk_seqnorm)"
# The #133 interaction: the triad evaluates only on ACTIVE ticks. The sidecar's state is
# the authoritative busy/idle signal ("active" = a tool in flight; the report no-op
# fixtures are idle). An idle session with an unchanged artifact set is the ordinary no-op
# (a HEALTHY line — the acked-report tick must stay visible as healthy), never a stall,
# and an idle tick mid-spin freezes the streak (intermittent idle samples must not reset
# an in-progress spin).
LV_NOW=$((LV_NOW + 60000))
mkstate idle 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=6
expect "stall: an idle tick with an unchanged artifact set is the ordinary no-op (#133's acked-report shape — HEALTHY, no accrual)" "2" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
expect "stall state: an idle tick neither advances nor resets the streak (keeps 3)" "3" "$(stallget streak)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=6
expect "stall: the next active tick continues the frozen streak (n=4 — not a fresh baseline)" "1" "$(grep -cF ' STALL n=4' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000))
mkstate idle 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=6
expect "stall: an idle tick mid-spin freezes the streak (HEALTHY — a healthy no-op stays visible)" "3" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
expect "stall state: the frozen streak survived the idle tick (4)" "4" "$(stallget streak)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=6
expect "stall: the next active tick continues past the freeze (n=5)" "1" "$(grep -cF ' STALL n=5' "$wl" 2>/dev/null)"
# Seam posture: 0 disables the wake (the streak still accrues); a malformed value falls
# back to the default 6 SILENTLY (the runtime-threshold posture — no rc 4, unlike status).
lvfresh; rm -f "$lvstate/watch-stall.json"
stall_art
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=0            # baseline
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=0            # n=1
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=0            # n=2
[ "$(wk_n)" -gt 0 ] && fail "K=0 fired the wake (0 disables it)" || pass "stall: K=0 disables the wake"
expect "stall log: with K=0 the streak accrues but never fires" "2" "$(grep -cF ' STALL n=' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=abc
expect "stall rc 0: a malformed MULTIPI_WATCH_STALL_TICKS is not refused (silent default 6)" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "a malformed K fired the wake (tick 4 against the default 6)" || pass "stall: a malformed K accrues far below the default (no wake at tick 4)"
expect "stall log: the malformed K accrues at the default pace (streak 3)" "1" "$(grep -cF ' STALL n=3' "$wl" 2>/dev/null)"
# A missing or corrupt streak state soft-reads as fresh: the baseline restarts, no crash.
rm -f "$lvstate/watch-stall.json"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall: a missing streak file restarts the baseline (HEALTHY, rc 0)" "2" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
printf 'not a streak state{\n' >"$lvstate/watch-stall.json"
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2
expect "stall: a corrupt streak file soft-reads as fresh (HEALTHY, rc 0)" "3" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
# The same-class latent crash in the SAFETY-wake tail (the pre-#163 channel's unbound-var
# rc-1 crash): an undeliverable wake must be the honest rc 6 with the fallback printed.
LV_NOW=$((LV_NOW + 60000))
mkstate active 1000 9 780000 "$DPID"   # a 13-min tool: the WAKE is due — dead target
lvwatch
expect "wake rc 6: a safety wake with no live session target is the honest rc 6 (not a crash)" "6" "$LV_RC"
expect "wake log: the safety no-target is ledgered (NOTARGET)" "1" "$(grep -cF ' NOTARGET' "$wl" 2>/dev/null)"
# The #166 phantom child: a pid:0 dispatch entry (spawn hiccup, hand-edited state, a
# crashed-spawn record) must never count as a live child. `kill -0 0` tests the CALLER'S
# own process group and answers "alive", so pre-fix the phantom classified ALIVE forever:
# the stall triad's clause (b) — every in-flight child within its bound — was blocked
# indefinitely (the phantom can never be "done"), and the board rendered a child that does
# not exist. lv_pid_alive (the single bash probe, mirroring the extension's isAlive in
# extension/src/state.ts) now refuses pid <= 0 WITHOUT probing; every reader classifies
# such an entry terminal — exactly like a dead-pid running entry.
# (1) The probe itself: a non-positive / non-canonical pid is DEAD, never probed (a
# regression here misclassifies at EVERY reader at once: watch children, triad, board,
# status, the daemon pidfile sweep).
( . "$plugin/scripts/lib/liveness.sh"
  out=""
  for bad in 0 00 -1 abc; do
    if lv_pid_alive "$bad"; then out="$out alive:$bad"; else out="$out dead:$bad"; fi
  done
  echo "${out# }" ) >"$work/lv166probe" 2>/dev/null
expect "lv_pid_alive: pid <= 0 (and non-canonical) reads DEAD, never probed — kill -0 0 is the caller's own process group" \
  "dead:0 dead:00 dead:-1 dead:abc" "$(cat "$work/lv166probe")"
# (2) The watcher: a stale pid:0 entry past the child bound is terminal — the triad hits
# and accrues (pre-fix the over-bound phantom missed clause (b) every tick), and the wake
# counts it as NOT in flight (kids=0).
lvfresh; rm -f "$lvstate/watch-stall.json"
stall_art
printf '{"9":{"pid":0,"role":"implementer","worktree":"/wt","startedAt":%s,"status":"running"}}\n' \
  "$((LV_NOW - 7200000))" >"$lvstate/dispatch.json"   # 2h old: past ANY bound
touch -d "@$((LV_NOW / 1000))" "$lvstate/dispatch.json"
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2 MULTIPI_BOARD_CHILD_BOUND_MIN=1   # baseline
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2 MULTIPI_BOARD_CHILD_BOUND_MIN=1   # n=1
expect "stall log: a pid:0 entry past its bound is not an in-flight child — the triad hits (STALL n=1, the phantom never blocked clause b)" \
  "1" "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)"
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=2 MULTIPI_BOARD_CHILD_BOUND_MIN=1   # n=2 → the wake
expect "stall: the wake's child count excludes the pid:0 phantom (0 children in flight)" \
  "ZERO-PROGRESS STALL [seq=<seq>] (multipi-watch): no loop state progress for 2 ticks — last artifact move 3m ago, 0 children in flight. If nothing is advancing, say so and break the stall (abort/retry or re-dispatch)." \
  "$(wk_first_msg | wk_seqnorm)"
expect "stall log: the delivered wake ledger the phantom as terminal (kids=0)" "1" "$(grep -cF ' WAKE stall ticks=2 kids=0' "$wl" 2>/dev/null)"
# Cleanup: leave the state exactly as this section found it (later sections key off it).
kill "$STPID" 2>/dev/null || true
rm -f "$lvstate/watch-stall.json" "$lvstate/dispatch.json" "$lvstate/gate-last.txt" "$lvstate/train-green.txt"
rm -rf "$lvstate/reports"
lvfresh
# --- end (c-z) zero-progress stall section ---

# (c-z2) gate-leg logs join the artifact set (ticket #249): a synchronous gate run writes
# logs/train-<leg>.log leg by leg — during a 7-10 min gate window those were the ONLY
# moving artifacts, the triad could not see them, and EVERY train's gate window false-fired
# the stall wake against a loop that was verifiably working. A fresh train-*.log mtime
# between ticks resets the streak like any other artifact move; a quiet logs/ dir changes
# nothing (a genuine stall still fires); only the train-*.log pattern counts (an unrelated
# write under logs/ never masks a real stall).
lvfresh; rm -f "$lvstate/watch-stall.json"
stall_art
mkdir -p "$lvstate/logs"
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3            # baseline (a logs dir exists, still quiet)
expect "stall(#249): the baseline tick with a quiet logs dir is HEALTHY" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
# The gate's shape: between ticks a leg log lands with a fresh mtime — the streak resets
# (pre-fix the triad saw no artifact move and accrued STALL n=1 against a working gate).
LV_NOW=$((LV_NOW + 60000))
printf 'unit leg output\n' >"$lvstate/logs/train-unit.log"
touch -d "@$((LV_NOW / 1000))" "$lvstate/logs/train-unit.log"
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall(#249): a fresh gate leg log write resets the streak (the #249 false-fire shape)" "0" "$(stallget streak)"
expect "stall(#249): the log-write tick logs no STALL accrual (a working gate is not a stall)" "0" "$(grep -cF ' STALL n=' "$wl" 2>/dev/null)"
# A quiet logs dir suppresses nothing: the gate goes silent for K ticks and the genuine
# stall still fires (the fix widens the evidence, it never exempts the window).
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3            # n=1
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3            # n=2
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3            # n=3 → due (the train log is 3 min old)
expect "stall(#249): a quiet logs dir does not suppress the genuine stall (K ticks, the wake fires)" "1" "$(wk_n)"
# The seq provenance (#243) brackets the kind label with [seq=<ms>.<frac>.<counter>].
# Pin its presence AND numeric shape: a missing or malformed bracket fails this leg —
# the stall surface's second guard of #243's refuse-unprovenanced-wake contract.
expect "stall(#249): the wake line reads 3 ticks — the log-write reset restarted the count" \
  "ZERO-PROGRESS STALL [seq=<digits>.<digits>.<digits>] (multipi-watch): no loop state progress for 3 ticks — last artifact move 3m ago, 0 children in flight. If nothing is advancing, say so and break the stall (abort/retry or re-dispatch)." \
  "$(wk_first_msg | sed -E 's/\[seq=[0-9]+\.[0-9]+\.[0-9]+\]/[seq=<digits>.<digits>.<digits>]/')"
# The boundary: ONLY the train-*.log pattern joins the set. A fresh unrelated file under
# logs/ (a judge log, a stray) does NOT reset the streak — widening to all of logs/ would
# let unrelated writes mask a real zero-progress spin.
lvfresh; rm -f "$lvstate/watch-stall.json"
stall_art
mkdir -p "$lvstate/logs"
LV_NOW=$((LV_NOW + 60000)); mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3            # baseline
LV_NOW=$((LV_NOW + 60000))
touch -d "@$((LV_NOW / 1000))" "$lvstate/logs/judge.log"
mkstate active 1000 0 0
lvwatch MULTIPI_WATCH_STALL_TICKS=3
expect "stall(#249): an unrelated (non train-*.log) write does NOT reset the streak" "1" "$(stallget streak)"
expect "stall(#249): the no-move tick after the unrelated write still accrues (STALL n=1)" "1" "$(grep -cF ' STALL n=1' "$wl" 2>/dev/null)"
# Cleanup: leave the state exactly as this section found it.
rm -rf "$lvstate/logs"
rm -f "$lvstate/watch-stall.json" "$lvstate/dispatch.json" "$lvstate/gate-last.txt" "$lvstate/train-green.txt"
rm -rf "$lvstate/reports"
lvfresh
# --- end (c-z2) gate-leg logs section ---

# (c-r) report-landing wake (ticket #133, fire-and-poll): a child entry that turned
# terminal (done/crashed/interrupted) with an UNCOLLECTED report injects exactly one wake
# per report; a second tick injects none (the per-report ledger in the watch log, the same
# pattern as the BLOCKED n= axis); a report already acked by the extension's seen ledger
# (the orchestrator collected it) never wakes. The rc table is untouched (0/6).
LV_NOW=1000000000000
plant_report_entry() { # plant_report_entry KEY ROLE STATUS — one terminal, uncollected entry
  printf '{"%s":{"pid":1,"role":"%s","branch":"feat/9-x","worktree":"/wt","startedAt":999900000000,"status":"%s","endedAt":999999000000,"report":"STATUS: DONE"}}\n' "$1" "$2" "$3" >"$lvstate/dispatch.json"
  rm -f "$lvstate/reconcile-seen.json"
}
lvfresh
mkstate idle 1000 0 0
plant_report_entry 42 implementer "done"
lvwatch
expect "watch rc 0: an uncollected terminal report wakes the session" "0" "$LV_RC"
expect "watch: the exact REPORT LANDED line (numeric key, role, status, the collect instruction)" \
  "REPORT LANDED [seq=<seq>] (multipi-watch): #42 implementer -> done (landed 16m ago) — run devloop_status to collect it (act in this turn)." \
  "$(wk_first_msg | wk_seqnorm)"
expect "watch log: the delivered report wake is ledgered per key+generation" "1" "$(grep -cF 'REPORT n=42 t=999999000000' "$wl" 2>/dev/null)"
lvwatch
expect "watch dedupe: the second tick injects NOTHING for the same report" "1" "$(wk_n)"
expect "watch dedupe: the suppressed repeat is logged with its reason" "1" "$(grep -cF 'REPORT-SKIP n=42 seen' "$wl" 2>/dev/null)"
# The ack ledger (reconcile-seen.json) is the extension's cursor: an acked generation never wakes.
printf '{"42":999999000000}\n' >"$lvstate/reconcile-seen.json"
lvfresh
mkstate idle 1000 0 0
lvwatch
expect "watch: an acked (collected) report is a healthy no-op" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
[ "$(wk_n)" -gt 0 ] && fail "an acked report woke anyway" || pass "watch: the acked report woke nothing"
# (c-r gen, ticket #252 AC2): the dedupe axis is per GENERATION, not per key. A genuinely
# new generation — a later round's endedAt on the same key — wakes exactly once. The pin
# guards the mirror regression: a key-only dedupe would swallow a new round's report.
lvfresh
mkstate idle 1000 0 0
plant_report_entry 51 implementer "done"
lvwatch
expect "gen(#252): the first round's landing wakes once" "1" "$(wk_kind_n report)"
expect "gen(#252): the marker carries the generation" "1" "$(grep -cF 'REPORT n=51 t=999999000000' "$wl" 2>/dev/null)"
# The next round on the SAME key: the entry rewritten by the dispatch, a NEW endedAt.
printf '{"51":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999900000,"status":"done","endedAt":999999940000,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
lvwatch
expect "gen(#252): the NEW generation wakes exactly once (per-generation dedupe, not per-key)" "2" "$(wk_kind_n report)"
expect "gen(#252): the new marker carries the NEW generation" "1" "$(grep -cF 'REPORT n=51 t=999999940000' "$wl" 2>/dev/null)"
lvwatch
expect "gen(#252): a third tick queues nothing more" "2" "$(wk_n)"
# (c-r overwrite, ticket #252 AC3): the report FILE is replaced between rounds — the same
# filename, new content — and the entry is rewritten by the next dispatch. The OLD
# generation cannot wake after the NEW round is dispatched: a running entry is no report,
# and the old generation is gone from the state. The NEW generation's landing wakes once.
lvfresh
mkdir -p "$lvstate/reports"
printf 'round one content\n' >"$lvstate/reports/243.md"
printf '{"243":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999900000000,"status":"done","endedAt":999999000000,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
rm -f "$lvstate/reconcile-seen.json"
mkstate idle 1000 0 0
# The next round is dispatched BEFORE any watch tick sees the old generation.
printf 'round two content\n' >"$lvstate/reports/243.md"
printf '{"243":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999950000,"status":"running"}}\n' >"$lvstate/dispatch.json"
lvwatch
expect "overwrite(#252): the OLD generation cannot wake after the NEW round is dispatched" "0" "$(wk_kind_n report)"
expect "overwrite(#252): no REPORT marker for the old generation is ledgered" "0" "$(grep -c 'REPORT n=243 ' "$wl" 2>/dev/null)"
# Round two lands: the NEW generation's own wake — once, on the NEW generation's marker.
printf '{"243":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999950000,"status":"done","endedAt":999999990000,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
lvwatch
expect "overwrite(#252): the NEW generation's landing wakes once" "1" "$(wk_kind_n report)"
expect "overwrite(#252): the marker carries the NEW generation" "1" "$(grep -cF 'REPORT n=243 t=999999990000' "$wl" 2>/dev/null)"
lvwatch
expect "overwrite(#252): a repeat tick queues nothing more" "1" "$(wk_n)"
# Leave the section as the next leg expects: no dispatch state, no ledger, no reports.
rm -rf "$lvstate/reports"
rm -f "$lvstate/dispatch.json" "$lvstate/reconcile-seen.json"
lvfresh
# Non-numeric keys name plainly (the late-report surface's own rule, mirrored in the wake).
lvfresh
mkstate idle 1000 0 0
plant_report_entry review-42 code-reviewer crashed
lvwatch
expect "watch: a non-numeric key names plainly (no ticket-number prefix)" \
  "REPORT LANDED [seq=<seq>] (multipi-watch): review-42 code-reviewer -> crashed (landed 16m ago) — run devloop_status to collect it (act in this turn)." \
  "$(wk_first_msg | wk_seqnorm)"
# (c-r provenance, #243): seq self-attestation. The composed wake embeds the intent's
# OWN seq ([seq=<seq>] right after the kind label), and the embedded seq must equal the
# intent file's seq (the <seq>-<kind>.json filename) AND the INBOX ledger line's seq —
# the three-way agreement that lets a collector reject an unprovenanced wake (a seq
# that is absent or matches no consumed intent) without trusting the text at all.
lvfresh
mkstate idle 1000 0 0
plant_report_entry 45 implementer "done"
lvwatch
PROVF=$(wklist | sed -n 1p)
PROVEMB=$(wk_first_msg | sed -nE 's/.*\[seq=([^]]*)\].*/\1/p')
PROVFILE=$(basename "$PROVF" .json); PROVFILE=${PROVFILE%-report}
expect "watch: the REPORT LANDED wake embeds its intent seq (the seq-carrying template)" \
  "REPORT LANDED [seq=<seq>] (multipi-watch): #45 implementer -> done (landed 16m ago) — run devloop_status to collect it (act in this turn)." \
  "$(wk_first_msg | wk_seqnorm)"
expect "watch: the embedded seq equals the intent file's seq (filename <seq>-<kind>.json)" \
  "$PROVFILE" "$PROVEMB"
expect "watch: the embedded seq equals the INBOX ledger's seq (the three-way agreement)" \
  "1" "$(awk -v s="$PROVEMB" '$2 == "INBOX" && $3 == "kind=report" && $4 == "seq=" s' "$wl" 2>/dev/null | wc -l)"
# (c-r echo, ticket #252): the landed-age token self-identifies a deferred wake. The wall
# axis can defer a report wake past the moment the orchestrator already collected the report
# by direct read — the generation stays unbooked, the wake fires late. The text names the
# generation's age, so the receiver needs no forensic step to tell echo from fresh.
lvfresh
mkstate idle 1000 0 0
plant_report_entry 46 implementer "done"
lvwatch
expect "echo(#252): the wake names the generation's landed age (16m — the fixture's gap)" \
  "1" "$(wk_first_msg | grep -cF '(landed 16m ago)')"
# The age tracks the generation, not a constant: a 2h-old generation names 2h0m.
lvfresh
printf '{"47":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999992800000,"status":"done","endedAt":999992800000,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
rm -f "$lvstate/reconcile-seen.json"
mkstate idle 1000 0 0
lvwatch
expect "echo(#252): a 2h-old generation names its age — echo and fresh are told apart from the text alone" \
  "1" "$(wk_first_msg | grep -cF '(landed 2h0m ago)')"
# (c-r float, #252): a hand-built entry with a FLOAT endedAt — real writers store integer ms.
# The jq reader floors it, the integer generation contract both readers share. The age
# arithmetic stays integer, and the ledger marker is the integer generation.
lvfresh
mkstate idle 1000 0 0
printf '{"52":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999000000.5,"status":"done","endedAt":999999000000.7,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
rm -f "$lvstate/reconcile-seen.json"
lvwatch
expect "float(#252): the float-ended entry wakes once, ledgered on the INTEGER generation" \
  "1" "$(awk '$2 == "REPORT" && $3 == "n=52" && $4 == "t=999999000000"' "$wl" 2>/dev/null | wc -l)"
lvwatch
expect "float(#252): the repeat is suppressed (the integer marker matches the scan)" \
  "1" "$(grep -cF 'REPORT-SKIP n=52 seen' "$wl" 2>/dev/null)"
lvfresh
# (c-r ack, ticket #252): the bookable direct-read ack. A report collected OUTSIDE
# devloop_status (read directly) leaves its generation unbooked — the wake condition keeps
# seeing it uncollected. multipi-ack.sh <key> books the entry's CURRENT terminal generation
# into the seen ledger: the next watch tick sees it collected, and no echo wake fires.
lvack() { # lvack KEY... — the ack script in the fixture repo; sets LV_RC/LV_LINE
  local line rc
  line=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-ack.sh" "$@" 2>&1); rc=$?
  LV_RC=$rc; LV_LINE=$line
}
lvfresh
mkstate idle 1000 0 0
plant_report_entry 48 implementer "done"
lvack 48
expect "ack(#252): rc 0 books the entry's current terminal generation" "0" "$LV_RC"
expect "ack(#252): the seen ledger carries the booked generation" "999999000000" "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$lvstate/reconcile-seen.json" 48)"
lvwatch
expect "ack(#252): a booked generation never wakes (collected outside the status path)" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
[ "$(wk_n)" -gt 0 ] && fail "ack(#252): the booked report woke anyway" || pass "ack(#252): the booked report woke nothing"
# Idempotent: a second ack rewrites nothing (the write-only-on-change discipline).
lvack 48
expect "ack(#252): a second ack is rc 0 (idempotent)" "0" "$LV_RC"
expect "ack(#252): the ledger is unchanged" "999999000000" "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$lvstate/reconcile-seen.json" 48)"
# Refusals: an unknown key, a running entry, a corrupt seen ledger (never rewrite it —
# other bookings would be lost), a missing dispatch state. All rc 2, nothing half-written.
lvack 99
expect "ack(#252): an unknown key refuses (rc 2)" "2" "$LV_RC"
echo "$LV_LINE" | grep -qF "99" && pass "ack(#252): the refusal names the key" || fail "ack(#252) refusal line: $LV_LINE"
expect "ack(#252): the unknown key books nothing" "0" "$(grep -c '\"99\"' "$lvstate/reconcile-seen.json" 2>/dev/null)"
printf '{"50":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999000000,"status":"running"}}\n' >"$lvstate/dispatch.json"
lvack 50
expect "ack(#252): a running entry refuses (rc 2)" "2" "$LV_RC"
echo "$LV_LINE" | grep -qFi "running" && pass "ack(#252): the refusal says still running" || fail "ack(#252) running line: $LV_LINE"
plant_report_entry 48 implementer "done"
printf 'not json\n' >"$lvstate/reconcile-seen.json"
lvack 48
expect "ack(#252): a corrupt seen ledger refuses (rc 2 — other bookings must not be lost)" "2" "$LV_RC"
expect "ack(#252): the corrupt ledger is left untouched" "not json" "$(cat "$lvstate/reconcile-seen.json")"
expect "ack(#252): the refusal releases the ledger lock (the next ack is not wedged)" "0" "$([ -f "$lvstate/reconcile-seen.json.lock" ] && echo 1 || echo 0)"
rm -f "$lvstate/dispatch.json"
lvack 48
expect "ack(#252): a missing dispatch state refuses (rc 2)" "2" "$LV_RC"
rm -f "$lvstate/dispatch.json" "$lvstate/reconcile-seen.json"
lvfresh
# (c-r ack-null, ticket #252 fold 2): endedAt PRESENT BUT NULL. The jq reader's // chain
# and the ack's own fallback both land on startedAt — the legacy terminalTime rule. The
# ack must book startedAt, never 0: a 0 booking is an echo no ack can ever suppress.
printf '{"66":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999000000,"status":"done","endedAt":null,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
lvack 66
expect "ack(#252): a NULL endedAt books the startedAt generation (never 0)" "0" "$LV_RC"
expect "ack(#252): the ledger holds the startedAt generation" "999999000000" "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$lvstate/reconcile-seen.json" 66)"
# (c-r acklock, ticket #252 fold 2): the ack's ledger merge takes the extension's OWN
# lock — reconcile-seen.json.lock, the O_EXCL lock ackTerminals serialises through
# (state.ts lockedJson). The threat model is the extension's own comment: parallel
# sessions. A concurrent devloop_status ack and this CLI ack must not interleave into a
# lost booking. Fixture: the lock is PLANTED (held by "another writer"). The ack must
# write NOTHING while it is held, book once it clears (bounded retries), and release
# its own lock. Pre-fix the ack ignored the lock and booked instantly.
lvfresh
mkstate idle 1000 0 0
plant_report_entry 67 implementer "done"
printf '999999\n' >"$lvstate/reconcile-seen.json.lock"
(cd "$work/project" && env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-ack.sh" 67) >"$work/.acklock.out" 2>&1 &
acklock_bg=$!
sleep 0.5
expect "acklock(#252): the ack writes nothing while another writer holds the lock" "0" "$([ -f "$lvstate/reconcile-seen.json" ] && echo 1 || echo 0)"
rm -f "$lvstate/reconcile-seen.json.lock"
wait "$acklock_bg"; acklock_rc=$?
expect "acklock(#252): the ack books once the lock clears (bounded retries)" "0" "$acklock_rc"
expect "acklock(#252): the booked generation is on the ledger" "999999000000" "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2]))' "$lvstate/reconcile-seen.json" 67)"
expect "acklock(#252): the ack released its own lock (the next ack is not wedged)" "0" "$([ -f "$lvstate/reconcile-seen.json.lock" ] && echo 1 || echo 0)"
# Exhaustion: the lock stays held past the 10 s window — the ack dies rc 2 (the
# unbookable family; nothing half-written) and never deletes a lock it does not hold.
# The 30 s timeout is the hang guard: a broken retry loop fails rc 124, it never wedges.
printf '999999\n' >"$lvstate/reconcile-seen.json.lock"
rm -f "$lvstate/reconcile-seen.json"
acklock_line=$(cd "$work/project" && env MULTIPI_HOME="$lvhome" timeout 30 bash "$plugin/scripts/multipi-ack.sh" 67 2>&1); acklock_ex=$?
expect "acklock(#252): a lock held past the window refuses (rc 2 — unbookable, bounded)" "2" "$acklock_ex"
expect "acklock(#252): the refusal wrote no ledger" "0" "$([ -f "$lvstate/reconcile-seen.json" ] && echo 1 || echo 0)"
expect "acklock(#252): the held lock survives the refusal (it is not ours to delete)" "1" "$([ -f "$lvstate/reconcile-seen.json.lock" ] && echo 1 || echo 0)"
echo "$acklock_line" | grep -qiF "lock" && pass "acklock(#252): the refusal names the lock" || fail "acklock lock line: $acklock_line"
rm -f "$lvstate/reconcile-seen.json.lock"
lvfresh
# (c-r parity, ticket #252 fold): the reader-parity matrix. report_scan has TWO
# implementations — jq, and the python3 fallback that MULTIPI_NO_JQ=1 forces (the documented
# seam) — and they must agree cell for cell:
#   (1) healthy integer state — the ledger books the entry's generation: a healthy no-op;
#   (2) the r1 float fixture — endedAt 999999000000.7 booked by the ack as 999999000000.
#       Pre-fix the python reader compared the RAW value: the booked generation stayed
#       invisible and the echo survived under MULTIPI_NO_JQ=1 (r1 SHOULD FIX 1);
#   (3) the r1 corrupt-ledger fixture — pre-fix the python path woke EVERY terminal while
#       the jq path read silent, inverting the ticket's goal on jq-less boxes (SHOULD FIX 2);
#   (4) a genuinely unbooked NEW generation — the ledger holds an OLDER generation; the
#       newer round must still wake once, on the integer marker, on BOTH readers: the
#       parity fix must never swallow a real echo;
#   (5) the r2 null-endedAt fixture — endedAt PRESENT BUT NULL, startedAt booked. jq's //
#       chain falls back to startedAt; pre-fix the python reader scored present-but-null
#       as 0 and woke EVERY tick — no ack could ever suppress it (r2 SHOULD FIX 1);
#   (6) the #269 unreadable-ledger fixture — a BOOKED ledger chmod 000: present but
#       cat-refused. Pre-fix the jq `|| printf '{}'` fallback read it as an EMPTY ledger
#       and woke every terminal while python stayed silent. Post-fix BOTH read NO REPORTS
#       (the jq pipe feeds jq empty stdin: rc 0, zero lines). The fixture chmods a
#       SCRATCH ledger and restores its mode before cleanup. A runner that defeats
#       mode 000 (root) reads the file anyway. The leg would pin cell (1)'s outcome
#       twice. It SKIPs loudly instead (review-269 SF);
#   (7) the #269 parseable non-object fixture — a JSON-array ledger folds to {} on BOTH
#       readers: every terminal is due. The fold is parity, not silence; the pin guards
#       the documented stance.
# Structure: one fixture block per reader (jq, then MULTIPI_NO_JQ=1), eight expects each.
# The unreadable leg SKIPs loudly on a runner that reads mode 000.
lvwatch_rd() { # lvwatch_rd READER — one watch tick on the named reader (jq|py)
  if [ "$1" = py ]; then lvwatch MULTIPI_NO_JQ=1; else lvwatch; fi
}
for rd in jq py; do
  # (1) healthy integer state: the booked generation matches the scan — no wake.
  lvfresh
  mkstate idle 1000 0 0
  plant_report_entry 61 implementer "done"
  printf '{"61":999999000000}\n' >"$lvstate/reconcile-seen.json"
  lvwatch_rd "$rd"
  expect "parity($rd): a booked integer generation is a healthy no-op" "0" "$(wk_kind_n report)"
  # (2) the float generation booked by the ack: floor first, then compare — no echo.
  lvfresh
  mkstate idle 1000 0 0
  printf '{"52":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999900000000,"status":"done","endedAt":999999000000.7,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
  printf '{"52":999999000000}\n' >"$lvstate/reconcile-seen.json"
  lvwatch_rd "$rd"
  expect "parity($rd): the acked FLOAT generation stays invisible (no echo)" "0" "$(wk_kind_n report)"
  # (3) the corrupt ledger: BOTH readers read NO REPORTS — never every terminal at once.
  lvfresh
  mkstate idle 1000 0 0
  plant_report_entry 63 implementer "done"
  printf 'not json\n' >"$lvstate/reconcile-seen.json"
  lvwatch_rd "$rd"
  expect "parity($rd): a corrupt ledger reads NO REPORTS (healthy, not an inversion)" "0" "$(wk_kind_n report)"
  # (4) the unbooked NEW generation: still wakes, once, on the integer marker.
  lvfresh
  mkstate idle 1000 0 0
  printf '{"64":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999000000,"status":"done","endedAt":999999940000,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
  printf '{"64":999999000000}\n' >"$lvstate/reconcile-seen.json"
  lvwatch_rd "$rd"
  expect "parity($rd): the unbooked NEW generation still wakes once" "1" "$(wk_kind_n report)"
  expect "parity($rd): the wake carries the integer generation marker" "1" "$(awk '$2 == "REPORT" && $3 == "n=64" && $4 == "t=999999940000"' "$wl" 2>/dev/null | wc -l)"
  # (5) the r2 null-endedAt fixture: the booked startedAt generation stays invisible.
  lvfresh
  mkstate idle 1000 0 0
  printf '{"65":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999999000000,"status":"done","endedAt":null,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
  printf '{"65":999999000000}\n' >"$lvstate/reconcile-seen.json"
  lvwatch_rd "$rd"
  expect "parity($rd): a NULL endedAt with the startedAt booked stays invisible (no echo)" "0" "$(wk_kind_n report)"
  # (6) the unreadable ledger: present but cat-refused (chmod 000) — NO REPORTS on both.
  #     The guard probes cat itself. A runner that defeats mode 000 (root) reads the file
  #     anyway, and the leg would pin cell (1)'s outcome twice — the jq regression could
  #     never go red. Such a runner SKIPs the leg loudly instead (review-269 SF).
  lvfresh
  mkstate idle 1000 0 0
  plant_report_entry 71 implementer "done"
  printf '{"71":999999000000}\n' >"$lvstate/reconcile-seen.json"
  chmod 000 "$lvstate/reconcile-seen.json"
  if cat "$lvstate/reconcile-seen.json" >/dev/null 2>&1; then
    echo "SKIP the unreadable-ledger leg ($rd): a mode-000 file reads here (uid $(id -u)); the pin cannot go red"
  else
    lvwatch_rd "$rd"
    expect "parity($rd): a PRESENT-UNREADABLE ledger reads NO REPORTS (never every terminal)" "0" "$(wk_kind_n report)"
  fi
  chmod 600 "$lvstate/reconcile-seen.json"
  # (7) the parseable non-object ledger: a stray JSON array folds to {} — every terminal
  # due, once, on both readers (the documented fold, pinned).
  lvfresh
  mkstate idle 1000 0 0
  plant_report_entry 72 implementer "done"
  printf '[1,2]\n' >"$lvstate/reconcile-seen.json"
  lvwatch_rd "$rd"
  expect "parity($rd): a parseable NON-OBJECT ledger folds to {} — every terminal due once" "1" "$(wk_kind_n report)"
done
rm -f "$lvstate/dispatch.json" "$lvstate/reconcile-seen.json"
lvfresh
# Wall axis: a WAKE within the last 3600 s suppresses a due report wake (one wake per hour, the
# safety wakes' own axis — a report is surfaced at the next stop-gate turn if the wall holds).
lvfresh
mkstate active 1000 9 780000
lvwatch
expect "watch: the tool wake still fires on its own" "1" "$(wk_kind_n tool)"
# the long tool resolves (advances to a young seq 10); the report lands — the wall window
# (this WAKE) still suppresses the report wake, on its own axis, with its own reason
mkstate active 1000 10 1000
plant_report_entry 43 implementer "done"
lvwatch
expect "watch: a due report inside the 3600 s wall window is suppressed with its reason" "1" "$(grep -cF 'REPORT-SKIP n=43 recent' "$wl" 2>/dev/null)"
expect "watch: the wall-suppressed report is not injected" "1" "$(wk_n)"
# rc 6 (the honest limit, unchanged from the other wakes): a due report with no live
# session to target.
lvfresh
mkstate idle 1000 0 0 "$DPID"
plant_report_entry 44 verifier interrupted
lvwatch
expect "watch rc 6: a due report with no live session target (the kill-and-resume fallback is printed)" "6" "$LV_RC"
echo "$LV_LINE" | grep -qF "no live session to target" && pass "watch rc 6 names the honest limit" || fail "rc 6 line: $LV_LINE"
expect "watch log: the unqueueable report wake is logged (the 24h-style window does NOT start)" "1" "$(grep -cF 'REPORT-NO-TARGET n=44' "$wl" 2>/dev/null)"
# Corrupt / missing dispatch state degrades to no wake (soft read, like the status surface).
rm -f "$lvstate/dispatch.json"
lvfresh
mkstate idle 1000 0 0
lvwatch
expect "watch: no dispatch state is a healthy no-op" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
printf 'not json at all\n' >"$lvstate/dispatch.json"
lvfresh
mkstate idle 1000 0 0
lvwatch
expect "watch: a corrupt dispatch.json never wakes (history is lossy)" "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
rm -f "$lvstate/dispatch.json"
lvfresh

# (c-t) wake-inbox housekeeping (ticket #163): the daemon-side duties that run on EVERY
# check — TTL expiry bounds accumulation, and an intent unconsumed past the escalation
# grace WHILE the session's heartbeat has stopped advancing surfaces WAKE-DEAD (the
# #162 half: a dead/stuck session escalates visibly within minutes). INFORMATIONAL only:
# the one-shot rc table is untouched, and a missing/invalid sidecar suppresses the judge.
LV_NOW=1000000000000
plant_intent() { # plant_intent AGE_MS KIND — a hand-planted pending intent (the writer's shape)
  local age=$1 kind=$2
  mkdir -p "$lvstate/wake-inbox"
  printf '{"seq":"%s.%s.%s","kind":"%s","message":"plant","createAt":%s,"daemonStamp":"fixture"}\n' \
    "$LV_NOW" "$$" 0 "$kind" "$((LV_NOW - age))" >"$lvstate/wake-inbox/${LV_NOW}.$$-${age}-${kind}.json"
}
lvfresh
mkstate active 300000 0 0          # heartbeat 5 min old: past the grace, under the wedge bound
plant_intent 200000 report         # unconsumed 200 s > the 120 s default grace
lvwatch
expect "inbox rc 0: housekeeping never changes the one-shot rc" "0" "$LV_RC"
expect "inbox escalation: WAKE-DEAD names the stalled session" "1" "$(grep -cF "WAKE-DEAD session=$LVPID" "$wl" 2>/dev/null)"
echo "$LV_LINE" | grep -qF "WAKE-DEAD session=$LVPID" && pass "inbox escalation: the one-shot prints the escalation" || fail "escalation line: $LV_LINE"
echo "$LV_LINE" | grep -qF "kill $LVPID" && pass "inbox escalation: the kill-and-resume hint rides with it" || fail "escalation hint: $LV_LINE"
lvwatch >/dev/null
expect "inbox escalation: the repeat is deduped (once per session per 3600 s)" "1" "$(grep -cF 'WAKE-DEAD' "$wl" 2>/dev/null)"
# A FRESH heartbeat suppresses the escalation (a live session's 15 s tick advances it —
# a live reader has the wake in hand; there is nothing to escalate).
lvfresh
mkstate active 1000 0 0
plant_intent 200000 report
lvwatch
expect "inbox escalation: a fresh heartbeat suppresses WAKE-DEAD" "0" "$(grep -cF 'WAKE-DEAD' "$wl" 2>/dev/null)"
# TTL: the sweep removes the past-TTL intent (bounded accumulation) and ledger it;
# an intent inside the TTL survives untouched.
lvfresh
mkstate active 300000 0 0
plant_intent 200000 report
lvwatch MULTIPI_WAKE_INBOX_TTL_MS=100000
expect "inbox ttl: the past-TTL intent is expired (accumulation bounded)" "0" "$(wk_n)"
expect "inbox ttl: the expiry is ledgered INBOX-EXPIRED" "1" "$(grep -cF 'INBOX-EXPIRED kind=report' "$wl" 2>/dev/null)"
lvfresh
mkstate active 1000 0 0
plant_intent 60000 report
lvwatch
expect "inbox ttl: a within-TTL intent survives the check" "1" "$(wk_n)"
expect "inbox ttl: nothing is expired" "0" "$(grep -cF 'INBOX-EXPIRED' "$wl" 2>/dev/null)"
rm -rf "$lvstate/wake-inbox"
lvfresh

# (c-s) retargeting (ticket #153, retargeted by #163): the wake follows the CURRENT
# session, not the daemon's launcher. The sidecar still names the LAUNCHER's pid (as in
# the incident) while the extension's sessions registry says a NEWER session is live: the
# resolution flips, the flip is ledgered (TARGET → RETARGET), and the per-report marker
# lands exactly once across the flip. Delivery is project-wide BY CONSTRUCTION (ticket
# #163): every queued intent lands in the shared inbox that any live session consumes —
# the per-pty capture pins of the paste era (which pinned a channel that could never
# deliver) are deleted. Targets are LIVE PROCESSES now: plain sleeps stand in for
# sessions; no pty, no stty, no typescripts.
R71="REPORT LANDED [seq=<seq>] (multipi-watch): #71 implementer -> done (landed 16m ago) — run devloop_status to collect it (act in this turn)."
sleep 20 & PA_PID=$!; sleep 20 & PB_PID=$!
sleep 0.3
lvfresh
LV_NOW=1000000000000
LV_REG="$lvstate/orchestrator-sessions.json"
# The sidecar still names the LAUNCHER session (pid A) — as in the incident. Tick 1: the
# registry says A too, so delivery establishes the TARGET ledger baseline.
mkstate idle 1000 0 0 "$PA_PID"
printf '{"schema":1,"sessions":{"sess-A":{"pid":%s,"startedAt":1700000000000}}}\n' "$PA_PID" >"$LV_REG"
plant_report_entry 71 implementer "done"
lvwatch
expect "retarget rc 0: a due report under the registry target is queued" "0" "$LV_RC"
expect "retarget log: the first resolution is ledgered as TARGET (the launcher's pid)" "1" "$(grep -cF " TARGET pid=$PA_PID" "$wl" 2>/dev/null)"
expect "retarget log: the report's marker lands (once)" "1" "$(grep -cF 'REPORT n=71 t=999999000000' "$wl" 2>/dev/null)"
expect "retarget inbox: the queued intent carries the exact report text" "1" "$(wk_msgs | wk_seqnorm | grep -cxF "$R71")"
# Session B joins (newer startedAt). The sidecar is STILL the launcher's (A) — pre-#153
# would keep waking A's mounted-but-abandoned terminal; now the resolution flips to B
# (RETARGET ledgered) and BOTH intents rest in the one project-wide inbox.
printf '{"schema":1,"sessions":{"sess-A":{"pid":%s,"startedAt":1700000000000},"sess-B":{"pid":%s,"startedAt":1700000060000}}}\n' "$PA_PID" "$PB_PID" >"$LV_REG"
printf '{"71":{"pid":1,"role":"implementer","branch":"feat/9-x","worktree":"/wt","startedAt":999900000000,"status":"done","endedAt":999999000000,"report":"STATUS: DONE"},"72":{"pid":1,"role":"implementer","branch":"feat/9-y","worktree":"/wt","startedAt":999900000000,"status":"done","endedAt":999999000001,"report":"STATUS: DONE"}}\n' >"$lvstate/dispatch.json"
rm -f "$lvstate/reconcile-seen.json"
lvwatch
expect "retarget rc 0: after the flip the due report is still queued" "0" "$LV_RC"
expect "retarget log: the flip is ledgered as RETARGET (B's pid, not the launcher's)" "1" "$(grep -cF " RETARGET pid=$PB_PID" "$wl" 2>/dev/null)"
expect "retarget log: the pre-flip report stays ledgred, not re-sent (REPORT-SKIP seen)" "1" "$(grep -cF 'REPORT-SKIP n=71 seen' "$wl" 2>/dev/null)"
expect "retarget log: the flipped-in report's marker lands exactly once" "1" "$(grep -cF 'REPORT n=72 t=999999000001' "$wl" 2>/dev/null)"
expect "retarget inbox: the inbox now carries exactly the two report intents" "2" "$(wk_kind_n report)"
expect "retarget inbox: the order is oldest-first (the consumer's contract)" "1" "$(wk_msgs | wk_seqnorm | sed -n 1p | grep -cxF "$R71")"
lvwatch
expect "retarget dedupe: a third tick queues NOTHING more (the markers hold)" "2" "$(wk_n)"
expect "retarget dedupe: the repeats are logged with their reason" "3" "$(grep -cF 'REPORT-SKIP ' "$wl" 2>/dev/null)"
# A registry entry whose pid is DEAD is skipped (a target is a live process): the
# resolution falls back to the sidecar pid WHEN IT IS STILL ALIVE — and the degrade is
# ledgered as a target change (never a crash, never a silent give-up).
sleep 20 & FBPID=$!          # top-level: a command-substitution-spawned pid dies with its subshell
printf '{"schema":1,"sessions":{"sess-X":{"pid":99999999,"startedAt":1700000120000}}}\n' >"$LV_REG"
mkstate idle 1000 0 0 "$FBPID"
plant_report_entry 73 verifier interrupted
lvwatch
expect "retarget fallback rc 0: a dead registry entry + a live sidecar pid falls back to the sidecar" "0" "$LV_RC"
expect "retarget fallback: the degrade is ledgered (RETARGET to the sidecar pid)" "1" "$(grep -cF " RETARGET pid=$FBPID" "$wl" 2>/dev/null)"
expect "retarget fallback: the fallback target receives the report intent (71+72 still pending + #73)" "3" "$(wk_kind_n report)"
# A corrupt registry degrades identically (history is lossy) — the same fallback resolves.
printf 'not a registry at all{\n' >"$LV_REG"
plant_report_entry 74 verifier interrupted
lvwatch
expect "retarget fallback rc 0: a corrupt registry degrades identically (history is lossy)" "0" "$LV_RC"
expect "retarget fallback: the corrupt-registry tick queues too (nothing lost)" "4" "$(wk_kind_n report)"
# No live target anywhere: the sidecar pid is dead and the registry names nothing live —
# the honest rc 6, and the due report stays unqueued.
rm -f "$LV_REG"
mkstate idle 1000 0 0 "$DPID"
plant_report_entry 75 verifier interrupted
lvwatch
expect "retarget fallback rc 6: a missing registry + a dead sidecar pid is the honest no-target" "6" "$LV_RC"
echo "$LV_LINE" | grep -qF "no live session to target" && pass "retarget fallback: the rc 6 line names the honest limit" \
  || fail "retarget fallback line: $LV_LINE"
expect "retarget fallback: the refused queue wrote nothing for #75" "4" "$(wk_kind_n report)"
kill "$PA_PID" "$PB_PID" "$FBPID" 2>/dev/null || true
wait "$PA_PID" "$PB_PID" "$FBPID" 2>/dev/null || true
rm -rf "$lvstate/wake-inbox" "$LV_REG" "$lvstate/dispatch.json" "$lvstate/reconcile-seen.json"
lvfresh

# (c2) the bounded-poll idiom (#82): the two daemon pins below replace fixed tick-completion
# sleeps with bounded polls; the idiom's two load-relevant behaviours are pinned here first.
# A flake is a test that assumes WHEN something async happens; a bounded poll assumes only
# THAT it happens, within a finite bound — load moves the arrival time, the poll absorbs it.
_wf_flag="$work/lv-waitfor.flag"
rm -f "$_wf_flag"
( sleep 0.3; touch "$_wf_flag" ) & _wf_spawn=$!
if wait_for 2000 [ -f "$_wf_flag" ]; then
  pass "bounded poll: a condition that arrives ~0.3 s succeeds inside its 2 s bound"
else
  fail "bounded poll: a condition that arrives ~0.3 s never succeeded inside its 2 s bound"
fi
wait "$_wf_spawn" 2>/dev/null || true
if wait_for 200 [ -f "$work/lv-waitfor-never" ]; then
  fail "bounded poll: reported success for a condition that never arrived"
else
  pass "bounded poll: a condition that never arrives exhausts the 200 ms bound with rc 1 (finite, no hang)"
fi
# --- concurrent-run isolation of the watch-daemon pins (ticket #227) --------------------
# Every fixture daemon this suite starts carries its ownership in MULTIPI_HOME: a path
# under this run's private scratch root ($work — one mktemp per run). The old hygiene
# lines killed by a MACHINE-WIDE cmdline pattern (`pkill -f 'multipi-watch.sh --daemon
# --interval 1'`): two concurrent smoke runs on one host killed each other's daemons
# mid-run — symmetric spurious FAILs on untouched sections, and failures that LOOKED like
# product defects (the two 2026-12-14 incidents). Every count and kill below resolves
# candidates through /proc and keeps ONLY processes whose MULTIPI_HOME is under $work:
# a foreign suite's daemon can never match, however identical its cmdline. /proc is the
# same surface the product's own pidfile identity check reads (lv_watch_daemon). The
# reads are pure bash (no per-pid fork): the count feeds a 0.2 s poll loop.
lv_owned_pids() { # lv_owned_pids FRAGMENT — one pid per line: every process whose
  # cmdline carries FRAGMENT (literal substring) AND whose MULTIPI_HOME is under this
  # run's scratch root. A process outside the root — a foreign suite's — is never listed,
  # whatever its cmdline (#227). An unreadable environ (another user's process) reads as
  # unowned: exclusion is the fail-safe direction.
  local frag=$1 p arg cmd mh
  for p in /proc/[0-9]*; do
    p=${p#/proc/}
    cmd=
    while IFS= read -r -d '' arg; do cmd+="$arg "; done 2>/dev/null <"/proc/$p/cmdline" || continue
    case "$cmd" in
      *"$frag"*) ;;
      *) continue ;;
    esac
    mh=
    while IFS= read -r -d '' arg; do
      case "$arg" in
        MULTIPI_HOME=*) mh=${arg#MULTIPI_HOME=} ;;
      esac
    done 2>/dev/null <"/proc/$p/environ" || continue
    case "$mh" in
      "$work"/*) printf '%s\n' "$p" ;;
    esac
  done
}
daemon_loop_count() { # 0-safe: an empty candidate list counts 0 — pgrep -fc's contract
  # (it PRINTS 0 at zero matches), ownership-scoped per #227.
  local n=0 p
  while read -r p; do n=$((n + 1)); done < <(lv_owned_pids 'multipi-watch.sh --daemon --interval 1')
  printf '%s' "$n"
}
lv_hygiene_kill() { # lv_hygiene_kill FRAGMENT — TERM then a bounded KILL to every watch
  # daemon THIS run owns (lv_owned_pids): the hygiene goal is unchanged — no stray daemon
  # leaks past the section — but the signal set is ownership-scoped: a foreign suite's
  # matching process is never signalled (#227).
  local frag=$1 p _i alive
  while read -r p; do kill "$p" 2>/dev/null || true; done < <(lv_owned_pids "$frag")
  _i=0
  while [ "$_i" -lt 25 ]; do
    alive=0
    while read -r p; do kill -0 "$p" 2>/dev/null && alive=1; done < <(lv_owned_pids "$frag")
    [ "$alive" = 0 ] && return 0
    sleep 0.2
    _i=$((_i + 1))
  done
  while read -r p; do kill -9 "$p" 2>/dev/null || true; done < <(lv_owned_pids "$frag")
}

# (d) watch --daemon: single instance, the pidfile, and a loop that actually checks
unset LV_NOW   # wall clock for the daemon (LV_NOW only bound the one-shot runs above)
mkstate idle 1000 0 0
env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 >/dev/null 2>&1 & WD_PID=$!
# #82: the pidfile appears when the daemon reaches the top of its daemon section — a
# startup event, not a tick. Poll for it (bounded) instead of assuming process startup
# completes within a fixed 1.2 s of sleep.
wait_for 5000 [ -f "$lvstate/watch.pid" ] || fail "watch daemon: the pidfile never appeared within 5 s (box too loaded?)"
expect "watch daemon: a pidfile is held" "1" "$([ -f "$lvstate/watch.pid" ] && echo 1 || echo 0)"
dl_daemon_second=$(env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 2>&1); dl_daemon_rc=$?
expect "watch daemon: a second launch exits 0" "0" "$dl_daemon_rc"
echo "$dl_daemon_second" | grep -qF "already running" && pass "watch daemon: the second launch says so" || fail "second-launch text: $dl_daemon_second"
# #104: the single-instance count is a process-table read with a multi-second transient —
# the foreground second launch spawns a wrapper that lingers while it detects the held
# pidfile, and the backgrounded daemon's own exec can briefly double-match. A single read
# (or a first-1 poll) is racy under load. Require the count to hold at exactly 1 across
# CONSECUTIVE reads inside a bound: the steady state is one persistent loop; anything else
# is the startup/teardown transient, which consecutive-stable reads outlast.
settle_one_loop() { # settle_one_loop — 0 once the count is 1 for 5 consecutive 0.2s reads
  local stable=0 i=0
  while [ "$i" -lt 50 ]; do
    if [ "$(daemon_loop_count)" = "1" ]; then stable=$((stable + 1)); else stable=0; fi
    [ "$stable" -ge 5 ] && return 0
    sleep 0.2; i=$((i + 1))
  done
  return 1
}
settle_one_loop \
  && pass "watch daemon: exactly ONE loop runs (no doubling)" \
  || fail "watch daemon: exactly ONE loop runs (no doubling) (settled count=$(daemon_loop_count))"
# #82: the tick-completion pin — poll the HEALTHY log line (the first tick runs at
# startup) instead of assuming it lands within a fixed 1.5 s of sleep.
if wait_for 5000 grep -qF " HEALTHY" "$wl"; then
  pass "watch daemon: the loop actually checks (HEALTHY logged)"
else
  fail "the daemon logged no check: $(tail -2 "$wl" 2>/dev/null)"
fi
# #65 round-4: wlog must take its timestamp EXPLICITLY — the global `now` one_shot used
# to set leaked into the daemon loop's CHECK-FAILED line. Under the pinned
# MULTIPI_WATCH_NOW_MS clock the behaviour is unobservable (the same ms is reused by
# design), so the shape is pinned structurally — the same idiom as the doc-agreement pin.
grep -qF "wlog() { printf '%s %s\n' \"\$1\"" "$plugin/scripts/multipi-watch.sh" &&
  grep -qF "local now" "$plugin/scripts/multipi-watch.sh" &&
  pass "watch: wlog takes its timestamp explicitly (no leaked one_shot global)" ||
  fail "watch: wlog still reads the leaked global now"
kill "$WD_PID" 2>/dev/null || true
# Bounded wait + KILL fallback: a wedged daemon must never hang the suite (and the
# daemon's own traps are the primary guarantee — this is the backstop).
_i=0
while [ "$_i" -lt 25 ] && kill -0 "$WD_PID" 2>/dev/null; do sleep 0.2; _i=$((_i + 1)); done
kill -9 "$WD_PID" 2>/dev/null || true
wait "$WD_PID" 2>/dev/null || true
[ -f "$lvstate/watch.pid" ] && fail "the daemon left its pidfile behind" || pass "watch daemon: the pidfile is released on exit"
lv_hygiene_kill 'multipi-watch.sh --daemon --interval 1'   # no stragglers may leak past this section (#227: ownership-scoped)
# (d2) watch --daemon: the pidfile is VERSION-STAMPED (ticket #149). The incident: a
# resident daemon predates the script that would replace it — bash parses the script once
# at startup, and a liveness-only pidfile can never notice. The pidfile becomes one line
# "<pid>\t<16-hex>" (16 hex = first 16 of the sha256 of the "<sha256>:<path>" lines of the
# scripts the daemon runs). A live resident the launcher cannot verify — a legacy
# numeric-only line (stamp UNKNOWN) or a different stamp — is UPGRADE-replaced: TERM, a
# bounded wait for release, acquire. A same-stamp resident still wins (exit 0, no kill,
# no re-stamp); a dead pid (either form) is swept cleanly with no upgrade; a cap timeout
# keeps the single-instance invariant (rc 4, pidfile untouched, no second daemon).
pid_dead() { ! kill -0 "$1" 2>/dev/null; }
pidfile_stamped() { # 0 iff FILE is exactly one line "<digits>\t<16-hex>"
  local f=$1 line pid rest
  [ -f "$f" ] || return 1
  line=$(cat "$f" 2>/dev/null) || return 1
  case "$line" in *$'\n'*) return 1 ;; esac
  pid=${line%%$'\t'*}; rest=${line#*$'\t'}
  [ "$rest" != "$line" ] || return 1
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  [ ${#rest} -eq 16 ] || return 1
  case "$rest" in *[!0-9a-f]*) return 1 ;; esac
  return 0
}
pidfile_pid() { # pidfile_pid FILE — the pid field of "<pid>\t<hash>" (the whole line if
  # legacy). A `${line%%$'\t'*}` INSIDE double quotes is a bad substitution (ANSI-C
  # quoting does not apply there) — a prior revision of these pins aborted SILENTLY on
  # exactly that construct (the assertion never ran), hence the helper.
  local line
  line=$(cat "$1" 2>/dev/null || true)
  printf '%s' "${line%%$'\t'*}"
}
pidfile_mine() { # 0 iff FILE is exactly one line "<$2>\t<16-hex>" — OUR pid AND the stamped
  # shape. The acquire wait must key off the new daemon's own pid, not merely "some
  # stamped line": the dead-stamped fixture PLANTS a valid stamped line, and a
  # stamp-only wait would return on the planted line (still carrying the dead
  # stand-in's pid) before the daemon re-stamps.
  pidfile_stamped "$1" && [ "$(pidfile_pid "$1")" = "$2" ]
}
lvdaemon_teardown() { # lvdaemon_teardown JOB — bounded TERM + KILL backstop, no straggler
  kill "$1" 2>/dev/null || true
  _i=0
  while [ "$_i" -lt 25 ] && kill -0 "$1" 2>/dev/null; do sleep 0.2; _i=$((_i + 1)); done
  kill -9 "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}
standin_daemon() { # standin_daemon CMD — PRINTS the pid of a stand-in "old daemon": a
  # `bash -c` whose extra arguments join its cmdline as "multipi-watch.sh --daemon",
  # so the launcher's /proc cmdline identity check (ticket #149 review) PASSES while
  # the process does CMD (a sleep loop — TERM kills it; a trapped TERM models the
  # TERM-resistant resident). Running the real script as stand-in is the wrong shape:
  # its stamp would match the launcher's and take the already-running path. The fds
  # must be redirected or the inherited pipe write-end holds the caller's $(...)
  # capture open until the stand-in dies.
  bash -c "$1" multipi-watch.sh --daemon </dev/null >/dev/null 2>&1 & echo "$!"
}
# (d2.1) legacy numeric pidfile + a LIVE stand-in resident → the current code must replace
# it: the old pid dies, the pidfile is re-stamped with the new daemon's OWN pid, exactly
# one loop runs, and the log carries UPGRADE (never UPGRADE-TIMEOUT) naming the old pid.
lvfresh
mkstate idle 1000 0 0
WUP_LEGACY=$(standin_daemon 'while :; do sleep 1; done')
kill -0 "$WUP_LEGACY" 2>/dev/null || fail "watch daemon upgrade: the stand-in 'old daemon' never started"
printf '%s\n' "$WUP_LEGACY" >"$lvstate/watch.pid"
( export MULTIPI_HOME="$lvhome" MULTIPI_WATCH_UPGRADE_STEP_MS=100 MULTIPI_WATCH_UPGRADE_CAP_MS=4000;
  exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD3_PID=$!
wait_for 5000 pid_dead "$WUP_LEGACY" \
  || fail "watch daemon upgrade (legacy line): the old resident survived the replacement"
# Backstop: if the implementation never killed the resident, this test must stay finite
# (a bare `wait` on the 300 s sleep would hang the suite with a red pin).
pid_dead "$WUP_LEGACY" 2>/dev/null || kill -9 "$WUP_LEGACY" 2>/dev/null || true
wait "$WUP_LEGACY" 2>/dev/null || true
settle_one_loop \
  && pass "watch daemon upgrade (legacy line): exactly ONE loop runs after the replacement (no doubling)" \
  || fail "watch daemon upgrade (legacy line): exactly ONE loop runs (settled count=$(daemon_loop_count))"
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD3_PID" \
  || fail "watch daemon upgrade (legacy line): the pidfile never became '<pid>\t<16-hex>' with the new daemon's pid after replacement (got: $(cat "$lvstate/watch.pid" 2>/dev/null))"
expect "watch daemon upgrade (legacy line): the log records UPGRADE naming the old pid and the new hash" \
  "1" "$(grep -cF "UPGRADE old=$WUP_LEGACY new-hash=" "$wl" 2>/dev/null)"
expect "watch daemon upgrade (legacy line): no UPGRADE-TIMEOUT on the replacement path" \
  "0" "$(grep -cF 'UPGRADE-TIMEOUT' "$wl" 2>/dev/null)"
lvdaemon_teardown "$WD3_PID"
[ -f "$lvstate/watch.pid" ] && fail "watch daemon upgrade (legacy line): the pidfile leaked on teardown" \
  || pass "watch daemon upgrade (legacy line): the pidfile is released on exit"
# (d2.2) stamped pidfile, live pid, SAME hash → already running: exit 0, no kill, no
# re-stamp, no UPGRADE line.
lvfresh
mkstate idle 1000 0 0
( export MULTIPI_HOME="$lvhome"; exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD4_PID=$!
wait_for 5000 pidfile_stamped "$lvstate/watch.pid" \
  || fail "watch daemon same-stamp: the first launch never wrote a stamped pidfile"
wd4_line=$(cat "$lvstate/watch.pid")
dl_same=$(env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 2>&1); dl_same_rc=$?
expect "watch daemon same-stamp: the second launch exits 0" "0" "$dl_same_rc"
echo "$dl_same" | grep -qF "already running" \
  && pass "watch daemon same-stamp: the second launch says so" || fail "second-launch text: $dl_same"
kill -0 "$WD4_PID" 2>/dev/null \
  && pass "watch daemon same-stamp: the resident was NOT killed" \
  || fail "watch daemon same-stamp: the same-stamp resident was killed"
expect "watch daemon same-stamp: the pidfile is byte-identical (no re-stamp)" "$wd4_line" "$(cat "$lvstate/watch.pid")"
expect "watch daemon same-stamp: no UPGRADE log line" "0" "$(grep -cF 'UPGRADE' "$wl" 2>/dev/null)"
lvdaemon_teardown "$WD4_PID"
# (d2.3) stamped pidfile, live pid, DIFFERENT hash → the replacement path (same
# assertions as d2.1).
lvfresh
mkstate idle 1000 0 0
WUP_FOREIGN=$(standin_daemon 'while :; do sleep 1; done')
kill -0 "$WUP_FOREIGN" 2>/dev/null || fail "watch daemon upgrade: the stand-in 'old daemon' never started"
printf '%s\t%s\n' "$WUP_FOREIGN" "0123456789abcdef" >"$lvstate/watch.pid"
( export MULTIPI_HOME="$lvhome" MULTIPI_WATCH_UPGRADE_STEP_MS=100 MULTIPI_WATCH_UPGRADE_CAP_MS=4000;
  exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD5_PID=$!
wait_for 5000 pid_dead "$WUP_FOREIGN" \
  || fail "watch daemon upgrade (different stamp): the old resident survived the replacement"
pid_dead "$WUP_FOREIGN" 2>/dev/null || kill -9 "$WUP_FOREIGN" 2>/dev/null || true
wait "$WUP_FOREIGN" 2>/dev/null || true
settle_one_loop \
  && pass "watch daemon upgrade (different stamp): exactly ONE loop runs after the replacement (no doubling)" \
  || fail "watch daemon upgrade (different stamp): exactly ONE loop runs (settled count=$(daemon_loop_count))"
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD5_PID" \
  || fail "watch daemon upgrade (different stamp): the pidfile never became a stamped line with the new daemon's pid after replacement (got: $(cat "$lvstate/watch.pid" 2>/dev/null))"
expect "watch daemon upgrade (different stamp): the log records UPGRADE naming the old pid and the new hash" \
  "1" "$(grep -cF "UPGRADE old=$WUP_FOREIGN new-hash=" "$wl" 2>/dev/null)"
expect "watch daemon upgrade (different stamp): no UPGRADE-TIMEOUT on the replacement path" \
  "0" "$(grep -cF 'UPGRADE-TIMEOUT' "$wl" 2>/dev/null)"
lvdaemon_teardown "$WD5_PID"
# (d2.4) dead pid in the pidfile (either form) → clean acquisition: the new daemon's
# own pid, stamped — and NO UPGRADE line (a dead pid is swept, not replaced).
lvfresh
mkstate idle 1000 0 0
sleep 0.2 & WUP_DEAD=$!; wait "$WUP_DEAD" 2>/dev/null || true
printf '%s\n' "$WUP_DEAD" >"$lvstate/watch.pid"
( export MULTIPI_HOME="$lvhome"; exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD6_PID=$!
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD6_PID" \
  || fail "watch daemon dead-legacy line: acquisition never stamped the pidfile with the new daemon's pid"
# A dead pid is swept, not upgraded — asserted once the first tick has SETTLED (the
# UPGRADE line, had the code taken the replacement path, lands before the stamp: by the
# time the first check is logged the decision is complete, and a not-yet-created log
# would otherwise read as "" and fail vacuously).
wait_for 5000 grep -qF ' HEALTHY' "$wl" \
  || fail "watch daemon dead-legacy line: no tick settled within 5 s (daemon died?)"
expect "watch daemon dead-legacy line: a dead pid is swept, not upgraded (no UPGRADE line)" \
  "0" "$(grep -cF 'UPGRADE' "$wl" 2>/dev/null)"
lvdaemon_teardown "$WD6_PID"
lvfresh
mkstate idle 1000 0 0
sleep 0.2 & WUP_DEAD2=$!; wait "$WUP_DEAD2" 2>/dev/null || true
printf '%s\t%s\n' "$WUP_DEAD2" "ffffffffffffffff" >"$lvstate/watch.pid"
( export MULTIPI_HOME="$lvhome"; exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD7_PID=$!
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD7_PID" \
  || fail "watch daemon dead-stamped line: acquisition never re-stamped the pidfile with the new daemon's pid (got: $(cat "$lvstate/watch.pid" 2>/dev/null))"
wait_for 5000 grep -qF ' HEALTHY' "$wl" \
  || fail "watch daemon dead-stamped line: no tick settled within 5 s (daemon died?)"
expect "watch daemon dead-stamped line: a dead pid is swept, not upgraded (no UPGRADE line)" \
  "0" "$(grep -cF 'UPGRADE' "$wl" 2>/dev/null)"
lvdaemon_teardown "$WD7_PID"
# (d2.5) the old resident IGNORES TERM: the cap must give up — rc 4, UPGRADE and
# UPGRADE-TIMEOUT logged, the pidfile untouched, no second daemon. Once the stubborn
# resident is gone, the next launch acquires cleanly.
lvfresh
mkstate idle 1000 0 0
WUP_TERMRESIST=$(standin_daemon 'trap "" TERM; while :; do sleep 1; done')
printf '%s\n' "$WUP_TERMRESIST" >"$lvstate/watch.pid"
env MULTIPI_HOME="$lvhome" MULTIPI_WATCH_UPGRADE_STEP_MS=100 MULTIPI_WATCH_UPGRADE_CAP_MS=800 \
  bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 >/dev/null 2>&1; dl_up_timeout_rc=$?
expect "watch daemon upgrade timeout: the launch exits rc 4 (never two daemons)" "4" "$dl_up_timeout_rc"
kill -0 "$WUP_TERMRESIST" 2>/dev/null \
  && pass "watch daemon upgrade timeout: the TERM-resistant resident is still alive" \
  || fail "watch daemon upgrade timeout: the TERM-resistant resident died unexpectedly"
expect "watch daemon upgrade timeout: the pidfile still holds the OLD pid (untouched)" \
  "$WUP_TERMRESIST" "$(cat "$lvstate/watch.pid")"
expect "watch daemon upgrade timeout: the log records UPGRADE and UPGRADE-TIMEOUT naming the old pid" \
  "1" "$(grep -cF "UPGRADE-TIMEOUT old=$WUP_TERMRESIST" "$wl" 2>/dev/null)"
expect "watch daemon upgrade timeout: no daemon was started" "0" "$(daemon_loop_count)"
kill -9 "$WUP_TERMRESIST" 2>/dev/null || true
wait "$WUP_TERMRESIST" 2>/dev/null || true
( export MULTIPI_HOME="$lvhome"; exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD8_PID=$!
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD8_PID" \
  || fail "watch daemon post-timeout: the next launch never acquired the freed pidfile"
lvdaemon_teardown "$WD8_PID"
# (d2.6) a LIVE INNOCENT pid planted in the pidfile (legacy line) must SURVIVE the
# launch: the daemon dies abnormally (OOM/SIGKILL — the documented death mode — leaves
# the line) and the kernel recycles the pid; the launcher never TERMs a process it
# cannot verify as a watch daemon — it sweeps the line like a dead one and acquires
# (ticket #149 review round 1).
lvfresh
mkstate idle 1000 0 0
sleep 300 & WUP_INNOCENT=$!
kill -0 "$WUP_INNOCENT" 2>/dev/null || fail "watch daemon pid-reuse: the stand-in innocent process never started"
printf '%s\n' "$WUP_INNOCENT" >"$lvstate/watch.pid"
( export MULTIPI_HOME="$lvhome" MULTIPI_WATCH_UPGRADE_STEP_MS=100 MULTIPI_WATCH_UPGRADE_CAP_MS=4000;
  exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD9_PID=$!
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD9_PID" \
  || fail "watch daemon pid-reuse (legacy line): the innocent line must be swept and acquired (pidfile: $(cat "$lvstate/watch.pid" 2>/dev/null))"
kill -0 "$WUP_INNOCENT" 2>/dev/null \
  || fail "watch daemon pid-reuse (legacy line): the launcher killed a process it could not verify as a watch daemon"
u6=0; u6=$(grep -cF 'UPGRADE' "$wl" 2>/dev/null) || u6=0
expect "watch daemon pid-reuse (legacy line): the sweep is quiet (no UPGRADE line)" "0" "$u6"
settle_one_loop \
  && pass "watch daemon pid-reuse (legacy line): exactly ONE loop runs after the sweep" \
  || fail "watch daemon pid-reuse (legacy line): exactly ONE loop runs (settled count=$(daemon_loop_count))"
lvdaemon_teardown "$WD9_PID"
kill "$WUP_INNOCENT" 2>/dev/null || true
wait "$WUP_INNOCENT" 2>/dev/null || true
# (d2.7) the same guard on a STAMPED line: a reused pid holding OUR current stamp must
# not read as "already running" — the stamp binds to the CODE, not the process.
# Sweep, acquire, the innocent survives, no UPGRADE line.
lvfresh
mkstate idle 1000 0 0
( export MULTIPI_HOME="$lvhome"; exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WDCAP_PID=$!
wait_for 5000 pidfile_stamped "$lvstate/watch.pid" \
  || fail "watch daemon pid-reuse (same-stamp line): no reference daemon to borrow the stamp from"
ref_line=$(cat "$lvstate/watch.pid")
lvdaemon_teardown "$WDCAP_PID"
reuse_stamp=${ref_line#*$'\t'}
sleep 300 & WUP_REUSE=$!
kill -0 "$WUP_REUSE" 2>/dev/null || fail "watch daemon pid-reuse: the stand-in innocent process never started"
printf '%s\t%s\n' "$WUP_REUSE" "$reuse_stamp" >"$lvstate/watch.pid"
( export MULTIPI_HOME="$lvhome" MULTIPI_WATCH_UPGRADE_STEP_MS=100 MULTIPI_WATCH_UPGRADE_CAP_MS=4000;
  exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WD10_PID=$!
wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$WD10_PID" \
  || fail "watch daemon pid-reuse (same-stamp line): a reused pid holding our stamp must be swept, not trusted (pidfile: $(cat "$lvstate/watch.pid" 2>/dev/null))"
kill -0 "$WUP_REUSE" 2>/dev/null \
  || fail "watch daemon pid-reuse (same-stamp line): the launcher killed a process it could not verify as a watch daemon"
u7=0; u7=$(grep -cF 'UPGRADE' "$wl" 2>/dev/null) || u7=0
expect "watch daemon pid-reuse (same-stamp line): the sweep is quiet (no UPGRADE line)" "0" "$u7"
lvdaemon_teardown "$WD10_PID"
kill "$WUP_REUSE" 2>/dev/null || true
wait "$WUP_REUSE" 2>/dev/null || true
# (d2.8) MULTIPI_WATCH_UPGRADE_STEP_MS=0 is refused at STARTUP (like `--interval 0`):
# a zero step never advances the cap and the launcher would spin on `sleep 0.000`
# (ticket #149 review). The refusal is usage-class rc 4, prompt — the pin back-stops
# itself so a spinning regression cannot hang the suite — before the pidfile is touched.
lvfresh
mkstate idle 1000 0 0
( export MULTIPI_HOME="$lvhome" MULTIPI_WATCH_UPGRADE_STEP_MS=0 MULTIPI_WATCH_UPGRADE_CAP_MS=120000;
  exec bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 ) >/dev/null 2>&1 & WDS_PID=$!
wait_for 3000 pid_dead "$WDS_PID" || kill -9 "$WDS_PID" 2>/dev/null || true
wait "$WDS_PID" 2>/dev/null; zstep_rc=$?
expect "watch daemon zero step: a zero poll step is refused with rc 4 (usage class; the 3 s bound held)" \
  "4" "$zstep_rc"
expect "watch daemon zero step: no daemon loop was started" "0" "$(daemon_loop_count)"
u8=0; u8=$(grep -cF 'UPGRADE' "$wl" 2>/dev/null) || u8=0
expect "watch daemon zero step: a refused launch leaves no UPGRADE side effects" "0" "$u8"
lv_hygiene_kill 'multipi-watch.sh --daemon --interval 1'   # no stragglers may leak past this section (#227: ownership-scoped)
# (d2b) the #153 daemon lifecycle boundary: the daemon is repo-owned, not launcher-owned —
# a DEAD pidfile (a crashed predecessor / a launcher's corpse) is swept at the next launch
# and the new daemon takes ownership; a LIVE pidfile is never stolen (pinned above).
mkstate idle 1000 0 0
lvfresh
printf '%s\n' "$DPID" >"$lvstate/watch.pid"
env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 >/dev/null 2>&1 & WD3_PID=$!
if wait_for 5000 grep -qF " HEALTHY" "$wl"; then
  pass "watch daemon (stale pidfile): a dead pidfile is swept and the loop checks (repo-owned, not launcher-owned)"
else
  fail "watch daemon (stale pidfile): no HEALTHY within 5 s (dead pidfile $DPID blocked the launch?) pidfile=[$(cat "$lvstate/watch.pid" 2>/dev/null)]"
fi
expect "watch daemon (stale pidfile): the new daemon took the pidfile (not the dead pid)" "$WD3_PID" "$(pidfile_pid "$lvstate/watch.pid")"
kill "$WD3_PID" 2>/dev/null || true
_i=0
while [ "$_i" -lt 25 ] && kill -0 "$WD3_PID" 2>/dev/null; do sleep 0.2; _i=$((_i + 1)); done
kill -9 "$WD3_PID" 2>/dev/null || true
wait "$WD3_PID" 2>/dev/null || true
[ -f "$lvstate/watch.pid" ] && fail "watch daemon (stale pidfile): the pidfile leaked" || pass "watch daemon (stale pidfile): the pidfile is released on exit"
lv_hygiene_kill 'multipi-watch.sh --daemon --interval 1'
# (e) watch --daemon + a malformed clock seam (#80, the #78 review tail): the daemon loop's
# CHECK-FAILED used to re-invoke lv_now, re-emitting the SAME refusal line a second time onto
# the daemon's (dropped) stderr while one_shot's own stderr redirect had already parked it in
# watch.log. Post-fix the refusal lands in the log (never onto the daemon's own streams) and
# the CHECK-FAILED line keeps writing, timestamped by the wall-clock fallback.
DERR="$work/lv-daemon.err"
rm -f "$DERR"; : >"$DERR"
lvfresh
mkstate active 200000 0 0
env MULTIPI_HOME="$lvhome" MULTIPI_WATCH_NOW_MS=08 \
  bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 2 >"$DERR" 2>&1 & WD2_PID=$!
# #82: the tick-completion pin — poll the CHECK-FAILED log line (the first tick runs at
# startup) instead of assuming a failed tick is logged within a fixed 2.5 s of sleep. It
# must also precede the stderr ABSENCE assert below: absence is only meaningful once at
# least one tick has happened and flushed its streams.
wait_for 5000 grep -qE '^[0-9]+ CHECK-FAILED$' "$wl" \
  || fail "watch daemon (bad clock): no CHECK-FAILED line within 5 s (box too loaded?)"
expect "watch daemon (bad clock): the refusal does NOT re-emit onto the daemon's stderr (the log already carries it)" \
  "0" "$(grep -cF 'must be a canonical decimal integer ms' "$DERR")"
expect "watch daemon (bad clock): the refusal STILL lands in watch.log (one emission per failed tick, never none)" \
  "1" "$( [ "$(grep -cF 'MULTIPI_WATCH_NOW_MS must be a canonical decimal integer ms' "$wl" 2>/dev/null)" -gt 0 ] && echo 1 || echo 0)"
expect "watch daemon (bad clock): every failed tick is still logged as CHECK-FAILED with a wall-clock fallback timestamp" \
  "1" "$( [ "$(grep -cE '^[0-9]+ CHECK-FAILED$' "$wl" 2>/dev/null)" -gt 0 ] && echo 1 || echo 0)"
kill "$WD2_PID" 2>/dev/null || true
_i=0
while [ "$_i" -lt 25 ] && kill -0 "$WD2_PID" 2>/dev/null; do sleep 0.2; _i=$((_i + 1)); done
kill -9 "$WD2_PID" 2>/dev/null || true
wait "$WD2_PID" 2>/dev/null || true
[ -f "$lvstate/watch.pid" ] && fail "watch daemon (bad clock): the pidfile leaked" || pass "watch daemon (bad clock): the pidfile is released on exit"
lv_hygiene_kill 'multipi-watch.sh --daemon --interval 2'
rm -f "$DERR"

# (d3) concurrent-run collision (ticket #227): the two 2026-12-14 incidents — two smoke
# suites on one host, each killing the other's watch daemon by the machine-wide pattern
# (`pkill -f` over a cmdline fragment any suite's daemon carries). Symmetric spurious
# FAILs on untouched sections, and a failure that LOOKS like a product defect. The leg
# pins the regression from BOTH sides: the FOREIGN daemon (same cmdline fragment, a state
# root outside this run's scratch) is invisible to the loop count and SURVIVES this run's
# cleanup; this run's OWN daemon does not. Pre-fix the count saw 2 and the machine-wide
# kill took the foreign daemon with it — the leg fails.
lvfresh
mkstate idle 1000 0 0
# The foreign fixture root is a SIBLING of this run's scratch root: unique per run
# (it carries the run's mktemp suffix), outside $work — that is what makes it foreign.
# The sweep never touches it (different prefix); this leg removes it at the end.
FOREIGN_HOME="${TMPDIR:-/tmp}/multipi-foreign-fixture.${work##*.}"
if mkdir -p "$FOREIGN_HOME/project" 2>/dev/null; then
  env MULTIPI_HOME="$FOREIGN_HOME" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 >/dev/null 2>&1 & FOREIGN_WD=$!
  wait_for 5000 pidfile_stamped "$FOREIGN_HOME/project/watch.pid" \
    || fail "concurrent-run collision: the foreign fixture daemon never started"
  env MULTIPI_HOME="$lvhome" bash "$plugin/scripts/multipi-watch.sh" --daemon --interval 1 >/dev/null 2>&1 & COLLIDE_WD=$!
  wait_for 5000 pidfile_mine "$lvstate/watch.pid" "$COLLIDE_WD" \
    || fail "concurrent-run collision: the local fixture daemon never started"
  expect "concurrent-run collision: the loop count sees only this run's daemon (the foreign one is invisible)" "1" "$(daemon_loop_count)"
  lv_hygiene_kill 'multipi-watch.sh --daemon --interval 1'
  kill -0 "$FOREIGN_WD" 2>/dev/null \
    && pass "concurrent-run collision: the foreign suite's daemon SURVIVES this run's cleanup" \
    || fail "concurrent-run collision: cleanup killed the FOREIGN suite's daemon (the 2026-12-14 collision)"
  kill -0 "$COLLIDE_WD" 2>/dev/null \
    && fail "concurrent-run collision: cleanup spared this run's OWN daemon (a stray-daemon leak)" \
    || pass "concurrent-run collision: this run's OWN daemon did not survive cleanup"
  [ -f "$lvstate/watch.pid" ] \
    && fail "concurrent-run collision: the own daemon left its pidfile behind" \
    || pass "concurrent-run collision: the own daemon's pidfile was released with it"
  # Teardown: the foreign fixture is MINE to remove (created above, outside this run's
  # scratch root). The shared teardown TERM-s, waits bounded, KILL-s, drops the root, then
  # UNSETS both variables — its last act. The run's four traps call the SAME function on
  # every exit path. A run that dies between spawn and here no longer leaks the daemon or
  # the root (review-227).
  # LIMIT: a SIGKILLed suite runs NOTHING. Reclaiming after SIGKILL needs an init-time
  # pidfile sweep — recorded future work, not built here.
  # The self-retiring unset closes the old two-statement gap. A signal landing after the
  # call re-enters a trap that reads empty variables and no-ops. A pid the kernel
  # recycles onto an innocent process never meets the trap later (review-227 round 2).
  smoke_scratch_foreign_teardown
else
  fail "concurrent-run collision: the foreign fixture root could not be created at $FOREIGN_HOME"
fi

# (f) blocked-ticket surfacing (ticket #104): the blocked-age wake — an open dl/blocked
# ticket older than MULTIPI_WATCH_BLOCKED_MS (default 4h) is woken once per ticket per
# 24h, naming the ticket and its question; "now resumable" when every Depends-on is
# verifiably CLOSED; timeline preferred, updatedAt fallback flagged approx=1; offline
# (no gh / failing list) skips silently. Separate fake trackers keep the global one
# pristine; the blocked start is the fixture's OWN ISO (epoch derived on this box).
bgh_issue() { # bgh_issue DIR TITLE BODY — create it in a private tracker, label it dl/blocked,
#            and print its number (the fake allocates the lowest free number; post-create
#            max is it).
  local d=$1 t=$2 b=$3 n=0 f cand
  FAKE_GH_DIR="$d" gh issue create "$t" "$b" >/dev/null
  for f in "$d/issues"/*; do
    [ -e "$f" ] || continue
    cand=$((10#$(basename "$f")))
    [ "$cand" -gt "$n" ] && n=$cand
  done
  FAKE_GH_DIR="$d" gh issue edit "$n" --add-label dl/blocked >/dev/null
  printf '%s\n' "$n"
}
BLGH="$work/blgh-1"; mkdir -p "$BLGH"
LV_BISO="2026-11-14T00:00:00Z"
TB=$(date -d "$LV_BISO" +%s%3N)
n1=$(bgh_issue "$BLGH" "Awaiting a human call" "Implementer report; the loop parked.

## Questions
Keep or delete the old snapshots?")
printf '%s dl/blocked\n' "$LV_BISO" >"$BLGH/timeline/$n1"
lvfresh

# (f1) older than the 4h default (5 days here) → the exact wake line, rc 0, one log line
LV_NOW=$((TB + 5 * 86400000))
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH" GH_REPO=owner/fixture
expect "blocked rc 0: a 5-day dl/blocked ticket is woken (a healthy sidecar still rc 0)" "0" "$LV_RC"
expect "blocked: the exact wake line (ticket, human age, the question's first line)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Keep or delete the old snapshots?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked log: the wake is recorded with the exact age, no resumable/approx flags" \
  "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=0 approx=0' "$wl" 2>/dev/null)"
expect "blocked: exactly ONE line hit the TTY (the healthy core added no WAKE/WEDGE)" \
  "1" "$(wk_n)"
expect "blocked: the healthy core still logs its HEALTHY line (existing contract untouched)" \
  "1" "$(grep -cF ' HEALTHY' "$wl" 2>/dev/null)"
echo "$LV_LINE" | grep -qF "watch: queued BLOCKED n=1" && pass "blocked: the one-shot announces the queue" \
  || fail "blocked announce line: $LV_LINE"

# (f2) younger than the default (3h < 4h) → silent
LV_NOW=$((TB + 3 * 3600000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH" GH_REPO=owner/fixture
expect "blocked rc 0: a 3h ticket under the 4h default is a clean no-op" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "a young blocked ticket woke anyway" \
  || pass "blocked: a young ticket is silent (the threshold is not crossed)"
[ -n "$(grep -F ' BLOCKED' "$wl" 2>/dev/null)" ] && fail "a young ticket left a BLOCKED log line: $(grep -F ' BLOCKED' "$wl")" \
  || pass "blocked: a young ticket leaves no BLOCKED log line"

# (f3) the seam is honoured; a MALFORMED value (08 — invalid octal bait) falls back to the
# DEFAULT silently (same posture as the other runtime thresholds). Private tracker: at this
# clock the main tracker's ticket 1 would be due and muddy the absence assert.
BLGH_M="$work/blgh-mal"; mkdir -p "$BLGH_M"
LBISO="2026-11-13T00:00:00Z"; TB2=$(date -d "$LBISO" +%s%3N)
mn=$(bgh_issue "$BLGH_M" "Quick park" "Parked on a review.

## Questions
Is the bound right?")
printf '%s dl/blocked\n' "$LBISO" >"$BLGH_M/timeline/$mn"
LV_NOW=$((TB2 + 61000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_M" GH_REPO=owner/fixture MULTIPI_WATCH_BLOCKED_MS=60000
expect "blocked seam: MULTIPI_WATCH_BLOCKED_MS=60000 wakes a 61 s ticket (exact age in the log)" \
  "1" "$(grep -cF ' BLOCKED n=1 age=61000 resumed=0 approx=0' "$wl" 2>/dev/null)"
BLGH_M2="$work/blgh-mal2"; mkdir -p "$BLGH_M2"
bgh_issue "$BLGH_M2" "Under default" "Still inside the default window.

## Questions
Wait or nudge?" >/dev/null
LBISO2="2026-11-13T06:00:00Z"; TB2B=$(date -d "$LBISO2" +%s%3N)
printf '%s dl/blocked\n' "$LBISO2" >"$BLGH_M2/timeline/1"
LV_NOW=$((TB2B + 3 * 3600000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_M2" GH_REPO=owner/fixture MULTIPI_WATCH_BLOCKED_MS=08
expect "blocked seam: 08 does not crash the check (invalid octal), rc 0" "0" "$LV_RC"
[ -n "$(grep -F ' BLOCKED' "$wl" 2>/dev/null)" ] && \
  fail "a leading-zero seam honoured 08 as 8 ms and woke a ticket under the 4h default" || \
  pass "blocked: a leading-zero MULTIPI_WATCH_BLOCKED_MS fell back to the default (silently, no crash)"

# (f3b) ticket #183: the question is in an OLDER comment; a newer comment has no question.
BLGH_Q="$work/blgh-q"; mkdir -p "$BLGH_Q"
nq=$(bgh_issue "$BLGH_Q" "Question earlier in the thread" "Implementer report; the loop parked.")
FAKE_GH_DIR="$BLGH_Q" gh issue comment "$nq" --body "## Questions
Which bucket holds the fixtures?" >/dev/null
FAKE_GH_DIR="$BLGH_Q" gh issue comment "$nq" --body "Orchestrator note: parked for the operator." >/dev/null
printf '%s dl/blocked\n' "$LV_BISO" >"$BLGH_Q/timeline/$nq"
LV_NOW=$((TB + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_Q" GH_REPO=owner/fixture
expect "blocked (#183): the nudge names the question of an older comment" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Which bucket holds the fixtures?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"

# (f4) dedupe: at most one wake per ticket per 24h (ledger: the watch log), then re-arm.
# The three steps SHARE the ledger (no lvfresh between them): wake → +1h skip → +25h re-wake.
LV_NOW=$((TB2 + 61000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_M" GH_REPO=owner/fixture MULTIPI_WATCH_BLOCKED_MS=60000
expect "blocked dedupe step 1: the first wake lands (exact line, age 1m)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 1m — "Is the bound right?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked dedupe step 1: exactly one wake entry in the ledger" "1" "$(grep -cF ' BLOCKED n=1 ' "$wl" 2>/dev/null)"
LV_NOW=$((TB2 + 61000 + 3600000))
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_M" GH_REPO=owner/fixture MULTIPI_WATCH_BLOCKED_MS=60000
expect "blocked dedupe step 2: still within 24h of the wake → rc 0, no second TTY line" "0" "$LV_RC"
expect "blocked dedupe step 2: the TTY still carries exactly one line" "1" "$(wk_n)"
expect "blocked dedupe step 2: the suppression is logged with its reason" "1" "$(grep -cF ' BLOCKED-SKIP n=1' "$wl" 2>/dev/null)"
expect "blocked dedupe step 2: the ledger still holds a single wake entry" "1" "$(grep -cF ' BLOCKED n=1 ' "$wl" 2>/dev/null)"
LV_NOW=$((TB2 + 61000 + 25 * 3600000))
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_M" GH_REPO=owner/fixture MULTIPI_WATCH_BLOCKED_MS=60000
expect "blocked dedupe step 3: 25h after the wake the window lapsed → woken again" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 25h1m — "Is the bound right?". Resume or drop it.' \
  "$(wk_msgs | wk_seqnorm | tail -1)"
expect "blocked dedupe step 3: the ledger now carries TWO wake entries for the ticket" \
  "2" "$(grep -cF ' BLOCKED n=1 ' "$wl" 2>/dev/null)"

# (f5) resumable: every "Depends on #k" verifiably MERGED (closed + dl/merged, ticket #186)
# → the explicit now-resumable line
BLGH_R="$work/blgh-resum"; mkdir -p "$BLGH_R"
FAKE_GH_DIR="$BLGH_R" gh issue create "Parser follow-up (unblocked)" "Waiting on the parser ticket to land.
Depends on #2

## Questions
May we proceed now?" >/dev/null
FAKE_GH_DIR="$BLGH_R" gh issue create "parser ticket" "the dependency" >/dev/null
FAKE_GH_DIR="$BLGH_R" gh issue close 2 >/dev/null
FAKE_GH_DIR="$BLGH_R" gh issue edit 2 --add-label dl/merged >/dev/null
FAKE_GH_DIR="$BLGH_R" gh issue edit 1 --add-label dl/blocked >/dev/null
LRISO="2026-11-15T00:00:00Z"; TL=$(date -d "$LRISO" +%s%3N)
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_R/timeline/1"
LV_NOW=$((TL + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_R" GH_REPO=owner/fixture
expect "blocked resumable: the now-resumable wording (every Depends-on MERGED)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "May we proceed now?". Its dependencies are all merged — now resumable. Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked resumable: the log flags resumed=1" "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=1 approx=0' "$wl" 2>/dev/null)"

# (f5b) (#186 review round 1) the loop's OWN dependency shape: a merged ticket carries its
# area label TOO (area labels are set at creation; setLifecycleLabel retires only lifecycle
# labels). The resumable claim must survive a multi-label dependency — the dependency-label
# extraction joins its lines (tr '\n' ' ') exactly like the blocked ticket's own-label scan;
# without the join a two-label dlabs never matches *" dl/merged "* and the claim dies for the
# NORMAL case (review repro: case C resumed=0).
BLGH_R2="$work/blgh-resum-2lab"; mkdir -p "$BLGH_R2"
FAKE_GH_DIR="$BLGH_R2" gh issue create "Parser follow-up (two-label dep)" "Waiting on the parser ticket to land.
Depends on #2

## Questions
May we proceed now with two labels?" >/dev/null
FAKE_GH_DIR="$BLGH_R2" gh issue create "parser ticket" "the dependency" >/dev/null
FAKE_GH_DIR="$BLGH_R2" gh issue close 2 >/dev/null
FAKE_GH_DIR="$BLGH_R2" gh issue edit 2 --add-label dl/merged >/dev/null
FAKE_GH_DIR="$BLGH_R2" gh issue edit 2 --add-label dl/area/scripts >/dev/null
FAKE_GH_DIR="$BLGH_R2" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_R2/timeline/1"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_R2" GH_REPO=owner/fixture
expect "blocked resumable (two-label dep): the now-resumable wording survives the area label" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "May we proceed now with two labels?". Its dependencies are all merged — now resumable. Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked resumable (two-label dep): the log flags resumed=1" "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=1 approx=0' "$wl" 2>/dev/null)"

# (f6) mixed deps: one dep MERGED, one still OPEN → NOT claimed (the plain line, resumed=0)
BLGH_X="$work/blgh-mixed"; mkdir -p "$BLGH_X"
FAKE_GH_DIR="$BLGH_X" gh issue create "Two dependencies" "Waiting on two tickets.
Depends on: #2, #4

## Questions
Can we start either?" >/dev/null
FAKE_GH_DIR="$BLGH_X" gh issue create "dependency A" "done" >/dev/null
FAKE_GH_DIR="$BLGH_X" gh issue create "dependency B" "still open" >/dev/null
FAKE_GH_DIR="$BLGH_X" gh issue close 2 >/dev/null
FAKE_GH_DIR="$BLGH_X" gh issue edit 2 --add-label dl/merged >/dev/null
FAKE_GH_DIR="$BLGH_X" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_X/timeline/1"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_X" GH_REPO=owner/fixture
expect "blocked mixed deps: an OPEN dependency keeps the plain line (no resumable claim)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Can we start either?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked mixed deps: the log keeps resumed=0 (never claimed on partial closure)" \
  "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=0 approx=0' "$wl" 2>/dev/null)"

# (f6b) (#186) closed WITHOUT dl/merged — the hand-closed shape: it suppresses the claim
# exactly like an open dependency does (done = MERGED: closed AND the label).
BLGH_CM="$work/blgh-closed-merged"; mkdir -p "$BLGH_CM"
FAKE_GH_DIR="$BLGH_CM" gh issue create "Hand-closed dep" "Parked behind a hand-closed ticket.
Depends on #2

## Questions
Is the work really done?" >/dev/null
FAKE_GH_DIR="$BLGH_CM" gh issue create "hand-closed dependency" "closed without the label" >/dev/null
FAKE_GH_DIR="$BLGH_CM" gh issue close 2 >/dev/null
FAKE_GH_DIR="$BLGH_CM" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_CM/timeline/1"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_CM" GH_REPO=owner/fixture
expect "blocked (#186): a CLOSED-not-MERGED dependency suppresses the claim" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Is the work really done?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked (#186): the log keeps resumed=0 (closed alone is never the claim)" \
  "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=0 approx=0' "$wl" 2>/dev/null)"

# (f7) fallback: no timeline file → updatedAt is used AND flagged approx=1 (the timeline
# call itself is provable in the fake's calls.log — the preference is real, not guessed)
BLGH_F="$work/blgh-fall"; mkdir -p "$BLGH_F"
FAKE_GH_DIR="$BLGH_F" gh issue create "No timeline" "Parked; the timeline is missing.

## Questions
Which one?" >/dev/null
FAKE_GH_DIR="$BLGH_F" gh issue edit 1 --add-label dl/blocked >/dev/null
FLISO="2026-11-16T00:00:00Z"; TF=$(date -d "$FLISO" +%s%3N)
printf '%s\n' "$FLISO" >"$BLGH_F/ts/1"
LV_NOW=$((TF + 5 * 3600000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_F" GH_REPO=owner/fixture
expect "blocked fallback: the updatedAt age still wakes (5h > 4h default)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5h0m — "Which one?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked fallback: the approximation is flagged approx=1 in the log (not silent)" \
  "1" "$(grep -cF ' BLOCKED n=1 age=18000000 resumed=0 approx=1' "$wl" 2>/dev/null)"
expect "blocked fallback: the timeline WAS attempted first (calls.log proves the preference)" \
  "1" "$(grep -cF 'repos/owner/fixture/issues/1/timeline' "$BLGH_F/calls.log" 2>/dev/null)"

# (f8) neither source parseable → BLOCKED-NO-AGE: the ticket is named, never guessed
BLGH_N="$work/blgh-noage"; mkdir -p "$BLGH_N"
FAKE_GH_DIR="$BLGH_N" gh issue create "No age at all" "Parked; no parseable time anywhere.

## Questions
When?" >/dev/null
FAKE_GH_DIR="$BLGH_N" gh issue edit 1 --add-label dl/blocked >/dev/null
printf 'not-a-date\n' >"$BLGH_N/ts/1"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_N" GH_REPO=owner/fixture
expect "blocked no-age: rc 0 (an unreadable timestamp never fails the check)" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "an age-less ticket woke with a guessed age" \
  || pass "blocked no-age: nothing is injected (no guessed age)"
expect "blocked no-age: the skip is logged with the ticket named" "1" "$(grep -cF ' BLOCKED-NO-AGE n=1' "$wl" 2>/dev/null)"

# (f9) offline: no usable gh (dead stub — auth fails) and a failing issue list are
# SILENT SKIPS — rc 0, no wake, no daemon-fatal error
BLGH_O="$work/blgh-off"; mkdir -p "$BLGH_O"
FAKE_GH_DIR="$BLGH_O" gh issue create "Old and blocked" "Parked.

## Questions
Why?" >/dev/null
FAKE_GH_DIR="$BLGH_O" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LV_BISO" >"$BLGH_O/timeline/1"
mkdir -p "$work/blgh-nox"; printf '#!/bin/sh\nexit 1\n' >"$work/blgh-nox/gh"; chmod +x "$work/blgh-nox/gh"
LV_NOW=$((TB + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_O" GH_REPO=owner/fixture PATH="$work/blgh-nox:$PATH"
expect "blocked offline: an unusable gh degrades to a silent skip (rc 0)" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "a wake fired while gh was unreachable" \
  || pass "blocked offline: no wake when gh is unavailable"
[ -n "$(grep -F ' BLOCKED' "$wl" 2>/dev/null)" ] && fail "an offline check left BLOCKED log lines" \
  || pass "blocked offline: the skip leaves no BLOCKED log line (silent by design)"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_O" GH_REPO=owner/fixture FAKE_GH_FAIL_ISSUE_LIST=1
expect "blocked offline: a failing issue list is a silent skip too (rc 0)" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "a wake fired despite the failing list" \
  || pass "blocked offline: no wake when the tracker list fails"

# (f10) a tracker with NO dl/blocked ticket: the check is a no-op (the list call only)
BLGH_E="$work/blgh-empty"; mkdir -p "$BLGH_E"
FAKE_GH_DIR="$BLGH_E" gh issue create "Plain open ticket" "nothing blocked here" >/dev/null
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_E" GH_REPO=owner/fixture
expect "blocked empty: a tracker without dl/blocked tickets is a quiet no-op (rc 0)" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "a wake fired with no blocked ticket" \
  || pass "blocked empty: no wake, no log line, the healthy no-op stands"

# (f11) probe throttle (ticket #104 gate revision): the tracker probe (gh auth + issue
# list, plus the per-ticket calls) runs at most once per BLOCKED_PROBE_THROTTLE_MS
# (15 min), ledgered by `BL-PROBE` lines in the watch log — INDEPENDENT of the 24h
# per-ticket wake dedupe. A 60 s daemon tick must not spend API calls every tick.
BLGH_T="$work/blgh-thr"; mkdir -p "$BLGH_T"
bgh_issue "$BLGH_T" "Awaiting a human call (throttle)" "Parked on a decision.

## Questions
Throttle me gently?" >/dev/null
THR_ISO="2026-11-17T00:00:00Z"; THR_T=$(date -d "$THR_ISO" +%s%3N)
printf '%s dl/blocked\n' "$THR_ISO" >"$BLGH_T/timeline/1"
LV_NOW=$((THR_T + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_T" GH_REPO=owner/fixture
expect "blocked throttle: the first probe wakes the overdue ticket" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Throttle me gently?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked throttle: the probe stamps exactly one BL-PROBE ledger line" "1" "$(grep -cF ' BL-PROBE' "$wl" 2>/dev/null)"
thr_calls_before=$(wc -l <"$BLGH_T/calls.log" 2>/dev/null || echo 0)
LV_NOW=$((LV_NOW + 60000))   # 1 min later: inside the throttle window AND the 24h dedupe
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_T" GH_REPO=owner/fixture
expect "blocked throttle rc 0: a throttled tick is still a clean no-op" "0" "$LV_RC"
expect "blocked throttle: a tick inside the 15-min window makes ZERO tracker calls" \
  "$thr_calls_before" "$(wc -l <"$BLGH_T/calls.log" 2>/dev/null || echo 0)"
expect "blocked throttle: the throttle short-circuits BEFORE the per-ticket dedupe (no BLOCKED-SKIP)" \
  "0" "$(grep -cF ' BLOCKED-SKIP' "$wl" 2>/dev/null)"
expect "blocked throttle: no second wake (the inbox still holds one intent)" "1" "$(wk_n)"
expect "blocked throttle: the ledger still carries exactly one BL-PROBE stamp" "1" "$(grep -cF ' BL-PROBE' "$wl" 2>/dev/null)"
LV_NOW=$((THR_T + 5 * 86400000 + 90060000))   # 25h+1m after the wake: 24h dedupe lapsed, throttle long past
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_T" GH_REPO=owner/fixture
expect "blocked throttle: 25h+1m later (dedupe lapsed) the second probe wakes again" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 6d — "Throttle me gently?". Resume or drop it.' \
  "$(wk_msgs | wk_seqnorm | tail -1)"
expect "blocked throttle: the inbox holds the fresh re-wake (the 25h-old first intent aged out and was TTL-swept)" "1" "$(wk_n)"
expect "blocked throttle: the second probe stamped a second BL-PROBE line (and a second ledger entry)" \
  "2" "$(grep -cF ' BL-PROBE' "$wl" 2>/dev/null)"
expect "blocked throttle: the ledger carries two wake entries at the exact ages (5d at the first wake, 6d at the re-wake)" \
  "2" "$(grep -cE ' BLOCKED n=1 age=(432000000|522060000) resumed=0 approx=0' "$wl" 2>/dev/null)"

# (f12) the throttle bounds PROBING; it never eats a due wake: with no live session
# target at probe time the wake is log-only (the 24h window does NOT start), a
# target-ready check inside the throttle window stays silent and makes ZERO tracker
# calls, and the due wake lands the moment the throttle window lapses — deferred at
# most one period, far inside the 24h dedupe window (the wake, not the throttle, owns
# the cadence).
BLGH_C="$work/blgh-nothy"; mkdir -p "$BLGH_C"
bgh_issue "$BLGH_C" "Awaiting a human call (no TTY first)" "Parked on a decision.

## Questions
Any TTY nearby?" >/dev/null
NOHY_ISO="2026-11-17T06:00:00Z"; NOHY_T=$(date -d "$NOHY_ISO" +%s%3N)
printf '%s dl/blocked\n' "$NOHY_ISO" >"$BLGH_C/timeline/1"
LV_NOW=$((NOHY_T + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0 "$DPID"          # a dead pid: no live session to target
lvwatch FAKE_GH_DIR="$BLGH_C" GH_REPO=owner/fixture
expect "blocked no-target probe rc 0: a due ticket with no live session target stays rc 0" "0" "$LV_RC"
[ "$(wk_n)" -gt 0 ] && fail "a no-target probe queued an intent" \
  || pass "blocked no-target probe: nothing is queued (the wake cannot land)"
expect "blocked no-target probe: the log-only BLOCKED-NO-TARGET line is written (window does NOT start)" \
  "1" "$(grep -cF ' BLOCKED-NO-TARGET n=1' "$wl" 2>/dev/null)"
expect "blocked no-target probe: the completed sweep still stamps BL-PROBE (the cost is paid once)" \
  "1" "$(grep -cF ' BL-PROBE' "$wl" 2>/dev/null)"
nhc_before=$(wc -l <"$BLGH_C/calls.log" 2>/dev/null || echo 0)
LV_NOW=$((LV_NOW + 60000))
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_C" GH_REPO=owner/fixture
expect "blocked wake-deferral: the target is back but the throttle window is not lapsed — still silent" \
  "0" "$( [ "$(wk_n)" -gt 0 ] && echo 1 || echo 0)"
expect "blocked wake-deferral: the throttled check made ZERO tracker calls" \
  "$nhc_before" "$(wc -l <"$BLGH_C/calls.log" 2>/dev/null || echo 0)"
LV_NOW=$((LV_NOW + 900000))   # 16 min after the stamp: the throttle window has lapsed
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_C" GH_REPO=owner/fixture
expect "blocked wake-deferral: the moment probing is permitted again, the due wake lands" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Any TTY nearby?". Resume or drop it.' \
  "$(wk_msgs | wk_seqnorm | tail -1)"
expect "blocked wake-deferral: the late wake starts the 24h window (one BLOCKED entry)" \
  "1" "$(grep -cF ' BLOCKED n=1 ' "$wl" 2>/dev/null)"

# (f13) throttle boundary, keyed off the ledger (the timestamps are seeded directly —
# the arithmetic is what is under test): a stamp EXACTLY 15 min old permits the probe;
# one 1 ms newer still throttles.
BLGH_B="$work/blgh-bound"; mkdir -p "$BLGH_B"
FAKE_GH_DIR="$BLGH_B" gh issue create "Boundary parking" "Plain open ticket.

## Questions
Boundary?" >/dev/null
LV_NOW=$((THR_T + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
printf '%s BL-PROBE\n' "$((LV_NOW - 900000))" >"$wl"
bb_before=$(wc -l <"$BLGH_B/calls.log" 2>/dev/null || echo 0)
lvwatch FAKE_GH_DIR="$BLGH_B" GH_REPO=owner/fixture
expect "blocked throttle boundary: a stamp exactly 900000 ms old permits the probe (auth + list)" \
  "$((bb_before + 2))" "$(wc -l <"$BLGH_B/calls.log" 2>/dev/null || echo 0)"
lvfresh
mkstate idle 1000 0 0
printf '%s BL-PROBE\n' "$((LV_NOW - 899999))" >"$wl"
bb_before=$(wc -l <"$BLGH_B/calls.log" 2>/dev/null || echo 0)
lvwatch FAKE_GH_DIR="$BLGH_B" GH_REPO=owner/fixture
expect "blocked throttle boundary: a stamp 899999 ms old still throttles (zero tracker calls)" \
  "$bb_before" "$(wc -l <"$BLGH_B/calls.log" 2>/dev/null || echo 0)"

# (f14) timeline pagination: a chatty ticket's newest dl/blocked event may sit past
# the first 100 events — the probe must paginate; `--paginate --slurp` keeps the
# concatenated pages one array, so the newest-event-wins max() semantics survive.
BLGH_P="$work/blgh-page"; mkdir -p "$BLGH_P"
FAKE_GH_DIR="$BLGH_P" gh issue create "Chatty ticket" "Parked several times.

## Questions
Which park?" >/dev/null
FAKE_GH_DIR="$BLGH_P" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n%s dl/blocked\n' "2026-11-14T00:00:00Z" "2026-11-15T00:00:00Z" >"$BLGH_P/timeline/1"
LV_NOW=$((TL + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_P" GH_REPO=owner/fixture
expect "blocked pagination: the age comes from the NEWEST of several dl/blocked events (5d, not 6d)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Which park?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked pagination: the timeline call paginates and slurps into one array" \
  "1" "$(grep -cF -e 'api --paginate --slurp repos/owner/fixture/issues/1/timeline' "$BLGH_P/calls.log" 2>/dev/null)"

# (f15) dep-cluster scoping: only the FIRST reference cluster after each "Depends on"
# marker is collected — a parenthetical mention ("#3 for the related note") is
# context, not a dependency. Claiming resumable while a referenced ticket is OPEN
# would be the dangerous false claim, so the scoping must exclude it.
BLGH_D="$work/blgh-clust"; mkdir -p "$BLGH_D"
FAKE_GH_DIR="$BLGH_D" gh issue create "Cluster scoping" "Waiting on the parser.
Depends on #2 (see #3 for the related note)

## Questions
Go?" >/dev/null
FAKE_GH_DIR="$BLGH_D" gh issue create "the closed dep" "done" >/dev/null
FAKE_GH_DIR="$BLGH_D" gh issue create "related, still open" "open" >/dev/null
FAKE_GH_DIR="$BLGH_D" gh issue close 2 >/dev/null
FAKE_GH_DIR="$BLGH_D" gh issue edit 2 --add-label dl/merged >/dev/null
FAKE_GH_DIR="$BLGH_D" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_D/timeline/1"
LV_NOW=$((TL + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_D" GH_REPO=owner/fixture
expect "blocked dep-cluster: a parenthetical #ref on the marker line is NOT a dependency (claim stands)" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "Go?". Its dependencies are all merged — now resumable. Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked dep-cluster: the log flags resumed=1" "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=1 approx=0' "$wl" 2>/dev/null)"

# (f16) dep-cap refusal: MORE THAN 10 distinct dependencies cannot all be verified —
# claiming "now resumable" from a truncated list would be the dangerous false claim,
# so the scan refuses (plain line, resumed=0). EXACTLY 10 are fully verifiable:
# the claim stays allowed.
BLGH_K11="$work/blgh-cap11"; mkdir -p "$BLGH_K11"
FAKE_GH_DIR="$BLGH_K11" gh issue create "Eleven dependencies" "Parking with an unusually long dependency list.
Depends on #2, #3, #4, #5, #6, #7, #8, #9, #10, #11, #12

## Questions
All closed?" >/dev/null
for k in 2 3 4 5 6 7 8 9 10 11 12; do FAKE_GH_DIR="$BLGH_K11" gh issue create "dep $k" "done" >/dev/null; done
for k in 2 3 4 5 6 7 8 9 10 11 12; do FAKE_GH_DIR="$BLGH_K11" gh issue close "$k" >/dev/null; done
FAKE_GH_DIR="$BLGH_K11" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_K11/timeline/1"
LV_NOW=$((TL + 5 * 86400000))
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_K11" GH_REPO=owner/fixture
expect "blocked dep cap: 11 closed deps (cap exceeded) REFUSES the resumable claim" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "All closed?". Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked dep cap: the log keeps resumed=0 (unverifiable above the cap, never claimed)" \
  "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=0 approx=0' "$wl" 2>/dev/null)"
BLGH_K10="$work/blgh-cap10"; mkdir -p "$BLGH_K10"
FAKE_GH_DIR="$BLGH_K10" gh issue create "Ten dependencies" "Parking with a long dependency list.
Depends on #2, #3, #4, #5, #6, #7, #8, #9, #10, #11

## Questions
All closed, exactly ten?" >/dev/null
for k in 2 3 4 5 6 7 8 9 10 11; do FAKE_GH_DIR="$BLGH_K10" gh issue create "dep $k" "done" >/dev/null; done
for k in 2 3 4 5 6 7 8 9 10 11; do FAKE_GH_DIR="$BLGH_K10" gh issue close "$k" >/dev/null; done
for k in 2 3 4 5 6 7 8 9 10 11; do FAKE_GH_DIR="$BLGH_K10" gh issue edit "$k" --add-label dl/merged >/dev/null; done
FAKE_GH_DIR="$BLGH_K10" gh issue edit 1 --add-label dl/blocked >/dev/null
printf '%s dl/blocked\n' "$LRISO" >"$BLGH_K10/timeline/1"
lvfresh
mkstate idle 1000 0 0
lvwatch FAKE_GH_DIR="$BLGH_K10" GH_REPO=owner/fixture
expect "blocked dep cap: exactly 10 merged deps (fully verifiable) keep the claim" \
  'BLOCKED [seq=<seq>] (multipi-watch): #1 has awaited a human decision for 5d — "All closed, exactly ten?". Its dependencies are all merged — now resumable. Resume or drop it.' \
  "$(wk_first_msg | wk_seqnorm)"
expect "blocked dep cap: the log flags resumed=1 at the exact cap" "1" "$(grep -cF ' BLOCKED n=1 age=432000000 resumed=1 approx=0' "$wl" 2>/dev/null)"

rm -rf "$BLGH" "$BLGH_M" "$BLGH_M2" "$BLGH_R" "$BLGH_R2" "$BLGH_X" "$BLGH_CM" "$BLGH_F" "$BLGH_N" "$BLGH_O" "$BLGH_E" "$work/blgh-nox" "$BLGH_T" "$BLGH_C" "$BLGH_B" "$BLGH_P" "$BLGH_D" "$BLGH_K11" "$BLGH_K10"

# Doc agreement (round-3 fold 4): the spec's --daemon sentence and the script header must
# tell the same story — the script does NOT self-daemonize; the extension's detached spawn
# IS the detach, manual launches need the operator's setsid.
LV_SPEC="$plugin/docs/superpowers/specs/2026-11-15-orchestrator-liveness.md"
grep -qF "does NOT self-daemonize" "$LV_SPEC" && \
  grep -qF "does NOT self-daemonize" "$plugin/scripts/multipi-watch.sh" && \
  pass "spec §4 and the watch header agree: the script does NOT self-daemonize" || \
  fail "spec §4 / the watch header disagree on self-daemonization"
rm -rf "$lvhome" "$work/lv-meminfo"
kill "$LVPID" 2>/dev/null || true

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
#      not name has no budget; suppressed at zero and under `prose: false`; the rc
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
# An absent prose block runs the DEFAULT map (implementer 400): 500 is over, 800-analyst is at budget.
printf '{"base_branch":"main"}' >"$bdbase/budget-config.json"
printf '{"85":{"pid":1,"role":"implementer","worktree":"%s/wt-85","startedAt":1,"status":"done","endedAt":2,"reportWords":500},"86":{"pid":1,"role":"analyst","worktree":"%s/wt-86","startedAt":1,"status":"done","endedAt":2,"reportWords":800}}' \
  "$bddir_state" "$bddir_state" >"$bddir_state/dispatch.json"
board MULTIPI_CONFIG="$bdbase/budget-config.json"
echo "$BOARD_OUT" | grep -qxF "over-budget reports: 1 implementer" && \
  pass "board: an absent prose block counts against the default map (an at-budget report never counts)" || \
  fail "board default map: $(grep -F over-budget <<<"$BOARD_OUT" || echo '<none>')"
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
    (cd "$HOLD_REPO" && env MULTIPI_HOME="$HOLD_HOME" FAKE_GH_DIR="$HOLD_GH" \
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
  printf '{"base_branch":"main","fast_check":"true"}\n' >"$TR_REPO/.devloop.json"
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
    (cd "$TR_REPO" && env MULTIPI_HOME="$TR_HOME" FAKE_GH_DIR="$TR_GH" \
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
# the installed script resolves it (installed targets have no templates/ dir).
vb_inst="$work/vbrief-install"
git init -q -b main "$vb_inst"
( cd "$vb_inst" && git commit -q --allow-empty -m "base" )
bash "$plugin/scripts/install.sh" "$vb_inst" >/dev/null 2>&1
[ -f "$vb_inst/scripts/verify-brief.template.md" ] && pass "install ships the brief template beside the scripts" || fail "no verify-brief.template.md in the installed scripts"
cmp -s "$vb_inst/scripts/verify-brief.template.md" "$plugin/templates/verify-brief.md" && pass "the installed template is a byte-identical copy" || fail "installed template drifts"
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

# --- the spec ledger writers (ticket #188: scripts/ledger.sh) ----------------------
# seed/tickets/tick/add on a self-contained fixture: its own bare origin, clone, tracker
# and state dir (<MULTIPI_HOME>/ledger-proj — isolated from every other section's state).
# The legs drive EVERY pinned exit code, including rc 3 on a corrupt base ledger with the
# line number named and rc 2 on bad usage. The seed grammar is the plan's `## Ledger`
# section: entry heads carry the PRD's own ##/### markers (tolerated as the coverage
# parser tolerates them); `<heading> → out of scope: <reason>` entries map to plain
# bullets under the ledger's `## Out of scope` (ticket #192). The plan tickets' `Ledger:`
# lines number the seeded rows (` — #<n>`, title→issue resolution shared with `tickets`,
# ticket #192): the planned titles exist in the tracker BEFORE the first run, because the
# skill flow raises the tickets first and a title matching no open issue is rc 2.
LG="$work/ledgergh"
LP="$work/ledger-proj"
mkdir -p "$LG"
git init -q --bare "$work/ledger-origin.git"
git clone -q "$work/ledger-origin.git" "$LP" 2>/dev/null
cd "$LP" || exit 1
mkdir -p docs
printf '# MINEWORLD PRD\n\n## World generation\n\n## Inventory\n\n### Water\n\n## Multiplayer\n' >docs/PRD.md
printf '{"base_branch":"main","docs":{"prd":"docs/PRD.md"}}\n' >.devloop.json
git add . && git commit -q -m "chore: ledger fixture" && git push -q origin main
# The two planned tickets exist BEFORE the first seed/tickets run (#192): both subcommands
# refuse a planned ticket title that matches no open issue (rc 2, before any branch write).
n1=$(FAKE_GH_DIR="$LG" gh issue create "Build caves" "the gap" | sed 's|.*/issues/||')
n2=$(FAKE_GH_DIR="$LG" gh issue create "Carve lakes" "the gap" | sed 's|.*/issues/||')
DORMANT="$work/ledger-dormant-cfg.json"
printf '{"base_branch":"main"}\n' >"$DORMANT"
led() { # led [CFG] ARGS... — ledger.sh in the fixture (cfg "" = none; stderr merged)
  local cfg=${1:-}
  shift
  local env_args=(FAKE_GH_DIR="$LG")
  [ -n "$cfg" ] && env_args+=(MULTIPI_CONFIG="$cfg")
  (cd "$LP" && env "${env_args[@]+"${env_args[@]}"}" bash "$plugin/scripts/ledger.sh" "$@") 2>&1
}
ledx() { # ledx ENVASSIGNMENT ARGS... — ledger.sh with ONE extra env assignment (stderr merged)
  local envassign=$1
  shift
  (cd "$LP" && env FAKE_GH_DIR="$LG" "$envassign" bash "$plugin/scripts/ledger.sh" "$@") 2>&1
}
lheads() { git -C "$LP" ls-remote --heads origin | awk '{print $2}' | sed 's|^refs/heads/||' | sort; }
ledge() { git -C "$LP" fetch -q origin && git -C "$LP" show "origin/$1:docs/PROGRESS.md"; }
jlen() { python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$1"; }

# The plans. The happy plan: two sections + one ### subsection + one out-of-scope entry;
# two tickets naming ledger rows (one ticket names several — repeated `Ledger:` lines).
cat >"$work/ledger-plan.md" <<'EOF'
# Plan — the first slice

## Ledger

## World generation
- [ ] Terrain is generated from a seed
- [ ] Caves appear below layer 10

### Water
- [ ] Lakes form in low terrain

## Inventory
- [ ] Items stack to 64

## Multiplayer → out of scope: PRD §9 Future

## Ticket: Build caves
Why: the gap.
Acceptance criteria:
- [ ] caves exist below layer 10
Depends on: none
Size: S
Visual: no
Ledger: Caves appear below layer 10

## Ticket: Carve lakes
Why: the gap.
Acceptance criteria:
- [ ] lakes form
Depends on: none
Size: S
Visual: no
Ledger: Lakes form in low terrain
Ledger: Ores are placed by depth
Ledger: Items stack to 64
EOF
sed 's/^Ledger: Lakes form in low terrain$/Ledger: No such row anywhere/' "$work/ledger-plan.md" >"$work/ledger-plan-bad.md"
printf '# Plan — no ledger\n\n## Ticket: Build caves\nWhy: x.\nAcceptance criteria:\n- [ ] a\nDepends on: none\nSize: S\nVisual: no\n' >"$work/ledger-plan-noled.md"

# --- usage: every bad-argument shape is rc 2 ---------------------------------------
out=$(led); rc=$?
expect "ledger: no subcommand is rc 2" "2" "$rc"
out=$(led "" bogus); rc=$?
expect "ledger: an unknown subcommand is rc 2" "2" "$rc"
out=$(led "" seed); rc=$?
expect "ledger: seed without a plan file is rc 2" "2" "$rc"
out=$(led "" tick x); rc=$?
expect "ledger: tick with a non-number is rc 2" "2" "$rc"
out=$(led "" add "some text"); rc=$?
expect "ledger: add without --under is rc 2" "2" "$rc"
out=$(led "" add "some text" --under "S" extra); rc=$?
expect "ledger: add with a trailing argument is rc 2" "2" "$rc"

# --- docs.prd unset: rc 2 on seed/tickets/tick, NEVER on add -----------------------
out=$(led "$DORMANT" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: seed with docs.prd unset is rc 2" "2" "$rc"
out=$(led "$DORMANT" tickets "$work/ledger-plan.md"); rc=$?
expect "ledger: tickets with docs.prd unset is rc 2" "2" "$rc"
out=$(led "$DORMANT" tick 1); rc=$?
expect "ledger: tick with docs.prd unset is rc 2" "2" "$rc"

# --- seed config errors ------------------------------------------------------------
out=$(led "" seed "$work/ledger-nope.md"); rc=$?
expect "ledger: seed with a missing plan file is rc 2" "2" "$rc"
out=$(led "" seed "$work/ledger-plan-noled.md"); rc=$?
expect "ledger: a seed plan with no ## Ledger section is rc 2" "2" "$rc"

# --- seed #1: the branch on origin with exactly the seeded ledger + the notes file ---
# #192: the rows the plan's tickets name are seeded NUMBERED (` — #<n>`), and the plan's
# out-of-scope entry maps to a plain bullet under the ledger's `## Out of scope`.
out=$(led "" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: seed writes the branch (rc 0)" "0" "$rc"
echo "$(lheads)" | grep -qxF "dl/ledger-prd-md-1" &&
  pass "ledger: the seeded branch exists on origin as dl/ledger-prd-md-1" || fail "no -1 branch on origin: $(lheads)"
SEED1=$(cat <<EOF
# Progress — docs/PRD.md
<!-- multipi:ledger prd=docs/PRD.md -->

## World generation
- [ ] Terrain is generated from a seed
- [ ] Caves appear below layer 10 — #$n1

### Water
- [ ] Lakes form in low terrain — #$n2

## Inventory
- [ ] Items stack to 64 — #$n2

## Out of scope
- Multiplayer — PRD §9 Future
EOF
)
expect "ledger: the branch carries exactly the seeded ledger (numbered rows, oos bullet, plan order)" "$SEED1" "$(ledge dl/ledger-prd-md-1)"
SEEDGED="$(ledge dl/ledger-prd-md-1)"
[ "$(printf '%s\n' "$SEEDGED" | grep -c 'Multiplayer')" = 1 ] &&
  pass "ledger: the out-of-scope heading appears in no other section" ||
  fail "the out-of-scope heading appears elsewhere: $SEEDGED"
NOTE="$work/home/ledger-proj/notes/pr-dl_ledger-prd-md-1.md"
[ -f "$NOTE" ] && [ -n "$(head -n1 "$NOTE")" ] &&
  pass "ledger: the seed writes the branch's PR notes file" || fail "no notes file at $NOTE"

# --- seed round derivation ----------------------------------------------------------
out=$(led "" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: a second seed derives the next round (rc 0)" "0" "$rc"
echo "$(lheads)" | grep -qF "dl/ledger-prd-md-2" &&
  pass "ledger: the second branch is dl/ledger-prd-md-2 on origin" || fail "no -2 branch: $(lheads)"
# The post-merge leftover: merge.delete_branch removed the branches from origin, the local
# branches survive (a temp-worktree run leaves them behind) — the next round must count
# BOTH sides and land past the local maximum.
git -C "$LP" push -q origin :dl/ledger-prd-md-1 :dl/ledger-prd-md-2
out=$(led "" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: a residual LOCAL branch forces the next round past it (rc 0)" "0" "$rc"
echo "$(lheads)" | grep -qxF "dl/ledger-prd-md-3" &&
  pass "ledger: the third branch is dl/ledger-prd-md-3 on origin (local -1/-2 counted)" || fail "no -3 branch: $(lheads)"

# --- add: the pending queue, the refusals, and the ride on the next seed ------------
PENDING="$work/home/ledger-proj/ledger-pending.json"
out=$(led "" add "Sort the inventory by type" --under "Inventory"); rc=$?
expect "ledger: add queues a row (rc 0)" "0" "$rc"
[ -f "$PENDING" ] && grep -qF "Sort the inventory by type" "$PENDING" &&
  pass "ledger: the pending file holds the queued row" || fail "no pending row in $PENDING"
out=$(led "" add "Sort the inventory by type" --under "Inventory"); rc=$?
expect "ledger: a retried add is a no-op (rc 0)" "0" "$rc"
echo "$out" | grep -qF "already queued" &&
  pass "ledger: the retried add says already queued" || fail "no already-queued note: $out"
expect "ledger: the retried add did not duplicate the queue" "1" "$(jlen "$PENDING")"
out=$(led "" add "Deep cave ambience" --under "Fresh Caveats"); rc=$?
expect "ledger: add before any seed queues a section absent everywhere (rc 0)" "0" "$rc"
PENDING_BEFORE=$(cat "$PENDING")
out=$(led "" add "Sneaky" --under "Out of scope"); rc=$?
expect "ledger: add refuses --under \"Out of scope\" with rc 2" "2" "$rc"
expect "ledger: the refused add left the pending file untouched" "$PENDING_BEFORE" "$(cat "$PENDING")"
out=$(led "" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: seed with pending rows rides them (rc 0)" "0" "$rc"
SEED2=$(cat <<EOF
# Progress — docs/PRD.md
<!-- multipi:ledger prd=docs/PRD.md -->

## World generation
- [ ] Terrain is generated from a seed
- [ ] Caves appear below layer 10 — #$n1

### Water
- [ ] Lakes form in low terrain — #$n2

## Inventory
- [ ] Items stack to 64 — #$n2
- [ ] (new) Sort the inventory by type

## Fresh Caveats
- [ ] (new) Deep cave ambience

## Out of scope
- Multiplayer — PRD §9 Future
EOF
)
expect "ledger: the named section carries the (new) row, the absent section is appended, the oos bullet stays last" "$SEED2" "$(ledge dl/ledger-prd-md-4)"
expect "ledger: the seed cleared the pending file" "0" "$(jlen "$PENDING")"

# --- the ledger lands on main; seed on an identical base is rc 1 --------------------
git -C "$LP" merge -q --ff-only dl/ledger-prd-md-1 && git -C "$LP" push -q origin main
SNAP=$(lheads)
out=$(led "" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: seed yielding a ledger byte-identical to the base is rc 1" "1" "$rc"
expect "ledger: the rc-1 seed wrote no branch" "$SNAP" "$(lheads)"
# Rebuild the base for the tickets phase (#192 numbering moved earlier): the two rows the
# plan numbers go back to gaps, one already-ticked decoy and one numbered gap decoy stay —
# tickets must leave both untouched.
sed -i -e "s|^- \[ \] Caves appear below layer 10 — #$n1\$|- [ ] Caves appear below layer 10|" docs/PROGRESS.md
sed -i -e "s|^- \[ \] Lakes form in low terrain — #$n2\$|- [ ] Lakes form in low terrain|" docs/PROGRESS.md
sed -i -e "s|^- \[ \] Items stack to 64 — #$n2\$|- [x] Items stack to 64 — #7|" docs/PROGRESS.md
sed -i -e '/^- \[ \] Caves appear below layer 10$/a - [ ] Ores are placed by depth — #9' docs/PROGRESS.md
git add -A && git commit -q -m "chore: ledger fixture — numbered and ticked rows" && git push -q origin main

# --- tickets: rc 2 on a value matching no row, BEFORE any branch is written ---------
BEFORE=$(lheads)
out=$(led "" tickets "$work/ledger-plan-bad.md"); rc=$?
expect "ledger: a Ledger value matching no base row is rc 2" "2" "$rc"
echo "$out" | grep -qF "No such row anywhere" &&
  pass "ledger: the rc 2 names the offending value" || fail "the value is not named: $out"
expect "ledger: the rc-2 tickets run wrote no branch" "$BEFORE" "$(lheads)"

# --- tickets: the happy shape --------------------------------------------------------
# (the planned issues n1/n2 were created in the fixture setup — #192 resolves titles first)
out=$(led "" tickets "$work/ledger-plan.md"); rc=$?
expect "ledger: tickets numbers the rows (rc 0)" "0" "$rc"
TICKETED=$(cat <<EOF
# Progress — docs/PRD.md
<!-- multipi:ledger prd=docs/PRD.md -->

## World generation
- [ ] Terrain is generated from a seed
- [ ] Caves appear below layer 10 — #$n1
- [ ] Ores are placed by depth — #9

### Water
- [ ] Lakes form in low terrain — #$n2

## Inventory
- [x] Items stack to 64 — #7

## Out of scope
- Multiplayer — PRD §9 Future
EOF
)
expect "ledger: only the named gap rows gained — #<n>; numbered/ticked rows untouched" "$TICKETED" "$(ledge dl/ledger-prd-md-5)"
git -C "$LP" merge -q --ff-only dl/ledger-prd-md-5 && git -C "$LP" push -q origin main

# --- tickets rc 1: every named row is already numbered or ticked --------------------
BEFORE=$(lheads)
out=$(led "" tickets "$work/ledger-plan.md"); rc=$?
expect "ledger: tickets where every named row is numbered/ticked is rc 1" "1" "$rc"
expect "ledger: the rc-1 tickets run wrote no branch" "$BEFORE" "$(lheads)"

# --- tickets: the open-issue-list ceiling is LOUD, never silent (review round 1) -------
# MULTIPI_LEDGER_ISSUE_LIMIT caps the one open-issue query (the fix for the silent
# `--limit 500` ceiling): a list that REACHES the ceiling warns — an issue past it can
# never be matched, so the numbering gap must not hide — a list below it stays quiet, and
# a malformed value falls back to the silent default. Every run here is rc 1 (all named
# rows are already numbered), so the legs mutate nothing.
BEFORE=$(lheads)
out=$(led "" tickets "$work/ledger-plan.md"); rc=$?
expect "ledger: tickets below the issue-list ceiling is rc 1" "1" "$rc"
echo "$out" | grep -qF "ceiling" &&
  fail "ledger: a below-ceiling issue list must not warn of a ceiling: $out" ||
  pass "ledger: a below-ceiling issue list carries no ceiling warning"
out=$(ledx MULTIPI_LEDGER_ISSUE_LIMIT=1 tickets "$work/ledger-plan.md"); rc=$?
expect "ledger: tickets at the issue-list ceiling is rc 1 (nothing written, the gap stays visible)" "1" "$rc"
echo "$out" | grep -qF "ceiling" &&
  pass "ledger: an issue list AT the ceiling warns loudly, naming the seam" ||
  fail "no ceiling warning at the cap: $out"
echo "$out" | grep -qF "MULTIPI_LEDGER_ISSUE_LIMIT" &&
  pass "ledger: the ceiling warning names MULTIPI_LEDGER_ISSUE_LIMIT" ||
  fail "the ceiling warning does not name the seam: $out"
out=$(ledx MULTIPI_LEDGER_ISSUE_LIMIT=abc tickets "$work/ledger-plan.md"); rc=$?
expect "ledger: a malformed issue-list limit is rc 1 (the default applies)" "1" "$rc"
echo "$out" | grep -qF "ceiling" &&
  fail "ledger: a malformed limit must fall back silently: $out" ||
  pass "ledger: the malformed limit fell back to the silent default (no ceiling warning)"
expect "ledger: the ceiling legs wrote no branch" "$BEFORE" "$(lheads)"

# --- #192: the unmatched planned title is rc 2 on seed AND tickets, before any write ----
# The skill flow raises the tickets before the seed branch is written, so a planned ticket
# title matching no open issue means its rows would stay unnumbered forever. Both
# subcommands refuse with rc 2 naming the title; no branch rides a refusal (validation
# precedes any branch write — the ls-remote shape shows no new ledger branch).
UNRAISED="$work/ledger-plan-unraised.md"
sed 's/^## Ticket: Carve lakes$/## Ticket: Dig shafts/' "$work/ledger-plan.md" >"$UNRAISED"
BEFORE=$(lheads)
out=$(led "" seed "$UNRAISED"); rc=$?
expect "ledger: a seed plan whose ticket title matches no open issue is rc 2" "2" "$rc"
echo "$out" | grep -qF "Dig shafts" &&
  pass "ledger: the rc-2 seed names the planned ticket title" || fail "the title is not named: $out"
expect "ledger: the rc-2 seed wrote no branch (ls-remote: no new ledger branch)" "$BEFORE" "$(lheads)"
BEFORE=$(lheads)
out=$(led "" tickets "$UNRAISED"); rc=$?
expect "ledger: a tickets plan whose ticket title matches no open issue is rc 2" "2" "$rc"
echo "$out" | grep -qF "Dig shafts" &&
  pass "ledger: the rc-2 tickets names the planned ticket title" || fail "the title is not named: $out"
expect "ledger: the rc-2 tickets wrote no branch" "$BEFORE" "$(lheads)"

# --- #245: the die paths sweep their mktemp scratch (the EXIT-trap sweep) --------------
# cmd_seed/cmd_tickets create three mktemp scratch files BEFORE title/value validation.
# Every rc-2 refusal below therefore runs with the temps alive, and the suite drives
# these legs on every run (review-192: the leak scaled with test frequency). The trap
# sweep closes the leak path: drive a forced rc-2 run with a private TMPDIR, then
# assert no multipi-ledger.* scratch survives it.
LTMPSOAK="$work/ledger-tmpsoak"
mkdir -p "$LTMPSOAK"
out=$(ledx TMPDIR="$LTMPSOAK" seed "$UNRAISED"); rc=$?
expect "ledger: the temp-sweep leg drives the rc-2 title refusal" "2" "$rc"
expect "ledger: a die path leaves no multipi-ledger scratch in TMPDIR (the EXIT-trap sweep)" "" "$(ls -A "$LTMPSOAK")"

# --- #192: `Ledger: none` never triggers the match failure -----------------------------
# "Quiet helper" carries `Ledger: none` and matches no open issue: the seed writes the
# plan's one row numbered by the OTHER ticket, and the none ticket raises no error.
n3=$(FAKE_GH_DIR="$LG" gh issue create "Shiny builder" "the gap" | sed 's|.*/issues/||')
cat >"$work/ledger-plan-none.md" <<'EOF'
# Plan — the Ledger: none ticket

## Ledger

## Core
- [ ] Shiny new row

## Ticket: Shiny builder
Why: the gap.
Ledger: Shiny new row

## Ticket: Quiet helper
Why: no PRD requirement.
Ledger: none

## Out of scope
- sync
EOF
out=$(led "" seed "$work/ledger-plan-none.md"); rc=$?
expect "ledger: a Ledger: none ticket in a seedable plan seeds without error (rc 0)" "0" "$rc"
echo "$out" | grep -qF "Quiet helper" &&
  fail "ledger: the none ticket raised an error: $out" ||
  pass "ledger: the none ticket (title matching no issue) raised no error"
NONESED=$(cat <<EOF
# Progress — docs/PRD.md
<!-- multipi:ledger prd=docs/PRD.md -->

## Core
- [ ] Shiny new row — #$n3
EOF
)
expect "ledger: the none ticket seeds without numbering and without error" "$NONESED" "$(ledge dl/ledger-prd-md-6)"

# --- #192: ONE grammar on both parser sides — the plan.test.ts fixture strings ----------
# The excerpt below is quoted identically in tests/unit/plan.test.ts (the #192 shared-
# grammar test): one row, several rows via repeated lines, `Ledger: none`, a row absent
# from the ledger, and the two near-miss shapes (a checkbox prefix, trailing whitespace).
# The lint accepts exactly the rows seeded here — Terrain (trimmed), Caves, Lakes, Items.
# Ores is named by no ticket and stays a gap. The refused near-misses number nothing.
# "Quiet helper" matches no open issue here either: `Ledger: none` never triggers rc 2.
FAKE_GH_DIR="$LG" gh issue create "Stock shelves" "the gap" >/dev/null
FAKE_GH_DIR="$LG" gh issue create "Polish gems" "the gap" >/dev/null
n6=$(FAKE_GH_DIR="$LG" gh issue create "Set the weather" "the gap" | sed 's|.*/issues/||')
cat >"$work/ledger-plan-grammar.md" <<'EOF'
# Plan — the shared Ledger: grammar excerpt

## Ledger

## World generation
- [ ] Terrain is generated from a seed
- [ ] Caves appear below layer 10
- [ ] Ores are placed by depth

### Water
- [ ] Lakes form in low terrain

## Inventory
- [ ] Items stack to 64

## Ticket: Build caves

Why: it is needed.

- [ ] it works
Ledger: Caves appear below layer 10
Depends on: none
Size: S
Visual: no

## Ticket: Carve lakes

Why: it is needed.

- [ ] it works
Ledger: Lakes form in low terrain
Ledger: Items stack to 64
Depends on: none
Size: S
Visual: no

## Ticket: Quiet helper

Why: it is needed.

- [ ] it works
Ledger: none
Depends on: none
Size: S
Visual: no

## Ticket: Stock shelves

Why: it is needed.

- [ ] it works
Ledger: No such row anywhere
Depends on: none
Size: S
Visual: no

## Ticket: Polish gems

Why: it is needed.

- [ ] it works
Ledger: - [ ] Caves appear below layer 10
Depends on: none
Size: S
Visual: no

## Ticket: Set the weather

Why: it is needed.

- [ ] it works
Ledger: Terrain is generated from a seed   
Depends on: none
Size: S
Visual: no

## Out of scope
- sync
EOF
out=$(led "" seed "$work/ledger-plan-grammar.md"); rc=$?
expect "ledger: the shared-grammar plan seeds (rc 0)" "0" "$rc"
GRAMMARSED=$(cat <<EOF
# Progress — docs/PRD.md
<!-- multipi:ledger prd=docs/PRD.md -->

## World generation
- [ ] Terrain is generated from a seed — #$n6
- [ ] Caves appear below layer 10 — #$n1
- [ ] Ores are placed by depth

### Water
- [ ] Lakes form in low terrain — #$n2

## Inventory
- [ ] Items stack to 64 — #$n2
EOF
)
expect "ledger: the lint-accepted rows are exactly the rows seed numbered (grammar parity)" "$GRAMMARSED" "$(ledge dl/ledger-prd-md-7)"

# --- add against an existing base ledger: the section check fires --------------------
out=$(led "" add "Late enhancement" --under "Nonexistent Section"); rc=$?
expect "ledger: --under naming a section absent from an existing base ledger is rc 2" "2" "$rc"
out=$(led "" add "Late enhancement" --under "World generation"); rc=$?
expect "ledger: --under naming a section of the base ledger queues (rc 0)" "0" "$rc"

# --- add honors no docs.prd requirement: it queues normally with it unset ------------
out=$(led "$DORMANT" add "Queued before any seed" --under "Whenever"); rc=$?
expect "ledger: add with docs.prd unset queues normally (rc 0)" "0" "$rc"

# --- tick: the implementer's flip, the working tree and nothing else -----------------
LEDGER="$LP/docs/PROGRESS.md"
head_sha=$(git -C "$LP" rev-parse HEAD)
out=$(led "" tick "$n1"); rc=$?
expect "ledger: tick flips the rows carrying — #$n1 (rc 0)" "0" "$rc"
grep -q "^- \[x\] Caves appear below layer 10 — #$n1\$" "$LEDGER" &&
  pass "ledger: the ticked row is [x] with its ticket" || fail "tick did not flip the row"
grep -q '^- \[ \] Terrain is generated from a seed$' "$LEDGER" &&
  grep -q "^- \[ \] Lakes form in low terrain — #$n2\$" "$LEDGER" &&
  pass "ledger: tick left the other rows alone" || fail "tick touched other rows"
git -C "$LP" rev-parse HEAD | grep -qF "$head_sha" &&
  [ "$(git -C "$LP" status --porcelain)" = " M docs/PROGRESS.md" ] &&
  pass "ledger: tick edits the working tree only (no commit, no branch)" ||
  fail "tick changed more than the working tree: $(git -C "$LP" status --porcelain)"
ck_before=$(cksum "$LEDGER")
out=$(led "" tick 999); rc=$?
ck_after=$(cksum "$LEDGER")
expect "ledger: tick with no row for the number is rc 1" "1" "$rc"
expect "ledger: the rc-1 tick changed nothing" "$ck_before" "$ck_after"
out=$(led "" tick "$n1"); rc=$?
expect "ledger: tick again after the flip is rc 1 (nothing left to write)" "1" "$rc"
printf 'just prose\n' >>"$LEDGER"
out=$(led "" tick "$n2"); rc=$?
expect "ledger: tick on a corrupt working-tree ledger is rc 3" "3" "$rc"
echo "$out" | grep -qE "ledger: line [0-9]+" &&
  pass "ledger: the rc-3 tick names the offending line" || fail "no line named: $out"
git -C "$LP" checkout -- docs/PROGRESS.md

# --- #192: the merged first slice ends numbered AND ticked on origin/main --------------
# The seed branch (-7, the shared-grammar plan) carries the covered rows as
# `- [ ] <requirement> — #<n>`. A follow-up branch ticks one covered row (the working-tree
# tick) and merges: origin/main ends with `- [x] <requirement> — #<n>`. Without the
# numbering path the row would stay `- [ ]` forever, the section would never complete, and
# the next-slice analyst would re-plan merged work.
git -C "$LP" merge -q --ff-only dl/ledger-prd-md-7 && git -C "$LP" push -q origin main
git -C "$LP" checkout -q -b feat/192-tick-first-slice
out=$(led "" tick "$n1"); rc=$?
expect "ledger: the follow-up branch ticks the seeded row (rc 0)" "0" "$rc"
git -C "$LP" commit -qam "chore(ledger): tick the first-slice row (Refs #192)" &&
  git -C "$LP" push -q origin feat/192-tick-first-slice
git -C "$LP" checkout -q main && git -C "$LP" merge -q --ff-only feat/192-tick-first-slice &&
  git -C "$LP" push -q origin main
git -C "$LP" fetch -q origin
git -C "$LP" show origin/main:docs/PROGRESS.md | grep -q "^- \[x\] Caves appear below layer 10 — #$n1\$" &&
  pass "ledger: the merged first slice leaves the row numbered AND ticked on origin/main" ||
  fail "origin/main lacks the numbered+ticked row: $(git -C "$LP" show origin/main:docs/PROGRESS.md)"

# --- #245: the empty-reason oos bullet shape — the regression pin -----------------------
# `## <heading> → out of scope:` with an empty reason seeds as the bare `- <heading>`
# bullet under the final `## Out of scope` — no trailing marker (the #192 shape). No
# leg guarded the rendering, so review-192 parked the shape unpinned. This leg drives
# the public seed path and pins the bullet: a refactor that changes the shape (a stray
# em-dash, a trailing space, a dropped bullet) reddens it.
cat >"$work/ledger-plan-oosempty.md" <<'EOF'
# Plan — the empty-reason out-of-scope entry

## Ledger

## Core
- [ ] Ship a sound cue

## Sound design → out of scope:
EOF
out=$(led "" seed "$work/ledger-plan-oosempty.md"); rc=$?
expect "ledger: a seed plan with an empty-reason oos entry seeds (rc 0)" "0" "$rc"
OOSLED="$(ledge dl/ledger-prd-md-8)"
printf '%s\n' "$OOSLED" | sed -n '/^## Out of scope$/,$p' | grep -qxF -e "- Sound design" &&
  pass "ledger: the empty-reason oos bullet is the bare heading (- <heading>, no trailing marker)" ||
  fail "the empty-reason oos bullet is not the bare heading: $(printf '%s\n' "$OOSLED" | grep -n 'Sound design' || echo '<none>')"

# --- seed rc 3: the corrupt ledger on the BASE, the line named -----------------------
printf 'just prose\n' >>"$LP/docs/PROGRESS.md"
git -C "$LP" add -A && git -C "$LP" commit -q -m "chore: corrupt the ledger (fixture)" && git -C "$LP" push -q origin main
out=$(led "" seed "$work/ledger-plan.md"); rc=$?
expect "ledger: seed on a corrupt base ledger is rc 3" "3" "$rc"
echo "$out" | grep -qE "ledger: line [0-9]+" &&
  pass "ledger: the rc-3 seed names the offending line" || fail "no line named: $out"

# --- the gate ledger check + ledger-row-union (ticket #189) ------------------------------
# A self-contained fixture (its own origin, tracker and state dir — isolated from every
# other section): docs.prd SET, so every gate run carries the built-in `ledger` step. The
# legs drive the whole contract: the green path (a truthful ledger is rc 0 — an always-red
# implementation fails here), checks (b)/(c)/(d), the (c) evasion guard (a REWORDED base-[x]
# row unticked — keyed by ticket number, review-189), the stacked-train attribution (the branch
# OWNING the ledger edit is named — the lower one, never the topmost stacked bystander,
# review-189), the parse failure, the unset-config skip
# (the skip line in BOTH the gate output and $logs/train-ledger.log, located through the
# logdir= field of gate-last.txt), the both-sides-absent red, the deletion red, the
# unresolvable-placeholder red (rc 1 — the gate's exit table is unchanged, NOT a config
# exit 2), the tracker-down fail-closed red (and its no-parser sibling — an answered
# tracker with no runnable parser reddens NAMING THE PARSER, not the parse,
# review-189 round 3), the dup-name leg (a configured check named
# `ledger` alongside a red built-in step lists the failure once), the three rebase-rule
# gate legs (tick-vs-numbering auto-resolves to a GREEN train; divergent text and the
# mixed shape refuse with exit 3 and the branch named), and the move-versus-delete
# resurrection guard pinned through the SHIPPED CLI on its reproduction shapes — the
# stacked-train wrapper around the pure shape is git's line merge, which ABSORBS it (both
# sides agree on the deletion at the original position; the moved copy is uncontested), so
# the union is never invoked and the guard is pinned where it lives (review-189 round 3).
# The train-shape legs (ticket #215) close the loop the CLI note describes: the two-branch
# resurrection and duplication trains git's line merge absorbs — red naming the accountable
# branch (the per-branch own-range attribution), green on the legitimate append+move shape.
# The tracker is reachable for every leg (MULTIPI_GATE_SCRUB_POLICY_SHIMS=0 keeps the
# fake-gh on PATH — the gate's own scrub would otherwise drop it as an interpreted
# script); issue 11 — the base ledger's pre-ticked row — is planted MERGED (closed +
# dl/merged), the shape main's ledger always has.
GL="$work/gateledgh"
GP="$work/gateled-proj"
GLSTATE="$work/home/gateled-proj"
GLLOGS="$GLSTATE/logs"
GLGATE="$GLSTATE/worktrees/gateled-proj/gate"
mkdir -p "$GL"
git init -q --bare "$work/gateled-origin.git"
git clone -q "$work/gateled-origin.git" "$GP" 2>/dev/null
cd "$GP" || exit 1
cat >check.sh <<'EOF'
#!/usr/bin/env bash
! grep -q BROKEN src.txt && echo "3 passed"
EOF
chmod +x check.sh
echo "line one" >src.txt
mkdir -p docs
printf '# PRD\n\n## Core\n' >docs/PRD.md
cat >.devloop.json <<'EOF'
{
  "base_branch": "main",
  "docs": {"prd": "docs/PRD.md"},
  "checks": [
    {"name": "unit", "command": "./check.sh", "summary": "passed|failed"},
    {"name": "lint", "command": "test -x check.sh", "heavy": false}
  ]
}
EOF
git add . && git commit -q -m "chore: gate-ledger fixture" && git push -q origin main
GLDORMANT="$work/gateled-dormant.json"
printf '{"base_branch":"main","checks":[{"name":"unit","command":"./check.sh","heavy":false},{"name":"lint","command":"test -x check.sh","heavy":false}]}' >"$GLDORMANT"
GLPH="$work/gateled-placeholder.json"
printf '{"base_branch":"main","docs":{"prd":"docs/PRD.md","ledger":"docs/{{sandbox}}/PROGRESS.md"},"checks":[{"name":"unit","command":"./check.sh","heavy":false},{"name":"lint","command":"test -x check.sh","heavy":false}]}' >"$GLPH"
# The fixture tracker: issue 11 closed + dl/merged (the base ledger's pre-ticked row).
mkdir -p "$GL/issues-closed" "$GL/labels"
printf 'Delta feature\nshipped and merged\n' >"$GL/issues-closed/11"
printf 'dl/merged\n' >"$GL/labels/11"

glg() { # glg [CFG] BRANCHES... — gate-train on the fixture (scrub off: fake-gh reachable)
  local cfg=${1:-}
  shift
  local envs=(FAKE_GH_DIR="$GL" MULTIPI_GATE_SCRUB_POLICY_SHIMS=0)
  [ -n "$cfg" ] && envs+=(MULTIPI_CONFIG="$cfg")
  (cd "$GP" && env "${envs[@]+"${envs[@]}"}" bash "$plugin/scripts/gate-train.sh" "$@") 2>&1
}
glbranch() { # glbranch NAME — a fresh branch off the fixture main
  git -C "$GP" checkout -q -B "$1" origin/main
}

# --- the both-sides-absent red (BEFORE the ledger exists on the fixture main) -----------
glbranch feat/50-zeta
echo "a line" >>"$GP/src.txt"
git -C "$GP" commit -q -am "feat: unrelated work (Refs #50)" && git -C "$GP" push -q -u origin feat/50-zeta
out=$(glg "" feat/50-zeta); rc=$?
expect "gate-ledger: docs.prd set with no ledger on base or train is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "TRAIN RED" && pass "gate-ledger: the both-absent train announces red" || fail "no TRAIN RED: $out"
echo "$out" | grep -qF "docs/PROGRESS.md" &&
  pass "gate-ledger: the both-absent red names the missing ledger path" ||
  fail "the both-absent red does not name the ledger path: $out"
grep -qF "detail=ledger" "$GLSTATE/gate-last.txt" &&
  pass "gate-ledger: the both-absent failure lists ledger in gate-last.txt" ||
  fail "gate-last.txt lacks detail=ledger: $(cat "$GLSTATE/gate-last.txt" 2>/dev/null)"

# --- the ledger lands on the fixture main ------------------------------------------------
# (back to main first — the both-absent leg left the working tree on its branch)
git -C "$GP" checkout -q main
cat >"$GP/docs/PROGRESS.md" <<'EOF'
# Progress — docs/PRD.md
<!-- multipi:ledger prd=docs/PRD.md -->

## Core
- [x] Delta feature is done — #11
- [ ] Alpha feature — #12
- [ ] Tick target — #61
- [ ] Diverge target — #70
- [ ] Mixed target — #80

## Out of scope
- Nothing
EOF
git -C "$GP" add docs/PROGRESS.md && git -C "$GP" commit -q -m "chore: seed the fixture ledger (Refs #189)" && git -C "$GP" push -q origin main

# --- the green path: a truthful ledger is rc 0 (an always-red implementation fails here) --
glbranch feat/12-alpha
sed -i 's/^- \[ \] Alpha feature — #12$/- [x] Alpha feature — #12/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: tick the alpha row (Refs #12)" && git -C "$GP" push -q -u origin feat/12-alpha
out=$(glg "" feat/12-alpha); rc=$?
expect "gate-ledger: a truthful ledger is TRAIN GREEN" "0" "$rc"
echo "$out" | grep -qF "ledger ok" && pass "gate-ledger: the green step reports ok" || fail "no ledger ok line: $out"
echo "$out" | grep -qF "TRAIN GREEN" && pass "gate-ledger: the green train announces green" || fail "no TRAIN GREEN: $out"
echo "$out" | grep -q "^ledger rc=0" && pass "gate-ledger: the step reports rc=0 on its own line" || fail "no ledger rc line: $out"

# --- a warning-riding config: the resolver's stderr rides a SEPARATE stream (ticket #292) --
# The two ledger-resolver captures in gate-train.sh carried the 2>&1 pollution shape
# #274 fixed elsewhere. A config-fallback warning (prose.decision_entries "009" — a
# fallback-able bad value) lands on the resolver's stderr and used to ride into the
# captured path. docs.ledger then "resolved outside the repository" and a truthful
# train reddened. The doctor's dec_err idiom keeps stdout — the path — alone.
GLWARN="$work/gateled-warn.json"
printf '{"base_branch":"main","docs":{"prd":"docs/PRD.md","ledger":"docs/PROGRESS.md"},"checks":[{"name":"unit","command":"./check.sh","summary":"passed|failed"},{"name":"lint","command":"test -x check.sh","heavy":false}],"prose":{"decision_entries":"009"}}' >"$GLWARN"
glbranch feat/292-warn
echo "a line" >>"$GP/src.txt"
git -C "$GP" commit -q -am "feat: unrelated work under a warning config (Refs #292)" && git -C "$GP" push -q -u origin feat/292-warn
out=$(glg "$GLWARN" feat/292-warn); rc=$?
expect "gate-ledger: a warning-riding config still gates a ledger-bearing train green" "0" "$rc"
echo "$out" | grep -qF "ledger ok" &&
  pass "gate-ledger: the resolved ledger path stays clean when the resolver's stderr warns" ||
  fail "no ledger ok line under the warning config: $out"
echo "$out" | grep -qF "resolves outside the repository" &&
  fail "gate-ledger: the resolver's stderr warning polluted the captured ledger path" ||
  pass "gate-ledger: no pollution-shaped verdict under the warning config"

# --- (b): a train ticket whose row is NOT ticked reddens the train ------------------------
glbranch feat/13-beta
python3 - "$GP/docs/PROGRESS.md" <<'PYEOF'
import sys
p = sys.argv[1]
t = open(p).read()
t = t.replace("## Out of scope", "- [ ] Gamma feature — #13\n\n## Out of scope", 1)
open(p, "w").write(t)
PYEOF
git -C "$GP" commit -q -am "feat: add the gamma row, unticked (Refs #13)" && git -C "$GP" push -q -u origin feat/13-beta
out=$(glg "" feat/13-beta); rc=$?
expect "gate-ledger: an unticked train-ticket row is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "Gamma feature" &&
  pass "gate-ledger: the (b) failure names the row" || fail "the (b) failure does not name the row: $out"
echo "$out" | grep -qF "feat/13-beta" &&
  pass "gate-ledger: the (b) failure names the branch" || fail "the (b) failure does not name the branch: $out"
echo "$out" | grep -q "^ledger rc=1" && pass "gate-ledger: the (b) step reports rc=1" || fail "no ledger rc=1 line: $out"

# --- (c): a row [x] on the base that is [ ] on the train reddens the train ----------------
glbranch feat/14-gamma
sed -i 's/^- \[x\] Delta feature is done — #11$/- [ ] Delta feature is done — #11/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: untick delta — a regression (Refs #14)" && git -C "$GP" push -q -u origin feat/14-gamma
out=$(glg "" feat/14-gamma); rc=$?
expect "gate-ledger: an unticked base row is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "Delta feature" &&
  pass "gate-ledger: the (c) failure names the row" || fail "the (c) failure does not name the row: $out"
echo "$out" | grep -qF "feat/14-gamma" &&
  pass "gate-ledger: the (c) failure names the branch" || fail "the (c) failure does not name the branch: $out"

# --- (c) evasion guard: a REWORDED base-[x] row that is unticked reddens too --------------
# (review-189 SHOULD FIX #1: keyed by requirement TEXT alone, a branch that rewords a
# completed row AND unticks it evades every check — (c) misses the new text, (d) skips an
# unticked row, (b) only sees train tickets. The ticket NUMBER ties the two rows together.)
glbranch feat/15-sigma
sed -i 's/^- \[x\] Delta feature is done — #11$/- [ ] Delta feature, reopened and reworded — #11/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: reword and untick delta (Refs #15)" && git -C "$GP" push -q -u origin feat/15-sigma
out=$(glg "" feat/15-sigma); rc=$?
expect "gate-ledger: a reworded AND unticked base row is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "Delta feature, reopened and reworded" &&
  pass "gate-ledger: the (c) number-keyed failure names the train row" ||
  fail "the (c) reword failure does not name the row: $out"
echo "$out" | grep -qF "feat/15-sigma" &&
  pass "gate-ledger: the (c) reword failure names the branch" ||
  fail "the (c) reword failure does not name the branch: $out"

# --- attribution: a STACKED train blames the branch that OWNS the ledger edit -------------
# (review-189 MUST FIX: stacking replays each branch onto the previous train head, so a
# branch's FULL range from the base contains every branch below it — a topmost-first
# full-range scan always blamed the TOPMOST branch whenever any branch touched the ledger.
# The lower branch edits the ledger, the upper branch does not; the (c) red must name the
# LOWER one, the branch most recently responsible for the ledger's shape.)
glbranch feat/16-theta
sed -i 's/^- \[x\] Delta feature is done — #11$/- [ ] Delta feature is done — #11/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: untick delta — a regression (Refs #16)" && git -C "$GP" push -q -u origin feat/16-theta
glbranch feat/17-iota
echo "a line" >>"$GP/src.txt"
git -C "$GP" commit -q -am "feat: unrelated work (Refs #17)" && git -C "$GP" push -q -u origin feat/17-iota
out=$(glg "" feat/16-theta feat/17-iota); rc=$?
expect "gate-ledger: an untick by a lower stacked branch is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "Delta feature is done" &&
  pass "gate-ledger: the attribution failure names the row" ||
  fail "the attribution failure does not name the row: $out"
echo "$out" | grep -qF "(branch feat/16-theta)" &&
  pass "gate-ledger: the stacked-train red names the branch that owns the ledger edit" ||
  fail "the stacked-train red does not name the owning (lower) branch: $out"
echo "$out" | grep -qF "(branch feat/17-iota)" &&
  fail "gate-ledger: the stacked-train red blames the innocent topmost branch" ||
  pass "gate-ledger: the innocent upper branch is not blamed"

# --- (d): a ticked row whose ticket is neither in the train nor merged reddens ------------
glbranch feat/30-delta
python3 - "$GP/docs/PROGRESS.md" <<'PYEOF'
import sys
p = sys.argv[1]
t = open(p).read()
t = t.replace("## Out of scope", "- [x] Epsilon feature — #42\n\n## Out of scope", 1)
open(p, "w").write(t)
PYEOF
git -C "$GP" commit -q -am "feat: add a ticked stranger (Refs #30)" && git -C "$GP" push -q -u origin feat/30-delta
out=$(glg "" feat/30-delta); rc=$?
expect "gate-ledger: a ticked row outside train and merged is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "Epsilon feature" &&
  pass "gate-ledger: the (d) failure names the row" || fail "the (d) failure does not name the row: $out"
echo "$out" | grep -qF "feat/30-delta" &&
  pass "gate-ledger: the (d) failure names the branch" || fail "the (d) failure does not name the branch: $out"

# --- (d) fail-closed: the tracker cannot answer ⇒ red naming the CAUSE --------------------
out=$(cd "$GP" && env FAKE_GH_DIR="$GL" MULTIPI_GATE_SCRUB_POLICY_SHIMS=0 FAKE_GH_FAIL_ISSUE_LIST=1 \
  bash "$plugin/scripts/gate-train.sh" feat/30-delta 2>&1); rc=$?
expect "gate-ledger: an unanswered tracker is TRAIN RED" "1" "$rc"
echo "$out" | grep -qiF "tracker" &&
  pass "gate-ledger: the tracker-down red names the cause" || fail "the tracker-down red does not name the cause: $out"
echo "$out" | grep -qF "simulated transient failure" &&
  pass "gate-ledger: the tracker-down red carries the tracker's own error line" ||
  fail "the tracker-down red does not carry the tracker error: $out"

# --- (d) no-parser honesty: the tracker answered but no JSON parser is runnable -----------
# (review-189 SHOULD FIX round 3: with dl_have_jq false AND python3 absent the named cause
# read "the closed-issue list does not parse" — the real cause was the missing parser
# (rc 127); the verdict was already the correct fail-closed red, the cause line lied.)
# With ZERO parsers the gate dies EARLIER at its config check (fail-closed, rc 2 — the
# checks list cannot be read), so the (d) shape is exercised end-to-end with a python3
# stand-in that serves the gate's config reads and answers 127 — the command-not-found
# shape — for the tracker-answer parse. The discriminator: the (d) block's merged-set
# query is the ONLY python3 call in the gate flow whose -c script mentions dl/merged
# (json_get/json_len never do); if the (d) script ever changes shape the stand-in
# misfires LOUDLY (the gate would answer the merged set and go green — the rc pin fails).
# MULTIPI_NO_JQ=1 forces the python3 path in dl_have_jq's consumers.
GLNPDIR="$work/gateled-noparser"
mkdir -p "$GLNPDIR"
GLREALPY=$(command -v python3)
[ -n "$GLREALPY" ] || { echo "smoke: no python3 on PATH; cannot test the no-parser case"; exit 1; }
cat >"$GLNPDIR/python3" <<EOF
#!/bin/sh
case "\$3" in
  *dl/merged*) exit 127 ;;
esac
exec "$GLREALPY" "\$@"
EOF
chmod +x "$GLNPDIR/python3"
out=$(cd "$GP" && env PATH="$GLNPDIR:$PATH" MULTIPI_NO_JQ=1 FAKE_GH_DIR="$GL" MULTIPI_GATE_SCRUB_POLICY_SHIMS=0 \
  bash "$plugin/scripts/gate-train.sh" feat/30-delta 2>&1); rc=$?
expect "gate-ledger: an answered tracker with no runnable parser is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "no JSON parser" &&
  pass "gate-ledger: the no-parser red names the missing parser" ||
  fail "the no-parser red does not name the parser: $out"
echo "$out" | grep -qF "does not parse" &&
  fail "gate-ledger: the no-parser cause must not read 'does not parse'" ||
  pass "gate-ledger: the no-parser cause is truthful (not the parse failure)"

# --- (a): an unparseable train ledger reddens, the parser line named ----------------------
glbranch feat/40-epsilon
printf 'just prose\n' >>"$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "chore: corrupt the fixture ledger (Refs #40)" && git -C "$GP" push -q -u origin feat/40-epsilon
out=$(glg "" feat/40-epsilon); rc=$?
expect "gate-ledger: an unparseable train ledger is TRAIN RED" "1" "$rc"
echo "$out" | grep -qE "ledger: line [0-9]+" &&
  pass "gate-ledger: the parse failure names the offending line" || fail "no line named: $out"

# --- the skip: docs.prd unset ⇒ a line in BOTH the gate output and train-ledger.log -------
out=$(glg "$GLDORMANT" feat/12-alpha); rc=$?
expect "gate-ledger: the dormant config still greens the train" "0" "$rc"
echo "$out" | grep -qF "ledger skipped" &&
  pass "gate-ledger: the skip line reaches the gate output" || fail "no skip line in the gate output: $out"
GLLAST_LOGDIR=$(sed -n 's/.*logdir=\([^ ]*\).*/\1/p' "$GLSTATE/gate-last.txt" | head -n 1)
[ -n "$GLLAST_LOGDIR" ] && [ -f "$GLLAST_LOGDIR/train-ledger.log" ] &&
  grep -qF "ledger skipped" "$GLLAST_LOGDIR/train-ledger.log" &&
  pass "gate-ledger: the skip line also lands in train-ledger.log (via gate-last.txt logdir=)" ||
  fail "the skip line is not in the ledger log (logdir='$GLLAST_LOGDIR')"

# --- the deletion red: a train that deletes the ledger never passes -----------------------
glbranch feat/51-eta
git -C "$GP" rm -q docs/PROGRESS.md
git -C "$GP" commit -q -m "chore: delete the ledger — never passes (Refs #51)" && git -C "$GP" push -q -u origin feat/51-eta
out=$(glg "" feat/51-eta); rc=$?
expect "gate-ledger: a train deleting the ledger is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "docs/PROGRESS.md" &&
  pass "gate-ledger: the deletion red names the ledger path" || fail "the deletion red does not name the path: $out"
echo "$out" | grep -qiF "deletes" &&
  pass "gate-ledger: the deletion red says the train deletes it" || fail "the deletion red is unclear: $out"

# --- the placeholder red: an unresolvable {{var}} is a RED CHECK, not a config exit 2 -----
glbranch feat/52-theta
echo "another line" >>"$GP/src.txt"
git -C "$GP" commit -q -am "feat: unrelated work (Refs #52)" && git -C "$GP" push -q -u origin feat/52-theta
out=$(glg "$GLPH" feat/52-theta); rc=$?
expect "gate-ledger: an unresolvable placeholder is the gate's rc 1 (NOT a config exit 2)" "1" "$rc"
echo "$out" | grep -qF "{{sandbox}}" &&
  pass "gate-ledger: the placeholder red names the variable" || fail "the placeholder red does not name the variable: $out"
grep -qF "detail=ledger" "$GLSTATE/gate-last.txt" &&
  pass "gate-ledger: the placeholder failure lists ledger in gate-last.txt" ||
  fail "gate-last.txt lacks detail=ledger: $(cat "$GLSTATE/gate-last.txt" 2>/dev/null)"

# --- the nit: a configured check NAMED `ledger` does not double-list the failure ----------
# (review-189 nit: the built-in step and a configured check can share the name; the
# failing-checks list names it once.) The built-in ledger is ALSO red here (an unticked
# base row) — two red sources, one name, one list entry.
glbranch feat/16-tau
sed -i 's/^- \[x\] Delta feature is done — #11$/- [ ] Delta feature is done — #11/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: untick delta for the dup-name leg (Refs #16)" && git -C "$GP" push -q -u origin feat/16-tau
GLEDUP="$work/gateled-dupname.json"
printf '{"base_branch":"main","docs":{"prd":"docs/PRD.md"},"checks":[{"name":"ledger","command":"exit 1","heavy":false}]}' >"$GLEDUP"
out=$(glg "$GLEDUP" feat/16-tau); rc=$?
expect "gate-ledger: a red ledger plus a configured check named ledger is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "Delta feature" &&
  pass "gate-ledger: the built-in ledger red still names its row alongside the dup name" ||
  fail "the built-in ledger row is missing from the output: $out"
gl_detail=$(sed -n 's/.*detail=\([^ ]*\).*/\1/p' "$GLSTATE/gate-last.txt" | head -n 1)
expect "gate-ledger: the failing-checks list names ledger exactly ONCE" "ledger" "$gl_detail"

# --- the rebase rule: tick-vs-numbering auto-resolves, and the train goes GREEN -----------
glbranch feat/61-kappa
sed -i 's/^- \[ \] Tick target — #61$/- [x] Tick target — #61/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: tick the tick target (Refs #61)" && git -C "$GP" push -q -u origin feat/61-kappa
glbranch feat/62-lambda
sed -i 's/^- \[ \] Tick target — #61$/- [ ] Tick target — #62/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: renumber the tick target (Refs #62)" && git -C "$GP" push -q -u origin feat/62-lambda
out=$(glg "" feat/61-kappa feat/62-lambda); rc=$?
expect "gate-ledger: a tick-vs-numbering collision auto-resolves" "0" "$rc"
echo "$out" | grep -qF "auto-resolved: ledger-row-union on docs/PROGRESS.md" &&
  pass "gate-ledger: the ledger auto-resolution is logged with rule and file" ||
  fail "no auto-resolved line for the ledger: $out"
echo "$out" | grep -qF "TRAIN GREEN" &&
  pass "gate-ledger: the resolved train goes GREEN (the union satisfies checks b-d)" ||
  fail "the resolved train is not green: $out"
grep -qF -- '- [x] Tick target — #62' "$GLLOGS/rebase-auto-feat%2F62-lambda-docs%2FPROGRESS%2Emd.txt" &&
  pass "gate-ledger: the keep-beside-logs artifact carries the composed row" ||
  fail "the resolved artifact lacks the composed row"
git -C "$GLGATE" show "train-feat/62-lambda:docs/PROGRESS.md" | grep -qF -- '- [x] Tick target — #62' &&
  pass "gate-ledger: the train head carries the tick AND the new number" ||
  fail "the train head lacks the composed row"

# --- the rebase rule: divergent rewording refuses with exit 3, the branch named -----------
glbranch feat/70-mu
sed -i 's/^- \[ \] Diverge target — #70$/- [ ] Diverge target reworded by mu — #70/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: reword mu (Refs #70)" && git -C "$GP" push -q -u origin feat/70-mu
glbranch feat/71-nu
sed -i 's/^- \[ \] Diverge target — #70$/- [ ] Diverge target reworded by nu — #70/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: reword nu (Refs #71)" && git -C "$GP" push -q -u origin feat/71-nu
out=$(glg "" feat/70-mu feat/71-nu); rc=$?
expect "gate-ledger: a divergent-text collision refuses with exit 3" "3" "$rc"
echo "$out" | tail -n 1 | grep -qF "TRAIN rebase conflict at feat/71-nu" &&
  pass "gate-ledger: the divergent refusal names the branch" ||
  fail "the divergent refusal does not name the branch: $(echo "$out" | tail -n 1)"
echo "$out" | grep -qF "auto-resolve refused: docs/PROGRESS.md" &&
  pass "gate-ledger: the divergent refusal names the ledger file" ||
  fail "the divergent refusal does not name the file: $out"
echo "$out" | grep -q "auto-resolved: ledger-row-union" &&
  fail "the divergent collision must NOT auto-resolve" ||
  pass "gate-ledger: the divergent collision is never auto-resolved"

# --- the rebase rule: the MIXED shape (reword vs tick) also refuses, exit 3 ---------------
glbranch feat/80-xi
sed -i 's/^- \[ \] Mixed target — #80$/- [ ] Mixed target reworded — #80/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: reword xi (Refs #80)" && git -C "$GP" push -q -u origin feat/80-xi
glbranch feat/81-omicron
sed -i 's/^- \[ \] Mixed target — #80$/- [x] Mixed target — #80/' "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: tick the mixed target (Refs #81)" && git -C "$GP" push -q -u origin feat/81-omicron
out=$(glg "" feat/80-xi feat/81-omicron); rc=$?
expect "gate-ledger: the mixed-shape collision refuses with exit 3" "3" "$rc"
echo "$out" | tail -n 1 | grep -qF "TRAIN rebase conflict at feat/81-omicron" &&
  pass "gate-ledger: the mixed refusal names the branch" ||
  fail "the mixed refusal does not name the branch: $(echo "$out" | tail -n 1)"
echo "$out" | grep -q "auto-resolved: ledger-row-union" &&
  fail "the mixed collision must NOT auto-resolve" ||
  pass "gate-ledger: the mixed collision is never auto-resolved"

# --- the rebase rule: a row MOVED on one side and DELETED on the other refuses -------------
# (review-189 MUST FIX round 3: one side MOVES the row, the other DELETES it — the moving
# side's copy surfaces as a pure INSERTION (a gap flush, a compose region's free line, or a
# foreign slice rider) while the deleting side's file never carries the row again: the
# deleted row came back with status ok, the gate certified the train GREEN and the ledger
# lied on main. The guard reads removal from the FILES (a region-local drop is a MOVE
# artifact when the owning side carries the row elsewhere in its own file) and insertion
# from the walk; the intersection refuses, named.)
#
# This leg drives the SHIPPED CLI — the exact artifact the gate invokes on the stage blobs
# (base = main's ledger, ours/theirs = the two branch versions) — because the stacked-train
# wrapper around these shapes is GIT'S LINE MERGE, not the union: a pure move+delete pair
# merges CLEANLY at the gate (both sides agree on the deletion at the original position;
# the moved copy is uncontested), the union is never invoked, and the resurrection would
# sail through as TRAIN GREEN regardless of the guard (verified: the two-branch fixture
# train goes green pre-fix). The gate-reachable conflict shapes (adjacent moves) are
# already refused by the pre-existing modify/delete classification. The CLI leg pins the
# guard on the reproduction shapes themselves, in the integration environment, through the
# same invocation the gate uses.
GLUNION="$plugin/extension/src/ledger-union.ts"
GLB="$work/gateled-resurrect-base"
GLO="$work/gateled-resurrect-ours"
GLT="$work/gateled-resurrect-theirs"
git -C "$GP" show origin/main:docs/PROGRESS.md >"$GLB"
# direction 1: ours MOVES the tick row to the top of the section, theirs DELETES it
sed -e '/^- \[ \] Tick target — #61$/d' -e 's/^## Core$/## Core\n- [ ] Tick target — #61/' "$GLB" >"$GLO"
cp "$GLB" "$GLT"
sed -i '/^- \[ \] Tick target — #61$/d' "$GLT"
out=$(node "$GLUNION" "$GLB" "$GLO" "$GLT" 2>&1 >/dev/null); rc=$?
expect "gate-ledger: the union CLI refuses the moved-then-deleted row (our side moves) with rc 1" "1" "$rc"
echo "$out" | grep -qF "Tick target" && echo "$out" | grep -qF "resurfaces as an insertion" &&
  pass "gate-ledger: the move-versus-delete refusal names the row and the ambiguity" ||
  fail "the move-versus-delete refusal does not name the row/ambiguity: $out"
# direction 2: the mirrored shape (our side DELETES, their side MOVES to the top) — the
# guard is direction-independent, and the resurrection is refused whichever side moves
cp "$GLB" "$GLO"
sed -i '/^- \[ \] Tick target — #61$/d' "$GLO"
sed -e '/^- \[ \] Tick target — #61$/d' -e 's/^## Core$/## Core\n- [ ] Tick target — #61/' "$GLB" >"$GLT"
out=$(node "$GLUNION" "$GLB" "$GLO" "$GLT" 2>&1 >/dev/null); rc=$?
expect "gate-ledger: the union CLI refuses the mirrored shape (their side moves) with rc 1" "1" "$rc"
echo "$out" | grep -qF "Tick target" &&
  pass "gate-ledger: the mirrored refusal names the row" ||
  fail "the mirrored refusal does not name the row: $out"
rm -f "$GLB" "$GLO" "$GLT"

# --- the train-shape leg (ticket #215): resurrection and duplication on the REAL gate ------
# The shapes git's line merge ABSORBS without any conflict (the #189 round-3 residual risk:
# "detecting deletion-loss after a clean merge is a new gate check"). Shape 1: one branch
# deletes a ledger row, another branch's MOVE hunk re-adds the same row elsewhere — the
# hunks never touch, the union resolver never runs, and the train carries the deleted row.
# Shape 2: opposing moves on cleanly-merging hunks yield TWO copies of one row. Every
# row-level check reads the rows THAT EXIST and stays vacuous on both. Pre-fix evidence:
# both two-branch trains below certify TRAIN GREEN on origin/main's gate (verified during
# the ticket's development — the same shapes on the same fixture); post-fix they redden,
# the resurrection naming the DELETING branch (the per-branch own-range attribution — never
# the cumulative base..train-top comparison, which hides the deletion when the train ends
# up carrying the row again), the duplication naming the branch that raised the count. The
# green companion (append + number-carrying move) stays green — the leg never false-reds
# the legitimate ledger shapes.
TICKROW='- [ ] Tick target — #61'
MIXEDROW='- [ ] Mixed target — #80'

# shape 1 — RESURRECTION: feat/90-res-a deletes the tick row, feat/90-res-b moves it to the
# top of the section; git absorbs the pair (the agreed deletion at the original position,
# the uncontested moved copy) and the train carries the deleted row.
glbranch feat/90-res-a
sed -i "/^- \[ \] Tick target — #61$/d" "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: delete the tick row (Refs #90)" && git -C "$GP" push -q -u origin feat/90-res-a
glbranch feat/90-res-b
sed -i -e "/^- \[ \] Tick target — #61$/d" -e "s/^## Core$/## Core\n$TICKROW/" "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: move the tick row to the top (Refs #90)" && git -C "$GP" push -q -u origin feat/90-res-b
out=$(glg "" feat/90-res-a feat/90-res-b); rc=$?
expect "gate-ledger: a resurrected row is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "resurrection" &&
  pass "gate-ledger: the train-shape leg names the resurrection shape" ||
  fail "the resurrection red does not name the shape: $out"
echo "$out" | grep -qF '"Tick target" (#61)' &&
  pass "gate-ledger: the resurrection red names the row" ||
  fail "the resurrection red does not name the row: $out"
echo "$out" | grep -qF "feat/90-res-a" &&
  pass "gate-ledger: the resurrection red names the DELETING branch" ||
  fail "the resurrection red does not name the deleting branch: $out"
echo "$out" | grep -qF "(branch feat/90-res-b)" &&
  fail "gate-ledger: the resurrection red blames the moving (innocent-hunk) branch" ||
  pass "gate-ledger: the mover is not blamed as the deleting branch"

# shape 2 — DUPLICATION: feat/91-dup-a moves the tick row before Out of scope, feat/91-dup-b
# moves it to the top; the opposing moves merge cleanly and the train carries TWO copies.
glbranch feat/91-dup-a
sed -i -e "/^- \[ \] Tick target — #61$/d" -e "s/^## Out of scope$/$TICKROW\n## Out of scope/" "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: move the tick row down (Refs #91)" && git -C "$GP" push -q -u origin feat/91-dup-a
glbranch feat/91-dup-b
sed -i -e "/^- \[ \] Tick target — #61$/d" -e "s/^## Core$/## Core\n$TICKROW/" "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: move the tick row up (Refs #91)" && git -C "$GP" push -q -u origin feat/91-dup-b
out=$(glg "" feat/91-dup-a feat/91-dup-b); rc=$?
expect "gate-ledger: a duplicated row is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "duplicated requirement" &&
  pass "gate-ledger: the train-shape leg names the duplication shape" ||
  fail "the duplication red does not name the shape: $out"
echo "$out" | grep -qF '"Tick target" (#61) appears 2 times' &&
  pass "gate-ledger: the duplication red names the row and the count" ||
  fail "the duplication red does not name the row/count: $out"
echo "$out" | grep -qF "feat/91-dup-b" &&
  pass "gate-ledger: the duplication red names the branch that raised the count" ||
  fail "the duplication red does not name the duplicating branch: $out"

# the green companion: an appended ticked row (the (b) contract) plus a number-carrying
# move of the Mixed row — the legitimate compaction shape stays GREEN through the leg.
glbranch feat/92-green
sed -i -e "s/^## Out of scope$/- [x] Zeta feature is done — #92\n\n## Out of scope/" \
  -e "/^- \[ \] Mixed target — #80$/d" -e "s/^## Core$/## Core\n$MIXEDROW/" "$GP/docs/PROGRESS.md"
git -C "$GP" commit -q -am "feat: append zeta and move mixed (Refs #92)" && git -C "$GP" push -q -u origin feat/92-green
out=$(glg "" feat/92-green); rc=$?
expect "gate-ledger: the append-plus-move companion is TRAIN GREEN" "0" "$rc"
echo "$out" | grep -qF "ledger ok" &&
  pass "gate-ledger: the companion's ledger step reports ok (the leg ran, not skipped)" ||
  fail "no ledger ok line on the companion: $out"
git -C "$GP" checkout -q main

# --- the chain-build failure path leaks no temp file (review-215 SHOULD FIX) ------------
# The shape-chain builder calls mktemp once per stacked branch, before any verdict runs.
# A mktemp failure there used to `return 1` past the `$base_file` cleanup further down:
# one temp file leaked per red run.

# The fixture mktemp stand-in arms on CONTENT, not on a call ordinal (review-215
# follow-up): the leg writes an arm file just before invoking the gate, and the stand-in
# fails the first mktemp call that finds a handed-out temp already holding
# $MKTEMP_SHIM_SIG — the ledger's signature row, a snapshot's mark — while the MOST
# RECENT handout sits unused (empty) or consumed-and-removed (gone). Under the current
# gate that is the chain builder's first call: the base-file temp holds the signature,
# and leg (d)'s stderr temp was queried and removed before the chain loop starts. There
# is no ordinal to shift. A mktemp call added before the base snapshot cannot redirect
# the injection. If a future geometry ever defeats the arming, the `.fired` assertion
# below fails loudly instead of passing vacuously.
# The stand-in is scoped to this one gate run through PATH. The leg pins the contract:
# the run stays RED and names the cause, no temp file survives it, and the injection
# demonstrably fired. Pre-fix evidence: the base-file temp remained afterwards;
# post-fix: none remains.
GKM="$work/gatemktemp"
mkdir -p "$GKM"
cat >"$GKM/mktemp" <<'EOF'
#!/usr/bin/env bash
# Fixture mktemp stand-in — NOT a loop script, a test fixture for the leg below.
# Hands out $MKTEMP_SHIM_DIR/tmp.<n>. The arm file in $MKTEMP_SHIM_DIR arms it; the leg
# touches it just before invoking the gate. While armed and unfired, the stand-in fails
# the first call that finds a handed-out temp already holding $MKTEMP_SHIM_SIG (the
# ledger's signature row) while the MOST RECENT handout is empty (unused) or gone
# (consumed and removed): the chain builder's first mktemp, reached after the base
# snapshot and leg (d)'s removed stderr temp. No call ordinals. Fires at most once;
# .fired records the shot. Unarmed or fired, it is a plain mktemp.
d="$MKTEMP_SHIM_DIR"
n=$(cat "$d/.count" 2>/dev/null) || n=
case "$n" in ''|*[!0-9]*) n=0 ;; esac
n=$((n + 1))
printf '%s' "$n" >"$d/.count"
if [ -f "$d/arm" ] && [ ! -f "$d/.fired" ]; then
  sig_seen=no; i=1
  while [ "$i" -lt "$n" ]; do
    p="$d/tmp.$i"
    if [ -f "$p" ] && grep -qF -- "$MKTEMP_SHIM_SIG" "$p" 2>/dev/null; then
      sig_seen=yes
    fi
    i=$((i + 1))
  done
  prev="$d/tmp.$((n - 1))"
  if [ "$sig_seen" = yes ] && { [ ! -e "$prev" ] || [ ! -s "$prev" ]; }; then
    : >"$d/.fired"
    printf 'mktemp: injected failure (test fixture)\n' >&2
    exit 1
  fi
fi
f="$d/tmp.$n"
: >"$f"
printf '%s\n' "$f"
EOF
chmod +x "$GKM/mktemp"
glbranch feat/93-tmpfail
echo "a line" >>"$GP/src.txt"
git -C "$GP" commit -q -am "chore: fixture work for the chain-failure leg (Refs #215)"
git -C "$GP" push -q -u origin feat/93-tmpfail
rm -f "$GKM"/tmp.* "$GKM/.count" "$GKM/.fired" "$GKM/arm"
touch "$GKM/arm" # the leg arms the stand-in immediately before the gate invocation
out=$(cd "$GP" && env FAKE_GH_DIR="$GL" MULTIPI_GATE_SCRUB_POLICY_SHIMS=0 \
  MKTEMP_SHIM_DIR="$GKM" MKTEMP_SHIM_SIG='Delta feature is done — #11' \
  PATH="$GKM:$PATH" \
  bash "$plugin/scripts/gate-train.sh" feat/93-tmpfail) 2>&1
rc=$?
[ -f "$GKM/.fired" ] &&
  pass "gate-ledger: the content-armed injection fired on the chain build" ||
  fail "the injected mktemp failure never fired — the arming missed the chain builder: $out"
expect "gate-ledger: a failed chain build is TRAIN RED" "1" "$rc"
echo "$out" | grep -qF "cannot build the train-shape chain" &&
  pass "gate-ledger: the chain-build failure names its cause" ||
  fail "the chain-build red does not name the cause: $out"
residue=$(find "$GKM" -maxdepth 1 -name 'tmp.*' | wc -l | tr -d '[:space:]')
expect "gate-ledger: the chain-build failure leaves no temp residue" "0" "$residue"
git -C "$GP" checkout -q main

# --- prose-lint.sh: the STE-lite prose lint CLI (ticket #204) -------------------
# The engine is extension/src/prose.ts; the CLI drives it through node (the repo's
# one-shot pattern). Pinned here — through the SHIPPED CLI, the artifact the gate
# will invoke: the rc contract (0 clean · 1 findings · 2 usage or config), the output
# shape `<file>:<line>: <rule>: <quote>`, the --diff NEW-TEXT-ONLY contract (a bad
# sentence untouched against the base stays silent; a reworded one surfaces at its
# own line) and the `prose: false` off-switch. fake-gh plays no part; the config is
# the fixture repo's own .devloop.json (backed up and restored, the polish-tail rule).
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP prose-lint section (node not found; the engine cannot run)"
else
  BADLINE='Old bad sentence with actually a banned term inside and enough filler words to push the count well past twenty five total words yes ok indeed.'
  printf 'First line is clean prose here.\n%s\n' "$BADLINE" >prose-fixture.md
  git add prose-fixture.md && git commit -q -m "test: the prose lint fixture (Refs #204)"
  cp .devloop.json "$work/.smoke-prose-backup"
  printf '{}' >.devloop.json # the defaults: prose ON, 25/6, the §1 banned list
  # Whole-file lint: the bad sentence is line 2 — long-sentence AND banned-word.
  out=$(bash "$plugin/scripts/prose-lint.sh" prose-fixture.md 2>&1); rc=$?
  expect "prose-lint exits 1 on findings" "1" "$rc"
  echo "$out" | grep -q "^prose-fixture.md:2: long-sentence: " &&
    pass "the long-sentence finding names file, line and rule" ||
    fail "the long-sentence finding is missing from the output: $out"
  echo "$out" | grep -q "^prose-fixture.md:2: banned-word: " &&
    pass "the banned-word finding names file, line and rule" ||
    fail "the banned-word finding is missing from the output: $out"
  # Clean text: rc 0, silent.
  printf 'Short clean prose here. Another short clean sentence.\n' >prose-clean.md
  out=$(bash "$plugin/scripts/prose-lint.sh" prose-clean.md 2>&1); rc=$?
  expect "prose-lint exits 0 on clean text" "0" "$rc"
  [ -z "$out" ] && pass "the clean run is silent" || fail "the clean run printed: $out"
  # Usage: no files is a named usage error (rc 2).
  out=$(bash "$plugin/scripts/prose-lint.sh" 2>&1); rc=$?
  expect "prose-lint with no args is a usage error" "2" "$rc"
  echo "$out" | grep -qF "usage: prose-lint.sh" && pass "the usage line is printed" ||
    fail "no usage line: $out"
  # The off-switch: `prose: false` checks nothing, says nothing.
  printf '{"prose": false}' >.devloop.json
  out=$(bash "$plugin/scripts/prose-lint.sh" prose-fixture.md 2>&1); rc=$?
  expect "prose false is the off-switch (rc 0 on the bad file)" "0" "$rc"
  [ -z "$out" ] && pass "the off-switch is silent" || fail "the off-switch printed: $out"
  mv "$work/.smoke-prose-backup" .devloop.json
  # --diff: NEW text only. The base holds the bad sentence; a clean line is appended
  # and committed — the bad text is untouched against the base, so it stays silent.
  PLBASE=$(git rev-parse HEAD)
  printf 'A brand new clean sentence appended at the end.\n' >>prose-fixture.md
  git add prose-fixture.md && git commit -q -m "test: append a clean line (Refs #204)"
  out=$(bash "$plugin/scripts/prose-lint.sh" --diff "$PLBASE" prose-fixture.md 2>&1); rc=$?
  expect "diff mode: untouched bad text stays rc 0" "0" "$rc"
  [ -z "$out" ] && pass "diff mode is silent on untouched text" ||
    fail "diff mode spoke about untouched text: $out"
  # A reworded bad sentence counts as changed (any of its lines changed) — rc 1 at
  # the sentence's own line, measured against the commit before the reword.
  sed -i 's/Old bad sentence with/Old bad sentence now with/' prose-fixture.md
  git add prose-fixture.md && git commit -q -m "test: reword the fixture line (Refs #204)"
  out=$(bash "$plugin/scripts/prose-lint.sh" --diff "$(git rev-parse HEAD~1)" prose-fixture.md 2>&1); rc=$?
  expect "diff mode: a reworded bad sentence is rc 1" "1" "$rc"
  echo "$out" | grep -q "^prose-fixture.md:2: long-sentence: " &&
    pass "diff mode names the changed sentence at its own line" ||
    fail "diff mode output: $out"
  # Nothing changed against the tip: rc 0.
  out=$(bash "$plugin/scripts/prose-lint.sh" --diff HEAD prose-fixture.md 2>&1); rc=$?
  expect "diff mode: no change against the base is rc 0" "0" "$rc"
fi

git -C "$GP" checkout -q main
cd "$work/project" || exit 1

# --- decision.sh: the append-only journal writer (ticket #211) ---------------------
# Pinned through the SHIPPED script (the artifact the prompts name): the rc contract
# (0 appended · 1 refused · 2 usage or config), the seam-dated entry at the end of
# docs/DECISIONS.md with the old bytes kept a prefix, the byte-unchanged journal on a
# refusal, and the configured decision_words budget. fake-gh plays no part; the config
# is the fixture repo's own .devloop.json (backed up and restored, the polish-tail
# rule); the journal is restored afterwards (the appended entries are uncommitted).
# Every leg pins MULTIPI_CHILD off: an ad-hoc run from a stamped session must not
# turn the rc-0 legs into the #281 child refusal. The child legs (main-checkout
# refusal, worktree append) live in tests/unit/decision.test.ts.
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP the decision.sh section (node not found; the engine cannot run)"
else
  DSHAPE="$plugin/scripts/decision.sh"
  DEC_JOURNAL=docs/DECISIONS.md
  cp .devloop.json "$work/.smoke-decision-backup"
  cp "$DEC_JOURNAL" "$work/.smoke-dec-before"

  # Append: the seam date, the entry at the end, the old bytes a prefix, rc 0.
  before_size=$(wc -c <"$work/.smoke-dec-before")
  out=$(MULTIPI_DECISION_NOW=2030-01-01 env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 "Pick the simplest option." 2>&1); rc=$?
  echo "$out"
  expect "decision.sh appends with the seam date" "0" "$rc"
  tail -n 1 "$DEC_JOURNAL" | grep -qxF -- '- 2030-01-01 — #99 Pick the simplest option.' &&
    pass "the appended entry carries the seam date and the journal grammar" ||
    fail "the appended entry is wrong: $(tail -n 1 "$DEC_JOURNAL")"
  head -c "$before_size" "$DEC_JOURNAL" | cmp -s - "$work/.smoke-dec-before" &&
    pass "the old journal bytes stay a prefix after the append" ||
    fail "the append touched the old bytes"
  cp "$DEC_JOURNAL" "$work/.smoke-dec-snap"

  # Refusal: a banned word — rc 1, the finding printed, the journal byte-unchanged.
  out=$(MULTIPI_DECISION_NOW=2030-01-02 env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 "We utilize a banned term." 2>&1); rc=$?
  echo "$out"
  expect "decision.sh refuses a banned-word entry with rc 1" "1" "$rc"
  echo "$out" | grep -qF "banned-word" &&
    pass "the refusal prints the prose finding" ||
    fail "no finding printed: $out"
  cmp -s "$DEC_JOURNAL" "$work/.smoke-dec-snap" &&
    pass "the journal is byte-unchanged after the refusal" ||
    fail "the refusal touched the journal"

  # Usage: the rc-2 shapes leave the journal untouched.
  usage_shapes=(
    "add"
    "add --ticket"
    "add --ticket abc Pick the simplest option."
    "remove --ticket 99 Pick the simplest option."
  )
  for shape in "${usage_shapes[@]}"; do
    # shellcheck disable=SC2086 # the shape is intentionally word-split into arguments
    out=$(MULTIPI_DECISION_NOW='' env -u MULTIPI_CHILD bash "$DSHAPE" $shape 2>&1); rc=$?
    expect "decision.sh usage error: $shape" "2" "$rc"
    cmp -s "$DEC_JOURNAL" "$work/.smoke-dec-snap" || fail "the usage error touched the journal: $shape"
  done
  # Empty text and a multi-line text are usage errors too.
  out=$(MULTIPI_DECISION_NOW='' env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 "" 2>&1); rc=$?
  expect "decision.sh refuses empty text with rc 2" "2" "$rc"
  out=$(MULTIPI_DECISION_NOW='' env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 $'two\nlines' 2>&1); rc=$?
  expect "decision.sh refuses a multi-line text with rc 2" "2" "$rc"
  # A malformed seam date is a usage error, not a silent default: a bad date would
  # poison the journal's order.
  out=$(MULTIPI_DECISION_NOW=yesterday env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 "Pick the simplest option." 2>&1); rc=$?
  expect "decision.sh refuses a malformed seam date with rc 2" "2" "$rc"
  cmp -s "$DEC_JOURNAL" "$work/.smoke-dec-snap" &&
    pass "every usage error leaves the journal untouched" ||
    fail "a usage error touched the journal"

  # The configured budget: decision_words 5 refuses a longer entry, accepts a shorter.
  printf '{"prose": {"decision_words": 5}}' >.devloop.json
  out=$(MULTIPI_DECISION_NOW=2030-01-03 env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 "alpha beta gamma delta epsilon" 2>&1); rc=$?
  echo "$out"
  expect "the configured decision_words budget refuses with rc 1" "1" "$rc"
  echo "$out" | grep -qF "over the prose.decision_words budget" &&
    pass "the refusal names the budget" ||
    fail "the refusal does not name the budget: $out"
  cmp -s "$DEC_JOURNAL" "$work/.smoke-dec-snap" &&
    pass "the journal is byte-unchanged after the budget refusal" ||
    fail "the budget refusal touched the journal"
  out=$(MULTIPI_DECISION_NOW=2030-01-03 env -u MULTIPI_CHILD bash "$DSHAPE" add --ticket 99 "alpha beta" 2>&1); rc=$?
  expect "an entry under the budget appends" "0" "$rc"

  # Restore the fixture: the config back, the journal back to its committed state.
  mv "$work/.smoke-decision-backup" .devloop.json
  git checkout -q -- "$DEC_JOURNAL"
  rm -f "$work/.smoke-dec-before" "$work/.smoke-dec-snap"
fi

echo "smoke: $passed passed, $failed failed"
# (The scratch root is removed by the EXIT trap a moment later — naming it here would
# promise a dir that no longer exists. The gate's summary regex keys off this line.)
[ "$failed" -eq 0 ]
