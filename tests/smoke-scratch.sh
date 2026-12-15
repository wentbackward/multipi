# shellcheck shell=bash
# tests/smoke-scratch.sh — the smoke suite's scratch-root policy (ticket #224).
#
# The suite's workdir is ONE mktemp root, ${TMPDIR:-/tmp}/multipi-smoke.XXXXXX. Two
# guarantees keep that root's inode bill bounded (the ~270-dir /tmp exhaustion of
# 2026-12-14 came from a suite with NEITHER):
#
#   1. TRAPS — EXIT/INT/TERM/HUP remove the run's root, nested dirs included, on normal
#      exit AND on signals. A SIGKILL (the loop's documented OOM deaths) runs NOTHING,
#      which is why the sweep exists:
#   2. SWEEP — every init removes multipi-smoke.* roots older than SMOKE_SWEEP_AGE_MIN.
#      Young roots (a concurrent run's) and other tools' prefixes (multipi-ledger.*,
#      multipi-scenario-stage.*, multipi-hygiene.*) are never touched.
#
# Removal is chmod-then-rm: git's packed-object dirs are 555 and a plain rm -rf fails on
# them (rc 1, tree left behind — the residue returns). The fixtures pin this.
#
# FOREIGN FIXTURE CONTRACT (#227 review): a suite that spawns a process and a root
# OUTSIDE the scratch root may publish them as FOREIGN_WD (a pid) and FOREIGN_HOME (a
# directory). The four traps below call smoke_scratch_foreign_teardown on every exit
# path: TERM, a bounded wait, KILL, rm -rf, then the unset that retires the publication.
# Unset variables = never published = no-op, so a run that never spawned them touches no
# stale path. A SIGKILLed suite runs NOTHING; reclaiming after SIGKILL needs an init-time
# pidfile sweep — future work.
#
# An operator relocates ALL smoke scratch — the root AND every nested tool's temp — by
# exporting TMPDIR before the run. There is deliberately no root-only seam: a
# MULTIPI_SMOKE_TMPDIR would split one run's scratch across two temp trees
# (docs/DECISIONS.md 2026-12-14).
#
# Sourced by tests/smoke.sh and by its leak fixtures — the fixtures drive the SAME code
# path the suite inits through. Public surface: smoke_sweep_stale [TMPROOT],
# smoke_scratch_init (sets SMOKE_WORK).

SMOKE_SWEEP_AGE_MIN=$((24 * 60)) # one day: the orchestrator's one-off sweep age (#224)

smoke_scratch_rm() { # smoke_scratch_rm DIR — remove one scratch root; read-only trees first
  local d=${1:-}
  [ -n "$d" ] && [ -d "$d" ] || return 0
  chmod -R u+w -- "$d" 2>/dev/null || true
  rm -rf -- "$d"
}

smoke_sweep_stale() { # [TMPROOT] — default ${TMPDIR:-/tmp}; strictly-older-than roots only
  local root=${1:-${TMPDIR:-/tmp}}
  find "$root" -mindepth 1 -maxdepth 1 -type d -name 'multipi-smoke.*' \
    -mmin "+$SMOKE_SWEEP_AGE_MIN" -print0 2>/dev/null |
    while IFS= read -r -d '' entry; do smoke_scratch_rm "$entry"; done
}

smoke_scratch_foreign_teardown() { # TERM + bounded KILL + rm the foreign fixture, if published
  # Contract: FOREIGN_WD (pid) + FOREIGN_HOME (root), published by the spawning suite
  # (the d3 leg, #227). Called by the four traps below AND by the leg's happy path — one
  # implementation, both paths. SELF-RETIRES: the unset of both variables is this
  # function's LAST act, after the TERM/wait/KILL/rm sequence. A signal landing after
  # the call re-enters a trap that reads empty variables and no-ops. A pid the kernel
  # can recycle onto an innocent process never meets the trap a second time — the leg's
  # own unset was the old shape's two-statement gap (review-227 round 2).
  # LIMIT: SIGKILL runs nothing — see the header; an init-time sweep is future work.
  local wd=${FOREIGN_WD:-} home=${FOREIGN_HOME:-} i=0
  [ -n "$wd" ] || return 0
  kill "$wd" 2>/dev/null || true
  while [ "$i" -lt 25 ] && kill -0 "$wd" 2>/dev/null; do sleep 0.2; i=$((i + 1)); done
  kill -9 "$wd" 2>/dev/null || true
  wait "$wd" 2>/dev/null || true
  [ -n "$home" ] && rm -rf "$home"
  unset FOREIGN_WD FOREIGN_HOME
  return 0
}

smoke_scratch_init() { # mktemp the run's root (sweeping stale roots first), arm the traps
  smoke_sweep_stale
  SMOKE_WORK=$(mktemp -d "${TMPDIR:-/tmp}/multipi-smoke.XXXXXX") || {
    echo "smoke: cannot create a scratch root under ${TMPDIR:-/tmp}" >&2
    return 1
  }
  trap 'smoke_scratch_rm "${SMOKE_WORK:-}"; smoke_scratch_foreign_teardown' EXIT
  trap 'smoke_scratch_rm "${SMOKE_WORK:-}"; smoke_scratch_foreign_teardown; exit 130' INT
  trap 'smoke_scratch_rm "${SMOKE_WORK:-}"; smoke_scratch_foreign_teardown; exit 143' TERM
  trap 'smoke_scratch_rm "${SMOKE_WORK:-}"; smoke_scratch_foreign_teardown; exit 129' HUP
}