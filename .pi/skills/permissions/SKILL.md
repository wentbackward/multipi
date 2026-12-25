---
name: permissions
description: Operate under the multipi permission model — the advisor classifier, the three rule classes (allow/deny/ask), the chat-ask protocol and the preflight playbook. Use before any ask-class or release action, when a verdict names a rule, or when an operator asks how arming works.
---

# The multipi permission model

Agent-facing runbook. One self-contained file: the installer ships this file only.
Everything you need is here. Pointers at the end lead to deeper sources.

## 1. The model

You are a trusted partner inside the sandbox. The permission model is an advisor, not a
wall. Nothing mechanically blocks a command. The classifier reports a posture; you honour
it by judgment.

Three rule classes live in `permissions.json`:

- **allow** — you do it, no question.
- **deny** — you stop. A chat "yes" does NOT lift a deny. Only a settings change does.
- **ask** — you ask the operator in chat. Their "yes" permits that one instance.

The `"ask"` posture (`policy.posture`) is the strict flip: an unmatched command reports
`ask` instead of `allow`.

Arming is opt-in. A fresh install has no `permissions.json`. The policy stays inactive
until an operator arms it with `scripts/policy.sh seed`.

There is NO mechanical hard-block and NO absolute-deny class. There are no ask-tokens, no
minter CLI, no token store, and no policy shims. The audit trail is the chat history: an
ask and the operator's answer live in the conversation.

## 2. Rule ids

The classifier decides by string patterns. A verdict always prints the exact rule that
decided. Rules are raw patterns: `Bash(git tag -a*)`, `Bash(*gh pr merge*)`, `Read(./.env)`.

- `Bash(...)` matches a shell command.
- `Read(...)` / `Edit(...)` match a file path.

Precedence is deny > ask > allow. An unusable policy fails closed: every command reports
`deny` until the files are repaired.

`policy.sh explain` also renders a structural-prediction section for git/gh commands
(the grammar at `scripts/policy-shims/lib/classify.sh`). Those lines carry class labels
like `policy:git-tag` or `gh:pr-merge`. They are PREDICTIONS — extra signal for your
judgment, never gates.

## 3. The chat-ask protocol

Asking belongs to the conversation. There is no token to mint and nothing to consume.

- Before an ask-class action, preview it: `./scripts/policy.sh explain "<command>"`.
- Treat the verdict as advisory truth for the string you gave it.
- Verdict `ask`: state the command and the rule to the operator in chat, then WAIT. Their
  "yes" permits that one instance. A "no" means stop.
- Verdict `deny`: stop. Do NOT ask — a chat "yes" does not lift a deny. Point the operator
  at `permissions.json` if they want it changed.
- Verdict `allow`: proceed.
- Batch every question into ONE operator message when several asks land together.
- On an ambiguous result: re-ask once. Never retry-loop.

## 4. The preflight playbook

Before any ask-class or release action:

1. Run `./scripts/policy.sh explain "<command>"`. It previews the verdict.
2. Explain never blocks — exit 0 for ANY verdict. It is a report, not an action.
3. Read the honesty note: the classifier sees the command STRING. Quoting, wrapping,
   substitution and compound lines (`cd … && …`) can hide what really runs.
4. The structural-prediction section adds git/gh class signal. It never lifts a deny.
5. If the verdict is `ask`, ask the operator in chat and wait for their "yes".

## 5. The recipe table

Source: the #453 measurement, measured 2026-12-24, re-cut for the advisor model (#468).
The classifier is the only judge; there is no second layer. `(posture)` means the default
posture decided: no rule matched, no rule id.

| Action | Verdict | Rule |
|---|---|---|
| Tag create: `git tag -a <tag> -m msg` | ask | `Bash(git tag -a*)` |
| Tag delete: `git tag -d <tag>` | ask | `Bash(git tag -d*)` |
| Tag push, qualified: `git push origin refs/tags/<tag>` | ask | `Bash(*push* refs/tags/*)` |
| Tag push, bare name: `git push origin <tag>` | allow (posture) | — |
| Tag listing, bare: `git tag` | allow (posture) | — |
| Base-branch push: `git push origin main` | ask | `Bash(*git push* main)` |
| Feature push: `git push -u origin <feature>` | allow (posture) | — |
| Force push: `git push -f origin <feature>` | deny | `Bash(*git*push* -f *)` |
| PR merge: `gh pr merge <branch> --squash` | ask | `Bash(*gh pr merge*)` |
| `gh release create <tag>` | ask | `Bash(gh release create *)` |
| Repo delete: `gh repo delete <org>/<repo>` | deny | `Bash(gh repo delete:*)` |
| Read `./.env` | deny | `Read(./.env)` |

Reading notes:

- The matcher scans the command as written. A literal inside a quoted argument can trip a
  bi-wildcard rule. Inside the string layer an ask outranks an allow at any specificity.
- A force push or a repo delete is a deny. Stop; do not ask.
- The loop merges through `scripts/merge-train.sh` and re-pushes through
  `scripts/push-rebased.sh` (a lease-pinned feature-branch force-push). Those are loop
  scripts; the sanctioned force-push path is `push-rebased.sh`, whose own lease and
  base-ref guards keep it scoped.

## 6. Operator cheat sheet

Render this section on operator request. Copy-paste blocks.

Preview a command:

```bash
./scripts/policy.sh explain "<command>"   # verdict + rule; exit 0 for ANY verdict
```

Show the effective policy:

```bash
./scripts/policy.sh show                  # posture, additionalDirectories, rules by class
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

Granting is a settings edit, not a mint. To change what the classifier reports, edit
`permissions.json` (or `policy.posture` in `.devloop.json`) through the ordinary pipeline.

## 7. Pointers

- `docs/SPEC.md` §10 (Permission model) is the source of truth. It lives in the multipi repo.
- The honest limits and the measurement history: `docs/superpowers/specs/2026-12-23-permissions-experience-design.md` §9.
- The regression pin: `tests/unit/policy-verdicts.test.ts`. The test pins the classifier
  verdicts against this repo's live armed `permissions.json`; the table above mirrors them
  by hand, verified at review.