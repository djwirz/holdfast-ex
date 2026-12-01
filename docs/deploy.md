# Deploying the demo

One node and Postgres on Railway (ADR 0021), traces and metrics to Grafana Cloud (ADR 0022), Stripe test mode only. Every step that needs an account or a secret is done by a person. Secrets go into Railway's variables or your git-ignored `.env.local`, never into the repo, chat, logs or PR text.

## The order

Some steps need a value from an earlier one (the GitHub app and the Stripe webhook both need the Railway domain), so do them in this order:

1. [Budget](#1-the-budget): the Railway limit and alert. Nothing deploys before it.
2. [Railway project and domain](#2-railway-project-and-domain).
3. [GitHub OAuth app](#3-github-oauth-app).
4. [Stripe test environment](#4-stripe-a-test-environment-of-its-own) and its webhook.
5. [Grafana Cloud](#5-grafana-cloud): the telemetry token, then the alert rules.
6. [The app service](#6-the-app-service): settings and variables. The deploy happens here.
7. [After the first deploy](#7-after-the-first-deploy).

## Everything you'll collect

Each value, what it is for, where it comes from, and where it goes. "Railway" means a variable on the app service (step 6). Nothing here is ever committed.

| Value | What it's for | Where it comes from | Where it goes |
|---|---|---|---|
| `APP_ORIGIN` | The app's public address, which must be `https`. Origin checks and the GitHub callback URL use it | Step 2: `https://` plus the generated domain, no trailing slash | Railway |
| `DATABASE_URL` | The database | Step 2: a reference to the Postgres service's private `DATABASE_URL` | Railway |
| `ALIAS_KEY` | Turns a user into a bidder alias. 32 characters or more. Changing it renames every bidder | You make it: `openssl rand -base64 48` | Railway |
| `GITHUB_CLIENT_ID` | GitHub sign-in (ADR 0020) | Step 3: the OAuth app's page | Railway |
| `GITHUB_CLIENT_SECRET` | The same | Step 3: generated on that page | Railway |
| `STRIPE_SECRET_KEY` (`sk_test_…`) | The server creates, captures and cancels holds | Step 4: API keys page of holdfast-ex's own Stripe environment | Railway |
| `STRIPE_PUBLISHABLE_KEY` (`pk_test_…`) | The page uses it to collect a card | Step 4: the same page | Railway |
| `STRIPE_WEBHOOK_SECRET` (`whsec_…`) | Checks that webhook calls come from Stripe. Unset, the webhook route is a 404 | Step 4: the webhook's page | Railway |
| `OTEL_EXPORTER_OTLP_ENDPOINT` | Where traces and metrics are sent | Step 5: the stack's OpenTelemetry page | Railway |
| `OTEL_EXPORTER_OTLP_HEADERS` | The token that goes with it, as `Authorization=Basic …` with a plain space | Step 5: the same page | Railway |
| `GRAFANA_URL`, `GRAFANA_TOKEN`, `ALERT_EMAIL` | Only for `scripts/alerts.exs`, once. The token is an Editor service account's | Step 5 | Your shell only. Delete the token afterwards |
| `SMOKE_URL` | The address the smoke workflow checks | Step 7: the same `https://` address as `APP_ORIGIN` | A GitHub Actions **variable** (not a secret) |

Fixed values, the same for everyone. Also Railway variables:

| Variable | Value | Why |
|---|---|---|
| `CLIENT_IP_HEADER` | `x-real-ip` | Railway's proxy puts the caller's address there, and the per-address rate limits count by it |
| `DEMO_AUCTIONS` | `1` | Keeps a demo auction open |
| `DEPLOYMENT_ENVIRONMENT` | `production` | Labels what is sent to Grafana |
| `RAILWAY_DEPLOYMENT_DRAINING_SECONDS` | `10` | Time to finish requests when a deploy replaces the node |

Railway sets `PORT`. The image sets the rest. A production node refuses to start with dev sign-in on, an origin that isn't `https`, anything but Stripe test keys, no GitHub app, or an alias key under 32 characters.

## 1. The budget

Railway's usage limits are **per workspace**, so everything in the workspace counts against one limit, and reaching it stops all of it. Decide the workspace first, looking at what already runs there.

1. Open the workspace's **Usage** page (use the account switcher at the top left to pick the workspace). You need to be its admin.
2. **Set Usage Limits**: a **Custom email alert** below the limit, and a **Hard limit** of $10, which is the smallest Railway allows. These are set for Compute Usage. A different limit needs a new ADR.
3. Nothing is deployed until both exist.

## 2. Railway project and domain

1. Create a project from this GitHub repository (connect the repo as the source). Add **Postgres** to the project.
2. On the app service, **Settings → Networking → Public Networking → Generate Domain**. `https://<domain>` is `APP_ORIGIN`.

Until step 6's variables are set, the first build deploys nothing usable. That is expected.

## 3. GitHub OAuth app

GitHub → your profile picture → **Settings → Developer settings → OAuth Apps → New OAuth App** (the first time, the button says Register a new application).

| Field | Value |
|---|---|
| Application name | anything, for example `holdfast-ex demo` |
| Homepage URL | `https://<domain>` |
| Authorization callback URL | `https://<domain>/api/auth/github/callback` |
| Enable Device Flow | leave off |

Then **Register application**. On the app's page, copy the **Client ID**, and generate a **client secret** and copy it. Those are `GITHUB_CLIENT_ID` and `GITHUB_CLIENT_SECRET`. Only you can do this: the secret belongs to your GitHub account.

## 4. Stripe: a test environment of its own

**What the app needs from Stripe, and why.** For each bid it places an authorization hold on a test card: money reserved, not taken. Three values make that work:

- the **secret key** (`sk_test_…`), so the server can create, capture and cancel holds;
- the **publishable key** (`pk_test_…`), so the page can collect a card;
- the **webhook signing secret** (`whsec_…`), so the server can trust the messages Stripe sends about holds.

The app refuses anything but `sk_test_` and `pk_test_` keys, so nothing here can touch real money. Test mode is also the only mode this project uses.

**Use an environment only holdfast-ex uses.** In a shared one each app lists the other's holds and receives its webhooks, they draw on the same request limit (our gate assumes most of it), and the other app has to be trusted to leave our holds alone.

### Get into the environment

1. Open the Stripe Dashboard and the **account picker** (top left). A new account starts in a sandbox, and **Sandboxes** in the picker lists them. Every account also has an older **legacy test mode**.
2. Look in each one you might use for the other app's PaymentIntents (Payments in the dashboard). Take one that has none.
3. If every one is in use, create a new sandbox (**Create**, top right of the Sandboxes page). If Stripe won't allow another, make a second Stripe account instead (account picker → New account). The old version of this guide said extra sandboxes need an activated live account. Stripe's current docs don't say so, and this hasn't been tried.
4. **Switch into it and stay there** for the rest of this step.
5. Check you are in it: the dashboard shows the sandbox's name in the account picker, and the keys you copy next start with `pk_test_` and `sk_test_`. If a key starts with `_live_`, stop: you are in live mode.

### Copy the keys

On the **API keys** page (`dashboard.stripe.com/apikeys`) copy:

- the publishable key, `pk_test_…`, as `STRIPE_PUBLISHABLE_KEY`;
- the secret key, `sk_test_…`, as `STRIPE_SECRET_KEY`. In a sandbox it can be revealed at any time.

Check that both come from this environment and differ from the other app's.

### Create the webhook

**Workbench → Webhooks** (`dashboard.stripe.com/webhooks`), then:

1. **Create an event destination**.
2. Events from: **Your account**.
3. Payload style: **Snapshot**. Not Thin, which the dashboard recommends: Thin leaves out the object, and our handler reads the PaymentIntent's metadata from it.
4. API version: `2026-11-18.endive`, the one our client sends.
5. Events: `payment_intent.amount_capturable_updated`, `payment_intent.canceled`, `payment_intent.succeeded`, `payment_intent.payment_failed`.
6. Continue, destination type **Webhook endpoint**, URL `https://<domain>/api/stripe/webhook`.
7. On the destination's page, **Reveal** the signing secret (`whsec_…`). That is `STRIPE_WEBHOOK_SECRET`.

Stripe retries a failed test delivery only a few times over a few hours. A lost one costs only time: HoldKeeper and the sweep catch up.

### Test card, for step 7

`4242 4242 4242 4242`, any future date such as `12/34`, any three-digit CVC, any postcode.

## 5. Grafana Cloud

The free tier is enough. A stack another project already uses is fine: everything here carries the job `holdfast-ex`, and the alert rules go in their own folder. The free limits are shared between them, so look at the stack's usage first.

**Telemetry token.** Sign in to the Grafana Cloud portal, launch the stack, and on its **OpenTelemetry** tile click **Configure**. Generate a token for holdfast-ex only, so it can be revoked on its own. The page gives you the endpoint and the headers:

- `OTEL_EXPORTER_OTLP_ENDPOINT`: the endpoint as shown (it looks like `https://otlp-gateway-<region>.grafana.net/otlp`; the app adds the rest).
- `OTEL_EXPORTER_OTLP_HEADERS`: the page may show `Authorization=Basic%20…`. Write it with a plain space: `Authorization=Basic …`.

Use the token that page generates. Don't use the Editor service account below for this: Grafana says to use access policies for sending telemetry.

**Alert rules, once.**

1. In the stack's Grafana, **Administration → Users and access → Service accounts → Add service account**, role **Editor**, then **Add service account token** and generate it. That role can change the whole stack, so delete the token once the rules are applied.
2. With `GRAFANA_URL` (your stack's address, as in the browser), `GRAFANA_TOKEN` and `ALERT_EMAIL` in your shell, from the repository root:

```bash
mix run --no-start scripts/alerts.exs
```

## 6. The app service

**Settings** on the app service:

| Setting | Value |
|---|---|
| Source branch | `main`, with **Wait for CI** on. CI runs on pushes to `main`, which Railway needs |
| Pre-deploy command | `/app/bin/holdfast_ex eval "HoldfastEx.Release.migrate()"` |
| Healthcheck path | `/healthz` |

Railway builds the `Dockerfile` by itself. These settings are set by hand and listed here: Railway has deprecated its `railway.json` file, and decisions-log Q49 records why none is kept.

**Variables:** add every row of [Everything you'll collect](#everything-youll-collect) that says Railway, plus the fixed values. For `DATABASE_URL`, use a reference to the Postgres service's variable, `${{<service name>.DATABASE_URL}}`, with the Postgres service's name as Railway shows it. Use `DATABASE_URL`, the private one, not `DATABASE_PUBLIC_URL`.

Railway stages variable changes. **Review and deploy** them, or nothing changes.

## 7. After the first deploy

1. In the GitHub repository (Settings → Secrets and variables → Actions → Variables), set the **variable** `SMOKE_URL` to `https://<domain>`. The smoke workflow then runs after each successful deploy. Run it by hand too, from the repository root:

```bash
scripts/smoke.sh https://<domain>
```

2. Hold one event stream past Railway's fifteen-minute limit on a request. It should end, and a browser's `EventSource` then reconnects and resumes with `Last-Event-ID`:

```bash
STREAM_SECONDS=960 scripts/smoke.sh https://<domain>
```

3. By hand, in a browser: sign in with GitHub, save the test card, bid, and outbid yourself from a second account or let the auction end. In holdfast-ex's Stripe environment, under Payments, check one hold per bid, the outbid one canceled, the winner's captured, and in Workbench → Webhooks that the deliveries were answered `200`.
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

## Not confirmed against the vendors' docs
Checked on 2026-12-01 against the official pages, except these, which are from the earlier guide or memory and worth a glance as you go:
- How Railway creates a project from a repository and adds Postgres, and the exact labels of the source branch, healthcheck path and pre-deploy command fields.
- Whether Stripe lets a non-activated account create a second sandbox, and what shows that you are in one.
- How GitHub generates and shows the OAuth client secret.
- The form of your Grafana stack's address, and whether the Configure page's token is an access-policy token.
- That the dashboard's API version picker offers `2026-11-18.endive`. The value is the one in `lib/holdfast_ex/payments/stripe/client.ex`.
