# Progress — docs/SPEC.md
<!-- multipi:ledger prd=docs/SPEC.md -->

## 1. What multipi is
- [ ] One orchestrator pi session drives one-shot role children: implementer and code-reviewer in the ticket worktree, analyst, scenario-writer and verifier at the repo root
- [ ] The loop continues coding while open unblocked requirements exist and stops only for the stop conditions
- [x] The factory config key presets collaborative (default) or dark operating modes; any explicit option wins — #7
- [ ] This repository is its own first installed instance: the config is committed and the loop runs on its own tickets

## 2. Architecture
- [ ] Three layers plus the operator console: skills carry the workflow, the extension the tools, the scripts the deterministic hands
- [x] Control-plane tool names are OpenAI-grammar-safe underscored names — #99
- [x] The tool names live in one single source shared by registration, labels, probe and pins — #107
- [ ] `install.sh <repo>` ships scripts, extension, roles, skills and the style template into the target; re-install is a sync
- [x] The installer owns the extension package manifest; doctor names the real import failure — #37
- [ ] All loop state lives under `MULTIPI_HOME/<repo>/` and is derivable: nothing is stored that cannot be reconstructed
- [ ] Testing is fully offline: `make check` runs with no network and no real GitHub, using fake stand-ins

## 3. Control-plane tools
- [ ] `devloop_dispatch` accepts any discovered role as a plain string; an unknown name errors listing the known names
- [ ] With a stage argument the role comes from the configured stage (a differing role errors) and the judge role is never dispatched directly
- [x] Dispatch is fire-and-poll: a receipt returns at spawn and the report lands exactly once at the next status — #133
- [ ] At most `heavy.slots` implementers run in flight; a further dispatch is refused with the in-flight list
- [x] An implementer dispatch with an unmerged dependency is refused `deps-unmerged` naming each dependency, before any side effect — #186
- [ ] An implementer dispatch is refused `plan-pending` while a ticket plan is drafted and not approved
- [x] `devloop_cancel` kills one running child by process group; a pid placeholder of zero is never signalled — #171
- [ ] `devloop_pause` terminates every child, writes the handoff file and comments each interrupted ticket
- [ ] `devloop_gate` refuses with `stage-pending` when a required review stage is unsatisfied for the branch content
- [x] `devloop_gate` wraps the gate train and the built-in ledger check runs whenever the docs key is set — #189
- [x] Merge books itself: every merged ticket is labelled and closed; a failure is ledgered as a merge follow-up and retried by status — #186
- [x] Status reclaims orphaned children (dead pid becomes crashed, slot freed) and surfaces late reports — #121
- [x] The status children table honours `scope`: focused shows current work, full shows history; an unknown scope errors — #167
- [x] `devloop_overrule` sets aside a stored changes-required verdict with a recorded reason, under a fixed refusal list — #185
- [x] A dispatch receipt warns with a prose findings block when the ticket body carries lint findings — #209
- [x] Over-budget child reports are counted and swapped in status and board; the contract lines always show — #208
- [x] Status and doctor print the decisions-compact info line when the journal passes the entry budget; neither blocks — #212
- [x] Every tool call is bounded by `orchestrator.tool_timeout_minutes`; on expiry the call resolves with reconciliation text — #65

## 4. Hooks and guards
- [ ] The stop-gate forces bounded continuations on a failing fast check or a dirty tree
- [ ] Loop drive: a startable ticket with a free implementer slot forces a continuation; the drive never uses the block counter
- [x] Each drive clause repeats at most three times, keyed by clause and its own tickets, then stays quiet — #147
- [x] A crashed reviewer no longer suppresses the review drive: only running reviews count as dispatched — #124
- [x] The gate clause obeys dependencies: an approved ticket is named only when every dependency is closed or gated — #184
- [ ] A delivered branch whose ticket sits in the review window with no running review also drives
- [x] Declared holds leave the dispatch clause; a hold whose blocker positively closed expires before suppression — #164
- [x] A hold declared `until: closed` withholds its tickets from every drive clause until the blocker closes — #184
- [ ] A required pending stage on an at-rest approved ticket drives its dispatch call; a changes stage drives the fix round
- [x] A branch riding the current or last train leaves the review clause; emptying the drive settles with one line — #176
- [ ] A broken gate never wedges the session: it fails open, reporting the error
- [ ] After a successful write or edit of a formatted file, the configured format command runs
- [ ] Children are stamped with the child marker and the extension registers nothing for them
- [x] A guarded role child loads a guard-only extension refusing tool calls naming a scenario-store path — #9
- [ ] Guarded means every role but analyst, scenario-writer and scenario-judge; a project role is always guarded

## 5. Loop and label state machine
- [ ] Phase is tracked by GitHub issue labels — the only loop state; no local ticket store exists
- [ ] The lifecycle runs open → `dl/in-progress` → `dl/in-review` → `dl/approved` → `dl/gated` → `dl/merged` (closed), with `dl/blocked` any phase
- [x] One lifecycle label at a time: every transition retires the previous one; doctor notes a stale pile — #143
- [ ] Closing is manual after the merge is confirmed; deleting a branch closes an open unmerged PR without merging
- [ ] Restart recovery reads the docs and decisions, then status; interrupted children re-dispatch into the same worktree
- [x] With the docs key set, the first restart read is the ledger on the base; an unseeded base runs Phase 0 self-seeding — #193

## 6. Configuration
- [ ] The config schema has one source (`DEVLOOP_CONFIG_KEYS`); unknown keys are ignored and malformed values coerce to defaults
- [x] The config table asserts against the key list and the freshness check is red on drift — #110
- [ ] Checks are read from the main repo root: a gated branch cannot redefine the checks validating it
- [ ] Placeholders expand only in the closed key list; values are one path segment, invalid or missing leaves a variable unset
- [ ] The analyst resolves variables once and stamps them on the plan; the lint fails a ticket without the exact line
- [x] An unresolved placeholder is misconfigured, never empty: lint, stage dispatch and docs surfaces fail naming key and variable — #187
- [ ] With no variables and no placeholders, no stamp, no lint rule and no fingerprint change occurs
- [x] `docs.prd` names the read-only PRD file(s); `docs.ledger` names the ledger, defaulting when the PRD is set — #187
- [x] The ledger format parses identically in TypeScript and shell, pinned on one fixture; a ticket stays as written — #187
- [x] The resolver is stamp-first (ticket values win, project values otherwise, never merged); the shell entry prints one path per line — #187
- [x] Doctor checks the docs surface: missing PRD or unparseable ledger is a problem naming it; an absent ledger is a note — #187
- [x] `scripts/ledger.sh` ships seed, tickets, tick and add with the pinned exit-code table — #188
- [x] The implementer brief carries the tick rule; the child ticks its own row before the final commit — #193
- [x] Status renders the ledger section (gap count, per-section state) and the board shows the same per-section state — #193
- [x] The gate ledger check: parses, fail-closed presence, train-ticket rows ticked, base ticks never unticked, stray ticks rejected — #189
- [x] The train-shape leg detects resurrection and duplication per branch range; an unparsable snapshot fails closed — #215
- [x] The `ledger-row-union` rebase rule composes both sides (ticks and numbers survive); anything else refuses naming the branch — #189
- [x] Codified auto-resolution rules cover only the ledger, decisions and smoke classes; a semantic conflict refuses exit 3 — #134
- [ ] Notes and reports folders expand variables; the session record is the one resolution; a changed value refuses dispatch
- [ ] The loop never moves or deletes a plan file; each product keeps its own notes folder

## 7. Child protocol
- [ ] Children spawn as headless pi runs with the role prompt appended, cwd per the role disposition
- [x] A dispatched child inherits the parent session model when neither config nor role file names one — #130
- [ ] Image roles select a registry model accepting images, probe it, and fall back to marked text mode
- [ ] The child runs detached with the child marker stamped and any inherited role marker deleted first
- [ ] Child events stream to the dispatch tool output, rate-limited, and feed the in-process visibility registry
- [ ] Process-group contract: kills target the group, exits sweep survivors, settlement rides the child exit event
- [ ] A child silent past `child_silence_minutes` is killed as a group, recorded crashed, and re-dispatched
- [x] Every child ends with exactly one terminal line matching the role contract, anchored on the last marker line — #22
- [ ] The status line is a claim and the work decides: an unmarked run is proved by the work or stays unproved
- [x] The judge ends with one JSON verdict line; the script decides green or red; a judge failure scores zero — #13
- [x] In-flight changes go through edit, cancel, re-dispatch; the list-lag retry is bounded by one seam — #19

## 8. Roles
- [ ] Seven bundled roles carry pinned tools, dispositions and contracts
- [x] Every brief carries the plain-language style block and the role report budget when named — #207
- [ ] A project role is one committed agent file read from the base branch; frontmatter keys fail closed
- [ ] A review stage places a role after the code review approval; its contract must be verdict or score
- [ ] The stage fingerprint binds the record to content; no file left or label miss records skipped
- [ ] Prepare runs bounded in its own group with the stage seams; trusted paths arrive as base versions
- [ ] The stage result is decided by the tool and recorded; an interrupted child changes no record
- [ ] A required stage is satisfied only by approval, overrule or skip; unsatisfied blocks the gate; rounds exhausted blocks the ticket
- [x] An outstanding review verdict is the implementer mission: findings cited with commits; a verify-only round fails — #172
- [x] Past the follow-up budget the should-fix tail is accepted and parked as a comment; no backlog ticket — #105
- [ ] The plan loop order is fixed and enforced: analyst, lint, ticket review, plan review, raise verbatim
- [ ] The plan lint errors name the ticket or heading: missing fields, duplicates, dangling dependencies, missing sections
- [x] With prose on, every ticket block is prose-linted; each finding is an error naming the ticket — #205
- [x] A dependency entry may name an open ticket, validated against the open set at lint time — #190
- [x] Lint format rules: ticket titles hold no comma or semicolon; coverage lines tolerate marks and backticks — #181
- [x] Three equal rounds (same errors or changes on unchanged content) stop the plan loop and ask the user — #181
- [x] The first slice plan carries a ledger section covering every spec heading; later slices name base gap rows — #191
- [x] The lint enforces both ledger shapes: first mode demands the covering section; later mode validates rows and refuses the section — #191
- [x] Planned ticket titles resolve against open issues; an unmatched title is refused before any branch is written — #192
- [ ] While the plan record is drafted, dispatch is refused and the stop gate drives the next plan step
- [ ] With a design direction set, the first visual ticket is the foundation; no other ticket holds a literal design value

## 9. Dark factory: scenario store, stage, guard
- [x] The store validates scenarios (id, required flag, user terms); duplicate ids resolve first-wins and sealed ids stay hidden — #8
- [x] With the store on, a ticket is startable only when a valid ticket-prefixed scenario covers it — #12
- [x] The scenarios block turns the store on in any mode; false is the only off-switch — #7
- [x] The scenario-writer writes holdout scenarios at ticket creation, reading the ticket and spec but never the code — #11
- [x] The scenario stage starts the system, judges every valid scenario and scores against the floors — #13
- [x] In the gate the stage runs after the checks; a failed check prints scenarios skipped — #14
- [x] Judges are one-shot children in their own group; judge evidence and sealed ids never travel to children — #13
- [x] Doctor reports factory mode and store health — #10
- [x] Worktree cleanup automates the dark-factory collection of closed and stale worktrees — #15

## 10. Permission model
- [x] Policy is default-allow with curated deny and ask classes; every non-default verdict is audited — #39
- [x] The extension hook judges the session tool calls, redacts action summaries and appends audit lines — #40
- [x] Git and gh policy shims are prepended to the child PATH; denied calls exit 126 — #41
- [x] Shims never accept an interpreted script as the real binary; the seam override fails closed — #72
- [x] Mutual-exec refusal: shim recursion depth above three exits 126 — #68
- [x] Trusted loop programs are exempted only from the base-branch and force-push denials and the merge ask — #41
- [x] The gate scrubs policy shims off its own PATH; default on, a test seam restores them — #70
- [x] Smoke self-scrubs the shims at entry and re-arms explicitly per invocation — #151
- [x] The approve CLI mints single-use ask tokens with a TTL and an issuing-clock test seam — #44
- [x] Both layers consult the token store before blocking; a live token passes and is consumed — #225
- [ ] Signing-secret resolution prefers the environment variable, else the keyring; unprovisioned state skips and blocks
- [x] The sanctioned carrier force-pushes feature branches with a mandatory lease, audited per attempt; the base is refused — #199
- [x] Doctor carries a policy section and the policy CLI shows, explains and audits — #42
- [x] The policy acceptance suite replays the oneshot incident and pins full-train zero-deny — #43

## 11. Liveness and operator console
- [x] The sidecar records session liveness, the in-flight tool with elapsed time and wake watermarks — #65
- [x] One console command dispatches status, board, interrupt, watch and doctor with rc passthrough — #109
- [x] The status and interrupt scripts pin their rc tables; the dead row names the OOM hint — #65
- [x] The wake inbox is the delivery channel: intents are scanned, delivered as steer and consumed structurally — #163
- [x] Inbox bounds: TTL expiry limits accumulation; a past-grace stall escalates and the board reddens — #163
- [x] Every daemon-composed wake embeds its intent seq; an unprovenanced wake is refused and ledgered — #243
- [x] The watchdog wakes a tool in flight past twelve minutes and wedges a silent heartbeat — #65
- [x] Zero-progress stall: K active ticks with no artifact move, no over-bound child, fresh heartbeat — #157
- [x] A child turning terminal with an uncollected report queues one report-landed intent per report — #133
- [x] A blocked ticket past the age nudges once per day; resumable wording only when deps are merged — #104
- [x] Wake targeting resolves fresh per check: the sessions registry, else a live sidecar pid — #153
- [x] The repo-owned daemon pidfile is version-stamped: upgrade-replace a stale resident, sweep dead or recycled lines — #149
- [x] The board is a pure-read one-glance dashboard; its rc table and offline degradation are pinned — #103
- [x] The blocking question is read from the whole thread: newest marker or question-mark text wins — #183
- [x] Declared holds render on the board with the gate expiry rule; aged ones show a question line — #164
- [x] The board gate line carries the train state from the gate record branch field — #176
- [x] The doctor prose trend line is never blocking: per-file long-sentence share and findings count — #210
- [x] The provider tool-name grammar probe warns at doctor and session start without shipping — #107

## 12. Exit-code contracts
- [x] The exit-code table is pinned in each script header and scanned by the freshness check — #110
- [x] The ledger writer pins its exit codes: written, nothing-to-write, usage-config, unparseable-line — #188

## 13. Environment seams
- [x] The seams table is the authoritative inventory; undocumented seams are never introduced — #110
- [x] Dependencies read from two sources (native edges and the body line); either holding the ticket holds it — #182
- [x] One dependency-line rule in two agreeing readers: any-case marker, optional colon, first other token ends the list — #182
- [x] `ticket-deps.sh` sets edges from the body line (never removes); the pure-node entry syncs — #182
- [x] The startable nudge states the actual satisfaction basis; a stacking-allowance dependency is disclosed, never claimed merged — #238
- [ ] `paths.sh` prints the resolved paths; session folders come from the live session record

## 14. Checks, gate and freshness
- [ ] The five named checks (ts, unit, smoke, hygiene, shellcheck) live in the config and are what the gate runs
- [x] The freshness check asserts the spec against pinned surfaces and is red on drift — #110
- [x] Smoke keeps one scratch root: traps remove it, a 24-hour sweep backs kills, TMPDIR relocates — #224
- [x] Unit fixture roots are tracked at creation, removed on exit and swept past 24 hours — #232
- [x] The smoke watch-daemon kill pattern is scoped to the run scratch root — #227
- [ ] The gate runs the main config once per train; a new check activates only after it lands
- [x] The built-in prose check lints the train diff on prose paths; a finding reddens the train — #206
- [x] The STE-lite prose engine and CLI carry the sentence, paragraph and banned-word rules — #204
- [x] The decisions check: the journal is append-only; a mid-file edit reddens naming the line — #211
- [x] A verified compaction passes only when the reconstruction carries every base entry in order — #212
- [x] The prose check skips the compaction archive; the same text elsewhere still reddens — #213
- [x] Every runnable script directly in scripts is executable in git, enforced by hygiene — #201
- [x] Post-merge verification classifies a merged train: dispatch the verifier, or the sanctioned docs-only skip — #108

## 15. Learnings and history
- [x] `docs/LEARNINGS.md` distils the operational lessons as institutional memory — #110
- [ ] The four dated specs are the audit trail: history, never rewritten except a documented drift fix
- [ ] `docs/DECISIONS.md` records every spec-silent decision; the plans directory is the implementation history
