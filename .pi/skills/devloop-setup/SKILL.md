---
name: devloop-setup
description: Bootstrap a repository for the multipi autonomous dev loop — inspect the toolchain, write .devloop.json, install the extension/agents/skills/scripts, verify with doctor. Use when the devloop tools are missing, when .devloop.json does not exist, or when asked to set up / enable the dev loop for this project.
---

# Dev loop setup

Make this repository loop-ready. Work through the steps in order; each leaves the repo in a runnable
state if you stop.

## 1. Locate the multipi plugin repo

The plugin (scripts, extension, agents, skills, templates) lives in the multipi repo. Find a checkout
(e.g. `~/src/multipi`, `~/hacking/multipi`), or clone it:
`git clone https://github.com/wentbackward/multipi`. Verify it has `scripts/install.sh` and
`extension/index.ts`. When THIS repository is multipi itself (dogfood), skip the clone — you are in it.

## 2. Inspect the target repository (do not guess)

- Language/toolchain: Makefile, package.json, pyproject.toml, go.mod, Cargo.toml — read the ones that
  exist, not a fixed list.
- The FAST check: the fastest command that fails when the working tree is broken (compile/lint/a small
  focused test set). It must finish in well under a minute; when unsure, time it.
- The GATE checks: the full suite(s) that must pass before merging (all tests, coverage gates, e2e).
  Mark `heavy: true` for anything that needs a slot (long tests, servers, big builds).
- FORMATTER: the project's canonical formatter command with a `{file}` placeholder, and the
  extensions it applies to. Plain suffix matching — list every distinct extension explicitly
  (".ts" does NOT cover ".tsx").
- PORTS: if servers run, pick `port_base`/`port_step` away from anything the project already binds;
  `port_env` is the variable the project's servers read (e.g. `PORT`) — leave it empty when the
  project has no configurable port.
- `memory_max`: a ceiling for one heavy job (e.g. "8G") when the machine is shared; empty = uncapped.
- `slots`: how many concurrent heavy jobs / implementers the machine comfortably runs.

## 3. Install

`<plugin>/scripts/install.sh <target-repo>`

It copies: `scripts/` (versioned in the target), `.pi/extensions/multipi-devloop/`,
`.pi/agents/`, `.pi/skills/devloop*/`. Re-runnable; it syncs from the plugin. On a fresh install
it also seeds `LOOP-RULES.md` at the target root from the plugin's `templates/LOOP-RULES.md`
(rule #1 = absorb-or-block); an existing rules file is never overwritten — project policy, like
`.devloop.json`. Commit the copied
`scripts/` (they are part of the project now); `.pi/` follows the repo's existing policy for it.
The run ends by writing `.pi/MULTIPI-STAMP` in the target — the source commit oid, the UTC
install time and the installer version. It is the provenance record `doctor.sh` reads; see
"Upgrading an installed repo" below.

Dependency note: the extension imports `typebox` and `@earendil-works/pi-coding-agent`. When the
target is not the multipi repo itself, add them as devDependencies so pi can resolve them from the
project: `npm i -D typebox @earendil-works/pi-coding-agent` (or the target's equivalent).

## 4. Write `.devloop.json` (committed) — first install only

First install only: an upgrade keeps the target's `.devloop.json` — the installer never
touches it (see "Upgrading an installed repo" below).

Start from the installed template (`.pi/templates/devloop.json` or the plugin's `templates/`) and fill
only what differs. Required for a functioning gate: `base_branch`, `remote`, `fast_check`,
`checks[]` (at least the full test suite; each entry `{name, command, heavy, summary?}` or a plain
command string). Defaults worth knowing: gate worktree `../<repo>-gate`, notes/logs under
`~/.multipi/<repo>/`, `heavy.slots=2`, `implementers.max` (defaults to `heavy.slots`),
`stop_gate.{require_clean_tree=true,max_blocks=5,nudge_interval_ms=60000}`,
`merge.method=squash`.

Label note: the `dl/*` state labels (`dl/in-progress`, `dl/in-review`, `dl/approved`, `dl/gated`,
`dl/merged`, `dl/blocked`) are created automatically on first use by the extension's labelling
(a missing label is created, the edit retried) — no manual pre-creation needed. The `dl/area/*`
ticket-area labels (ticket #134: `dl/area/extension`, `dl/area/smoke`, `dl/area/skills`,
`dl/area/scripts`, `dl/area/docs`) are applied by the orchestrator via raw gh, which does not
self-heal — on a fresh install, `gh label create` each area label you will use so the first
labelled ticket does not fail.

## 5. Wire the repo docs — first install only

First install only: an upgrade keeps the wired docs as they are (see "Upgrading an
installed repo" below).

- AGENTS.md: add a short "Dev loop" section pointing at `.devloop.json` and the `devloop` skill
  ("work through the open tickets with the devloop skill"). Keep it three lines — the skill carries
  the procedure.
- `docs/DECISIONS.md`: create from the plugin's template when absent; seed it with the setup
  decisions that matter later (chosen fast check and why, slots, ports, memory cap).
- `LOOP-RULES.md`: the installer seeds it on the first install (rule #1 = absorb-or-block). It
  carries the PROCESS policy: the orchestrator reads it at session start and BEFORE any stop, and
  every escalation cites a rule ID or wears the ruleless tag. The operator commits entries
  directly; agents propose entries through a ticket comment or a PR. Product decisions and debt
  stay in `docs/DECISIONS.md` and the tickets.

## 6. Permissions (optional)

The dev loop can arm a permission model for the repo. Arming is opt-in. The installer ships the
seed at `.pi/templates/permissions.json`; it never writes the target's `permissions.json`.

The model is an advisor, not a wall. The agent is a trusted partner inside the sandbox; nothing
mechanically blocks a command. Curated allow/deny/ask rules guard the dangerous moves; everything
else passes under the default posture. An `ask` verdict pauses the call — the agent asks the
operator in chat, and their "yes" permits that one instance. A `deny` verdict stops the agent;
a chat "yes" does not lift it. The audit trail is the chat history.

To arm the repo, run `scripts/policy.sh seed`. It writes `permissions.json` at the repo root.
It prints every rule class with its one-line reason, then validates the policy and reports the
verdict, posture and rule counts. Replacing an existing file needs `--force`. The doctor's
"policy not configured" note points at the same command.

The full model — the rule classes, the chat-ask protocol, the preflight playbook and the release
recipes — lives in the permissions skill: `.pi/skills/permissions/SKILL.md`. Ask it to render the
operator cheat-sheet.

## 7. Verify

1. `<target>/scripts/doctor.sh` — must print `doctor: ready` with zero MISSING.
   Its **provider tool-name grammar** line (offline, no live API call) checks the
   registered `devloop_*` tool names against the strictest common provider grammar
   (`^[A-Za-z][A-Za-z0-9_-]*$`): `ok provider tool-name grammar (N tools)` means the
   names are portable; `PROBLEM provider <X> rejects tool name <Y> (grammar …)` means
   provider <X> (identified via `MULTIPI_PROVIDER`, falling back to pi's `PI_PROVIDER`)
   will 400 the session's first real API call — fix the name in `extension/src/
   toolnames.ts` (the single source), rerun. `MULTIPI_PROBE_TOOL_NAMES`
   (colon-separated; empty = unset) what-ifs a rename without shipping it, and the
   orchestrator's session start prints the same warning (non-blocking; its provider is
   the session's configured model) on a known grammar-strict (OpenAI-completions shape)
   provider.
2. `bash <target>/tests/smoke.sh` when the plugin's own tests are present (dogfood) — offline proof.
3. In a fresh pi session in the target: `devloop_status` answers, and `devloop_dispatch` refuses a
   bogus role with the list of real ones. (Both are cheap; no tickets are created.)

Done. Hand back to the `devloop` skill: it creates the tickets from the spec and keeps the loop
turning.

## Upgrading an installed repo

An upgrade is a re-run of the installer, not a re-setup. Steps 4 and 5 (write `.devloop.json`,
wire the repo docs) are first-install only: an upgrade keeps the target's config and docs.

1. Re-run the installer from the new source: `<plugin>/scripts/install.sh <target-repo>`.
   Every copy is overwritten. The run ends by rewriting `.pi/MULTIPI-STAMP` in the target:
   the source commit oid, the install time and the installer version.
2. Run `<target>/scripts/doctor.sh`. The provenance NOTE names the stamped oid and the install
   time. When the doctor can resolve the upstream source (`MULTIPI_SOURCE`, or a sibling
   `multipi` clone beside the target), it names both oids and the gap, so a stale install is
   visible without a diff. The note is advisory: it never fails the run.
3. Dogfood repos (the target keeps the plugin source): run the target's mirror sweep — the
   install-sync test (`node --test tests/unit/installsync.test.ts` in multipi) — so the
   installed `.pi/` copies cannot lag the sources.
4. Read what changed since the stamped oid: `git log --oneline <stamped-oid>..HEAD` in the
   source repo, with `docs/SPEC.md` and `docs/DECISIONS.md` as the contract record.
