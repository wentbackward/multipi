---
name: permissions
description: Operate under the multipi permission policy — the default-allow model, the two enforcement layers, the rule-id taxonomy, the operator mint protocol and the preflight playbook. Use before any ask-class or release action, when a block message names a rule id, or when an operator asks how granting or arming works.
---

# The multipi permission policy

Agent-facing runbook. One self-contained file: the installer ships this file only.
Everything you need is here. Pointers at the end lead to deeper sources.

## 1. The model

The policy is default-ALLOW with curated deny and ask classes.
The `"ask"` posture flips the default: every command asks unless a rule allows it.
Arming is opt-in. A fresh install has no `permissions.json`. The policy stays inactive until an operator arms it.

Two enforcement layers judge every call:

1. **The extension hook** judges the command STRING. It is a best-effort tripwire.
2. **The policy shims** judge the real ARGV. They are the reliable layer.

A call blocked at Layer 1 never reaches Layer 2.
Every non-default verdict writes an audit line.
Trust the shim when the two layers disagree. The string layer anchors crudely and scans whole lines. The shim sees what really runs.

## 2. Rule ids

A block message always prints the exact id to mint. Two forms exist.

**Raw patterns** name hook-layer asks: `Bash(git tag *)`, `Bash(*gh pr merge*)`.
Quote the raw pattern verbatim when you mint.

**Named ids** name structural rules at the shim layer:

- `policy:git-tag` — a tag mutation: create or delete.
- `policy:tag-push` — a push of a tag-shaped refspec.
- `policy:base-branch` — a push to the base branch. A DENY. No token lifts it.
- `policy:force-push` — a force push. A DENY. No token lifts it.
- `gh:pr-merge` — a pull-request merge.
- `gh:repo-delete` — a repository deletion. A DENY. No token lifts it.
- `policy:unusable` — the real binary is unusable. The shim fails closed, exit 127.
- `policy:shim-error` — the shim itself failed. It fails closed, exit 126.

The last two are fail-closed verdicts, not grants. Fix the environment, then retry.

## 3. The mint protocol

Granting belongs to the OPERATOR. The agent never mints.

- The operator runs `scripts/multipi-approve <rule-id>` in their own shell.
- They run it from anywhere inside the project.
- Quote the rule id: `scripts/multipi-approve 'Bash(git tag *)'`.
- The first run creates the keyring `~/.multipi/<project>/policy-secret` (file 0600).
- Tokens live in `~/.multipi/<project>/dev-loop-tokens/` (dir 0700, file 0600).
- Two rule ids that sanitize identically share one token file name. The payload check fails a foreign consumption closed — a deny, never a wrong grant. Separate invocations do NOT avoid the collision: the token write is keyed on the sanitized file name. The later mint supersedes the earlier token. The earlier rule then fails foreign-rule.
- The TTL defaults to 10 minutes (`policy.token_ttl_minutes`). `--ttl <minutes>` overrides it.
- A token is SINGESHOT. One passing call consumes it.
- One mint satisfies one asking LAYER. A call that asks at both layers needs two mints.
- The two layers name the action differently. The token store keys on the rule id. No single mint crosses the layers.
- Replacing the secret ROTATES it. Rotation invalidates every outstanding token. That is by design.
- The seed rule denies the agent the minter: `Bash(*multipi-approve*)`. That deny is an audit property, not an obstacle. Self-approval would be a quiet pass. The design forbids quiet passes.
- A DENY is absolute. No token lifts a deny. Never ask the operator to mint one.
- `scripts/multipi-approve --help` carries the rule-id forms.

## 4. The preflight playbook

Before any ask-class or release action:

1. Run `./scripts/policy.sh explain "<command>"`. It previews the string-layer verdict.
2. Treat explain as string-layer truth. Cross-check the recipe table below.
3. Explain never sees the shims. A real call also reaches Layer 2. Its own output says so.
4. Batch every mint request into ONE operator message. Quote the exact command per rule id.
5. On a block: retry ONCE per minted token. Then stop and re-ask. Never retry-loop.
6. Compound lines (`cd … && …`) can skip anchored string rules. The shim is the layer to trust.

## 5. The recipe table

Source: the #453 measurement, measured 2026-12-24.
Full table: `docs/superpowers/specs/2026-12-23-permissions-experience-design.md` §9.
Permanent pin: `tests/unit/policy-verdicts.test.ts`. It drives the measured command set through both layers — 16 tests: the measured rows, the token experiment, the full-line matcher fold-in. The mapping is not one row per test: the pin lists the tag spellings apart, and the unmeasured gh-release row below has no pin. Verdict drift in the code reddens the gate.
The measurement ran against this repo's live armed `permissions.json` (the reference policy).
`(posture)` means the default posture decided: no rule matched, no rule id.

| Action | Hook (Layer 1) | Shim (Layer 2) | Mint commands (operator) |
|---|---|---|---|
| Tag create: `git tag -a <tag> -m msg` | ask `Bash(git tag *)` | ask `policy:git-tag` | `scripts/multipi-approve 'Bash(git tag *)'` then `scripts/multipi-approve policy:git-tag` |
| Tag delete: `git tag -d <tag>` | ask `Bash(git tag *)` | ask `policy:git-tag` | same two mints as tag create |
| Tag push, qualified: `git push origin refs/tags/<tag>` | ask `Bash(*push* refs/tags/*)` | ask `policy:tag-push` | `scripts/multipi-approve 'Bash(*push* refs/tags/*)'` then `scripts/multipi-approve policy:tag-push` |
| Tag push, bare name: `git push origin <tag>` | allow (posture) | allow (posture) | none — ungated, the tag lands |
| Tag listing, bare: `git tag` | allow (posture) | allow (posture) | none |
| Tag listing: `git tag -n1`, `git tag -l` | ask `Bash(git tag *)` | allow (posture) | `scripts/multipi-approve 'Bash(git tag *)'` only if the hook blocks |
| Base-branch push: `git push origin main` | ask `Bash(*git push* main)` | DENY `policy:base-branch` | none — a deny is absolute |
| Feature push: `git push -u origin <feature>` | allow (posture) | allow (posture) | none |
| Force push: `git push -f origin <feature>` | DENY `Bash(*git*push* -f *)` | DENY `policy:force-push` | none — denials are absolute |
| PR merge: `gh pr merge <branch> --squash` | ask `Bash(*gh pr merge*)` | ask `gh:pr-merge` | `scripts/multipi-approve 'Bash(*gh pr merge*)'` then `scripts/multipi-approve gh:pr-merge` |
| `gh release create <tag>` | allow (posture) | allow (posture) | none |
| `gh release upload` / `gh release delete` | unmeasured (#453) | unmeasured (#453) | preflight with explain before acting |
| Repo delete: `gh repo delete <org>/<repo>` | DENY `Bash(gh repo delete:*)` | DENY `gh:repo-delete` | none — absolute deny |
| Any command mentioning `gh pr merge` in an argument (example: `gh issue create --body "…gh pr merge…"`) | ask `Bash(*gh pr merge*)` | allow (posture) | `scripts/multipi-approve 'Bash(*gh pr merge*)'` only if the hook blocks |

Reading notes, all measured:

- Exit 126 at the shim means blocked: a deny, or an ask without a live token.
- Tag create, tag push and PR merge each ask at BOTH layers. They need TWO mints each. One mint per asking layer.
- The bare-name tag push is the named residual. The shim classifies the literal refspec. A bare name is neither tag-shaped nor base. Both layers allow it. Pin the spelling: the qualified `refs/tags/<tag>` form is the gated one. The `--tags` spelling is tag-shaped too (design §9.1).
- The broad `Bash(git tag *)` ask swallows tag listings at the hook. The shim exempts them by listing grammar.
- The matcher scans the WHOLE command line. A literal inside a quoted argument trips a bi-wildcard rule (last row). Inside the string layer an ask outranks an allow at any specificity.
- Trusted programs ride an exemption. Loop scripts in a checkout of this repo pass a PPID identity walk. They are exempted from the base-branch and force-push DENIES and the pr-merge ASK. Tag asks are never lifted (SPEC §10).
- The loop's sanctioned force-push path is `scripts/push-rebased.sh`: a trusted program with a mandatory lease (SPEC §10).
- The loop merges through `scripts/merge-train.sh`, a trusted loop script. The pr-merge exemption covers it. Mint the two PR-merge tokens only for a hand merge.

## 6. Operator cheat sheet

Render this section on operator request. Copy-paste blocks.

Mints — operator shell, anywhere inside the project:

```bash
# Tag create or delete — two asking layers, two mints
scripts/multipi-approve 'Bash(git tag *)'
scripts/multipi-approve policy:git-tag

# Tag push, qualified refspec — two mints
scripts/multipi-approve 'Bash(*push* refs/tags/*)'
scripts/multipi-approve policy:tag-push

# PR merge — two mints
scripts/multipi-approve 'Bash(*gh pr merge*)'
scripts/multipi-approve gh:pr-merge
```

Preview and audit:

```bash
./scripts/policy.sh explain "<command>"   # string-layer verdict; exit 0 for ANY verdict
./scripts/policy.sh audit                 # the last 50 audit lines, verbatim
./scripts/policy.sh audit --since 300     # only lines from the last 300 seconds
```

Arm a fresh repo:

```bash
./scripts/policy.sh seed
```

Status of `seed`: SHIPPED with the guided-arming ticket (#456). It writes `permissions.json`
at the repo root, refuses an overwrite without `--force`, prints every rule class with its
one-line reason, then validates the policy and reports the verdict, posture and rule counts.
An unarmed repo runs the default posture. The doctor reports the policy "inactive by design"
and points at `policy.sh seed`.

## 7. Pointers

- `docs/SPEC.md` §10 (Permission model) is the source of truth. It lives in the multipi repo.
- The permission-policy spec §9 holds the honest limits: `docs/superpowers/specs/2026-11-09-multipi-permission-policy.md`.
- The measured verdicts and their reproduction: `docs/superpowers/specs/2026-12-23-permissions-experience-design.md` §9.
- `scripts/multipi-approve --help` carries the rule-id forms.
- The regression pin: `tests/unit/policy-verdicts.test.ts`. The test pins the measured verdicts; the table above mirrors them by hand, verified at review.
