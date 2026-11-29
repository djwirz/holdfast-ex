# holdfast-ex

Real-time auctions in Elixir/OTP where a bid counts only once a Stripe test-mode hold covers it. Each auction is one supervised process that rebuilds itself from an append-only event log, so a crash is a restart, not a repair. Holds that stop mattering follow from the state and are released by one loop, and Stripe's rate limit is part of the design.

**Status:** slices 1 to 5 of 7 are built: the pure core with its property tests, the event log in Postgres, one supervised process per auction, the HTTP and SSE contract with Holdfast's page and storm running against it, and payments: Stripe test mode, the rate gate, and the loop that releases holds and captures winners, and two clustered nodes that survive one dying or the two being split. Nothing is deployed. Design: [docs/spec.md](docs/spec.md), [docs/adr/](docs/adr/), [docs/plan.md](docs/plan.md) and [docs/decisions-log.md](docs/decisions-log.md). Stripe test mode and synthetic data only.

## Development
Elixir and OTP at the versions in [.tool-versions](.tool-versions), and Docker for Postgres.

```bash
docker compose up -d --wait
```

```bash
mix deps.get
```

```bash
mix test
```

`mix test` creates and migrates its own database, and empties it as it goes. For a local node, create the development one first:

```bash
mix do ecto.create + ecto.migrate
```

The adapter tests against Holdfast's shared fake are opt-in (`fnm exec --using 26 mix test --only shared_fake`, after `scripts/fetch-page.sh --no-build`), and CI runs them. The suite against Stripe's real test mode is run by hand, before payment-touching merges:

```bash
scripts/stripe-live.sh
```

It takes `STRIPE_SECRET_KEY` from the environment or from a `.env.local` file (git ignores it), and otherwise asks.

CI also runs `mix format --check-formatted`, `mix compile --warnings-as-errors`, `mix credo --strict`, `mix dialyzer` and gitleaks. `PROPERTY_RUNS=20000 mix test` runs the property tests longer.

## Run it
Holdfast's page is built once from a pinned commit (Node 26 or later, and pnpm):

```bash
scripts/fetch-page.sh
```

```bash
mix run --no-halt
```

In another terminal, open an auction that ends in five minutes, then visit http://localhost:3000 in Chrome or Firefox (Safari won't send the `Secure` session cookie over local HTTP):

```bash
mix holdfast.seed --ends-in 300
```

## Traces, metrics and logs
One bid's trace runs from the request through the auction's process, the append, the Stripe gate and the provider to each event stream written, on whichever node. Metrics cover bid outcomes, latency, the gate, pending bids and holds that shouldn't exist, and four alert rules watch them ([ops/alerts.json](ops/alerts.json), [docs/runbook.md](docs/runbook.md)). Nothing is exported unless `OTEL_EXPORTER_OTLP_ENDPOINT` is set (see [.env.example](.env.example)).

## Payments
By default holds are in memory. For Holdfast's shared fake, run it and point a node at it:

```bash
scripts/fake.sh
```

```bash
FAKE_PAYMENTS_URL=http://localhost:4010 mix run --no-halt
```

For Stripe test mode, export `STRIPE_SECRET_KEY` and `STRIPE_PUBLISHABLE_KEY` (see [.env.example](.env.example)) before `mix run --no-halt`. Anything but test keys is refused.

## Storm
Holdfast's k6 storm, unchanged, against two clustered nodes behind a small round-robin proxy and the shared fake with latency, declines, lost responses and failing cancels, then the invariants over the auction's log and the fake's record. It starts its nodes on ports 3001 and 3002, the proxy on 3000 and the fake on 4010, needs Docker, and is a correctness check, not a benchmark:

```bash
scripts/storm.sh
```

`CHAOS=kill` kills the node that owns the auction partway through, `CHAOS=split` cuts the two apart and heals them, and `NODES=1` runs one node. The two-node tests are `mix test --only cluster`.

### Throughput under the sandbox limit
Five two-node runs with the gate at Stripe's sandbox share (20 requests a second for the account, half to each node) and the fake taking 150 to 500 ms: one auction with thirty bidders had about four authorization holds placed a second, and accepted between eight and twelve bids over its twenty seconds. About three bids in ten were first answered `pending`. All of an auction's holds are placed by the node that owns it, so one busy auction gets only half the account's rate (decisions log, Q-G1). Not a comparison with anything.
