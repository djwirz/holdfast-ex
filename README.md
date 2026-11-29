# holdfast-ex

Real-time auctions in Elixir/OTP where a bid counts only once a Stripe test-mode hold covers it. Each auction is one supervised process that rebuilds itself from an append-only event log, so a crash is a restart, not a repair. Holds that stop mattering follow from the state and are released by one loop, and Stripe's rate limit is part of the design.

**Status:** slices 1 to 4 of 7 are built: the pure core with its property tests, the event log in Postgres, one supervised process per auction, the HTTP and SSE contract with Holdfast's page and storm running against it, and payments: Stripe test mode, the rate gate, and the loop that releases holds and captures winners. Nothing is deployed. Design: [docs/spec.md](docs/spec.md), [docs/adr/](docs/adr/), [docs/plan.md](docs/plan.md) and [docs/decisions-log.md](docs/decisions-log.md). Stripe test mode and synthetic data only.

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
Holdfast's k6 storm, unchanged, against one node and the shared fake with latency, declines, lost responses and failing cancels, then the invariants over the auction's log and the fake's record. It starts its own node on port 3000 and fake on 4010, needs Docker, and is a correctness check, not a benchmark:

```bash
scripts/storm.sh
```
