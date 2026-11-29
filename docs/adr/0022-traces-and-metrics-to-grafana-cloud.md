# 22. Traces and metrics over OTLP to Grafana Cloud, spans written by hand

Date: 2026-11-29
Status: Accepted

## Context
Spec §8 asks for one bid's trace across two nodes, a handful of metrics, and alerts that each fire once (acceptance criteria 5 and 6). Somewhere has to store and alert on them, within the budget of spec §3. In Erlang, OpenTelemetry's traces are stable and its metrics are still experimental.

## Options considered
**Where they go.**
1. **Grafana Cloud Free.** Traces, metrics and alert rules with email, no card asked. Limits are far above a demo's traffic, with 14 days kept.
2. **Honeycomb Free.** Good trace search, but two alerts, and three are needed.
3. **Self-hosted on Railway.** More services to pay for and keep up, and an alerting system that goes down with the thing it watches.

**Metrics.**
1. **OpenTelemetry's experimental metrics SDK,** pushed over OTLP like the traces. One exporter and one endpoint; its API may change.
2. **A Prometheus endpoint** on the node. Needs something to scrape it, which is another service.
3. **Our own OTLP sender.** Stable under us, but protocol code this project doesn't exist to write.

**Spans.**
1. **Written by hand** with the API, where spec §8 names them.
2. **Instrumentation libraries** for Bandit and Ecto. A server span would last as long as an event stream does, and every query in the app would be traced, not a bid's path.

## Decision
Grafana Cloud Free, the experimental metrics SDK pinned to one minor version, and spans by hand.
- Only a bid request starts a trace. Its context goes along in the call, beside each authorization Task and in each PubSub message.
- Export happens only when `OTEL_EXPORTER_OTLP_ENDPOINT` is set. The token travels in `OTEL_EXPORTER_OTLP_HEADERS`.
- Alert rules are in `ops/alerts.json` and applied by a script. Each rule names its own contact point, so nothing else on the stack changes.
- Logs stay on the host, one JSON object a line, from our own formatter.

## Why
It is the least running machinery that meets both criteria at no cost. The experimental part is small and checked by tests, so an upgrade that breaks it fails in CI.

## Consequences
- An alert can't fire from a node that sends nothing, so the orphaned-holds rule also fires on missing data.
- Grafana outages or a free-tier change would leave the demo unwatched. The budget alert is Railway's and doesn't depend on it.
- Telemetry holds ids (auction, bid, PaymentIntent), never users, logins, keys or card data. It leaves our infrastructure.
- Rules are applied through provisioning routes Grafana calls deprecated; their replacements were beta. The script is the one place to change.
