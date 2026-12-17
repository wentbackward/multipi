#!/usr/bin/env bash
# Check that this machine and repository have what the dev loop needs, and print the resolved config.
set -u
scripts_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$scripts_dir/lib/common.sh"

problems=0
# The resolved decisions-journal path (ticket #274), filled in the config block below;
# empty when the resolver cannot speak (the journal lines then stay silent).
DEC_JOURNAL=""
DEC_JOURNAL_REL=""
ok() { echo "ok      $*"; }
missing() {
  echo "MISSING $*"
  problems=$((problems + 1))
}
problem() { printf 'PROBLEM %s\n' "$*"; problems=$((problems + 1)); }
optional() { echo "note    $*"; }

if command -v git >/dev/null 2>&1; then ok "git $(git --version | cut -d' ' -f3)"; else missing "git"; fi
if command -v jq >/dev/null 2>&1; then ok "jq"; elif command -v python3 >/dev/null 2>&1; then
  optional "jq not found: JSON is read with python3"
else missing "jq or python3 (to read .devloop.json)"; fi
if command -v gh >/dev/null 2>&1; then
  if gh auth status >/dev/null 2>&1; then ok "gh (authenticated)"; else missing "gh is not logged in (gh auth login)"; fi
else missing "gh (GitHub CLI) for issues and PRs"; fi
if command -v flock >/dev/null 2>&1; then ok "flock"; else optional "flock not found: heavy.sh uses lock directories"; fi
# Loaded before the systemd check so the report can say whether a memory cap is even configured:
# "heavy.memory_max is enforced" is only true when the config actually sets one.
dl_load_config
memcap=$(cfg heavy.memory_max "")
if command -v systemd-run >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
  if [ -n "$memcap" ]; then ok "systemd user scopes (heavy.memory_max is enforced)"
  else ok "systemd user scopes (ready; no heavy.memory_max configured)"; fi
elif [ -n "$memcap" ]; then
  optional "no systemd user manager: heavy.memory_max is not enforced"
else
  optional "no systemd user manager (no heavy.memory_max configured — nothing to enforce)"
fi

if [ -z "$DL_ROOT" ]; then
  missing "a git repository (run inside the project)"
elif [ ! -f "$DL_CONFIG" ]; then
  missing "$DL_CONFIG (run the devloop setup skill)"
else
  ok "config $DL_CONFIG"
  cfg_valid=0
  if [ -n "$(json_get "" <"$DL_CONFIG")" ]; then ok "valid JSON"; cfg_valid=1; else missing "valid JSON in $DL_CONFIG"; fi
  if [ "$(cfg_len checks)" -gt 0 ]; then ok "$(cfg_len checks) gate checks"; else missing "\"checks\" in $DL_CONFIG"; fi
  if git -C "$DL_ROOT" remote get-url "$DL_REMOTE" >/dev/null 2>&1; then ok "remote $DL_REMOTE"; else missing "git remote $DL_REMOTE"; fi
  echo "        base branch   $DL_BASE"
  echo "        gate worktree $(dl_gate_dir)"
  echo "        notes         $(dl_notes_dir 2>/dev/null || echo "(not resolved — see the notes_dir problem below)")"
  echo "        reports       $(dl_reports_dir 2>/dev/null || echo "(not resolved — see the reports_dir problem below)")"
  echo "        logs          $(dl_logs_dir)"
  echo "        heavy slots   $(cfg heavy.slots 2), memory cap $(cfg heavy.memory_max none)"
  # The decisions-journal path (ticket #274): resolved through the ONE resolver
  # (vars-cli path docs.decisions) — the journal is no longer pinned to docs/DECISIONS.md.
  # An unresolved placeholder is a PROBLEM naming the key and the variable (the §6
  # wording, like the docs.prd/docs.ledger legs below); a resolver that cannot RUN is a
  # note carrying the reason (the factory posture).
  if [ "$cfg_valid" -eq 1 ]; then
    dec_src=$(dl_ext_src 2>/dev/null) || dec_src=""
    if [ -z "$dec_src" ] || ! command -v node >/dev/null 2>&1; then
      optional "decisions journal path unavailable (the extension source or node was not found)"
    else
      dec_err=$(mktemp)
      # EXIT trap owns the temp file until the normal path resets it (the factory pattern).
      trap 'rm -f "$dec_err"' EXIT
      DEC_JOURNAL=$(cd "$DL_ROOT" && node "$dec_src/vars-cli.ts" path docs.decisions 2>"$dec_err"); dec_rc=$?
      if [ "$dec_rc" -eq 2 ]; then
        problem "$(head -n 1 "$dec_err" | sed 's/^multipi: //')"
        DEC_JOURNAL=""
      elif [ "$dec_rc" -ne 0 ]; then
        optional "decisions journal path unavailable (resolver failed: $(head -n 1 "$dec_err"))"
        DEC_JOURNAL=""
      else
        DEC_JOURNAL_REL=${DEC_JOURNAL#"$DL_ROOT"/}
      fi
      rm -f "$dec_err"
      trap - EXIT
    fi
  fi
  # Factory mode and store health (dark-factory spec §2): the report is computed by
  # importing the pure modules (loadConfig/scenariosOn/resolvePaths from config.ts,
  # scanStore/storeCounts from scenarios.ts) so doctor shares exactly one notion of
  # on/off, path resolution, and scenario validity with the gate. Node prints one JSON
  # object; doctor applies the spec's note-vs-MISSING rules and does the tallying.
  if [ "$cfg_valid" -eq 1 ]; then
    factory_src=""
    for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
      if [ -f "$cand/config.ts" ] && [ -f "$cand/scenarios.ts" ]; then factory_src=$cand; break; fi
    done
    factory_json=""
    if [ -z "$factory_src" ]; then
      optional "factory report unavailable (scenario modules not found)"
    elif ! command -v node >/dev/null 2>&1; then
      optional "factory report skipped (node not found)"
    else
      # SCEN_SRC env, not string interpolation: the path never enters the JS source, so a
      # path containing a quote can't break (or alter) the one-shot — the stage's pattern.
      # stderr goes to a temp file, not /dev/null (ticket #37): when the import fails the
      # note must carry the first line of the error — a stale type:commonjs manifest, a
      # missing module — not just "import failed" (the #15 WARN pattern: diagnose, don't
      # hide). Only the extension's own source paths can appear in that line; the store
      # path is computed after a successful import, so the store-path rule holds.
      factory_err=$(mktemp)
      # EXIT trap owns the temp file until the normal path resets it (same discipline as
      # cleanup-worktrees.sh's tracker temp): a mid-run death cannot leak it.
      trap 'rm -f "$factory_err"' EXIT
      factory_json=$(
        SCEN_SRC=$factory_src node --input-type=module -e '
const { loadConfig, scenariosOn, resolvePaths } = await import(process.env.SCEN_SRC + "/config.ts");
const { scanStore, storeCounts } = await import(process.env.SCEN_SRC + "/scenarios.ts");
const cfg = loadConfig(process.cwd());
if (cfg) {
  const on = scenariosOn(cfg);
  const source = cfg.scenarios === undefined ? (on ? "preset" : "default") : "explicit";
  const report = { mode: cfg.factory, on, source };
  if (on) {
    const store = resolvePaths(cfg).scenariosDir;
    const scanned = scanStore(store);
    report.store = store;
    if (scanned.ok) {
      const counts = storeCounts(scanned.files);
      report.total = counts.total;
      report.required = counts.required;
      report.invalid = scanned.files.filter((f) => !f.valid).map((f) => ({ file: f.file, reason: f.reason || "unknown" }));
    } else {
      // Named reason only (never the store path — the reason text carries the defect class).
      report.scanError = scanned.reason;
    }
  }
  process.stdout.write(JSON.stringify(report));
}
' 2>"$factory_err"
      )
      if [ -z "$factory_json" ]; then
        err_first=$(head -n 1 "$factory_err")
        optional "factory report unavailable (node import failed${err_first:+: $err_first})"
      fi
      rm -f "$factory_err"
      trap - EXIT
    fi
    if [ -n "$factory_json" ]; then
      f_mode=$(json_get mode <<<"$factory_json")
      f_on=$(json_get on <<<"$factory_json")
      f_source=$(json_get source <<<"$factory_json")
      echo "        factory $f_mode, scenarios $([ "$f_on" = "true" ] && echo on || echo off) ($f_source)"
      if [ "$f_on" = "true" ]; then
        f_store=$(json_get store <<<"$factory_json")
        f_scanerr=$(json_get scanError <<<"$factory_json")
        if [ -n "$f_scanerr" ]; then
          # The store path exists but cannot be read (regular file, permissions): a config
          # defect the operator fixes, never a crash of the scan — the doctor names it.
          missing "scenario store: $f_scanerr ($f_store)"
        else
          f_total=$(json_get total <<<"$factory_json")
          f_required=$(json_get required <<<"$factory_json")
          echo "        store         $f_store ($f_total scenarios, $f_required required)"
          inv_count=$(json_len invalid <<<"$factory_json")
          inv_i=0
          while [ "$inv_i" -lt "$inv_count" ]; do
            missing "scenario $(json_get "invalid.$inv_i.file" <<<"$factory_json"): $(json_get "invalid.$inv_i.reason" <<<"$factory_json")"
            inv_i=$((inv_i + 1))
          done
          if [ ! -d "$f_store" ]; then
            optional "scenario store not created yet: $f_store"
          elif [ "$f_mode" = "dark" ] && [ "$f_required" -eq 0 ]; then
            missing "factory dark: no valid required scenario in $f_store (seed the store)"
          fi
        fi
      fi
    fi
  fi

  # --- policy (permission-policy spec §8) ---------------------------------------
  # Same one-evaluator discipline as the factory report: doctor imports loadPolicy
  # from policy.ts, so the doctor's "loaded/valid" means exactly what the hook's
  # loader means — the doctor cannot drift from the hook on what a broken policy is.
  # The MAIN root is passed as the policy root (a checkout may be a linked worktree;
  # the config and permissions.json live in the main tree).
  policy_perm_file="$DL_ROOT/permissions.json"
  policy_active_files=0
  [ -n "$(cfg policy "")" ] && policy_active_files=1   # explicit policy block in .devloop.json
  [ -f "$policy_perm_file" ] && policy_active_files=1
  if [ "$policy_active_files" -eq 0 ]; then
    optional "policy not configured (no policy block, no permissions.json — inactive by design)"
  elif ! command -v node >/dev/null 2>&1; then
    missing "node (the policy files are present but cannot be validated without it)"
  else
    policy_src=""
    for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
      if [ -f "$cand/policy.ts" ] && [ -f "$cand/config.ts" ]; then policy_src=$cand; break; fi
    done
    if [ -z "$policy_src" ]; then
      optional "policy report unavailable (evaluator source not found)"
    else
      policy_err=$(mktemp)
      # EXIT trap owns the temp file until the normal path resets it (the factory pattern).
      trap 'rm -f "$policy_err"' EXIT
      policy_json=$(
        POLICY_SRC=$policy_src POLICY_ROOT=$DL_ROOT node --input-type=module -e '
const { loadPolicy } = await import(process.env.POLICY_SRC + "/policy.ts");
const policy = loadPolicy(process.env.POLICY_ROOT);
const counts = { deny: 0, ask: 0, allow: 0 };
for (const r of policy.rules) counts[r.cls]++;
process.stdout.write(JSON.stringify({ ok: policy.ok, error: policy.error ?? null, posture: policy.config.posture, hasPermissionsFile: policy.hasPermissionsFile, counts }));
' 2>"$policy_err"
      )
      if [ -z "$policy_json" ]; then
        # First line of stderr only (the factory pattern): name the error class, do not
        # re-print source text; the one-shot's own output was empty, so no store paths
        # can travel either.
        perr_first=$(head -n 1 "$policy_err")
        missing "policy report (node import failed${perr_first:+: $perr_first})"
      else
        if [ "$(json_get ok <<<"$policy_json")" != "true" ]; then
          # Broken PRESENT file: the hook fails closed (it denies everything non-trusted
          # while the policy is broken), so doctor names the error AND the repair.
          missing "policy: $(json_get error <<<"$policy_json") (repair the policy files — while broken the policy FAILS CLOSED and denies everything non-trusted)"
        else
          p_posture=$(json_get posture <<<"$policy_json")
          if [ "$(json_get hasPermissionsFile <<<"$policy_json")" = "true" ]; then
            ok "policy loaded (posture $p_posture; rules: $(json_get counts.deny <<<"$policy_json") deny, $(json_get counts.ask <<<"$policy_json") ask, $(json_get counts.allow <<<"$policy_json") allow)"
          else
            ok "policy posture $p_posture (knobs only — no permissions.json)"
          fi
          # Shim presence: PATH-resolved realpath inside the installed scripts/policy-shims.
          # Spec §8: an uninstall that removes shims but leaves the policy is a BROKEN
          # state, not a quiet bypass — MISSING, fail closed.
          shim_c=$(dl_canonical "$DL_ROOT/scripts/policy-shims")
          shim_missing=""
          for bin in git gh; do
            bin_path=$(command -v "$bin" 2>/dev/null) || { shim_missing=${shim_missing:+$shim_missing, }$bin; continue; }
            case "$(dl_canonical "$bin_path")" in
              "$shim_c"/*) ;;
              *) shim_missing=${shim_missing:+$shim_missing, }$bin ;;
            esac
          done
          if [ -z "$shim_missing" ]; then
            ok "policy shims on PATH (git, gh)"
          else
            missing "policy shims on PATH ($shim_missing) — policy is active but the Layer-2 guarantee is absent (rerun scripts/install.sh)"
          fi
          # Token dir (spec §6): phase 1 observes and notes; the 0700/0600 pin lands in
          # P6, so a loose dir is a NOTE here — observability, not a wall, until then.
          tok_dir="$DL_STATE/dev-loop-tokens"
          if [ ! -d "$tok_dir" ]; then
            optional "policy token dir not created yet ($tok_dir — phase 2)"
          else
            tok_mode=$(stat -c %a "$tok_dir" 2>/dev/null)
            tok_owner=$(stat -c %U "$tok_dir" 2>/dev/null)
            if [ "$tok_mode" = 700 ] && [ -n "$tok_owner" ] && [ "$tok_owner" = "$(id -un)" ]; then
              ok "policy token dir ($tok_dir, 0700)"
            else
              optional "policy token dir is ${tok_mode:-unreadable} owned by ${tok_owner:-unknown} — 0700 owner-only is the P6 pin ($tok_dir)"
            fi
          fi
        fi
      fi
      rm -f "$policy_err"
      trap - EXIT
    fi
  fi
  if [ -f "$DL_ROOT/AGENTS.md" ]; then ok "AGENTS.md"; else missing "AGENTS.md (run the devloop setup skill)"; fi
  if [ -n "$DEC_JOURNAL" ]; then
    if [ -f "$DEC_JOURNAL" ]; then ok "decisions journal $DEC_JOURNAL_REL"; else optional "no decisions journal at $DEC_JOURNAL_REL"; fi
  fi
fi

# Orphaned local branches (review of #15): a local branch with no worktree and no remote
# counterpart is the residue of a failed `git branch -D` after a worktree removal. It is
# NOTED, never counted — notes are advisory, and deleting a branch is the operator's consent
# (the same collector-not-bulldozer stance as cleanup-worktrees.sh). The remote probe is
# SKIPPED when the remote itself is absent: `git remote get-url` failing must not read as
# "every branch not on origin" — with no remote the scan cannot classify anything.
if [ -n "$DL_ROOT" ] && git -C "$DL_ROOT" remote get-url "$DL_REMOTE" >/dev/null 2>&1; then
  checked=""
  while IFS= read -r line; do
    case $line in branch*) checked+="${line#branch }"$'\n' ;; esac
  done < <(git -C "$DL_ROOT" worktree list --porcelain 2>/dev/null)
  while IFS= read -r br; do
    [ -n "$br" ] || continue
    [ "$br" = "$DL_BASE" ] && continue
    git -C "$DL_ROOT" rev-parse -q --verify "$DL_REMOTE/$br" >/dev/null 2>&1 && continue
    case "$checked" in *"refs/heads/$br"$'\n'*) continue ;; esac
    optional "orphaned local branch $br (no worktree, not on $DL_REMOTE — a failed branch -D?)"
  done < <(git -C "$DL_ROOT" for-each-ref --format='%(refname:short)' refs/heads 2>/dev/null)
fi

# Stale lifecycle labels (ticket #143): the label line IS the loop state — at most one
# lifecycle label (dl/in-progress, dl/in-review, dl/approved, dl/gated, dl/merged) is
# current at a time, each transition retiring the previous. Accumulation — an OPEN issue
# carrying >1, a CLOSED issue carrying one other than dl/merged — is NOTED, never counted
# (the same collector-not-bulldozer stance as the orphan-branch scan above): the repair is
# a one-line edit the operator makes with consent. dl/blocked and dl/area/* pause and
# classify, respectively — they are not lifecycle labels and never count. The scan is
# skipped silently when gh is missing, unauthenticated or the tracker query fails: a
# degraded tracker is already named by the auth check above, and the scan must not turn
# the outage into per-issue noise.
LC_LIFECYCLE=(dl/in-progress dl/in-review dl/approved dl/gated dl/merged)
lc_is_lifecycle() { local l; for l in "${LC_LIFECYCLE[@]}"; do [ "$1" = "$l" ] && return 0; done; return 1; }
lc_pairs() { # LC_PAIRS ISSUE_LIST_JSON -> one "<number><TAB><label>" line per attached label
  if command -v jq >/dev/null 2>&1; then
    jq -r '.[] | .number as $n | (.labels // [])[] | "\($n)\t\(.name)"' <<<"$1"
  else
    python3 -c 'import json,sys
for r in json.loads(sys.stdin.read()):
    for l in (r.get("labels") or []):
        print("%d\t%s" % (r["number"], l["name"]))' <<<"$1"
  fi
}
lc_scan_state() { # LC_SCAN_STATE STATE — note the stale accumulations among that state's issues
  local state=$1 rows
  rows=$(gh issue list --state "$state" --json number,labels --limit 500 2>/dev/null) || return 0
  local -A have=()
  local n l
  while IFS=$'\t' read -r n l; do
    [ -n "$n" ] || continue
    lc_is_lifecycle "$l" || continue
    have[$n]="${have[$n]:+${have[$n]}, }$l"
  done < <(lc_pairs "$rows")
  local seps
  for n in "${!have[@]}"; do
    if [ "$state" = open ]; then
      seps=${have[$n]//[^,]}
      [ $(( ${#seps} + 1 )) -gt 1 ] &&
        optional "stale lifecycle labels: open #${n} carries ${have[$n]} — each transition retires the previous (want at most one)"
    else
      [ "${have[$n]}" != "dl/merged" ] &&
        optional "stale lifecycle labels: closed #${n} carries ${have[$n]} — a closed issue ends with dl/merged (+ dl/area/*, dl/blocked)"
    fi
  done
}
if [ -n "$DL_ROOT" ] && command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  lc_scan_state open
  lc_scan_state closed
fi

# Roles (spec 2026-12-09 §1): the role set the dispatch tool accepts — the bundled roles
# plus the project's `.pi/agents` AS COMMITTED ON THE BASE BRANCH — and the `roles` config
# block. Computed by importing the extension's own modules (one notion of discovery and of
# the config, shared with the tool). A `roles.<name>` override that names no role is a
# PROBLEM (a typo silently pins nothing); an `inputs: image` role with no image-capable
# model in pi's models.json is a note — it will run in text mode. Built-in provider models
# are not listed in models.json, so that note is advisory.
if [ -n "$DL_ROOT" ] && [ -f "$DL_CONFIG" ] && command -v node >/dev/null 2>&1; then
  roles_src=""
  for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
    if [ -f "$cand/roles.ts" ] && [ -f "$cand/config.ts" ]; then roles_src=$cand; break; fi
  done
  if [ -n "$roles_src" ]; then
    roles_out=$(
      cd "$DL_ROOT" && ROLES_SRC=$roles_src node --input-type=module -e '
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import os from "node:os";
import path from "node:path";
const { loadConfig, allStages } = await import(process.env.ROLES_SRC + "/config.ts");
const { discoverRoles, isPinnedRole } = await import(process.env.ROLES_SRC + "/roles.ts");
const { resolveVars, placeholders, varFileProblem, isVarName, SPEC_VAR } = await import(process.env.ROLES_SRC + "/vars.ts");
const cfg = loadConfig(process.cwd());
if (cfg) {
  const bundled = [path.join(process.env.ROLES_SRC, "..", "agents"), path.join(process.env.ROLES_SRC, "..", "..", "agents")].find((d) => existsSync(d)) ?? "";
  const cache = mkdtempSync(path.join(os.tmpdir(), "multipi-doctor-roles-"));
  let roles = [];
  try {
    roles = discoverRoles(bundled, path.join(cfg.root, ".pi", "agents"), { root: cfg.root, branch: cfg.baseBranch, cacheDir: cache });
  } finally {
    rmSync(cache, { recursive: true, force: true });
  }
  const names = roles.map((r) => r.name);
  const project = roles.filter((r) => !isPinnedRole(r.name));
  console.log("ok\troles: " + names.length + " (" + (project.length ? "project: " + project.map((r) => r.name + " [" + r.contract + ", " + r.cwd + (r.inputs ? ", inputs " + r.inputs : "") + "]").join(", ") : "no project roles") + ")");
  for (const [name, o] of Object.entries(cfg.roles)) {
    if (!names.includes(name)) console.log("problem\troles." + name + " in the config names no role (known: " + names.join(", ") + ")");
    else console.log("ok\troles." + name + ": " + [o.model ? "model " + o.model : "", o.thinking ? "thinking " + o.thinking : ""].filter(Boolean).join(", "));
  }
  // Stages (spec 2026-12-09 §2): what the parser kept, checked against the roles. The
  // parser already drops (and warns about) an entry with an invalid name or hook point; the raw
  // count shows such a drop here.
  let rawStages = 0;
  try {
    const raw = JSON.parse(readFileSync(process.env.MULTIPI_CONFIG || path.join(cfg.root, ".devloop.json"), "utf8")).stages;
    rawStages = Array.isArray(raw) ? raw.length : 0;
  } catch { /* unreadable: the config check above already said so */ }
  if (rawStages > cfg.stages.length) console.log("problem\t" + (rawStages - cfg.stages.length) + " stages entry(ies) are invalid and were dropped (name not [a-z0-9-]+ or repeated, no role, or at not ticket/plan/review)");
  // The plan loop (spec 2026-12-09 §4): its two built-in stages ride the same checks below.
  console.log("ok\tplan loop: review " + (cfg.plan.review ? "on" : "off (lint only)") + ", max_rounds " + cfg.plan.maxRounds + ", design direction " + (cfg.plan.designDirection || "not set"));
  for (const st of allStages(cfg)) {
    const role = roles.find((r) => r.name === st.role);
    const label = "stage " + st.name + " (" + st.at + ", role " + st.role + (st.required ? ", required" : ", not required") + ")";
    if (!role) { console.log("problem\t" + label + ": the role does not exist (known: " + names.join(", ") + ")"); continue; }
    if (role.contract === "status") { console.log("problem\t" + label + ": the role has contract status; a stage needs verdict or score"); continue; }
    if (role.contract === "score" && !st.rubric) { console.log("problem\t" + label + ": the role has contract score and the stage has no rubric"); continue; }
    console.log("ok\t" + label);
    if (st.prepare && !st.trustedPaths) console.log("note\t" + "stage " + st.name + ": prepare is set without trusted_paths — a script it runs comes from the branch under review");
  }
  // Variables (spec 2026-12-09-config-variables): the raw block shows what the parser
  // dropped; the values are the CURRENT ones (a ticket keeps the values of its stamp).
  let rawCfg = {};
  try { rawCfg = JSON.parse(readFileSync(process.env.MULTIPI_CONFIG || path.join(cfg.root, ".devloop.json"), "utf8")); } catch { /* reported above */ }
  const rawVars = rawCfg.vars && typeof rawCfg.vars === "object" && !Array.isArray(rawCfg.vars) ? rawCfg.vars : {};
  const now = resolveVars(cfg).values;
  for (const [name, def] of Object.entries(rawVars)) {
    if (!isVarName(name)) { console.log("problem\tvars: the name " + JSON.stringify(name) + " is invalid (use [a-z][a-z0-9_]*)"); continue; }
    if (name === SPEC_VAR) { console.log("problem\tvars." + name + ": the name is reserved for the built-in variable"); continue; }
    if (!Object.hasOwn(cfg.vars, name)) { console.log("problem\tvars." + name + ": neither a string nor {file: <repo path>}"); continue; }
    const d = cfg.vars[name];
    const problem = typeof d === "string" ? null : varFileProblem(cfg.root, d.file);
    if (problem) console.log("problem\tvars." + name + ": " + problem + " (" + d.file + ")");
    else if (!Object.hasOwn(now, name)) console.log("problem\tvars." + name + ": the value is not one path segment ([A-Za-z0-9][A-Za-z0-9._-]*), so the variable is unset");
    else console.log("ok\tvars." + name + " = " + now[name] + (typeof d === "string" ? "" : " (first line of " + d.file + ")"));
  }
  const known = new Set([...Object.keys(cfg.vars), SPEC_VAR]);
  const expanding = [["plan.design_direction", [cfg.plan.designDirection || ""]]];
  for (const st of cfg.stages) expanding.push(["stages[" + st.name + "].paths", st.paths || []], ["stages[" + st.name + "].trusted_paths", st.trustedPaths || []]);
  for (const [key, texts] of expanding) {
    for (const name of new Set(texts.flatMap(placeholders))) {
      if (!known.has(name)) console.log("problem\t" + key + " names {{" + name + "}}, which is no known variable (known: " + [...known].sort().join(", ") + ")");
    }
  }
  // The session folders (spec 2026-12-10-state-dir-variables): notes_dir and reports_dir
  // expand project variables only; an unknown name, {{spec}} or a variable with no value
  // stops the session start, so each one is a problem here.
  {
    const { resolveSessionPaths, recordedSessionPaths } = await import(process.env.ROLES_SRC + "/sessionpaths.ts");
    const { resolveState } = await import(process.env.ROLES_SRC + "/config.ts");
    const sp = resolveSessionPaths(cfg);
    for (const e of sp.errors) console.log("problem\t" + e);
    if (sp.paths) {
      const pairs = Object.keys(sp.paths.vars).sort().map((k) => k + "=" + sp.paths.vars[k]).join(" ");
      console.log("ok\tsession folders (current values" + (pairs ? ": " + pairs : "") + "): notes " + sp.paths.notes + ", reports " + sp.paths.reports);
      const rec = recordedSessionPaths(resolveState(process.cwd()));
      if (rec && (rec.notes !== sp.paths.notes || rec.reports !== sp.paths.reports)) console.log("note\ta live session recorded other folders (notes " + rec.notes + ", reports " + rec.reports + "): it keeps them until it ends");
    }
  }
  // A placeholder anywhere else is literal text: say so once per key.
  const literal = [];
  const walk = (v, key) => {
    if (typeof v === "string") { if (placeholders(v).length > 0) literal.push(key); }
    else if (Array.isArray(v)) v.forEach((x, i) => walk(x, key + "[" + i + "]"));
    else if (v && typeof v === "object") for (const [k, x] of Object.entries(v)) walk(x, key ? key + "." + k : k);
  };
  walk(rawCfg, "");
  for (const key of literal) {
    if (key === "notes_dir" || key === "reports_dir" || key === "plan.design_direction" || /^stages\[\d+\]\.(paths|trusted_paths)\[\d+\]$/.test(key) || key === "docs.prd" || /^docs\.prd\[\d+\]$/.test(key) || key === "docs.ledger" || key === "docs.decisions" || key.startsWith("vars.")) continue;
    console.log("note\t" + key + " holds a {{name}} placeholder, but this key does not expand variables: the text is literal" + (/\.prepare$/.test(key) ? " (a prepare command reads the MULTIPI_VAR_<NAME> exports)" : ""));
  }
  const wantImage = roles.filter((r) => r.inputs === "image");
  if (wantImage.length > 0) {
    const file = path.join(process.env.PI_CODING_AGENT_DIR || path.join(os.homedir(), ".pi", "agent"), "models.json");
    let image = 0;
    const walk = (v) => {
      if (Array.isArray(v)) v.forEach(walk);
      else if (v && typeof v === "object") {
        if (Array.isArray(v.input) && v.input.includes("image")) image += 1;
        Object.values(v).forEach(walk);
      }
    };
    try { walk(JSON.parse(readFileSync(file, "utf8"))); } catch { /* no models.json: zero listed */ }
    if (image === 0) console.log("note\t" + wantImage.map((r) => r.name).join(", ") + " wants images, and models.json lists no model with image input: it will run in text mode unless a built-in provider model can see");
    else console.log("ok\timage input: " + image + " model(s) in models.json for " + wantImage.map((r) => r.name).join(", "));
  }
}' 2>/dev/null
    ) || roles_out=""
    if [ -z "$roles_out" ]; then
      optional "role report unavailable (the extension modules did not load)"
    else
      while IFS=$'\t' read -r kind msg; do
        case $kind in
          ok) ok "$msg" ;;
          problem) problem "$msg" ;;
          note) optional "$msg" ;;
        esac
      done <<<"$roles_out"
    fi
  fi
fi

# --- docs (spec ledger §1/§8, ticket #187): the PRD files and the ledger ---------------
# Checked ONLY when docs.prd is set (dormant otherwise — spec 2026-12-12 §1). Resolution
# goes through the ONE resolver (vars-cli path, the current project values) BEFORE the
# exists/parse checks; the ledger is parsed by dl_ledger_parse (lib/common.sh — the same
# parser the gate reads). Severity per defect class: a missing docs.prd file is a PROBLEM
# naming the file; the ledger ABSENT is the not-seeded note, never a PROBLEM (the normal
# phase-0/first-slice state); a ledger present but unparseable is a PROBLEM naming the line.
# A resolver that cannot RUN (any failure other than its named rc 2 — a broken extension
# copy under a foreign manifest, a node crash) is the factory posture: a note carrying the
# reason, never a PROBLEM — and only when docs.prd is set (a dormant config has no docs
# surface to report on). rc 2 is the resolver ANSWERING with a named defect (an unresolved
# placeholder, no config found): that stays a PROBLEM.
if [ -n "$DL_ROOT" ] && [ -f "$DL_CONFIG" ]; then
  docs_src=$(dl_ext_src) || docs_src=""
  docs_cfg=$(cfg docs.prd "")
  docs_set=no
  if [ -n "$docs_cfg" ] && [ "$docs_cfg" != "[]" ]; then docs_set=yes; fi
  if [ -n "$docs_src" ] && command -v node >/dev/null 2>&1; then
    docs_err=$(mktemp)
    # EXIT trap owns the temp file until the normal path resets it (the factory pattern).
    trap 'rm -f "$docs_err"' EXIT
    docs_prd=$(cd "$DL_ROOT" && node "$docs_src/vars-cli.ts" path docs.prd 2>"$docs_err"); docs_rc=$?
    docs_ledger=""; docs_lrc=0
    if [ "$docs_rc" -eq 0 ] && [ -n "$docs_prd" ]; then
      docs_ledger=$(cd "$DL_ROOT" && node "$docs_src/vars-cli.ts" path docs.ledger 2>"$docs_err"); docs_lrc=$?
    fi
    if [ "$docs_rc" -eq 2 ] || [ "$docs_lrc" -eq 2 ]; then
      problem "$(head -n 1 "$docs_err" | sed 's/^multipi: //')"
    elif [ "$docs_rc" -ne 0 ] || [ "$docs_lrc" -ne 0 ]; then
      # The resolver itself failed: the factory posture (a note, never a PROBLEM), and
      # only when docs.prd is set — a dormant config stays silent.
      if [ "$docs_set" = yes ]; then
        optional "docs report unavailable (resolver failed: $(head -n 1 "$docs_err"))"
      fi
    elif [ -n "$docs_prd" ]; then
      while IFS= read -r pf; do
        [ -n "$pf" ] || continue
        if [ -f "$pf" ]; then ok "docs.prd: $pf"; else problem "docs.prd: the file is missing: $pf"; fi
      done <<<"$docs_prd"
      if [ ! -f "$docs_ledger" ]; then
        optional "ledger not seeded yet: $docs_ledger"
      elif docs_out=$(dl_ledger_parse "$docs_ledger" 2>"$docs_err"); then
        ok "ledger $docs_ledger ($(grep -c '^section' <<<"$docs_out") sections, $(grep -c '^row' <<<"$docs_out") rows)"
      else
        problem "docs.ledger: $(head -n 1 "$docs_err" | sed 's/^multipi: ledger: //')"
      fi
    fi
    rm -f "$docs_err"
    trap - EXIT
  elif [ "$docs_set" = yes ]; then
    # docs.prd is set but the report cannot run — say so (a dormant config stays silent).
    if [ -z "$docs_src" ]; then optional "docs report unavailable (extension source not found)"
    else optional "docs report skipped (node not found)"; fi
  fi

  # --- prose trend (plain-language spec §4.5, ticket #210) ---------------------------
  # ONE information line — never a PROBLEM, never counted (the ready count and the rc
  # are untouched whatever the content: long text does not stop the loop). The share
  # comes from the ONE engine (prose.ts lintProseWithTotals — findings + the sentence
  # denominator over the WHOLE file, the trend surface, never a diff, never a second
  # sentence splitter); a zero-sentence file prints the pinned `n/a` placeholder instead
  # of a share — never NaN or Infinity. The open-ticket count lints each open body with
  # all three rule ids; gh unusable (missing, unauthenticated, or the list query
  # failing) degrades that part to an explicit unavailable note — the file shares still
  # print. `prose: false` prints no line at all (the off-switch). Compute-then-tally:
  # node prints one JSON object, doctor renders the line (the factory/policy pattern).
  if [ "$cfg_valid" -eq 1 ]; then
    prose_src=""
    for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
      if [ -f "$cand/prose.ts" ] && [ -f "$cand/config.ts" ]; then prose_src=$cand; break; fi
    done
    if [ -z "$prose_src" ]; then
      optional "prose trend report unavailable (prose engine source not found)"
    elif ! command -v node >/dev/null 2>&1; then
      optional "prose trend report skipped (node not found)"
    else
      # The open-issue bodies travel through a temp file (the env carries the PATH, never
      # the data — the stage's pattern). Every unusable-tracker shape (no gh, no auth, a
      # failed list query) leaves the file empty or the var unset: node reads an unusable
      # list as UNAVAILABLE, never as zero.
      prose_issues=""
      if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
        prose_issues=$(mktemp)
        gh issue list --state open --json number,body --limit 500 >"$prose_issues" 2>/dev/null || true
      fi
      prose_err=$(mktemp)
      # EXIT trap owns the temp files until the normal path resets them (the factory pattern).
      trap 'rm -f "$prose_err" "$prose_issues"' EXIT
      prose_json=$(
        cd "$DL_ROOT" && PROSE_SRC=$prose_src PROSE_ISSUES_FILE="$prose_issues" node --input-type=module -e '
const { loadConfig } = await import(process.env.PROSE_SRC + "/config.ts");
const { lintProseWithTotals, lintProse } = await import(process.env.PROSE_SRC + "/prose.ts");
const { globSync, readFileSync } = await import("node:fs");
const cfg = loadConfig(process.cwd());
if (!cfg || cfg.prose === false) {
  process.stdout.write(JSON.stringify({ enabled: false }));
} else {
  const rules = { maxSentenceWords: cfg.prose.maxSentenceWords, maxParagraphSentences: cfg.prose.maxParagraphSentences, banned: cfg.prose.banned };
  const files = [];
  const seen = new Set();
  for (const pat of cfg.prose.paths) {
    let matches = [];
    try { matches = globSync(pat); } catch { matches = []; }
    for (const f of matches.sort()) {
      if (seen.has(f)) continue; // a file two patterns match is listed once
      seen.add(f);
      let text;
      try { text = readFileSync(f, "utf8"); } catch { continue; } // unreadable: the trend skips what it cannot read
      const r = lintProseWithTotals(text, rules);
      const long = r.findings.filter((x) => x.rule === "long-sentence").length;
      files.push({ path: f, total: r.totalSentences, long, pct: r.totalSentences > 0 ? Math.round((100 * long) / r.totalSentences) : null });
    }
  }
  let tickets = { ok: false, count: 0 };
  const issueFile = process.env.PROSE_ISSUES_FILE;
  if (issueFile) {
    try {
      const rows = JSON.parse(readFileSync(issueFile, "utf8"));
      if (Array.isArray(rows)) {
        let count = 0;
        for (const row of rows) {
          if (row && typeof row.body === "string" && lintProse(row.body, rules).length > 0) count++;
        }
        tickets = { ok: true, count };
      }
    } catch { /* an unusable list reads as unavailable, never as zero */ }
  }
  process.stdout.write(JSON.stringify({ enabled: true, files, tickets }));
}
' 2>"$prose_err"
      )
      if [ -z "$prose_json" ]; then
        perr_first=$(head -n 1 "$prose_err")
        optional "prose trend report unavailable (node import failed${perr_first:+: $perr_first})"
      elif [ "$(json_get enabled <<<"$prose_json")" = "true" ]; then
        # Render ONE line: `<path> <long>/<total> (<pct>%)` per file — `n/a` when the
        # file holds zero sentences — then the ticket part. An empty match set says so.
        prose_line=""
        prose_n=$(json_len files <<<"$prose_json")
        pi=0
        while [ "$pi" -lt "$prose_n" ]; do
          pp=$(json_get "files.$pi.path" <<<"$prose_json")
          pt=$(json_get "files.$pi.total" <<<"$prose_json")
          pl=$(json_get "files.$pi.long" <<<"$prose_json")
          if [ "$pt" = "0" ]; then pshare="n/a"; else pshare="$pl/$pt ($(json_get "files.$pi.pct" <<<"$prose_json")%)"; fi
          if [ -n "$prose_line" ]; then prose_line+="; "; fi
          prose_line+="$pp $pshare"
          pi=$((pi + 1))
        done
        [ -n "$prose_line" ] || prose_line="no files matched prose.paths"
        if [ "$(json_get tickets.ok <<<"$prose_json")" = "true" ]; then
          echo "info prose: $prose_line; open tickets with findings: $(json_get tickets.count <<<"$prose_json")"
        else
          echo "info prose: $prose_line; open tickets: unavailable (gh)"
        fi
      fi
      # enabled false (`prose: false`, or no config to read): silent by design.
      rm -f "$prose_err" "$prose_issues"
      trap - EXIT
    fi
    # --- decisions: compact (ticket #212; resolved journal, ticket #274) ------------------
    # ONE information line — never a PROBLEM, never counted (the ready count and the
    # rc are untouched whatever the content): the journal's live entries past
    # prose.decision_entries name the compaction ticket the orchestrator raises. The
    # journal is the RESOLVED docs.decisions path, resolved once at the top. The
    # count rides the ONE grammar (common.sh dl_journal_index — the same reading
    # docs-archive.sh and the gate's compaction leg use). `prose: false` prints no
    # line; an unresolved path, an unreadable journal prints no line and writes no
    # stderr (the -r guard keeps the grammar reader from ever opening it); a malformed
    # knob is a NOTE, never a problem.
    if [ "$(cfg prose '')" != false ] && [ -n "$DEC_JOURNAL" ] && [ -f "$DEC_JOURNAL" ] && [ -r "$DEC_JOURNAL" ]; then
      dec_budget=$(cfg prose.decision_entries 60)
      case $dec_budget in
        "" | *[!0-9]* | 0)
          optional "decisions journal count skipped (prose.decision_entries: \"$dec_budget\" is not a positive integer)"
          ;;
        *)
          dec_n=$(dl_journal_index "$DEC_JOURNAL" | LC_ALL=C awk 'END{print NR}')
          if [ "$dec_n" -gt "$dec_budget" ]; then
            echo "info decisions: compact — $dec_n entries over the prose.decision_entries budget ($dec_budget) — raise one compaction ticket (scripts/docs-archive.sh journal)"
          fi
          ;;
      esac
    fi
  fi
fi

# Extension runtime: the installed extension imports typebox and the pi package at load time;
# a repo missing either dies inside pi with an inscrutable load error, so doctor catches it here.
# Resolution is probed with Node's own resolver FROM THE EXTENSION DIRECTORY — the same lookup
# pi performs when it loads the extension. The probe silences stdout while a package is imported
# (so dependency side-effects cannot masquerade as verdicts) and prints exactly one verdict line
# per known package that fails to load (does not resolve, or throws at evaluation).
if [ -n "$DL_ROOT" ] && [ -d "$DL_ROOT/.pi/extensions/multipi-devloop" ]; then
  if ! command -v node >/dev/null 2>&1; then
    missing "node (the devloop extension cannot run; install Node.js)"
  else
    probe_out=$(
      cd "$DL_ROOT/.pi/extensions/multipi-devloop" && node --input-type=module -e '
const say = process.stdout.write.bind(process.stdout);
for (const pkg of ["typebox", "@earendil-works/pi-coding-agent"]) {
  process.stdout.write = () => true; // swallow import-time side effects of a dependency
  let missed = false;
  try { await import(pkg); } catch { missed = true; } finally { process.stdout.write = say; }
  if (missed) say(pkg + "\n");
}
' 2>/dev/null
    )
    probe_rc=$?
    # Only verdict lines for the two known packages count as missing-package names; any other
    # line (or a non-zero probe exit) means the probe itself did not run cleanly — nothing
    # beyond the extracted names was verified, so it is reported as its own MISSING line.
    known_missing=''
    probe_bad=0
    while IFS= read -r line; do
      case "$line" in
        typebox | @earendil-works/pi-coding-agent) known_missing+="$line"$'\n' ;;
        '') ;;
        *) probe_bad=1 ;;
      esac
    done <<<"$probe_out"
    if [ -n "$known_missing" ]; then
      while IFS= read -r pkg; do
        [ -n "$pkg" ] || continue # herestring: skip the trailing empty line
        missing "$pkg (cannot be loaded from .pi/extensions/multipi-devloop; npm i -D typebox @earendil-works/pi-coding-agent)"
      done <<<"$known_missing"
    fi
    if [ "$probe_bad" -ne 0 ] || [ "$probe_rc" -ne 0 ]; then
      missing "extension runtime probe (import check did not run cleanly; node exit $probe_rc)"
    elif [ -z "$known_missing" ]; then
      ok "extension runtime (node $(node --version), typebox, pi-coding-agent)"
    fi
  fi
fi
# Provider tool-name grammar probe (ticket #107 — #99's pin as an operational surface):
# a STATIC validation of the registered control-plane tool names against the strictest
# common provider function-name grammar — NO live API call (the doctor stays offline).
# The names and the grammar come from the extension's single source (toolnames.ts), so
# this check and the unit-test pin share one list and one ruler. The provider is taken
# from MULTIPI_PROVIDER (documented operator seam), falling back to PI_PROVIDER (pi's
# shell-tool session env); MULTIPI_PROBE_TOOL_NAMES (colon-separated) is the diagnostic
# seam that what-ifs a name change (empty = unset). The evaluator is pure node, so the
# one-shot never drags the pi runtime in — the same compute-then-tally discipline as
# the factory and policy reports: node prints one JSON object, doctor applies the lines.
probe_src=""
for cand in "$DL_ROOT/.pi/extensions/multipi-devloop/src" "$scripts_dir/../extension/src"; do
  if [ -f "$cand/toolnames.ts" ]; then probe_src=$cand; break; fi
done
if [ -z "$probe_src" ]; then
  optional "provider tool-name grammar probe unavailable (extension source not found)"
elif ! command -v node >/dev/null 2>&1; then
  optional "provider tool-name grammar probe skipped (node not found)"
else
  probe_err=$(mktemp)
  # EXIT trap owns the temp file until the normal path resets it (the factory pattern):
  # a mid-run death cannot leak it.
  trap 'rm -f "$probe_err"' EXIT
  probe_json=$(
    PROBE_SRC=$probe_src node --input-type=module -e '
const m = await import(process.env.PROBE_SRC + "/toolnames.ts");
process.stdout.write(JSON.stringify(m.probeToolNameGrammar(m.toolNamesFromEnv(process.env), m.resolveProvider(process.env))));
' 2>"$probe_err"
  )
  if [ -z "$probe_json" ]; then
    perr_first=$(head -n 1 "$probe_err")
    optional "provider tool-name grammar probe unavailable (node import failed${perr_first:+: $perr_first})"
  else
    p_provider=$(json_get provider <<<"$probe_json")
    p_strict=$(json_get strict <<<"$probe_json")
    p_count=$(json_get count <<<"$probe_json")
    [ "$p_strict" = "true" ] && p_provider="$p_provider (grammar-strict)"
    echo "        provider      $p_provider"
    bad_n=$(json_len bad <<<"$probe_json")
    bi=0
    while [ "$bi" -lt "$bad_n" ]; do
      problem "provider $p_provider rejects tool name $(json_get "bad.$bi" <<<"$probe_json") (grammar ^[A-Za-z][A-Za-z0-9_-]*\$)"
      bi=$((bi + 1))
    done
    [ "$bad_n" -eq 0 ] && ok "provider tool-name grammar ($p_count tools)"
  fi
  rm -f "$probe_err"
  trap - EXIT
fi
[ "$problems" -eq 0 ] && echo "doctor: ready" || echo "doctor: $problems problem(s)"
[ "$problems" -eq 0 ]
