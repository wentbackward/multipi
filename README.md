# multipi

The autonomous multi-agent development loop for the [pi](https://pi.dev) coding agent.
The main pi session orchestrates; one-shot role children (analyst, implementer, code-reviewer,
verifier) work in isolated git worktrees; a batch gate proves each train of approved
branches with one full check run; green trains are squash-merged in order.

GitHub issues are the tickets. Issue labels are the loop state. Deterministic scripts
plus a small pi extension are the hands; skills are the brain. The loop seeds itself:
with an empty board the analyst turns the spec into tickets, and the user's in-session
feedback becomes tickets the same turn it arrives.

Derived from [`wentbackward/claude-dev-loop`](https://github.com/wentbackward/claude-dev-loop)
(Claude Code). Design: `docs/superpowers/specs/2026-10-27-devloop-pi-design.md`.

## How it works

```
spec ──► devloop_dispatch analyst ──► ticket plan (ordered, falsifiable criteria)
           │                              │ orchestrator raises them
           ▼                              ▼
   GitHub issues (acceptance criteria, Depends on #n)
           │
           ▼
   devloop_dispatch ──► role child: pi -p --no-session --mode json
                        (own worktree, own ports, notes file, STATUS: report)
           │
           ▼
   devloop_dispatch code-reviewer ──► VERDICT: APPROVE / CHANGES REQUIRED
           │
           ▼
   devloop_gate [branches…]      one full check run per train (red ⇒ nothing merges)
           │
           ▼
   devloop_merge [branches…]     replay ⇒ tree==gated ⇒ ordered squash ⇒ close issues
           │
           ▼
   devloop_dispatch verifier     audit real outputs; anomalies become new tickets
           ▲
   user feedback in session ────┘ (steering: every request becomes a ticket, §skill 8)
```

The stop-gate hook (`agent_before_settle`) makes "keep going while work is startable" a
harness property, not a discipline: red fast check → continue (bounded), dirty tree →
continue (bounded), startable ticket + free slot → continue (unbounded). The gate is
orchestrator-only (ticket #472) — a child session settles freely — and
`stop_gate.nudge_interval_ms` (default 60000 ms; `0` disables) spaces identical nudges.
While a `devloop_dispatch` call is running, the child streams progress into the tool output
(elapsed, tokens, cost, current activity — `[implementer 12:03 · tok 132k · $1.44 ·
bash: npm test:unit]`), so a long wait is observable, not opaque.

Running children are also visible at a glance in the TUI: while any child is live, a
bar under the editor shows one line per child (`● implementer #2 · 12:03 · tok 132k ·
$1.44 · bash: npm test:unit`), updating every second. `/devloop-agents` opens a browse
panel — ↑/↓ selects a child (running or just finished), PgUp/PgDn scrolls its recent
output (tool calls, turn summaries, finish line), `q` closes.

Children are also protected against the two ways a loop loses hours: a **watchdog** kills
a child whose stream goes quiet for `child_silence_minutes` (default 30) — a child wedged
inside one tool call is restarted, not mourned — and **process-tree discipline**: each child
runs in its own process group, so a cancelled/paused/watched/killed child takes its whole
descendant tree with it (abandoned browsers and test runners are reaped on every child
exit, and when the orchestrator itself quits, no child tree survives).

Each ticket's work lives in its **own worktree**, and the loop owns its full lifecycle: all
worktrees sit in one directory per project (`worktree_dir`, default
`~/.multipi/<repo>/worktrees/<repo>/` — so the repo's parent directory holds a single entry
instead of one folder per ticket), a child re-dispatch resumes in the same worktree, and
`devloop_merge` **removes the worktree when the train it belonged to merges** (a dirty
worktree is kept — uncommitted work is never destroyed to tidy a directory). Litter left by
earlier versions is collected with `scripts/cleanup-worktrees.sh [repo]`, which only removes
clean worktrees whose branch is already gone from the remote.

## Tools (pi extension)

| Tool | What it does |
|---|---|
| `devloop_dispatch` | `{role, ticket}` (implementer) / `{role, ticket}` (reviewer) / `{role, task, worktree?}` (verifier) / `{role, spec}` or `{role, focus}` (analyst — spec decomposition or feedback-to-tickets; no ticket, no capacity slot, plan lands in the notes dir). Computes branch, worktree, ports, notes path and the full brief; enforces the concurrency cap; labels the ticket as it goes. |
| `devloop_cancel` | Kill one child by ticket. Worktree and branch are kept; re-dispatch resumes. |
| `devloop_pause` | Operator pause: interrupt every running child (worktrees kept), write `HANDOFF.md` (per-child positions + board snapshot) to the notes dir, and comment each interrupted ticket. A fresh session resumes from the handoff (skill step 0.3). |
| `devloop_gate` | `{branches}` — stack on latest base in the gate worktree, run every configured check once. green / red / conflict(branch) / error. |
| `devloop_merge` | `{branches}` — replay, verify tree == gated tree, squash each PR in order, delete branches. Refusals are informative, never silent. |
| `devloop_status` | In-flight children, open tickets with `dl/` labels, capacity, last green gate. |
| `devloop_overrule` | `{ticket, stage?, reason, waive?}` — the orchestrator sets aside a `CHANGES REQUIRED` verdict of the code review or of one review stage. The reason goes on the ticket; the result reads `overruled`. With `waive: true` it waives one review stage the loop cannot satisfy (a role that emits no parsable verdict line); the result reads `waived`. It cannot overrule the gate. |

## Hooks

- **Stop-gate** (`agent_before_settle`): the three-way "keep going" enforcement above —
  orchestrator-only, with interval-spaced identical nudges (#472).
- **Format-on-edit** (`tool_result`): after a successful write/edit, runs the configured
  formatter on that file (extension-filtered). Failures never block the agent.

## Layout

- `scripts/` — the deterministic core: `multipi` (the operator's single entry point, see
  below), `heavy.sh` (machine-wide slot queue with ports and a memory cap), `gate-train.sh`,
  `merge-train.sh`, `open-pr.sh`, `ticket-deps.sh`, `paths.sh`, `doctor.sh`, `install.sh`. Pinned exit-code
  contracts in each header and in the spec.
- `extension/` — the pi extension: pure-node domain modules (`config`, `state`, `brief`,
  `child`, `roles`, `stopgate`, `formatter`, `gate`, `merge`, `issues`) and a thin
  registration layer (`tools`, `index`). No build step (Node 24 type stripping).
- `agents/` — role prompts (analyst, implementer, code-reviewer, verifier).
- `skills/` — `devloop` (orchestrator workflow), `devloop-setup` (project bootstrap) and `permissions` (the permission-policy playbook).
- `templates/` — `.devloop.json`, AGENTS.md and DECISIONS.md skeletons.
- `tests/` — offline suites: `smoke.sh` (bash, local bare origin, `fake-gh`) and
  `tests/unit/*.test.ts` (node:test, `fake-pi`). No network, no real GitHub.

## Installing into a project

You manage multipi as a plain clone alongside your projects; it is **not** installed into pi
itself. Everything the loop needs is copied into the **target project**, where pi picks it up
automatically from the project layer:

```bash
git clone https://github.com/wentbackward/multipi ~/src/multipi
~/src/multipi/scripts/install.sh /path/to/target
```

What that does (idempotent — re-run after a `git pull` in multipi to update):

- `scripts/` → copied into the target and **versioned with the target** (the deterministic
  backbone: doctor, gate-train, merge-train, heavy queue).
- `extension/` → `.pi/extensions/multipi-devloop/` in the target — pi loads project extensions
  on session start, so the seven `devloop_*` tools and both hooks are simply present.
- `agents/*.md` → `.pi/agents/` (role prompts, analyst/implementer/code-reviewer/verifier) **and** a copy
  bundled inside the extension (fallback when the project layer is absent).
- `skills/` → `.pi/skills/devloop` + `.pi/skills/devloop-setup` + `.pi/skills/permissions` (visible via pi's skill picker).

So: yes — after running the script, open pi in the target folder and the extension, roles and
skills are already there (pi loads the project layer on session start; on first open it will ask
you to trust the project's extensions/skills — approve). Then, inside that pi session, run the **`devloop-setup`** skill (or do
it by hand): it writes the target's `.devloop.json` (start from `templates/devloop.json`) and
runs `scripts/doctor.sh` to verify the prerequisites.

Prerequisites on the target: git, node ≥ 24 (pi's native TS support), and — for non-multipi
targets — `typebox` and `@earendil-works/pi-coding-agent` resolvable from the repo root
(devDependencies; doctor checks this and prints the remedy).

This repo dogfoods itself: its committed `.pi/` directory **is** the result of
`scripts/install.sh .` — the loop that built this project ran from these exact files.

## Operator console

A human owner learns ONE command — `scripts/multipi` (installed into every target alongside
the other scripts): one line per surface, with its rc contract:

| Command | What it does |
|---|---|
| `multipi status` | One line: is the orchestrator session live, idle, stale/wedged, or dead? |
| `multipi board` | One-glance dashboard: open tickets (blocked first, with the blocking question), last gate, in-flight children. |
| `multipi interrupt [--dry-run] "msg"` | Queue a message into the live session's wake inbox — a live session's extension delivers it via `pi.sendUserMessage` (consumed = delivered; prints the kill-and-resume fallback when no live session exists). |
| `multipi watch [--daemon] [--interval N]` | The watchdog: wakes a wedged session before the tool bound becomes hours; nudges long-blocked tickets. |
| `multipi doctor` | Prerequisites and the resolved config (offline). |
| `multipi help` | This summary with each command's rc contract. |

The dispatcher is pure: each subcommand execs the named `scripts/multipi-{status,board,interrupt,watch}.sh`
or `scripts/doctor.sh` and passes the exit code through — the scripts also work standalone,
and their own headers carry the full rc tables, seams and mechanisms. Bare `multipi`
renders the board (status when the board script is absent); an unknown subcommand exits 2.

## Checks

```bash
make check    # tsc --noEmit + node unit tests + shellcheck (loud warning if absent) + smoke
```

A fresh clone gets its dev dependencies on the first `make check`: the install guard runs
`npm ci` when `node_modules` is absent. Later runs print one line and move on.

Fully offline. A live end-to-end pass needs API access: open a pi session in a managed
repo and run `devloop_status`, then dispatch a trivial ticket.

## Field record (this repo runs its own loop)

- **#1** "doctor verifies the extension runtime" — dispatched implementer → independent reviewer
  found 2 real defects across 3 review rounds (each reproduced with fixtures) → implementer
  re-dispatched into the same worktree both times → batch gate → squash-merged (5b5aad8).
- **#3** "shellcheck 0.11.0 hygiene" — ran **in parallel** with #1 (slots=2, independent worktrees);
  root-caused a CWD-relative source-follow quirk of shellcheck 0.11.0 → reviewed → gated →
  squash-merged (ee09284).
- Defects the loop itself caught and fixed while running: gh output format drift, a state-file
  write race between concurrent dispatches, review findings never reaching the implementer
  (briefs now carry the latest ticket comment), gate worktree dependency staleness (`gate_setup`).

## Project config (`.devloop.json`, committed)

`base_branch`, `remote`, `fast_check`, `format`/`format_extensions`, `checks[]`
(`{name, command, heavy, summary}` or plain command), `gate_worktree`, `worktree_dir`
(single dir for all issue worktrees; default under `~/.multipi/<repo>/worktrees/<repo>`),
`heavy.{slots, memory_max, port_env, port_base, port_step}`, `stop_gate.{require_clean_tree,
max_blocks, nudge_interval_ms (min ms between identical stop-gate nudges; 0 disables)}`,
`merge.{method, delete_branch}`, `child_silence_minutes` (watchdog: kill a
child whose stream goes quiet this long, default 30 — see "How it works"). Runtime state
(notes, logs, green-train record, dispatch state) lives under `~/.multipi/<repo>/` —
derivable, never authoritative over GitHub + git.

---

This project was built 100% autonomously by Qwen3.8-27B-FP8 and pi.
