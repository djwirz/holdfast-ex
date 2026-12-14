# holdfast-ex: case study

An auction service where a bid counts only once a Stripe test-mode authorization hold covers it. Each auction is one supervised Elixir process that decides its bids and rebuilds itself from an append-only event log. This page is the story of how it was built and what went wrong along the way. The design is in [spec.md](spec.md) and the [ADRs](adr/); the decisions, settled and open, are in [decisions-log.md](decisions-log.md).

## What it set out to prove
Three things (spec §1): every accepted bid is covered by a hold, a crash at any step loses nothing and leaks nothing, and it is live and watched. Elixir and OTP were new ground, so each slice explains the OTP idea behind each new piece in its pull request.

## How it was built
In seven slices, one pull request each, spec and ADRs first, and an eighth that moved the page to its own service after Holdfast went API only (the plan is [plan.md](plan.md)). Built with Claude Code: each slice was planned and approved before any code, and the merged pull requests are the record of the work.

## What went wrong
The mistakes found, in the order they were found. The same few causes come back: a check that couldn't fail, an assumption about a service nobody had tried, and a setting that reported success without taking effect.

- **A property test that ran a tenth of what it claimed.** The options of the property tests sat in a module attribute, which the library reads as a filter, so the run count was ignored. Everything passed. Coverage counts that were too low gave it away, and the test now asserts the number of runs it did.
- **Stubbed tests that agreed with the wrong request.** Payments were first checked against stubs that asserted what was sent, so a parameter Stripe refuses at the pinned API version passed every test. Only a real run in test mode showed it, and the suite against Stripe's test mode is now run by hand before payment-touching merges (`scripts/stripe-live.sh`).
- **A hot spot in the supervision tree.** The metrics process was first placed where its crashing would have restarted the whole application. It moved to a place where it can fail alone.
- **Shared infrastructure assumed to be private.** The alert queries and setup guide first assumed a Grafana stack of the project's own; the stack is shared with another project, so the queries would have picked up its metrics. Every query is filtered on `job="holdfast-ex"` now.
- **Metrics that never arrived.** From its first deploy, the node's metric exports were all rejected by Grafana (`invalid temporality and type combination`). This SDK reports counters and histograms as deltas and Grafana Cloud takes only cumulative. The unit tests used a test exporter, which accepts anything, so nothing before the deploy could have caught it; the exporter's log line was the only sign. The fix is one setting on the metric reader (decisions log Q56). Since then a scheduled smoke run asks Grafana whether fresh metrics and histograms from the node are there.
- **A secret that held the command.** The token for deploying from CI was stored by pasting the command that sets it, not the token. The deploy workflow's own check (length, prefix, whitespace; never the value) found it in one run.
- **Auto-deploy that never fired.** Railway's own deploy-on-push didn't start after two merges that had passed CI, and its configuration reported the setting applied while still listing it as pending. Deploys now run from CI after CI passes, wait for the deployment to be healthy and smoke-test it (`.github/workflows/deploy.yml`).
- **A configuration change that redeployed with no build.** Applying the Railway configuration once started a deployment that had nothing to build and failed. The running node was untouched, but it is a reminder that "apply" can act.

## What it shows
The four Grafana alerts were each fired once on purpose ([runbook](runbook.md#drills)), a bid's trace across two nodes is in the README, and the invariants are checked from the log after every storm, with a node killed or the nodes split. It is a correctness exercise: the throughput numbers are in words, and nothing here is a comparison with any other system.
