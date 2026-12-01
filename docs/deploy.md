# Deploying the demo

One node and Postgres on Railway (ADR 0021), traces and metrics to Grafana Cloud (ADR 0022), Stripe test mode only. The demo shares Holdfast's Stripe test environment, GitHub OAuth app and Grafana stack (decisions-log Q53), so most of the values already exist. What is left for you is a short list of things only you can make. Secrets go into Railway's variables or your git-ignored `.env.*` files, never into the repo, chat, logs or PR text.

## What is already done

Two git-ignored files in the repository folder hold everything that came from Holdfast, filled in from its `.env.local` without printing any value:

- **`.env.railway`**: the variables for the Railway app service, ready to paste into Railway's **RAW Editor** (step 6). It is not a shell file: don't `source` it, because the OTLP header contains a space.
- **`.env.local`**: the Stripe keys (for `scripts/stripe-live.sh`) and the three values `scripts/alerts.exs` reads.

| Value | Where it came from | File |
|---|---|---|
| `STRIPE_SECRET_KEY`, `STRIPE_PUBLISHABLE_KEY` | Holdfast's Stripe test keys: the same environment, so the same keys | both |
| `GITHUB_CLIENT_ID`, `GITHUB_CLIENT_SECRET` | Holdfast's GitHub OAuth app | `.env.railway` |
| `OTEL_EXPORTER_OTLP_ENDPOINT`, `OTEL_EXPORTER_OTLP_HEADERS` | Holdfast's Grafana endpoint, with the `Authorization=Basic …` header built from its instance ID and token | `.env.railway` |
| `GRAFANA_URL`, `GRAFANA_TOKEN` | Holdfast's Grafana stack and its Editor service account token | `.env.local` |
| `ALIAS_KEY` | Generated here (`openssl rand -base64 48`). Changing it renames every bidder | `.env.railway` |
| `CLIENT_IP_HEADER=x-real-ip`, `DEMO_AUCTIONS=1`, `DEPLOYMENT_ENVIRONMENT=production`, `RAILWAY_DEPLOYMENT_DRAINING_SECONDS=10` | Fixed values: Railway's proxy puts the caller's address in `x-real-ip`; one demo auction stays open; the label sent to Grafana; seconds to finish requests when a deploy replaces the node | `.env.railway` |

A production node refuses to start with dev sign-in on, an origin that isn't `https`, anything but Stripe test keys, no GitHub app, or an alias key under 32 characters.

## What only you can make

Everything below is new for holdfast-ex. In order:

| # | What | Why it can't be copied | Ends up as |
|---|---|---|---|
| 1 | Check the Railway budget limit and alert you already set | It is per workspace; decisions-log Q-D4 still needs the workspace and figure recorded | nothing; a one-time check |
| 2 | Railway project, Postgres, and a public domain | The domain is new | `APP_ORIGIN`, and the `DATABASE_URL` reference (both Railway variables) |
| 3 | holdfast-ex's callback URL on Holdfast's GitHub OAuth app | The app only accepts callbacks it lists | nothing new; the app's id and secret are already in `.env.railway` |
| 4 | holdfast-ex's own Stripe webhook destination | A webhook belongs to one URL, so it has its own signing secret | `STRIPE_WEBHOOK_SECRET` (Railway variable) |
| 5 | `ALERT_EMAIL`, then applying the alert rules | Only you know where alerts should go | a line in `.env.local`; run once |
| 6 | The app service settings and variables | Set in Railway by hand | the deploy |
| 7 | `SMOKE_URL` | Same address as `APP_ORIGIN` | a GitHub Actions **variable** |

## 1. The budget

You have already set the limits and the email alert on your Railway account, so there is nothing to create. Railway's usage limits are **per workspace**, though, and everything in the workspace counts against one limit. So check once, on the workspace's **Usage** page (account switcher, top left), that the workspace you deploy into is the one with the limit, and that the hard limit is $10 (ADR 0021; any other figure needs a new ADR). Then record the workspace and figure as the answer to decisions-log Q-D4.

## 2. Railway project, Postgres and domain

1. Create a project from this GitHub repository (connect the repo as the source). Add **Postgres** to the project.
2. On the app service, **Settings → Networking → Public Networking → Generate Domain**. `https://<domain>`, with no trailing slash, is `APP_ORIGIN`. You'll add it in step 6.

Until step 6's variables are set, the first build deploys nothing usable. That is expected.

## 3. Add the callback URL to Holdfast's GitHub OAuth app

GitHub → your profile picture → **Settings → Developer settings → OAuth Apps**, open the app whose client ID is in `.env.railway`. Under **Authorization callback URL**, add a second URL, `https://<domain>/api/auth/github/callback`, and save. GitHub allows several. Leave Holdfast's own URL and the homepage as they are.

The app's client secret is shared now, so rotating it breaks both apps.

## 4. holdfast-ex's own Stripe webhook

The keys are already shared. Only the webhook is new, because Stripe sends events to a URL and each app has its own.

**Make sure you're in the right environment.** It is the one Holdfast's keys come from. The API keys page (`dashboard.stripe.com/apikeys`) shows the publishable key by default, so compare its ending with this local one:

```bash
grep '^STRIPE_PUBLISHABLE_KEY=' .env.local | tail -c 9
```

If the endings match, you're in the right place. If they don't, switch environments in the account picker (top left) until they do.

Then **Workbench → Webhooks** (`dashboard.stripe.com/webhooks`):

1. **Create an event destination**. Leave Holdfast's existing one alone.
2. Events from: **Your account**.
3. Payload style: **Snapshot**. Not Thin, which the dashboard recommends: Thin leaves out the object, and our handler reads the PaymentIntent's metadata from it.
4. API version: `2026-11-18.endive`, the one our client sends.
5. Events: `payment_intent.amount_capturable_updated`, `payment_intent.canceled`, `payment_intent.succeeded`, `payment_intent.payment_failed`.
6. Continue, destination type **Webhook endpoint**, URL `https://<domain>/api/stripe/webhook`.
7. On the destination's page, **Reveal** the signing secret (`whsec_…`). That is `STRIPE_WEBHOOK_SECRET`. It differs from Holdfast's, so don't reuse that one.

Stripe retries a failed test delivery only a few times over a few hours. A lost one costs only time: HoldKeeper and the sweep catch up.

### What sharing the environment means

- **Holds don't mix.** holdfast-ex lists and cancels only PaymentIntents carrying its own `holdfast_ex_bid_id` and `holdfast_ex_auction_id` metadata, and its webhook handler starts no auction for events without them. Holdfast's holds are left alone. Its events still reach our webhook, though, and each one nudges HoldKeeper to check again, which is another reason to keep load on one app at a time. In the Stripe dashboard you'll see both apps' payments in one list.
- **The request limit is shared.** The gate assumes most of a sandbox's request limit (about 20 a second of about 25). Run load, such as a storm or a drill, on only one app at a time. If both must run busy, lower the gate's `STRIPE_ACCOUNT_RATE` and the other gate settings first.
- **Test card:** `4242 4242 4242 4242`, any future date such as `12/34`, any three-digit CVC.

## 5. Alert rules, once

The Grafana stack and token are Holdfast's, and already in `.env.local`. The alert rules go in their own folder and contact point, filtered on `job="holdfast-ex"` (Q51). Fill in `ALERT_EMAIL=` in `.env.local`, then from the repository root:

```bash
set -a && source .env.local && set +a && mix run --no-start scripts/alerts.exs
```

The telemetry token is shared too, so revoking it cuts both apps' telemetry.

## 6. The app service

**Settings** on the app service:

| Setting | Value |
|---|---|
| Source branch | `main`, with **Wait for CI** on. CI runs on pushes to `main`, which Railway needs |
| Pre-deploy command | `/app/bin/holdfast_ex eval "HoldfastEx.Release.migrate()"` |
| Healthcheck path | `/healthz` |

Railway builds the `Dockerfile` by itself. These settings are set by hand and listed here: Railway has deprecated its `railway.json` file, and decisions-log Q49 records why none is kept.

**Variables:** on the app service's **Variables** tab, open the **RAW Editor** and paste the contents of `.env.railway` (without any quotes). Then add the three that only exist now:

| Variable | Value |
|---|---|
| `APP_ORIGIN` | `https://<domain>`, from step 2 |
| `DATABASE_URL` | a reference to the Postgres service's variable, `${{<service name>.DATABASE_URL}}`, with the Postgres service's name as Railway shows it. Use `DATABASE_URL`, the private one, not `DATABASE_PUBLIC_URL` |
| `STRIPE_WEBHOOK_SECRET` | the `whsec_…` from step 4 |

Railway stages variable changes. **Review and deploy** them, or nothing changes. Railway sets `PORT`. The image sets the rest.

## 7. After the first deploy

1. In the GitHub repository (Settings → Secrets and variables → Actions → Variables), set the **variable** `SMOKE_URL` to `https://<domain>`. The smoke workflow then runs after each successful deploy. Run it by hand too, from the repository root:

```bash
scripts/smoke.sh https://<domain>
```

2. Hold one event stream past Railway's fifteen-minute limit on a request. It should end, and a browser's `EventSource` then reconnects and resumes with `Last-Event-ID`:

```bash
STREAM_SECONDS=960 scripts/smoke.sh https://<domain>
```

3. By hand, in a browser: sign in with GitHub, save the test card, bid, and outbid yourself from a second account or let the auction end. In Stripe, under Payments, find the payments with holdfast-ex's metadata: one hold per bid, the outbid one canceled, the winner's captured. In Workbench → Webhooks, check that the deliveries to your new destination were answered `200`.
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

## Not confirmed
Dashboard steps were read against the vendors' docs on 2026-12-01, not tried. Still unconfirmed:
- How Railway creates a project from a repository and adds Postgres, and the exact labels of the source branch, healthcheck path and pre-deploy command fields.
- That the Stripe API version picker offers `2026-11-18.endive`. The value is the one in `lib/holdfast_ex/payments/stripe/client.ex`.
- That GitHub's OAuth app page still lets you add a second callback URL. GitHub's docs say up to ten.
- That Railway's RAW Editor takes `.env.railway` as pasted, including the `Authorization=Basic …` value with its space.
