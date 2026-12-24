# LOOP-RULES.md — process rules

Process policy for this repository's dev loop. Versioned, human-readable, append-only.

- **Who writes.** The operator commits entries directly. Agents propose entries through a
  ticket comment or a PR. An agent adding an entry mid-session must quote the operator
  utterance it derives from — rules enter the baseline only through a human word.
- **Who reads.** The orchestrator at session start and after every handoff, alongside
  `HANDOFF.md`. And mandatorily BEFORE any stop or escalation. Every escalation cites a
  rule ID from this file, or wears the tag "ruleless — genuine uncertainty". The ruleless
  tag is itself the trigger to ask. This closes the source failure mode: a promised rule
  became a stop because nothing forced a check against written policy first.
- **Format.** One entry per line: `ID | date | scope | source | statement | examples`.
  Entries are append-only. Supersede by reference to the old ID — the same convention as
  issue text; never an edit of an old line.
- **Boundaries.** Product decisions and product debt live in `docs/DECISIONS.md`, tickets
  and the repo docs. This file carries PROCESS policy. Ticket comments carry per-run
  briefs. Loop state files (`loop-holds.json`, handoffs, dispatch state) carry machine
  session state — never policy prose.

## Rules

1 | 2026-12-24 | loop-wide | ticket #452 — generalized from the oneshot ESCALATION-RULE-PROPOSAL (incidents #281/#282) | A finding, review verdict, or open debt stops the loop ONLY IF continuing would fundamentally impact the system design or change the spec in a meaningful way — the absorb-or-block test. The question is not "is this a new question?" but "can the architecture absorb this debt, or fight it?". Test, in order: (1) BLOCKING — does the remedy require changing a pinned contract (control-plane tool schemas, the label state machine, script rc tables, MULTIPI_* seams, the pinned report and verdict-line contracts, gate/merge invariants, loop-state file shapes), break an invariant, or rewrite a subsystem? Stop, package the trail, ask the operator. (2) ABSORBABLE — can the system cope with the debt for a next sprint through an existing abstraction: a config knob or seam, a recorded deviation in docs/DECISIONS.md with a named owner, an owning ticket, a documented limitation? Proceed; record the debt with owner and failure scenario; remedy later. (3) NEITHER — proceed with the cheapest reversible step; record the uncertainty in the loop notes. A review plateau ships as-is: encode the debt as an owning ticket plus a DECISIONS.md entry, or overrule with a recorded reason; never re-ask a precedent the operator already set. Contradicting verdicts are settled by measurement, never by opinion. Findings that touch another ticket's scope are scope-split on the ticket; the residue is banked on the owning ticket with a failure scenario. Issue text is immutable; remediate with supersession records, never an edit. Every absorbed debt names an owner (ticket or DECISIONS entry) and a failure scenario; debt without an owner is a phantom blocker and is forbidden. | Example: a reviewer's style nit returns after a correct fix — ABSORBABLE under step (2): the polish tail parks and the ticket advances; a stop would be a phantom blocker.
