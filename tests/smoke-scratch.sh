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

smoke_scratch_init() { # mktemp the run's root (sweeping stale roots first), arm the traps
  smoke_sweep_stale
  SMOKE_WORK=$(mktemp -d "${TMPDIR:-/tmp}/multipi-smoke.XXXXXX") || {
    echo "smoke: cannot create a scratch root under ${TMPDIR:-/tmp}" >&2
    return 1
  }
  trap 'smoke_scratch_rm "${SMOKE_WORK:-}"' EXIT
  trap 'smoke_scratch_rm "${SMOKE_WORK:-}"; exit 130' INT
  trap 'smoke_scratch_rm "${SMOKE_WORK:-}"; exit 143' TERM
  trap 'smoke_scratch_rm "${SMOKE_WORK:-}"; exit 129' HUP
}