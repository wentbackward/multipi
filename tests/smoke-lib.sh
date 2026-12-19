# shellcheck shell=bash
# tests/smoke-lib.sh — the smoke suite's shared library (ticket #308).
#
# The suite runs as parallel parts (tests/smoke-parts/NN-*.sh) under tests/smoke-runner.sh.
# This lib holds what every part needs and the fixture helpers more than one part shares.
# Sourcing is SIDE-EFFECT FREE (the house rule, cf. scripts/lib/common.sh): every action
# lives in a function. A part calls smoke_part_init first — it builds the part's OWN
# scratch root, environment and counters, so parts never share state.
#
# Public surface:
#   smoke_part_init NAME   — the part's init: scratch root, env, PATH scrub, fake-gh,
#                            real-git resolution, counters (set -u safe; exits 1 if the
#                            environment is broken, naming the cause)
#   smoke_seed_project     — the fixture project: bare origin + clone + check.sh/src.txt
#                            + the base .devloop.json, AGENTS.md, .gitignore, committed
#                            and pushed; leaves the cwd inside the project (the monolith's
#                            config-layer fixture, verbatim)
#   smoke_cfg_snapshot F   — snapshot the cwd's .devloop.json to F (#308: the scrub
#                            section's restore takes its backup ONCE at entry)
#   smoke_cfg_restore F    — restore .devloop.json from F; FAILS LOUDLY (rc 1 + a named
#                            message) when F is gone or the copy fails — the consumed-
#                            backup bug (#308) could never recur silently
#   mkcfg [EXTRA-JSON]     — the base fixture config (+ EXTRA before the closing brace)
#   write_scen FILE ID T R — write one scenario file; the caller sets $store_dir
#   pass/fail/expect       — the leg emitters (one line each; the runner counts them)
#   doct / ask_now_ms      — the two helper functions whose callers cross part boundaries
#   wait_for BOUND_MS CMD… — the #82 bounded-poll idiom
#   smoke_part_done        — the part's trailer + exit code (0 green, 1 red)

# The repo root, in the house bootstrap form (heavy.sh / gate-train.sh): shellcheck
# follows this pattern's dot-sources CWD-relative; the `$(dirname ...)` form did not.
case "${BASH_SOURCE[0]}" in
  */*) _pl=${BASH_SOURCE[0]%/*} ;;
  *) _pl=. ;;
esac
plugin=$(cd -- "$_pl/.." && printf '%s' "$PWD")
unset _pl

passed=0
failed=0
pass() { echo "PASS $*"; passed=$((passed + 1)); }
fail() { echo "FAIL $*"; failed=$((failed + 1)); }

expect() { # expect DESCRIPTION EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}

# Two section-local functions of the monolith whose callers live in OTHER parts (the
# boundary screen proved the crossings); they cross here.
doct() { bash "$plugin/scripts/doctor.sh" 2>&1; }
ask_now_ms() { date +%s%3N; }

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

smoke_part_init() { # smoke_part_init PART-NAME — this part's scratch root + environment
  SMOKE_PART_NAME=$1
  # Scratch-root policy (#224): the lib sweeps stale roots, mktemps THIS part's root and
  # arms the EXIT/INT/TERM/HUP cleanup traps. TMPDIR relocates the whole scratch (root +
  # nested tool temps) — deliberately no root-only seam (docs/DECISIONS.md 2026-12-14).
  . "$plugin/tests/smoke-scratch.sh"
  smoke_scratch_init || exit 1
  work="$SMOKE_WORK"
  export MULTIPI_HOME="$work/home" MULTIPI_LOCK_DIR="$work/locks" MULTIPI_GH_SETTLE_SECONDS=0
  export FAKE_GH_DIR="$work/gh" GIT_CONFIG_GLOBAL="$work/gitconfig"

  # Authority separation (ticket #70, enforced for this suite by #151): a gate-driven run
  # arrives already scrubbed by gate-train (MULTIPI_GATE_SCRUB_POLICY_SHIMS=1 default), but
  # an ad-hoc run inherited from a dogfood loop session arrives ARMED — its PATH carries
  # the policy-shims dir, and every fixture mutation died `DENIED oneshot:foreign-repo`
  # (185+ pins, before the first section finished). Apply the SAME scrub rule as the gate
  # here, before the first git call: the shims never adjudicate the loop's own
  # verification. $work/bin (fake-gh) is prepended AFTERWARD, so it is never on PATH when
  # the scrub runs; the shims' P3 area opts back in per invocation.
  . "$plugin/scripts/lib/common.sh"
  PATH="$(dl_scrub_policy_shims "$PATH")"
  export PATH

  git config --global user.name tester
  git config --global user.email tester@example.invalid
  git config --global init.defaultBranch main
  mkdir -p "$work/bin" && ln -s "$plugin/tests/fake-gh" "$work/bin/gh"
  export PATH="$work/bin:$PATH"

  # Shared resolution rule from the policy shims (#68): the git fixtures resolve the real
  # git the same wrapper-agnostic way the shims do — never `command -v`. By the time we
  # reach here the PATH has been self-scrubbed (ticket #151) — no interpreted git/gh
  # wrapper stands on it — but the resolution is kept as the belt: it still refuses any
  # wrapper that slipped in, and names the broken-environment case (no compiled git at
  # all). Sourcing the library is side-effect free.
  shim_dir="$plugin/scripts/policy-shims"
  . "$shim_dir/lib/policyshim.sh"
  # Consumed across the file boundary: the sourced shim_find_real reads SIM_SHIM_DIR to
  # anchor its own-dir exclusion (shellcheck cannot see the use, cf. the shims' suppression).
  # shellcheck disable=SC2034
  SIM_SHIM_DIR="$shim_dir"
  # Resolve ONCE: every git fixture in this part execs the SAME real git the shims resolve
  # to (a fixture that captures the wrapper it sits next to is the bug #68 fixed).
  smoke_real_git=$(shim_find_real git)
  [ -n "$smoke_real_git" ] || { echo "smoke: no compiled git on PATH — broken test environment" >&2; exit 1; }

  passed=0
  failed=0
}

smoke_seed_project() { # the fixture project, verbatim from the monolith's config layer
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
  # The seed opts into the prose lint with an explicit block (#417): an absent block now
  # parses to OFF, and the legs that pin the built-in prose/decisions checks and the
  # decision.sh content refusals need the lint ON — the opt-in keeps every leg as it was.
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
  "prose": {}
}
EOF
  echo "project instructions" >AGENTS.md
  printf 'fmt.log\nfast-fail\n' >.gitignore
  git add . && git commit -q -m "chore: dev-loop config" && git push -q origin main
}

# #308: the snapshot/restore pair the scrub section (and any future parallel part) shares.
# The monolith's section restored from a backup an EARLIER section had consumed with mv:
# the cp wrote nothing and the section survived by luck (the branch checkout happened to
# leave the config clean). Snapshot once at entry; restore from the snapshot at exit;
# fail LOUDLY when the restore cannot be performed.
smoke_cfg_snapshot() { # smoke_cfg_snapshot FILE — snapshot the cwd's .devloop.json
  local dest=${1:-}
  if [ -z "$dest" ]; then
    echo "smoke: smoke_cfg_snapshot needs a destination path" >&2
    return 1
  fi
  cp .devloop.json "$dest" || {
    echo "smoke: cannot snapshot .devloop.json to $dest" >&2
    return 1
  }
}

smoke_cfg_restore() { # smoke_cfg_restore FILE — restore .devloop.json from FILE, loudly
  local src=${1:-}
  if [ -z "$src" ] || [ ! -f "$src" ]; then
    echo "smoke: config restore FAILED — snapshot '${src:-<empty>}' is gone; .devloop.json was NOT restored" >&2
    return 1
  fi
  cp "$src" .devloop.json || {
    echo "smoke: config restore FAILED — cannot copy '$src' to .devloop.json" >&2
    return 1
  }
}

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
  "heavy": {"slots": 2, "port_env": "SMOKE_PORT", "port_base": 9100, "port_step": 10, "poll_seconds": 1},
  "prose": {}
}
EOF
  fi
}

# write_scen serves more than one part (#308), so it lives here. The CALLER sets
# $store_dir — the resolved scenario-store path (both callers resolve it from the same
# rule: <MULTIPI_HOME>/project/scenarios) — and creates it before the first call.
# shellcheck disable=SC2154 # $store_dir is set by the calling section, by contract above
write_scen() { # write_scen FILE ID TITLE REQUIRED
  printf -- '---\nid: %s\ntitle: %s\nrequired: %s\n---\n## User and goal\ndo it\n' "$2" "$3" "$4" >"$store_dir/$1"
}

smoke_part_done() { # the part's machine-readable trailer + its exit code (0 green, 1 red)
  local rc=0
  [ "$failed" -eq 0 ] || rc=1
  echo "# SMOKE_PART_RESULT name=${SMOKE_PART_NAME:-?} passed=${passed} failed=${failed} rc=${rc}"
  exit "$rc"
}