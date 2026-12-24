#!/usr/bin/env bash
# Install the multipi dev loop into a target project:
#   scripts/                  (versioned with the target)
#   .pi/extensions/multipi-devloop/   (extension + agents copy for the bundled fallback)
#   .pi/agents/               (role prompts; project layer, overrides the bundled copy)
#   .pi/skills/devloop*/      (orchestrator skills)
#   templates/style.md        (the plain-language style block every brief carries, #207)
#   .pi/templates/permissions.json  (the guided-arming seed — shipped, never armed:
#                              policy.sh seed is the opt-in path, #456)
#   LOOP-RULES.md             (the process-rules file, seeded on FIRST install only —
#                              an existing file is never overwritten; #452)
#   .pi/MULTIPI-STAMP         (the provenance stamp: source oid, UTC time, installer
#                              version — the record that makes a stale install
#                              discoverable, ticket #428; a re-run overwrites it)
# Idempotent: re-running syncs from this repo. Usage: install.sh [target-repo]   (default: current dir)
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
plugin_root=$(cd "$here/.." && pwd)
target=${1:-.}
target=$(cd "$target" && pwd)

# A worktree's .git is a FILE pointing at the main repo, not a directory — and bare
# repos have neither at the top level. Validate with git itself so a stray file named
# .git in a non-repo never passes (any of the shapes git accepts is acceptable here).
git -C "$target" rev-parse --git-common-dir >/dev/null 2>&1 || { echo "install: $target is not a git repository" >&2; exit 2; }

# 1. scripts/ — the deterministic backbone, versioned inside the target (skipped when installing
#    the plugin into itself)
if [ "$(realpath "$plugin_root/scripts")" != "$(realpath "$target/scripts" 2>/dev/null || echo "$target/scripts")" ]; then
	mkdir -p "$target/scripts"
	# The wildcard is the trusted-program set: every scripts/*.sh copied below earns
	# the §5 identity (PPID walk) from this copy — including the sanctioned carrier
	# scripts/push-rebased.sh (ticket #199), the only feature-branch force-push path;
	# its own base-ref/lease guards keep the widening scoped (permission-policy spec
	# §5 amendment 2026-12-14).
	cp -f "$plugin_root"/scripts/*.sh "$target/scripts/"
	mkdir -p "$target/scripts/lib"
	cp -f "$plugin_root/scripts/lib/"*.sh "$target/scripts/lib/"
	chmod +x "$target"/scripts/*.sh "$target/scripts/lib/"*.sh
	# The operator's ask-mint CLI (spec §6). Deliberately NOT a .sh name: it is the
	# operator's tool, never a loop script, and the seeded Bash(*multipi-approve*)
	# deny keeps the policy'd session from minting its own approvals.
	cp -f "$plugin_root"/scripts/multipi-approve "$target/scripts/"
	chmod +x "$target/scripts/multipi-approve"
	# The operator's single entry point (ticket #109): a pure dispatcher over the five
	# console scripts. Deliberately NOT a .sh name — it is the operator's tool, never a
	# loop program, and the §5 identity check keys on the .sh suffix like it does for
	# multipi-approve.
	cp -f "$plugin_root"/scripts/multipi "$target/scripts/"
	chmod +x "$target/scripts/multipi"
	# The standard post-merge verify brief (ticket #108): verify-brief.sh resolves the
	# template beside its own scripts dir when the target has no templates/
	# verify-brief.md (a fresh install has none there: its templates/ dir carries
	# style.md, #382) — the source repo's templates/verify-brief.md stays the single
	# source.
	cp -f "$plugin_root/templates/verify-brief.md" "$target/scripts/verify-brief.template.md"
	# policy shims (ticket #41): the Layer-2 git/gh wrappers + shared helper. Kept OUT of the
	# scripts/*.sh trusted set on purpose: they are not loop programs, and the §5 identity
	# check keys on both the checkout's scripts dir and the .sh suffix.
	mkdir -p "$target/scripts/policy-shims/lib"
	cp -f "$plugin_root/scripts/policy-shims/git" "$plugin_root/scripts/policy-shims/gh" "$target/scripts/policy-shims/"
	cp -f "$plugin_root/scripts/policy-shims/lib/"*.sh "$target/scripts/policy-shims/lib/"
	chmod +x "$target/scripts/policy-shims/git" "$target/scripts/policy-shims/gh"
fi

# 2. extension (self-contained copy, incl. agents for the bundled-dir fallback)
dest_ext="$target/.pi/extensions/multipi-devloop"
mkdir -p "$dest_ext"
cp -f "$plugin_root/extension/index.ts" "$dest_ext/"
mkdir -p "$dest_ext/src"
cp -f "$plugin_root/extension/src/"*.ts "$dest_ext/src/"
mkdir -p "$dest_ext/agents"
cp -f "$plugin_root/agents/"*.md "$dest_ext/agents/"
# The extension's package.json is OWNED BY THE INSTALLER (ticket #37): it is
# rewritten on every sync — never copied — so a stale local copy (an npm-init'd
# type:commonjs manifest left in the extension dir to host the runtime probe's
# node_modules) can no longer survive an upgrade and force CJS parsing of the
# ESM .ts sources (which silently kills the doctor's factory report). Same
# ownership class as the scripts/ copy: the installer, not the target repo,
# decides the bytes. The dep pins mirror this repo's package.json devDeps.
cat >"$dest_ext/package.json" <<'EOF'
{
  "name": "multipi-devloop",
  "version": "0.1.0",
  "private": true,
  "type": "module",
  "dependencies": {
    "@earendil-works/pi-coding-agent": "1.4.0",
    "typebox": "1.3.27"
  }
}
EOF
cp -f "$plugin_root/extension/tsconfig.json" "$dest_ext/" 2>/dev/null || true

# 3. role prompts at the project layer (these win over the bundled copy)
mkdir -p "$target/.pi/agents"
cp -f "$plugin_root/agents/"*.md "$target/.pi/agents/"

# 4. orchestrator skills
for skill in "$plugin_root"/skills/*/; do
	name=$(basename "$skill")
	mkdir -p "$target/.pi/skills/$name"
	cp -f "$skill"SKILL.md "$target/.pi/skills/$name/SKILL.md"
done

# 5. templates for the setup skill to reference
mkdir -p "$target/.pi/templates"
cp -f "$plugin_root/templates/devloop.json" "$target/.pi/templates/devloop.json"
# The guided-arming seed (#456): shipped beside devloop.json, NEVER armed — the installer
# never writes the target's permissions.json. `scripts/policy.sh seed` is the opt-in path.
cp -f "$plugin_root/templates/permissions.json" "$target/.pi/templates/permissions.json"
# The plain-language style block (ticket #207): the brief builder resolves
# <repo>/templates/style.md at every dispatch. It ships into the target's OWN templates/
# dir; the same-file guard keeps a dogfood self-install (source == target) from failing
# the self-copy under set -e.
if [ "$(realpath "$plugin_root/templates/style.md")" != "$(realpath "$target/templates/style.md" 2>/dev/null || true)" ]; then
	mkdir -p "$target/templates"
	cp -f "$plugin_root/templates/style.md" "$target/templates/style.md"
fi

# LOOP-RULES.md (ticket #452): the process-rules file at the target root, beside
# .devloop.json. Seeded on FIRST install only — the installer never overwrites an
# existing rules file: the rules are project policy, like .devloop.json. The seed
# carries rule #1 (absorb-or-block); the operator and the loop append entries to the
# target's own copy afterwards.
if [ ! -e "$target/LOOP-RULES.md" ]; then
	cp "$plugin_root/templates/LOOP-RULES.md" "$target/LOOP-RULES.md"
	echo "install: seeded $target/LOOP-RULES.md (process rules; rule #1 = absorb-or-block)"
fi

# 6. The provenance stamp (ticket #428): the record that makes a stale installed loop
#    discoverable. The source HEAD oid, the UTC install time and the installer version
#    land in one small file; scripts/doctor.sh reads it for an advisory NOTE (spec §11).
#    Written LAST: by the time set -e lets us get here, every copy above succeeded.
#    Idempotent — a re-run overwrites the stamp.
stamp_oid=$(git -C "$plugin_root" rev-parse HEAD 2>/dev/null || echo unknown)
stamp_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
stamp_ver=$(sed -nE 's/^[[:space:]]*"version":[[:space:]]*"([^"]+)".*$/\1/p' "$plugin_root/package.json" 2>/dev/null | head -n1 || true)
[ -n "$stamp_ver" ] || stamp_ver=unknown
mkdir -p "$target/.pi"
cat >"$target/.pi/MULTIPI-STAMP" <<EOF
# multipi provenance stamp — written by scripts/install.sh at the end of a successful run.
# Advisory: which source commit this installed copy came from. scripts/doctor.sh reads it
# for a NOTE (docs/SPEC.md §11); nothing in the loop consumes it. Safe to delete: the
# next install rewrites it.
oid=$stamp_oid
installed=$stamp_ts
installer=$stamp_ver
EOF

echo "install: provenance stamp written to $target/.pi/MULTIPI-STAMP"
echo "install: multipi dev loop installed into $target"
echo "install: next: write $target/.devloop.json (see .pi/templates/devloop.json), then run scripts/doctor.sh"
