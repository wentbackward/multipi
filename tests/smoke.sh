#!/usr/bin/env bash
# tests/smoke.sh — the suite's entry point: the gate's smoke check and `make smoke` call
# THIS file. Since #308 the suite runs as parallel parts: this execs tests/smoke-runner.sh,
# which discovers tests/smoke-parts/*.sh, runs each part under heavy.sh (the runner-private
# slot pool), aggregates rc and leg counts, and prints the pinned summary line
# ("smoke: N passed, M failed" — the gate's summary regex keys off it). One optional
# argument (a parts directory) overrides discovery — the unit tests inject fake parts
# through it. The legs live in tests/smoke-parts/, the shared fixture helpers in
# tests/smoke-lib.sh, the scratch-root policy in tests/smoke-scratch.sh (unchanged).
set -u
case "${BASH_SOURCE[0]}" in
  */*) _sl=${BASH_SOURCE[0]%/*} ;;
  *) _sl=. ;;
esac
exec bash "$(cd -- "$_sl" && printf '%s' "$PWD")/smoke-runner.sh" "$@"