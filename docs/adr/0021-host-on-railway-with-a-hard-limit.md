# 21. Host on Railway Hobby, with a hard usage limit

Date: 2026-11-29
Status: Accepted

## Context
One node and a small Postgres, under about $10 a month, with a hard limit and an email alert set before the first deploy (spec §3). ADR 0012 left the host to slice 6 with current prices. Prices below were read from each provider's own pages on 2026-11-29. The monthly figures are rough arithmetic from list rates, not measurements.

## Options considered
1. **Railway Hobby.** $5 a month including $5 of usage, with Postgres billed as another service. Roughly $8 to $12 for the app and database. A hard usage limit of $10 or more, with email warnings as it is approached; reaching it stops everything.
2. **A Hetzner server.** About €6 plus tax, a fixed price. The cheapest, but we would run the operating system, TLS, Postgres and backups.
3. **Fly.io.** About $6 to $8, but its docs say there is no spending cap and no billing alerts.
4. **Render.** About $13, and no compute spending cap was found.

## Decision
Option 1. Before the first deploy: a hard limit of $10 and an email alert below it.

## Why
It is the one managed option read that meets the budget rule. A fixed-price server also bounds spending, but its upkeep is work this project doesn't exist to show.

## Consequences
- The estimate sits close to the limit. Slice 6 measures the release's memory use before deploying, and reaching the limit takes the demo offline.
- Not confirmed from Railway's pages: how it treats long-lived connections, which the event streams need, and whether the $5 fee counts toward the hard limit. Slice 6 checks the first early. If streams can't be served, a new ADR supersedes this one.
- Backups and Postgres upgrades are ours to arrange.
- A two-node deploy stays a stretch (Q-D2).
