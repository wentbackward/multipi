/**
 * The command-line entry of the native ticket dependencies (ticket #182), for
 * scripts/ticket-deps.sh. Pure node.
 *
 *   node deps-cli.ts sync <ticket>...
 *
 * Sets the "blocked by" edges of each ticket from the `Depends on` line of its body. The
 * repository is $GH_REPO (owner/name). Prints one line per ticket.
 * Exit: 0 done · 4 usage · 7 the tracker failed (a ticket is not open, an edge was refused,
 * or the dependencies could not be read).
 */
import { syncBlockedBy } from "./issues.ts";

const [cmd, ...rest] = process.argv.slice(2);
const tickets = rest.map(Number);
if (cmd !== "sync" || tickets.length === 0 || tickets.some((n) => !Number.isInteger(n) || n < 1)) {
	console.error("usage: deps-cli.ts sync <ticket>...");
	process.exit(4);
}
const res = syncBlockedBy(process.env.GH_REPO ?? "", tickets);
for (const l of res.lines) console.log(l);
process.exit(res.ok ? 0 : 7);
