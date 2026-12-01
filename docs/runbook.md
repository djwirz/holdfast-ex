# Runbook

One section per alert (spec §8, acceptance criterion 6). The first three come from Grafana, from the rules in [ops/alerts.json](../ops/alerts.json); the budget alert is Railway's own email.

## Where to look
- **Alerts** name the node (`instance`) and where it runs (`deployment_environment`: `production`, `drill` or `local`).
- **Logs** are one JSON object a line, with `auction_id`, `bid_id`, `seq`, `payment_intent_id` and `request_id` where they apply. In Railway: the service → its logs, then filter by an id.
- **Metrics** start with `holdfast_` and carry `job="holdfast-ex"`. The stack may hold other projects' metrics, so filter on it. **Traces** are under the service name `holdfast-ex`, one per bid request.
- **Stripe** (test mode) shows each hold with the metadata `holdfast_ex_bid_id` and `holdfast_ex_auction_id`.
- **The log of an auction** is the truth: `SELECT seq, type, data, inserted_at FROM auction_events WHERE auction_id = '<id>' ORDER BY seq;`

## Orphaned holds
**Means:** a hold that no open auction or winner needs has stayed live for more than three minutes (invariant 4), or no metrics arrive at all.

1. If the alert says there is no data, check the node first: is it up, and do its logs show export errors? Nothing else here can fire while no metrics arrive. `status=400 … invalid temporality and type combination` means Grafana got delta counters or histograms. The reader's `default_temporality_mapping` in `config/runtime.exs` must stay cumulative; the SDK reads no `OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE`.
2. Search the logs for `cancel of` to get the PaymentIntent, auction and the provider's reason.
3. `rate_limited` or a lost connection: HoldKeeper retries by itself, up to every five minutes. Watch the next passes.
4. Any other reason: look at the intent in the Stripe dashboard. If it is already canceled or expired, the list will drop it and the alert clears. If it is live, cancel it there.
5. If the node isn't making passes at all (no `hold keeper` lines, and the list is stale too), restart the service. Everything it needs is in the log.

## HoldKeeper can't see the holds
**Means:** the provider's list hasn't been read for three minutes, so the orphaned-holds alert would be blind.

1. Search the logs for `couldn't list holds` and `hold keeper pass failed`.
2. A database error: check Postgres. A provider error: check Stripe's status, and that the test key hasn't been rolled.
3. Nothing is lost meanwhile. The next good pass cancels what piled up.

## Capture keeps failing
**Means:** a winner's capture has failed five times in a row (decisions log, Q-S1). It is retried for ever, waiting up to five minutes between tries.

1. Search the logs for `capture of` to get the PaymentIntent, auction and reason.
2. Look at the intent in the Stripe dashboard.
   - **Still capturable** and the failure was passing: leave it. The next try succeeds and records `capture_succeeded`.
   - **Capturable, but our call is refused:** capture it in the dashboard for the winning amount. The next try finds it captured and records it.
   - **Canceled or expired:** the winner can't be charged. A person decides what happens to the item; nothing in the system gives the auction up by itself, so the retries and this alert go on. Silence the alert in Grafana for that instance, and note the auction. A restart forgets the count, and it climbs back.

## Gate is starving cancels
**Means:** a cancel or capture has waited more than five seconds for a turn at the Stripe gate, for two minutes (ADR 0008). Part of the budget is reserved for these, so this should not happen.

1. Check `holdfast_gate_turns_total` by class: what is using the turns?
2. Search the logs for 429s from Stripe. Each halves the gate's rate for a while. Something else may be using the same Stripe account.
3. Check the settings: `STRIPE_ACCOUNT_RATE`, `STRIPE_BURST`, `STRIPE_MAX_IN_FLIGHT`, the reserves and `NODE_COUNT`. A node count set too high shrinks every node's share.
4. A burst of outbid holds at a very low rate drains by itself. Holds stay capturable for days.

## Budget
**Means:** Railway has emailed that usage passed the alert threshold. At the hard limit it stops every service in the workspace.

1. Railway → the workspace's Usage page: which service is growing?
2. Look for a loop (restarts, a stuck storm, a scraper holding many event streams) before raising anything.
3. Raising the limit costs money: it is Dan's call. Once raised, Railway redeploys the stopped services by itself.

## Drills
Each alert is fired once on purpose, from local nodes against Holdfast's shared fake, with `DEPLOYMENT_ENVIRONMENT=drill`: `scripts/drill.sh` starts one node and one fake for each, causes the fault, and waits until Grafana reports the rule as Alerting for that node (the alert emails the contact point). The budget alert is fired by lowering Railway's alert threshold below current usage, once. No fault switch exists in this service.

`scripts/drill.sh` reads the stack's address and a service account token from `.env.local`, and the OTLP endpoint and header from `.env.railway`, in the main checkout, and prints none of them. It needs Postgres, and `scripts/fetch-page.sh --no-build` run once.

| Alert | How it is fired | Fired |
|---|---|---|
| Orphaned holds | The fake refuses every cancel (`FAKE_CANCEL_FAIL=permanent`), and a bid is outbid | fired 2026-12-01, 278 s after the node started |
| HoldKeeper can't see the holds | The fake is stopped | fired 2026-12-01, 321 s after the node started |
| Capture keeps failing | The fake refuses every capture (`FAKE_CAPTURE_FAIL=permanent`) | fired 2026-12-01, 88 s after the node started |
| Gate is starving cancels | One slot at the gate and a provider call of twenty seconds, with bids in flight and twenty auctions closing: safety calls wait behind the bids (the gate serves them first, so their own demand can't back them up) | fired 2026-12-01, 368 s after the node started |
| Budget | The alert threshold lowered below usage | not fired, by choice (Dan, 2026-12-01): the limit and the alert were set up and confirmed in Railway, not drilled |
