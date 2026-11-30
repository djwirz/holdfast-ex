# Deploying the demo

One node and Postgres on Railway (ADR 0021), traces and metrics to Grafana Cloud (ADR 0022), Stripe test mode only. The steps that need an account or a secret are done by a person. Secrets go into Railway's variables or your git-ignored `.env.local`, never into the repo, chat, logs or PR text.

## Before anything is deployed: the budget
Railway's usage limits are **per workspace**, so everything in the workspace counts against one limit, and reaching it stops all of it. Decide the workspace first, looking at what already runs there.

1. In the workspace's **Usage** page, set a **hard limit** of $10 (the smallest) and an **email alert** below it. A different limit needs a new ADR.
2. Nothing is deployed until both exist.

## Accounts, once
**Grafana Cloud** (free). A stack another project already uses is fine: everything from here carries the job `holdfast-ex`, and the alert rules go in their own folder. The free limits are shared between them, so look at the stack's usage first.
1. On the stack's **OpenTelemetry** tile, note the OTLP endpoint and create a token used by holdfast-ex only, so it can be revoked on its own. The tile gives the header as `Authorization=Basic%20…`. Here it is written with a plain space: `Authorization=Basic …`.
2. For the alert rules, create a service account with the **Editor** role and a token for it. That role can change the whole stack, so delete the token once the rules are applied. With `GRAFANA_URL`, `GRAFANA_TOKEN` and `ALERT_EMAIL` in the environment:

```bash
mix run --no-start scripts/alerts.exs
```

**Railway:**
1. New project, **Deploy from GitHub repo**, this repository. Add **Postgres**. The first build deploys nothing usable until the variables below are set.
2. On the app service, under **Networking**, generate a domain. `https://<domain>` is `APP_ORIGIN`.

**GitHub OAuth app** (GitHub → Settings → Developer settings → OAuth Apps):
- Homepage URL: `https://<domain>`.
- Authorization callback URL: `https://<domain>/api/auth/github/callback`. Leave wildcard matching and device flow off.

**Stripe** (test mode). holdfast-ex has a **test environment of its own**, not one another app uses. In a shared one each app lists the other's holds and receives its webhooks, they draw on the same request limit (our gate assumes most of a sandbox's), and the other app has to be trusted to leave our holds alone. More than one sandbox needs an activated live account, which this project doesn't use.
1. An account without one still has two places: its **sandbox** and the older **test mode**. Look in each for the other app's PaymentIntents, and take the one without them. If both are in use, make a second Stripe account instead (account name at the top left → **New account**).
2. **Switch into it** and stay there for the rest of these steps. Check that it can hold a webhook of its own.
3. From its API keys, `STRIPE_PUBLISHABLE_KEY` is the `pk_test_…` key and `STRIPE_SECRET_KEY` the `sk_test_…` key. Check both come from this environment, and that they differ from the other app's.
4. In **Workbench → Webhooks**, create an event destination for **your account**:
   - Payload: **Snapshot**. Not Thin, which the dashboard recommends: Thin leaves out the object, and the handler reads the PaymentIntent's metadata from it.
   - API version: `2026-11-18.endive`, the one the client sends.
   - Events: `payment_intent.amount_capturable_updated`, `payment_intent.canceled`, `payment_intent.succeeded`, `payment_intent.payment_failed`.
   - Destination: **Webhook endpoint**, URL `https://<domain>/api/stripe/webhook`.
5. Reveal its signing secret (`whsec_…`): that is `STRIPE_WEBHOOK_SECRET`.

Stripe retries a failed test delivery only a few times. A lost one costs only time: HoldKeeper and the sweep catch up.

## The app service
**Settings:**

| Setting | Value |
|---|---|
| Source branch | `main`, with **Wait for CI** on |
| Pre-deploy command | `/app/bin/holdfast_ex eval "HoldfastEx.Release.migrate()"` |
| Healthcheck path | `/healthz` |

Railway builds the `Dockerfile` by itself. These settings are set by hand and listed here: Railway has deprecated its `railway.json` file.

**Variables:**

| Variable | Value |
|---|---|
| `APP_ORIGIN` | `https://<domain>`, no trailing slash |
| `DATABASE_URL` | a reference to the Postgres service's `DATABASE_URL` (the private one) |
| `ALIAS_KEY` | 32 characters or more, e.g. `openssl rand -base64 48`. Changing it renames every bidder |
| `STRIPE_SECRET_KEY`, `STRIPE_PUBLISHABLE_KEY` | `sk_test_…` and `pk_test_…` from holdfast-ex's own environment; anything but test keys is refused |
| `STRIPE_WEBHOOK_SECRET` | from that environment's webhook, above |
| `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET` | from the OAuth app |
| `CLIENT_IP_HEADER` | `x-real-ip`: Railway's proxy puts the caller's address there |
| `DEMO_AUCTIONS` | `1`: keeps a demo auction open |
| `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_HEADERS` | from Grafana |
| `DEPLOYMENT_ENVIRONMENT` | `production` |
| `RAILWAY_DEPLOYMENT_DRAINING_SECONDS` | `10`: time to finish requests when replaced |

Railway sets `PORT`. The image sets the rest. A production node refuses to start with dev sign-in, a non-`https` origin, anything but Stripe test keys, no GitHub app, or a short alias key.

## After the first deploy
1. In the GitHub repository, set the Actions **variable** `SMOKE_URL` to `https://<domain>`. The smoke workflow then runs after each successful deploy. Run it by hand too:

```bash
scripts/smoke.sh https://<domain>
```

2. Hold one event stream past Railway's fifteen-minute limit on a request. It should end, and a browser's `EventSource` then reconnects and resumes with `Last-Event-ID`:

```bash
STREAM_SECONDS=960 scripts/smoke.sh https://<domain>
```

3. By hand, in a browser: sign in with GitHub, save the test card `4242 4242 4242 4242`, bid, and outbid yourself from a second account or let the auction end. In holdfast-ex's Stripe environment check one hold per bid, the outbid one canceled, the winner's captured, and the webhook's deliveries answered `200`.
4. If Hobby offers them, turn on daily backups on the Postgres volume.

## Operating it
- **Logs:** Railway → the app service → the deploy → Logs. One JSON object a line.
- **Alerts:** [runbook.md](runbook.md).
- **Migrations** run before each deploy. If one fails the deploy stops and the previous one keeps serving.
- **Roll back:** Railway → Deployments → an earlier one → Redeploy. A migration isn't undone, so migrations should keep the previous code working.
- **A redeploy** runs the old and new node together for a moment, unclustered. The sequence constraint is what makes that safe (ADR 0005).
- **Over budget:** the email arrives first. At the hard limit Railway stops the services.

## Trying the image locally
Builds it, starts it as production would against a throwaway Postgres, and smoke-tests it. Nothing leaves the machine:

```bash
scripts/image-smoke.sh
```
