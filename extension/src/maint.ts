/**
 * The maintenance lane (ticket #283): a branch a loop SCRIPT writes alone for a job
 * no ticket carries. The branch class is `dl/maint-<name>-<n>`; the only writer is
 * `scripts/maint-branch.sh`. A lane branch joins the next gate train with no ticket,
 * no review and no stage record. A model never writes one: the gate refuses a
 * `dl/maint-*` branch whose single commit lacks the writer's trailer.
 */

/** The branch-name prefix of the lane. */
export const MAINT_BRANCH_PREFIX = "dl/maint-";

/** True when the branch name belongs to the maintenance lane. */
export function isMaintenanceBranch(branch: string): boolean {
	return branch.startsWith(MAINT_BRANCH_PREFIX);
}

/**
 * The CLOSED LIST of loop scripts that may write a maintenance branch (ticket #283).
 * A script joins the list by a reviewed change: the list is the inventory of
 * sanctioned jobs, and the gate's trailer check is the mechanical proof that a
 * branch came from the writer. `ledger.sh` keeps its own `dl/ledger-*` branch names
 * and stays off the list.
 *
 * The overlap settlement (#280): ticket #280 merged first and moved the journal
 * compaction into the gate itself. The list therefore carries the compaction
 * carrier's MANUAL leg — `docs-archive.sh journal --apply`, the command the gate's
 * compaction step runs — and the lane's first runtime user is the next script job
 * that needs a ticket-less change.
 */
export const MAINTENANCE_LANE_SCRIPTS: readonly string[] = ["docs-archive.sh journal --apply"];