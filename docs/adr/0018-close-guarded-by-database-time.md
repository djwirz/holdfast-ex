# 18. The close is guarded by database time, like an accept

Date: 2026-11-29
Status: Accepted

## Context
ADR 0007 guards the append of a `bid_accepted` with database time, and left the close to the node's clock. A node whose clock runs ahead would close an auction before `ends_at`, and bidders in those last seconds would lose out. No invariant of spec §7 broke, but nothing stopped it, and with two nodes (slice 5) their clocks can differ from each other.

This adds to ADR 0007 and keeps its decision.

## Options considered
1. **Guard the close the same way.** The append of `auction_closed` carries `ends_at` and is refused while the database's time is before it. The server then waits out what is left by the database's time.
2. **Schedule the close by database time** instead: ask the database for its time on start and set the timer from it. It avoids the early attempt, but costs a read per start, and a timer that drifts still has nothing to stop it.
3. **Leave it**, and rely on clocks being synchronized. No work, and the one decision that ends an auction stays on the least checked clock.

## Decision
Option 1. An append holding `auction_closed` must pass the time it may not precede. A refused close is not a conflict: the server stays up, reschedules from the database's time, and tries again. Invariant 3's check also fails a log whose auction closed before `ends_at`.

## Why
Both sides of `ends_at` are now judged by one clock at the moment of commit: nothing is accepted at or after it, and nothing closes before it. It is the same mechanism as the accept guard.

## Consequences
- A node with a slow clock still closes late. Nothing is wrongly accepted meanwhile (ADR 0007).
- A node with a fast clock tries the close early, is refused, and tries again at the right time.
- The core still decides by the node's clock whether a new bid or an authorization is too late. A fast node can reject a bid as `ended` while the auction is open by the database's time (decisions log, Q-T2).
