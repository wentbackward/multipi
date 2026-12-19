#!/usr/bin/env bash
# Hygiene guard: the shell script corpus stays shellcheck-clean (ticket #3),
# fake-gh's issue listing keeps its numeric ordering (guards the SC2012
# fix), and every shebang script directly in scripts/ stays executable IN GIT
# (ticket #201). Offline. Run: bash tests/hygiene.sh
set -u
plugin=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

# Authority separation (tickets #70/#151/#369; this suite by #415): a dogfood session
# arms PATH with the policy-shims dir, and the session's git shim denies the script-mode
# fixture's raw `git init` — DENIED oneshot:foreign-repo (rc 126) — so the fixture legs
# died from an armed local run. The gate scrubs PATH itself, so CI never saw the gap.
# Apply the SAME rule before the first git call: drop every PATH entry whose git or gh
# is an interpreted script. Unconditional and seam-free, like the smoke entry (#151) and
# the unit harness (#369); MULTIPI_GATE_SCRUB_POLICY_SHIMS stays gate-owned. No named
# empty-PATH error here either: an emptied PATH lacks the coreutils these lines already
# ran, so the guard would be dead code (the #151 reasoning).
# shellcheck disable=SC1091 # the sourced library is checked on its own in scripts/;
# this suite reaches it through $plugin at run time.
. "$plugin/scripts/lib/common.sh"
PATH="$(dl_scrub_policy_shims "$PATH")"
export PATH

work=$(mktemp -d "${TMPDIR:-/tmp}/multipi-hygiene.XXXXXX")
trap 'rm -rf "$work"' EXIT

passed=0
failed=0
pass() { echo "PASS $*"; passed=$((passed + 1)); }
fail() { echo "FAIL $*"; failed=$((failed + 1)); }
expect() { # expect DESCRIPTION EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}

# --- shellcheck: the Makefile target is the contract -------------------------
if command -v shellcheck >/dev/null 2>&1; then
  out=$(make -C "$plugin" shellcheck 2>&1)
  rc=$?
  expect "make shellcheck exits 0 under shellcheck $(shellcheck --version | awk '/^version:/{print $2}')" "0" "$rc"
  [ -n "$out" ] && echo "$out"
  if echo "$out" | grep -Eq 'SC[0-9]{4}'; then
    fail "shellcheck printed findings"
  else
    pass "shellcheck reports no findings"
  fi
else
  # Same degrade-to-warning policy as the Makefile target.
  out=$(make -C "$plugin" shellcheck 2>&1)
  rc=$?
  expect "make shellcheck degrades to a warning without the binary" "0" "$rc"
  if echo "$out" | grep -q "WARNING: shellcheck not installed"; then
    pass "absence warns instead of skipping silently"
  else
    fail "no absence warning"
  fi
fi

# --- the gate wiring: hygiene must be visible to the batch gate ---------------
# The gate reads its checks from .devloop.json, not from `make check` (learned
# the hard way in gate round 1): the suite must be exposed there. Same reader
# policy as the loop itself: jq when installed, else python3.
gate_check_field() {
  if command -v jq >/dev/null 2>&1; then
    jq -r '[.checks[]? | select(.name == "hygiene")] | first // empty
      | "\(.command) \(.heavy)"' "$plugin/.devloop.json" 2>/dev/null
  elif command -v python3 >/dev/null 2>&1; then
    python3 -c 'import json, sys
e = [c for c in json.load(open(sys.argv[1])).get("checks", [])
      if isinstance(c, dict) and c.get("name") == "hygiene"]
sys.stdout.write("%s %s" % (e[0]["command"], str(e[0]["heavy"]).lower()) if e else "")' \
      "$plugin/.devloop.json" 2>/dev/null
  fi
}
expect ".devloop.json exposes the hygiene check to the gate (non-heavy)" \
  "bash tests/hygiene.sh false" "$(gate_check_field)"

# --- fake-gh issue list: numeric ordering ------------------------------------
list_numbers() { # list_numbers STATE -> space-separated issue numbers, in order
  # Layout-agnostic: real gh (and the fake) emit ONE compact array line.
  FAKE_GH_DIR="$work/gh" "$plugin/tests/fake-gh" issue list --state "$1" --json number \
    | grep -oE '"number"[[:space:]]*:[[:space:]]*[0-9]+' | grep -oE '[0-9]+$' \
    | tr '\n' ' ' | sed -e 's/ $//'
}
expect "issue list is empty for a fresh fake gh (open)" \
  "0" "$(FAKE_GH_DIR="$work/gh" "$plugin/tests/fake-gh" issue list --state open >/dev/null 2>&1; echo $?)"
expect "issue list (open) sorts numerically, not lexicographically" \
  "1 2 10" "$(printf 'one\nb\n' >"$work/gh/issues/1";
            printf 'two\nb\n' >"$work/gh/issues/2";
            printf 'ten\nb\n' >"$work/gh/issues/10";
            list_numbers open)"
expect "issue list (closed) sorts numerically too" \
  "3 11" "$(printf 'three\nb\n' >"$work/gh/issues-closed/3";
           printf 'eleven\nb\n' >"$work/gh/issues-closed/11";
           list_numbers closed)"
expect "issue list without --json stays one line per issue" \
  "#1 one" "$(FAKE_GH_DIR="$work/gh" "$plugin/tests/fake-gh" issue list --state open | head -1)"

# --- fake-gh issue list: --json honours the requested fields -----------------
# An issue body containing JSON-like number text must not pollute a numbers-only
# query, and unrequested fields are not emitted at all (real CLI contract).
printf 'probe\ntext with "number": 999 inside\n' >"$work/gh/issues/20"
expect "a JSON-shaped body does not pollute a --json number query" \
  "1 2 10 20" "$(list_numbers open)"
num_only=$(FAKE_GH_DIR="$work/gh" "$plugin/tests/fake-gh" issue list --state open --json number)
printf '%s' "$num_only" | grep -q 'title\|body\|labels' &&
  fail "a --json number query leaked unrequested fields" ||
  pass "a --json number query carries no unrequested fields"
full=$(FAKE_GH_DIR="$work/gh" "$plugin/tests/fake-gh" issue list --state open --json number,title,body)
printf '%s' "$full" | grep -qF '"number":20' &&
  printf '%s' "$full" | grep -qF 'probe' &&
  printf '%s' "$full" | grep -qF '999' &&
  pass "a --json number,title,body query still carries every requested field" ||
  fail "requesting title/body dropped requested fields"

# --- script modes (ticket #201): the skill execs scripts/verify-brief.sh directly,
# but git stored it 100644 — the mode lives in GIT (git ls-files -s), not on disk.
# Offender = a DIRECT child of scripts/ (a second slash = subdirectory, out of
# scope: scripts/lib/ files are sourced), git mode 100644, first two bytes of the
# indexed blob are '#!'. The legs below prove it on the real repo and a fixture.
check_script_modes() { # check_script_modes REPO_DIR — rc 0 clean; rc 1 + one line per offender
  local repo="$1" mode path magic bad=0 # _sha/_stage in the read below are ls-files -s positional fillers
  while read -r mode _sha _stage path; do
    case "$path" in
      scripts/*/*) continue ;; # subdirectory — sourced or shimmed, never exec'd directly
      scripts/*)   ;;
      *)           continue ;;
    esac
    [ "$mode" = "100644" ] || continue # only the non-executable regular-file mode is an offender (100755 fine; symlink/submodule entries are not script files)
    magic=$(git -C "$repo" cat-file blob ":$path" 2>/dev/null | head -c 2)
    [ "$magic" = '#!' ] || continue
    echo "not executable in git: $path (mode $mode, starts with #!)"
    bad=1
  done < <(git -C "$repo" ls-files -s -- scripts/)
  return "$bad"
}

mode_out=$(check_script_modes "$plugin" 2>&1); mode_rc=$?
expect "every shebang script directly in scripts/ is executable in git (real repo)" "0" "$mode_rc"
[ -z "$mode_out" ] && pass "script-mode check is silent on the real repo" \
                   || fail "script-mode check printed on the real repo: $mode_out"

# Fixture repo proves the check itself: exclusions, offender naming, recovery.
# Every staging add pins core.fileMode=true ON THE COMMAND LINE — the only form
# that beats every ambient config layer (system/global/local config AND the
# GIT_CONFIG_* env injection, which demonstrably DEFEATS a local `git config`
# pin) — so the fixture's indexed modes never depend on the machine's git
# config: a core.fileMode=false host must not be able to turn these legs red
# (#201 review). check_script_modes only READS the index, so it needs no pin.
fix="$work/moderepo"
mkdir -p "$fix/scripts/lib"
git -C "$fix" init -q
printf '#!/usr/bin/env bash\necho ok\n' >"$fix/scripts/exec-ok.sh"; chmod 755 "$fix/scripts/exec-ok.sh"
printf '#!/usr/bin/env bash\n# sourced library — scripts/lib/ is out of scope even with a shebang\n' >"$fix/scripts/lib/helper.sh"
printf 'plain notes, no shebang\n' >"$fix/scripts/NOTES.txt"
git -C "$fix" -c core.fileMode=true add -A
mode_out=$(check_script_modes "$fix" 2>&1); mode_rc=$?
expect "script-mode check passes a clean fixture repo (755 direct, shebang in lib/, no-shebang)" "0" "$mode_rc"

printf '#!/usr/bin/env bash\necho trapped\n' >"$fix/scripts/trapped.sh" # stays 644
git -C "$fix" -c core.fileMode=true add scripts/trapped.sh
mode_out=$(check_script_modes "$fix" 2>&1); mode_rc=$?
expect "script-mode check fails a shebang file stored 100644 directly in scripts/" "1" "$mode_rc"
case "$mode_out" in
  *trapped.sh*) pass "script-mode failure names the offending file" ;;
  *) fail "script-mode failure did not name the file (got: $mode_out)" ;;
esac

chmod 755 "$fix/scripts/trapped.sh"; git -C "$fix" -c core.fileMode=true add scripts/trapped.sh
mode_rc=$(check_script_modes "$fix" >/dev/null 2>&1; echo $?)
expect "script-mode check recovers once the git mode is fixed" "0" "$mode_rc"

echo "hygiene: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
