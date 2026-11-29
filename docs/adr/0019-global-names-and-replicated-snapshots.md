# 19. Global names that yield, and snapshots republished to every node

Date: 2026-11-29
Status: Accepted

Adds to ADRs 0009 and 0012 and keeps their decisions.

## Context
ADR 0012 chose `:global` for server names and ADR 0009 one ETS copy of each public view per node, refreshed from PubSub. Two things were left open until there were two nodes. What happens to a name two nodes both hold after a split heals. And how a node's copy recovers from a lost message: ADR 0013 covers SSE connections only, so a snapshot could stay stale for good.

## Options considered
**A name conflict.**
1. **The loser is told** (`:global.random_notify_name/3`) and stops normally.
2. **The default resolver,** which kills one process. Its supervisor would restart it into a taken name, and it dies without a say.
3. **Resolve by who is ahead in the log.** Needs a database read inside `:global`'s resolver, for a choice the sequence constraint makes safe either way.

**A stale copy.**
1. **The owner republishes** its view on an interval, and a node replaces its copy only with a later version.
2. **Copies expire,** and the next read asks the owner. Reads then reach the server, which ADR 0009 keeps them from.
3. **Read the log** for a stale-looking copy. Nothing says a copy is stale.

**Finding the other nodes.**
1. **A fixed list** kept connected by a small process of our own.
2. **libcluster.** Worth it when nodes have to be discovered, which two local ones don't.

## Decision
Option 1 each time.
- A server registers `{:auction, id}` in `:global` as it starts. If the name is taken, or a healed split takes it away, it stops normally and its supervisor with it. A name still pointing at a dead predecessor on the same node is taken over.
- Servers publish their view to every node after each append, and again shortly after the last one and on an interval while unfinished. Before a finished server stops it publishes once more. ETS keeps the highest version, compared and replaced in one step.
- `CLUSTER_NODES` names the nodes; `Cluster` reconnects any that are missing.

## Why
The registry stays a convenience and the sequence constraint the guarantee (ADR 0005), so a conflict needs no clever choice, only a quiet end for one side. Republishing costs a small message per live auction every couple of seconds and keeps reads away from servers.

## Consequences
- While nodes are split, both may run a server for an auction. They take turns losing their seq and replaying until the split heals. That is safe and noisy, and many bids are answered `pending` meanwhile. Restart limits (ADR 0016) make each node's supervisor give up now and then, and the next bid or sweep starts it again.
- A node's copy can lag by one republish interval after a lost message. The bid path never reads it.
- Every node runs the sweep and HoldKeeper, so the provider is listed once per node.
- The bid and sign-in rate limits are per node.
- A deploy that has to discover its nodes will need libcluster or similar, in its own ADR.
