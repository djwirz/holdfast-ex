# 17. HoldKeeper cancels only what the log, read after the list, calls unwanted

Date: 2026-11-29
Status: Accepted

## Context
ADR 0006 chose one loop that cancels the holds that shouldn't exist, and left its exact rules to slice 4. A wrong cancel loses a covered bid (invariant 1), a missed one leaves money held (invariant 4), and the loop runs on every node while auction servers keep deciding. It also reads a payment account that other databases and apps may share.

## Options considered
**What it judges against.**
1. **The log, read after the provider's list.** A hold only exists once its bid is in the log (ADR 0006), and a bid only moves from pending to an outcome and from current high to outbid. So whatever is unwanted by a log read after the list stays unwanted.
2. **The auction servers' memory.** Quicker, but needs a server per auction and is stale on a node that isn't the owner.
3. **The log, read before the list.** A bid placed between the two has a hold and no entry, so it looks like a stray and is canceled.

**Holds it doesn't recognize.**
1. **Leave a hold whose auction isn't in our log.** Never touches another database or app on the account. A hold of ours from a lost database stays until it expires.
2. **Cancel everything carrying our metadata.** Cleans more, but one developer's run would cancel another environment's live holds.

**Who writes `hold_released` and `capture_*`.**
1. **The auction server, asked by HoldKeeper.** One writer per log stays true.
2. **HoldKeeper appends itself.** A second writer by design, and every release would crash the server on its next append.

## Decision
- A pass lists the live holds, then reads each auction's log, then cancels.
- Kept: a pending bid's hold; the hold the log names for the current high, and for the winner until captured. Canceled: everything else of an auction in our log, including a second intent for a bid whose log names another, and a hold for a bid the log doesn't have.
- A hold whose auction isn't in our log is left alone.
- Captures are driven from the log (closed, a winner, no `capture_succeeded`), not from the provider's list, so a capture that happened and wasn't recorded is asked again and recorded.
- Results are recorded by the auction's server. A failed capture is recorded when its reason changes, and retried with growing waits.

## Why
The read order makes the rules safe without any lock or coordination between nodes and servers, and the property tests can state it: what was ever judged unwanted stays so, through any crash. Leaving unknown auctions alone costs at most a hold that Stripe releases by itself within about a week.

## Consequences
- Listing costs provider calls every pass. They use the gate's reserve (ADR 0008), and a pass is nudged by changes, so the interval can be long.
- If a cancel succeeds and the server can't record it, the release is missing from the log. The provider's record is what invariant 4 is checked against, so nothing depends on it.
- A capture that can never succeed is retried until someone acts. The alert for that is slice 6's.
- A node pointed at a different provider than the one that placed its old holds will fail to capture those winners, and keep trying.
