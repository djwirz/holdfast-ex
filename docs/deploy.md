# Deploying the demo

One node, the UI service in front of it (ADR 0023) and Postgres on Railway (ADR 0021), traces and metrics to Grafana Cloud (ADR 0022), Stripe test mode only. The demo shares Holdfast's Stripe test environment, GitHub OAuth app and Grafana stack (decisions-log Q53), so most of the values already exist. This project's deploy is done; the steps are kept for doing it again, with a short list of things only you can make. Secrets go into Railway's variables or your git-ignored `.env.*` files, never into the repo, chat, logs or PR text.

## What is already done

Two git-ignored files in the repository folder hold everything that came from Holdfast, filled in from its `.env.local` without printing any value:

- **`.env.railway`**: the variables for the Railway app service, set on the service by a command (step 5). It is not a shell file: don't `source` it, because the OTLP header contains a space.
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
| 1 | Railway project, Postgres, and a public domain | The domain is new | `APP_ORIGIN`, and the `DATABASE_URL` reference (both Railway variables) |
| 2 | holdfast-ex's callback URL on Holdfast's GitHub OAuth app | The app only accepts callbacks it lists | nothing new; the app's id and secret are already in `.env.railway` |
| 3 | holdfast-ex's own Stripe webhook destination | A webhook belongs to one URL, so it has its own signing secret | `STRIPE_WEBHOOK_SECRET` (Railway variable) |
| 4 | The alert rules | Only you know where alerts should go | applied 2026-12-01; run again only after changing `ops/alerts.json` |
| 5 | The app service settings and variables | The settings are in `.railway/railway.ts` and the variables in `.env.railway`; two commands apply them | the deploy (commands already run for this project) |
| 6 | `SMOKE_URL` | Same address as `APP_ORIGIN` | a GitHub Actions **variable**, set with one `gh` command (already done for this domain) |
| 7 | `GRAFANA_URL` (variable), `GRAFANA_READ_TOKEN` (secret) | Holdfast's stack address, and the token of a Viewer service account made for CI. The scheduled smoke run uses them to check that metrics arrive (`scripts/metrics-check.sh`). Skipped with a warning while unset | `gh variable set GRAFANA_URL`, `gh secret set GRAFANA_READ_TOKEN` |

## 1. Railway project, Postgres and domain

1. Create a project from this GitHub repository (connect the repo as the source). Add **Postgres** to the project.
2. On the app service, **Settings → Networking → Public Networking → Generate Domain**. `https://<domain>`, with no trailing slash, is `APP_ORIGIN`. You'll add it in step 5.

Until step 5's variables are set, the first build deploys nothing usable. That is expected.

## 2. Add the callback URL to Holdfast's GitHub OAuth app

GitHub → your profile picture → **Settings → Developer settings → OAuth Apps**, open the app whose client ID is in `.env.railway`. Under **Authorization callback URL**, add a second URL, `https://<domain>/api/auth/github/callback`, and save. GitHub allows several. Leave Holdfast's own URL and the homepage as they are.

The app's client secret is shared now, so rotating it breaks both apps.

## 3. holdfast-ex's own Stripe webhook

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

## 4. Alert rules

Already applied. The Grafana stack and token are Holdfast's, and in `.env.local` with `ALERT_EMAIL`. The rules live in their own folder and contact point, filtered on `job="holdfast-ex"` (Q51). The "Orphaned holds" rule alerts on missing data, so it emails until the node is up. To apply them again after changing `ops/alerts.json`, from the repository root:

```bash
set -a && source .env.local && set +a && mix run --no-start scripts/alerts.exs
```

The telemetry token is shared too, so revoking it cuts both apps' telemetry.

## 5. The app service

Both parts are commands, not dashboard clicks (decisions-log Q55). They use Railway's CLI, run through `npx` on Node 26 so nothing is installed globally (`brew install railway` builds from source and is slow):

```bash
rw() { fnm exec --using 26 npx -y @railway/cli "$@"; }
rw login                                   # approve the code in your browser, once
rw link --project welcoming-growth --service holdfast-ex
fnm exec --using 26 npm install railway --no-save --no-package-lock   # the SDK the config file imports; git-ignored
```

**Settings** are in [`.railway/railway.ts`](../.railway/railway.ts): the source branch `main` with Wait for CI on (`checkSuites`), the `Dockerfile` as the builder, the pre-deploy migration, and the healthcheck path `/healthz`. Preview, then apply:

```bash
rw config plan     # read only: what would change
rw config apply --yes
```

Variables are deliberately not in that file (it would hold secrets), so the file leaves them alone.

**Variables** come from `.env.railway`, one command, which sets them without starting a deploy. `APP_ORIGIN`, `STRIPE_WEBHOOK_SECRET` and the `DATABASE_URL` reference (`${{Postgres.DATABASE_URL}}`, the private one, not `DATABASE_PUBLIC_URL`) are already in that file:

```bash
args=(); while IFS= read -r line; do [ -n "$line" ] && args+=("$line"); done < .env.railway
rw variable set "${args[@]}" --skip-deploys
```

Railway sets `PORT`. The image sets the rest. Check the **Variables** tab once that `OTEL_EXPORTER_OTLP_HEADERS` starts `Authorization=Basic ` and `DATABASE_URL` shows as a reference to Postgres.

## 6. After the first deploy

1. Set the repository variable `SMOKE_URL` (already done for this domain), so the smoke workflow runs after each successful deploy, and every half hour on a schedule (Railway has not been seen to send GitHub deployment events, so the schedule is what runs it in practice; a failed run emails the repository owner):

```bash
gh variable set SMOKE_URL --body "https://<domain>" --repo djwirz/holdfast-ex
```

Run the smoke check by hand too, from the repository root. It expects the page at the address it is given, so on a new project do [the UI service](#the-ui-service) first, then give it the UI's address and the node's:

```bash
API_URL=<node> scripts/smoke.sh <ui>
```

2. Hold one event stream past Railway's fifteen-minute limit on a request. It should end, and a browser's `EventSource` then reconnects and resumes with `Last-Event-ID`:

```bash
STREAM_SECONDS=960 API_URL=<node> scripts/smoke.sh <ui>
```

3. By hand, in a browser: sign in with GitHub, save the test card, bid, and outbid yourself from a second account or let the auction end. In Stripe, under Payments, find the payments with holdfast-ex's metadata: one hold per bid, the outbid one canceled, the winner's captured. In Workbench → Webhooks, check that the deliveries to your new destination were answered `200`.
4. If Hobby offers them, turn on daily backups on the Postgres volume.

## The UI service

[holdfast-web](https://github.com/djwirz/holdfast-web) serves the page and forwards `/api/*` to the node over the private network (ADR 0023). It is declared in `.railway/railway.ts`; merging that creates nothing, the steps below do. It is one more small service on the bill, so it is yours to start. It was created and cut over on 2026-12-14, and the demo's address is https://holdfast-web-production-aa99a8ad.up.railway.app. The node serves no page. The steps are kept for doing it again; on a new project, `APP_ORIGIN` in the sections above ends up as the UI's origin, while the webhook and `SMOKE_API_URL` stay on the node's.

Run these from a linked checkout of `main`, with `rw` as in step 5. `<node>` is the node's public origin, `<ui>` the new one.

### Create it
1. In GitHub → Settings → Applications → Railway → Configure, check the app can access `djwirz/holdfast-web`.
2. Preview. On 2026-12-14 this showed `1 to add, 1 to change, 0 to destroy`. The add is `holdfast-web`. The change is `source.checkSuites` on `holdfast-ex`, pending since the first apply (see "Not confirmed"). Stop on anything else, and on any destroy. If that change makes Railway's own deploy-on-push start working, a merge deploys twice: remove one (Q57):

```bash
rw config plan
```

3. Apply it. The first deploy is expected to fail its health check, since it has no `API_HOST` yet:

```bash
rw config apply
```

4. The node must listen on a fixed port for the private network. Check its deploy log shows it listening on 8080 (if it shows another, use that number for `API_PORT` below, and pin that), then pin it:

```bash
rw variable set PORT=8080 --service holdfast-ex
```

5. Set the UI's variables (none is a secret), which redeploys it, and give it a domain:

```bash
rw variable set 'API_HOST=${{holdfast-ex.RAILWAY_PRIVATE_DOMAIN}}' API_PORT=8080 PORT=8080 RAILWAY_DEPLOYMENT_DRAINING_SECONDS=10 --service holdfast-web
```

```bash
rw domain --service holdfast-web --port 8080
```

6. Check the proxy, the stream and the private network before switching anything. Writes go through with the node's own origin, so the whole smoke run passes:

```bash
ORIGIN=<node> API_URL=<node> scripts/smoke.sh <ui>
```

### Cut over
1. In the GitHub OAuth app, add `<ui>/api/auth/github/callback`. Keep the others: the app is shared with Holdfast.
2. Point `APP_ORIGIN` at the UI, which redeploys the node, and move the smoke run with it:

```bash
rw variable set 'APP_ORIGIN=https://${{holdfast-web.RAILWAY_PUBLIC_DOMAIN}}' --service holdfast-ex
```

```bash
gh variable set SMOKE_API_URL --body "<node>" --repo djwirz/holdfast-ex
```

```bash
gh variable set SMOKE_URL --body "<ui>" --repo djwirz/holdfast-ex
```

3. Run `API_URL=<node> scripts/smoke.sh <ui>`, then in a browser sign in on the UI, save the test card and bid. Everyone signs in again, since cookies belong to one origin. The Stripe webhook stays on the node's domain.

**Rolling back:** the node has no page to fall back to. For a bad UI release, see below. To go back to one service, first revert the change that removed the page, then point `APP_ORIGIN`, `SMOKE_URL` and the GitHub callback at the node's origin again and delete `SMOKE_API_URL`.

**A UI release** deploys from holdfast-web's `main`. A merge there hasn't always started a deploy, and our deploy workflow can't see that repository, so look after the first one and deploy by hand if needed:

```bash
rw redeploy --service holdfast-web --from-source
```

For a bad UI release, redeploy an earlier deployment of `holdfast-web` in Railway.

## Operating it
- **Logs:** Railway → the app service → the deploy → Logs. One JSON object a line.
- **Alerts:** [runbook.md](runbook.md).
- **Migrations** run before each deploy. If one fails the deploy stops and the previous one keeps serving.
- **Roll back:** Railway → Deployments → an earlier one → Redeploy. A migration isn't undone, so migrations should keep the previous code working.
- **A redeploy** runs the old and new node together for a moment, unclustered. The sequence constraint is what makes that safe (ADR 0005).
- **Over budget:** the email arrives first. At the hard limit Railway stops the services.

## While the project is on ice
Put on ice on 2026-12-14. The demo stays up, and these keep running without anyone:

- **Cost.** Railway bills the node, the UI and Postgres, under the $10 hard limit (ADR 0021).
- **The scheduled smoke run** emails the repository owner when it fails. GitHub turns off the schedules of a public repository after 60 days without activity, after which nothing checks the demo from outside; the Grafana alerts still run.
- **Dependabot** opens pull requests monthly. Merging one deploys the node.
- **Advisories.** Nothing watches for them on locked packages (decisions log, Q62). `mix hex.audit` by hand is the check.

## Trying the image locally
Builds it, starts it as production would against a throwaway Postgres, and smoke-tests it, directly and through holdfast-web's image (`scripts/ui-image.sh`). The building fetches sources and base images; the running containers send nothing out:

```bash
scripts/image-smoke.sh
```

## The scheduled smoke run
Looked into on 2026-12-05, after three scheduled runs failed (2026-12-02 about 17:00 UTC, 12-03 about 18:44, 12-04 about 09:53) and the next ones passed.

**What the logs show**
- Every `scripts/smoke.sh` check passed in all three failed runs, endpoint by endpoint, including the health check, the auction list and the event stream. The run failed in the next step, "Metrics reach Grafana": `curl: (22) The requested URL returned error: 503`, about half a second into the step. That curl calls the Grafana stack's API (`scripts/metrics-check.sh`), not the node. So the 503 is Grafana's (or something in front of it), and the node was answering in the same seconds.
- Railway kept no restart to blame. `railway deployment list` shows one live deployment since 2026-12-02 15:51 (-06:00), and the node's retained logs, from that start to now, hold a single container start, no shutdown, crash or out-of-memory line. The 12-03 and 12-04 failures fall inside that window. The 12-02 failure (about 11:00 -06:00) is before it, in the previous deployment, whose logs are gone, but its node checks passed too.
- The scheduled runs do not come every 30 minutes. In four days GitHub started 7 scheduled runs (gaps of 7 to 26 hours between them), at times well off the `:07` and `:37` marks. GitHub is known to delay and drop scheduled runs under load, and a cron of `*/30` does not change that. 3 of 7 is therefore a rate over very few runs.

**Not seen, and so not known**
- Which of the two Grafana calls drew the 503: `curl -fsS` prints no address. [unverified] It was the first call in each, going by the half-second.
- Why Grafana answered 503. [unverified] A brief outage or a rate limit on the free stack are guesses. Grafana's status history was not checked.
- Why GitHub runs the schedule so seldom. [unverified] Load-based delay is the usual explanation.
- The earlier "Railway restart or cold start" guess is not supported: nothing restarted, and Railway keeps the node running.

**Chosen**
- `scripts/metrics-check.sh` now retries each Grafana call (`--retry 3 --retry-delay 5`; curl treats 408, 429, 500, 502, 503 and 504 as transient). A real outage still fails the run after about 15 seconds. Nothing else changes: a retry on the node checks is not needed, since they never failed.
- The schedule stays at every 30 minutes. It already runs about three times a day, relaxing it would only make that rarer, and a run costs nothing on a public repository. The comment in `smoke.yml` and the line in section 6 say "every half hour", which is the request, not what arrives.
- If the failures continue after the retry, the next step is to log the Grafana address's path on failure, then ask Grafana's status page, not to loosen the check.

## Not confirmed
Dashboard steps were read against the vendors' docs on 2026-12-01, not tried. Still unconfirmed:
- That the `source.checkSuites` setting (Wait for CI) took effect. `rw config apply` reported success, but a later `rw config plan` still listed it as a pending change, and the service showed a waiting deployment. Look at Railway's service settings once, and at the deploy.
- That Railway deploys `main` by itself. It did not on 2026-12-01 (PR 17 and PR 18 each passed CI and no deployment started; `rw config plan` still lists `source.checkSuites` as pending), so `.github/workflows/deploy.yml` deploys the commit CI passed, using the repository secret `RAILWAY_TOKEN` (a project token for production), and waits for it. If Railway's own trigger works after all, two deploys happen per merge; remove one.
- That the Stripe API version picker offers `2026-11-18.endive`. The value is the one in `lib/holdfast_ex/payments/stripe/client.ex`.
- That GitHub's OAuth app page still lets you add a second callback URL. GitHub's docs say up to ten.
- That `rw variable set` stored the `Authorization=Basic …` value (with its space) and the `${{Postgres.DATABASE_URL}}` reference as written. The values were not read back.
