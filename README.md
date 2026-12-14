# holdfast-ex

Real-time auctions in Elixir/OTP where a bid counts only once a Stripe authorization hold covers it. Each auction is one supervised process that rebuilds itself from an append-only event log, so a crash is a restart, not a repair. Holds that stop mattering follow from the state and are released by one loop, and Stripe's rate limit is part of the design.

It is the second implementation of [Holdfast](https://github.com/djwirz/holdfast): the same problem in a different language and design, built to the same HTTP and SSE contract.

![Two people bid against each other in two browsers. Each page updates live, the loser is told they were outbid, a bid under the minimum is refused, and the auction ends on the server's clock.](docs/img/demo.gif)

Two bidders in two browsers, against a local node and Holdfast's payment fake. `scripts/demo-gif.sh` records it again.

**Live demo:** https://holdfast-web-production-aa99a8ad.up.railway.app. Watching an auction needs no sign-in. To bid, sign in with GitHub and add Stripe's test card; it is Stripe test mode, so no real money moves.

**Status:** built and deployed on Railway, one node with Postgres, with traces and metrics in Grafana Cloud. The pure core with its property tests, the event log, one supervised process per auction, the HTTP and SSE contract (Holdfast's page and storm run against it unchanged), payments (Stripe test mode, the rate gate, the loop that releases holds and captures winners), two clustered nodes that survive one dying or the two being split, GitHub sign-in, alerts with a runbook, and deploys from CI. Design: [docs/spec.md](docs/spec.md), [docs/adr/](docs/adr/), [docs/plan.md](docs/plan.md) and [docs/decisions-log.md](docs/decisions-log.md). How it was built and what went wrong: [docs/case-study.md](docs/case-study.md). Stripe test mode and synthetic data only.

## The Holdfast family
One problem, that a bid counts only once a card hold covers it, solved twice behind one HTTP and SSE contract and one page, and recorded from outside. No real money and only synthetic data throughout.

| Repo | What it is | See it |
|---|---|---|
| [holdfast](https://github.com/djwirz/holdfast) | The problem solved in TypeScript, Postgres and Redis: a row lock orders the bids, an outbox and a reconciler settle the holds | [live demo](https://holdfast-web-production-9f4b6a45.up.railway.app) |
| [holdfast-ex](https://github.com/djwirz/holdfast-ex) (this repo) | The same contract built again in Elixir/OTP: a process per auction, an append-only event log, holds derived from state | [live demo](https://holdfast-web-production-aa99a8ad.up.railway.app) |
| [holdfast-web](https://github.com/djwirz/holdfast-web) | The one page, deployed as its own service in front of either | both demos |
| [bid-storm](https://github.com/djwirz/bid-storm) | Records a storm of bids from outside and shows it in data; compares the two as run on one laptop, with no winner claimed | [a recorded storm](https://bid-storm.pages.dev), [the comparison](https://bid-storm.pages.dev/comparison) |

## How it works
Each auction is one process, started under its own small supervisor, so one that keeps crashing uses up only its own restarts. A node's processes start in order, and if one is restarted so are the ones after it (`rest_for_one`).

```mermaid
flowchart TB
  root["HoldfastEx.Supervisor<br/>rest_for_one"]
  root --> repo["Repo (Postgres)"]
  root --> pubsub["PubSub"]
  root --> cluster["Cluster"]
  root --> gate["StripeGate<br/>every provider call takes a turn"]
  root --> auctions["AuctionSupervisors<br/>DynamicSupervisor"]
  root --> sweep["Sweep<br/>restarts auctions without a server"]
  root --> keeper["HoldKeeper<br/>releases and captures holds"]
  root --> web["Web (Bandit)"]
  root --> metrics["Metrics"]
  auctions --> sup1["AuctionSupervisor<br/>one per auction, temporary"]
  sup1 --> server1["AuctionServer<br/>decides this auction's bids"]
```

A bid is decided in one place and is written to the log before anything else happens. Nothing replies, publishes or changes memory until the append has committed, so a crash at any step is a restart that replays the log.

```mermaid
sequenceDiagram
  participant B as Browser
  participant W as Web (any node)
  participant A as AuctionServer (its node)
  participant L as Postgres log
  participant G as StripeGate
  participant S as Stripe (test mode)
  B->>W: POST /bids
  W->>A: place_bid
  A->>L: append bid_placed
  A->>G: wait for a turn
  G->>S: authorize the hold
  S-->>A: hold authorized
  A->>L: append bid_accepted
  A-->>W: reply
  A--)B: event stream (PubSub)
```

## Correct under load
Holdfast's k6 storm, unchanged, runs against two clustered nodes behind a round-robin proxy and a shared Stripe fake with latency, declines, lost responses and failing cancels. Afterwards a checker applies the invariants to the auction's log and the fake's record: every accepted bid covered by a hold and higher than the last, nothing accepted after the end, no retry making a second bid or hold, and no hold left over once idle. CI runs a short storm on every pull request.

Throughput under Stripe's sandbox limit, in words: in five two-node runs with the gate at the sandbox share (20 requests a second for the account, half to each node) and the fake taking 150 to 500 ms, one auction with thirty bidders had about four authorization holds placed a second, and accepted between eight and twelve bids over its twenty seconds. About three bids in ten were first answered `pending`. All of an auction's holds are placed by the node that owns it, so one busy auction gets only half the account's rate (decisions log, Q-G1). It is a correctness test, not a measurement of the ceiling, and not a comparison with anything. The one comparison with Holdfast is [bid-storm's](https://bid-storm.pages.dev/comparison), reported as it ran: seven recordings, six usable, five of the twelve planned slots empty, and no winner claimed.

## One bid, traced
One bid's trace runs from the request through the auction's process, the append, the Stripe gate and the provider to each event stream written, on whichever node. Metrics cover bid outcomes, latency, the gate, pending bids and holds that shouldn't exist. Four alert rules watch for what a trace wouldn't show ([ops/alerts.json](ops/alerts.json)), each with a section in the [runbook](docs/runbook.md). Nothing is exported unless `OTEL_EXPORTER_OTLP_ENDPOINT` is set.

![One bid's trace: the request lands on one node, the auction runs on the other, and the hold is placed there. 501 milliseconds in all.](docs/img/trace.svg)

The picture is drawn from the spans Grafana Tempo returned for one bid in a local two-node run (`scripts/trace-svg.py` draws it from a trace's JSON).

## Watched
Four alerts live in Grafana, from [ops/alerts.json](ops/alerts.json), and the budget alert is Railway's own. Each has a section in [docs/runbook.md](docs/runbook.md), and `scripts/drill.sh` fires each Grafana alert once on purpose against local nodes. A scheduled run checks the deployed node and that its metrics arrive in Grafana.

## Local development
Elixir and OTP at the versions in [.tool-versions](.tool-versions), and Docker for Postgres.

```bash
docker compose up -d --wait
```

```bash
mix deps.get
```

Checks, as CI runs them:

```bash
mix format --check-formatted && mix compile --warnings-as-errors && mix credo --strict && mix dialyzer
```

```bash
mix test
```

`mix test` creates and migrates its own database, and empties it as it goes. `PROPERTY_RUNS=20000 mix test` runs the property tests longer. The adapter tests against Holdfast's shared fake are opt-in (`fnm exec --using 26 mix test --only shared_fake`, after `scripts/fetch-holdfast.sh`), and so are the two-node tests (`mix test --only cluster`). CI runs both, and gitleaks.

The suite against Stripe's real test mode is run by hand, before payment-touching merges. It takes `STRIPE_SECRET_KEY` from the environment or a `.env.local` file (git ignores it), and otherwise asks:

```bash
scripts/stripe-live.sh
```

### Run it
The node serves only the API. The page is [holdfast-web](https://github.com/djwirz/holdfast-web)'s image, which forwards `/api/*` to the node (ADR 0023). Build it once, at the pinned commit, and run it in its own terminal:

```bash
scripts/ui-image.sh
```

```bash
docker run --rm -p 127.0.0.1:8081:8080 -e API_HOST=host.docker.internal -e API_PORT=3000 holdfast-web:pinned
```

```bash
mix do ecto.create + ecto.migrate
```

```bash
APP_ORIGIN=http://localhost:8081 mix run --no-halt
```

In another terminal, open an auction that ends in five minutes, then visit http://localhost:8081 in Chrome or Firefox (Safari won't send the `Secure` session cookie over local HTTP):

```bash
mix holdfast.seed --ends-in 300
```

The container reaches the node through `host.docker.internal`, as Docker Desktop allows. To work on the page instead, run holdfast-web's `pnpm dev` and set `APP_ORIGIN=http://localhost:5173`.

By default holds are in memory. For Holdfast's shared fake, fetch it, run it and point a node at it:

```bash
scripts/fetch-holdfast.sh
```

```bash
scripts/fake.sh
```

```bash
APP_ORIGIN=http://localhost:8081 FAKE_PAYMENTS_URL=http://localhost:4010 mix run --no-halt
```

For Stripe test mode, export `STRIPE_SECRET_KEY` and `STRIPE_PUBLISHABLE_KEY` (see [.env.example](.env.example)) before `mix run --no-halt` (with the same `APP_ORIGIN`). Anything but test keys is refused.

### Storm
It starts its nodes on ports 3001 and 3002, the proxy on 3000 and the fake on 4010, and needs Docker:

```bash
scripts/storm.sh
```

`CHAOS=kill` kills the node that owns the auction partway through, `CHAOS=split` cuts the two apart and heals them, and `NODES=1` runs one node.

### Deploy
[docs/deploy.md](docs/deploy.md). The release image can be tried locally with `scripts/image-smoke.sh`.
