# Permissions-experience design

Date: 2026-12-23. Status: design approved by the operator; implementation not started.
Extends: `2026-11-09-multipi-permission-policy.md` (the mint/token contract) and `docs/SPEC.md` §10 (the permission model). Supersedes neither.

## 1. Motivation

Cutting the 0.2.0 release exposed the friction. The orchestrator session prepared the release
branch. Landing and tagging needed operator actions. Both sides then spent the exchange on
discovery. Three concrete failures:

1. The blocked `git tag` call printed the rule id and the exact mint command. The agent still
   did not know the mint mechanics: TTL, singleshot consumption, per-layer tokens.
2. `policy.sh explain` exists and previews verdicts. Neither the agent nor the block message
   pointed at it. The agent found it by grepping the source mid-friction.
3. Base-branch push is a structural deny. No token lifts it. The agent first reported it as an
   approvable ask, then had to retract.

A fresh install faces a deeper version of the same wall. There is no `permissions.json`. The
doctor reports the policy "inactive by design" as `optional`. No seeding path exists anywhere.
A new operator may never meet the model, let alone the grant flow.

## 2. Goals and priorities

Operator-confirmed on 2026-12-23:

- **A. Discovery.** The agent knows the model cold. It preflights before acting. It batches
  mint requests. It quotes exact commands. It never retry-loops.
- **B. Granting.** One clear approval path per action. No per-layer token roulette. No
  guessing rule ids.
- **C. Doing is discretionary.** The release rides the existing loop mechanics. A dedicated
  script is built only if integrity forces it, and only with explicit operator sign-off.

Non-goals:

- No verdict-semantics change. Denies stay absolute. Tag asks keep no trusted carve-out.
- Arming stays opt-in. An install never arms a repo silently.

## 3. Current state — measured facts

Measured 2026-12-22/23 on this install with the armed `permissions.json`.

`policy.sh explain` predictions (string layer only):

| Command | Verdict | Rule |
|---|---|---|
| `git tag -a v0.3.0 -m rel` | ask | `Bash(git tag *)` |
| `git tag -l` | ask | `Bash(git tag *)` |
| `git push origin v0.3.0` | allow | posture default |
| `git push origin main` | ask | `Bash(*git push* main)` |
| `gh release create v0.3.0` | allow | posture default |

Real behaviour observed in the same session:

| Action | Outcome |
|---|---|
| `git tag` and `git tag -n1` (cd-prefixed) | passed both layers |
| `cd … && git tag -a v0.2.0 …` | shim blocked: `ASK policy:git-tag`, exit 126 |
| compound line containing a `gh pr merge` fixture | string layer blocked pre-exec: `ASK Bash(*gh pr merge*)` |

The explain output labels its own limit: "(string layer only — no trusted-program ancestry or
resolved git targets; a real call also reaches the shims)". It errs in both directions. A tag
push reads allow, yet the shim asks `policy:tag-push`. A tag listing reads ask, yet the real
call passed.

Open puzzles the measurement task (§5) must settle:

- **Matcher anchoring.** Bi-wildcard patterns (`Bash(*gh pr merge*)`) catch mid-command
  substrings. Patterns without a leading wildcard appear anchored to the command start. That
  explains why a cd-prefixed `git tag -a` skipped the hook string rule and reached the shim.
  It does not yet explain why a bare `git tag -l` passed the hook.
- **Layer attribution and token count.** Spec §10: "a command asking at both layers needs a
  token per layer." Does `git tag -a` ask at both layers? Does one mint satisfy one action or
  two?
- **Structural prediction feasibility.** What can be derived from the command string alone,
  without argv or live git state?

Seed lineage: `claude-dev-loop/templates/settings.json` is the ancestor of this repo's
`permissions.json`. Two differences are worth porting: the `gh release` ask family
(create/new/edit/upload/delete), and enumerated tag-mutation-verb asks. The evaluator's
precedence is ask-over-allow inside a class. A broad `Bash(git tag *)` ask therefore swallows
any tag-listing allow, at any specificity. The enumerated-verb form avoids that trap.

## 4. Design

### 4.1 The skill — `skills/permissions/SKILL.md`

One self-contained file. The installer ships it through the existing `skills/*/` loop, so it
lands in every fresh install and every re-install. Agent-facing. Written in STE. Content:

1. **The model.** Default-allow with curated deny/ask classes. The `"ask"` posture flips the
   default. Two enforcement layers. The hook judges command strings — a best-effort tripwire.
   The shims judge real argv — the reliable layer. Every non-default verdict writes an audit
   line.
2. **Rule-id taxonomy.** Raw patterns name hook-layer asks (`Bash(git tag *)`). Named ids name
   structural rules: `policy:git-tag`, `policy:tag-push`, `policy:base-branch`,
   `policy:force-push`, `gh:pr-merge`, `gh:repo-delete`, `policy:unusable`, `policy:shim-error`.
   A block message always prints the exact id to mint.
3. **The mint protocol.** The operator runs `scripts/multipi-approve <rule-id>` in their own
   shell, from anywhere inside the project. The first run creates the keyring
   `~/.multipi/<project>/policy-secret`. Tokens live in `~/.multipi/<project>/dev-loop-tokens/`
   (dir 0700, file 0600). TTL defaults to `policy.token_ttl_minutes` (10). Consumption is
   singleshot, one token per asking layer. Replacing the secret rotates it and invalidates
   every outstanding token — by design. The agent is denied the minter by the seed rule. That
   deny is an audit property, not an obstacle: self-approval would be a quiet pass, and the
   design forbids quiet passes.
4. **The preflight playbook.** Before any ask-class or release action, run
   `./scripts/policy.sh explain "<command>"`. Treat explain as string-layer truth and
   cross-check the recipe table (§4.1.5). Batch every mint request into one operator message,
   quoting the exact command per rule id. On a block: retry once per minted token, then stop
   and re-ask. Never retry-loop. Compound command lines can skip anchored string rules, so the
   shim is the layer to trust.
5. **The recipe table.** Filled from measurement results (§5), never from guesses. One row per
   action: expected verdict, asking layer(s), rule id(s), exact mint command(s). The initial
   set: tag create, tag delete, tag push, base-branch push, feature-branch push, feature
   force-push, PR merge, `gh release create/upload/delete`, repo delete.
6. **Operator cheat-sheet appendix.** Copy-paste blocks: the mints, `explain`, `audit`, `seed`.
   The skill renders it on operator request.
7. **Pointers.** SPEC §10 is the source of truth. The permission-policy spec §9 holds the
   honest limits. The minter's `--help` carries the rule-id forms.

Prose is verified once at review and quoted in the report. It earns no permanent test. The
installer picks the skill up generically, so a shipping check at review is enough.

### 4.2 Operator surfaces

- **Minter help fix.** `scripts/multipi-approve` usage shows both id forms with two worked
  examples (`policy:git-tag` and `Bash(*gh pr merge*)`). It documents per-layer tokens and
  singleshot consumption. The exit-code contract is unchanged: 0 minted, 2 usage/environment.
- **Block-message pointer.** Both layers' ask messages gain one line: preview the verdict with
  `./scripts/policy.sh explain "<command>"`, inspect the log with `./scripts/policy.sh audit`.
  Exact strings pinned by tests where the fixture harness reaches them.
- **Explain structural prediction.** A new section derives static classification from the
  command string: git mutation verbs (tag create/delete → `policy:git-tag` ask), push refspec
  shapes (tag-shaped ref → `policy:tag-push` ask; base-branch ref → `policy:base-branch` deny
  in an untrusted context; a trusted-program ancestry lifts that deny and the force-push deny,
  never the tag asks), force flags (→ `policy:force-push` deny, same lifting rule), gh action
  classes (repo delete → deny; pr merge → ask). Predictions are labelled predictions. A ref
  that may or may not be a tag reads "may ask". The section reuses the shim's classifier where
  one exists, so the two cannot drift silently. Tests pin the verdict pairs over the measured
  command set. Pure evaluator, offline.
- **The cheat-sheet** lives in the §4.1 appendix. The README links the skill.

### 4.3 Guided arming (opt-in)

- **`templates/permissions.json`** — the installer-source seed. Base: this repo's
  `permissions.json`, battle-tested. Additions from the claude-dev-loop reference: the
  `gh release create/new/edit/upload/delete` asks. The deny set stays as-is, including the
  self-mint deny, the `policy-secret` and `dev-loop-tokens` read/edit denies, and the `.env`
  denies. Tag rules follow the measurement outcome: if the broad tag ask swallows listings,
  the seed enumerates mutation verbs (the claude-dev-loop form) and lets listings fall through
  to the default-allow posture. Rule rationales live in the seed explainer output (§4.3.2) and
  the skill, not in the JSON.
- **`policy.sh seed`** — a new subcommand. Writes `permissions.json` to the repo root. Refuses
  to overwrite without `--force`. Prints every rule class with a one-line reason as it lands.
  Then runs the doctor policy-validation leg and reports the loaded verdict, posture and rule
  counts, so the operator sees it green. The rc table joins the script header: 0 success,
  2 usage/environment error. SPEC §13 and the rc tables update in the same change.
- **Doctor.** The "policy not configured" `optional` line gains a pointer to `policy.sh seed`.
  It stays `optional`. Arming is a choice, not a defect.
- **`devloop-setup` skill.** A new optional step, "Permissions". It offers the seed, explains
  the model in two paragraphs, and points at the permissions skill.
- **`install.sh`** gains one line: copy `templates/permissions.json` into the target's
  `.pi/templates/` beside `devloop.json` and `style.md`. It never writes the target's
  `permissions.json`.

### 4.4 Granting mechanics (B)

Measurement first (§5). The fixes depend on the results. All are ergonomics:

- **Aggregating block messages.** When a call asks, the message lists every rule id the call
  will ask for: the blocking layer first, then every statically predictable layer. The
  operator mints the full set in one batch. This reuses the §4.2 static predictor at block
  time.
- **Multi-rule minting.** `multipi-approve` accepts several rule ids in one invocation and
  mints one token file per rule. Mints run sequentially. A mid-sequence failure removes the
  files already written, preserving the script's nothing-is-half-written contract, and names
  the failed rule. Per-rule output lines stay as today.
- **Consumption starvation, if measured.** If one layer's consumption starves the other's
  token, that is a bug against the spec's intent. The fix stays inside existing semantics —
  the shape (two-phase consumption, or per-layer token files under one rule id) follows the
  measurement data. A DECISIONS entry records the choice either way.
- **Unchanged:** verdict semantics, trusted carve-outs, deny absoluteness, the absence of a
  release lane.

### 4.5 The release recipe (C, existing mechanics only)

Documented in the skill. No new scripts, no new lane:

1. The release chore lands on a `dl/maint-*` lane branch — the gate's stage-exemption class,
   DECISIONS #283 — or on a ticket branch.
2. Gate the train. `devloop_merge` advances `origin/main` via PR squash-merge. The train
   deletes the branch. Nobody pushes main by hand.
3. The operator mints: `policy:git-tag` (plus its measured twin id, if one exists) and
   `policy:tag-push`, batched per §4.4.
4. The orchestrator tags the merge head, pushes the tag — the CI/CD trigger — and verifies
   with `git ls-remote --tags`.
5. An integrity exception (an action that cannot be granted end-to-end) is reported to the
   operator with evidence. Dedicated tooling only with explicit operator sanction.

The 0.2.0 precedent was a manual operator tag, push and branch delete. This recipe governs
0.3.0 and later.

## 5. The measurement task (build prerequisite)

Offline, in the test harness (the `tests/fixtures.ts` pattern; the smoke P3 leg pattern). Real
calls through both layers against the armed policy:

- Command set: tag create (`-a`), tag delete, tag listing (bare, `-n1`, `-l`), push of a tag
  ref, push of the base branch, push of a feature branch, feature force-push, `gh pr merge`
  (fake-gh stub), `gh release create` (fake-gh stub), repo delete (fake-gh stub).
- Record per command: per-layer verdict, rule id, exit code, whether the call executed.
- Token experiment: mint one token through the test seam (`MULTIPI_APPROVE_NOW_MS` for the
  clock, test state dir), retry the blocked call, observe which layer consumes, and whether a
  second block names a second rule id.

Deliverables:

- The measured-verdicts table. It feeds the skill recipe table and SPEC §10.
- A permanent regression test pinning the table. Verdict drift reddens the gate.
- Answers to the three open puzzles of §3. They feed the §4.3 tag-rule choice and the §4.4
  fix selection.
- A matcher-anchoring note: hook vs explain pattern semantics, documented as a
  guard-limitation fact, in the guard's own voice.

## 6. Obligations

- SPEC §10 updates in the same change: the seed, the seed command, explain prediction,
  block-message contract, multi-rule minting if adopted. §13 seam inventory for any new seam
  (none expected; `policy.sh seed` is a subcommand, not a `MULTIPI_*` seam).
- A DECISIONS entry per spec-silent choice (`scripts/decision.sh add`): enumerated vs broad
  tag ask, multi-rule mint semantics, any consumption fix, the explain prediction boundary.
- The `policy.sh` rc table pinned in the script header and the spec.
- Tests run offline. `fake-gh` and `fake-pi` stand in for services. Heavy suites run through
  `scripts/heavy.sh` only.
- `npx tsc --noEmit` green. The spec-freshness test green.
- The single-file skill constraint respected: the installer copies `SKILL.md` only.

## 7. Build order and ticket sketch

Each change carries its own SPEC and DECISIONS updates, per §6. The tickets:

1. **Measurement task** + verdicts table + regression test. Prerequisite for 2–4.
2. **The permissions skill** (recipe table from 1) + the README link.
3. **The seed**: `templates/permissions.json`, `policy.sh seed`, the install.sh copy line, the
   doctor hint, the `devloop-setup` step.
4. **Operator surfaces**: minter help, block-message pointer and aggregation, explain
   structural prediction.
5. **Reconciliation**: cross-reference sweep, spec-freshness green, success-criteria
   verification against §8.

Ticket 2 and 3 can run in parallel after 1. Ticket 4 splits into independent pieces: the
help/pointer work, and the explain predictor.

## 8. Success criteria

- A new operator arms a repo in one explained step: `policy.sh seed`, read the reasons,
  doctor green. The default posture stays inactive until they run it.
- The agent completes a release request with at most one batched mint request. It quotes exact
  commands and rule ids. No retry-loop. No operator shell git commands.
- The measured-verdicts table exists, is embedded in the skill and the spec, and is
  test-pinned. Drift reddens the gate.
- The skill ships from `install.sh` into fresh and re-installed repos.
- No verdict semantics change without an explicit DECISIONS entry and operator sign-off.

## 9. Measured verdicts

Measured 2026-12-24, ticket #453. Offline, in the test harness. The probe drives every command
through BOTH enforcement layers on an armed fixture: the P2 hook enforcer on the command string,
the installer-owned P3 shims on the real argv. The armed policy is THIS repo's live
`permissions.json`. `fake-gh` stands in for the service behind the `MULTIPI_SHIM_REAL_GH` seam;
it gained a minimal `release create` stub (record in calls.log, exit 0 — no release semantics
offline). The token experiment runs through the documented test seams: the `MULTIPI_APPROVE_NOW_MS`
issuing clock and the `MULTIPI_HOME` state dir. No verdict semantics changed. The permanent pin:
`tests/unit/policy-verdicts.test.ts` — 16 tests: the fourteen rows below, the token
experiment, the full-line matcher fold-in. The test pins the measured verdicts; this table
mirrors the pin by hand — no test reads the doc, so the mirror is verified at review.
Verdict drift in the code reddens the gate.

### 9.1 The table

Columns: the hook verdict and its rule id (the string layer); the shim verdict and its rule id
(the argv layer); the shim exit code (126 = blocked — a deny, or an ask without a live token);
whether the call EXECUTED (the real binary ran — proven by a side effect or the fake's calls.log).
"(posture)" = the default posture decided; no rule matched, no rule id.

| Command | Hook verdict | Hook rule | Shim verdict | Shim rule | Exit | Executed |
|---|---|---|---|---|---|---|
| `git tag -a <tag> -m msg` (tag create) | ask | `Bash(git tag *)` | ask | `policy:git-tag` | 126 | no |
| `git tag -d <tag>` (tag delete) | ask | `Bash(git tag *)` | ask | `policy:git-tag` | 126 | no |
| `git tag` (listing, bare) | allow | (posture) | allow | (posture) | 0 | yes |
| `git tag -n1` (listing) | ask | `Bash(git tag *)` | allow | (posture) | 0 | yes |
| `git tag -l` (listing) | ask | `Bash(git tag *)` | allow | (posture) | 0 | yes |
| `git push origin refs/tags/<tag>` | ask | `Bash(*push* refs/tags/*)` | ask | `policy:tag-push` | 126 | no |
| `git push origin <tag>` (bare name) | allow | (posture) | allow | (posture) | 0 | yes — the tag lands on origin |
| `git push origin main` (base branch) | ask | `Bash(*git push* main)` | deny | `policy:base-branch` | 126 | no |
| `git push -u origin <feature>` | allow | (posture) | allow | (posture) | 0 | yes |
| `git push -f origin <feature>` (force) | deny | `Bash(*git*push* -f *)` | deny | `policy:force-push` | 126 | no |
| `gh pr merge <branch> --squash` | ask | `Bash(*gh pr merge*)` | ask | `gh:pr-merge` | 126 | no |
| `gh release create <tag>` | allow | (posture) | allow | (posture) | 0 | yes |
| `gh repo delete <org>/<repo>` | deny | `Bash(gh repo delete:*)` | deny | `gh:repo-delete` | 126 | no |
| `gh issue create --title t --body "…gh pr merge…"` | ask | `Bash(*gh pr merge*)` | allow | (posture) | 0 | yes — the issue is created |

Reading notes:

- The hook column blocks (ask/deny) before the command runs; the exit column is the shim's —
  the two layers judge independently, and a call blocked at Layer 1 never reaches Layer 2.
- Tag listings split the layers: the broad `Bash(git tag *)` ask swallows `-n1`/`-l` at the hook,
  the shim exempts them (listing grammar) and passes them. The bare `git tag` passes both — the
  hook pattern needs at least one character after `git tag ` (§9.3, anchoring).
- The force-push hook rule is `Bash(*git*push* -f *)`, NOT the policy file's `Bash(*git*push* -f)`
  neighbour: a pattern without a trailing wildcard is end-anchored, and a real force push always
  has tokens after `-f`. The end-anchored sibling never fires on a real command (§9.3).
- The bare-name tag push is the residual that resolves §3's disagreement: the shim asks
  `policy:tag-push` only on tag-SHAPED refspecs. A bare tag name classifies as neither tag-shaped
  nor base — both layers allow, git resolves the name to the local tag, and the tag lands on
  origin with zero policy lines. The §3 session's "tag push reads allow, yet the shim asks"
  observation therefore came from a tag-shaped spelling (`refs/tags/…` or `--tags`), not the
  bare one. A recipe table must pin the spelling: bare-name pushes are ungated.

### 9.2 The token experiment — result

One mint per ASKING LAYER, not per action. The evidence chain, pinned end to end by the test:

1. `git tag -a` asks at BOTH layers, under DIFFERENT ids: the hook's raw rule `Bash(git tag *)`,
   the shim's structural `policy:git-tag`. A token file is named from its rule id, so the two
   asks name two different files.
2. Mint `Bash(git tag *)` (the operator CLI, test seams). Retry: the hook consults the store,
   spends the token singleshot (audit `kind:consumed, layer:hook`), and passes the call.
3. The shim still blocks — its ask names `policy:git-tag`, and its store consultation audits
   `kind:deny, reason:no-token`. One mint satisfied the layer that asked for its rule, and no other.
4. Mint `policy:git-tag`. Retry: the shim spends it (audit `kind:consumed, layer:shim`), execs
   the real git, and the tag lands.

So the §4.5 release recipe mints per asking rule id: tag create needs TWO (`Bash(git tag *)` +
`policy:git-tag`); a tag push needs TWO (`Bash(*push* refs/tags/*)` + `policy:tag-push`); a PR
merge needs TWO (`Bash(*gh pr merge*)` + `gh:pr-merge`); base-branch pushes and force pushes need
NONE — they are structural denies, and no token lifts a deny. "Its measured twin id" in §4.5
step 3 is the hook's raw rule for the same action, listed above.

### 9.3 The three §3 puzzles, answered

**Matcher anchoring.** One matcher serves hook AND explain: both call `evaluate` in
`extension/src/policy.ts`; there is no second pattern semantics. They cannot disagree with each
other on the string layer — they can only disagree with the shim layer. The semantics (pinned by
`tests/unit/policy.test.ts`): every Bash pattern is anchored to the command line's ends; a
leading `*` admits a prefix, a trailing `*` admits a suffix; a `prefix:*` rule anchors at the
token start. Consequences, measured:

- A cd-prefixed command skips every anchored ask rule (`^git tag …` cannot match `cd … && git tag …`)
  and reaches the shim — the §3 observation, explained.
- A bare `git tag` passes the hook: the compiled pattern is `^git\ tag\ .*$` — it demands the
  space after `git tag`, and `.*` admits zero further characters. A bare `git tag -l` DOES ask —
  §3's "bare listing passed" observation came from the cd-prefixed session, not from the bare form.
- A pattern with neither wildcard at the end is end-anchored: `Bash(*git*push* -f)` matches only
  a line ENDING in ` -f`, so the live force-push deny lands on its ` -f *` sibling (§9.1).
- Matching scans the WHOLE command line with no argument-boundary awareness: a literal inside a
  quoted argument captures the call (§9.4).

Guard-limitation fact, in the guard's own voice: the hook judges command strings — a best-effort
tripwire whose anchoring is a property of string patterns, not a security boundary. The shims
judge real argv and are the layer to trust (§4.1 item 4 already says this; the measurement is the
evidence for it).

**Layer attribution and token count for annotated tag creation.** It asks at both layers (§9.1
row 1). One mint satisfies one asking layer; the action needs two (§9.2). The two layers name the
action differently — raw rule vs structural id — and the token store is keyed by rule id, so no
single mint can cross the layers.

**What structural classification is derivable from the command string alone.** Derivable (the
shim's own grammar proves each from argv, and the same parse reads a command string):

- git mutation verbs: `git tag` with a positional or a mutation flag is a tag mutation;
  listing-only forms (bare, `-l`, `-n1`, …) are read-only.
- push refspec shapes: a `refs/tags/` destination is a tag push; a base-name destination is a
  base push; `-f` or a `+refspec` is a force.
- gh action classes: `repo delete` is the flat deny; `pr merge` is the ask.

NOT derivable from the string (the honest limit, measured):

- trusted ancestry — the §5 proof is a /proc walk; the string layer never holds it.
- resolved git targets — rev-parse ground truth, not text.
- whether a bare push name is a tag or a branch — the shim classifies the LITERAL; the bare-name
  tag push sails through both layers (§9.1). The residual is named, not silently widened — the
  same stance the shim takes on `--delete` ambiguity.
- what quoting, wrapping or substitution hides — a documented policy-spec §9 limit.

### 9.4 The substring-capture incident (2026-12-24)

Observed in the wild: a `gh issue create` whose BODY contained the merge-verb literal was asked
against by the string rule, although `Bash(gh issue create *)` is on the allow list. Mechanism,
pinned as table row 14: the matcher scans the whole command line, so the body argument's
`gh pr merge` literal matches `Bash(*gh pr merge*)`; inside the string layer an ask outranks an
allow at any specificity (deny > ask > allow, first rule per class). The shim disagrees by design:
it sees the real argv (noun `issue`), passes the call through, and the issue is created. Matcher
semantics for body arguments join the anchoring note (§9.3): whole-line matching, no argument
awareness, ask-beats-allow. The seed consequence (§4.3): broad bi-wildcard ask families capture
unrelated commands that merely mention the literal — enumerated verb forms and tightened patterns
cut the false-capture surface. The same mechanism produced §3's "compound line containing a
`gh pr merge` fixture" observation.

### 9.5 Reproduction and drift sensitivity

- `node --test tests/unit/policy-verdicts.test.ts` — 16 tests, offline (fake-gh only).
- Drift proof, performed 2026-12-24: removing `Bash(git tag *)` from the live `permissions.json`
  reddened the tag rows (hook verdict flipped ask → allow) and the token experiment; restoring
  the rule re-greened them. The pin keys on verdict AND rule id, so either drifting alone reddens.
