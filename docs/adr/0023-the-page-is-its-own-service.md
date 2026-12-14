# 23. The page is holdfast-web's, run as its own service

Date: 2026-12-14
Status: Accepted

Supersedes the part of [ADR 0011](0011-reuse-the-contract-and-holdfasts-page.md) that builds the page from a pinned Holdfast commit and serves it from this node. Its choice of contract (spec §6), and of that page over one of our own or LiveView, stands.

## Context
The page moved to its own repo and image, [holdfast-web](https://github.com/djwirz/holdfast-web), which serves the built files with Caddy and forwards `/api/*` to whichever API it is in front of ([its ADR 0002](https://github.com/djwirz/holdfast-web/blob/main/docs/adr/0002-the-ui-is-its-own-repo-and-image.md)). Holdfast no longer holds a page to build: our pin can't move past that change while we build one from it. The live demo deploys from `main`, so it has to keep a page at every step.

## Options considered
1. **A holdfast-web service beside the node,** built from that repo's `main` in this Railway project, reaching the node over the private network.
2. **Keep serving the page from the node,** built from a pinned holdfast-web commit. One service, but a page change needs a pin bump and redeploys the node, and every auction server restarts for it.
3. **One UI deployment for both APIs,** reaching this one through its public domain. Every visitor would share the proxy's address, and so one sign-in limit.

## Decision
Option 1, in two steps.
- First, `.railway/railway.ts` declares the service and the node still serves its own page. The cutover is pointing `APP_ORIGIN` at the UI ([docs/deploy.md](../deploy.md)).
- Then, in a later change, the node stops building and serving a page. A browser's `GET` or `HEAD` outside `/api` gets a `302` to the same path on `APP_ORIGIN`, or a `404` when that origin is the node itself, so it can't redirect to itself.

CI runs the image, built at a pinned holdfast-web commit, in front of the release image and smoke-tests through it.

## Why
The browser still sees one origin, so the cookie, the origin check and the contract don't change, and there is no CORS. The node's deploys, which restart auction servers, stop following page changes. Redirecting keeps old links working.

## Consequences
- **A merge in holdfast-web changes this demo with no pull request here.** The pin covers CI only; the scheduled smoke run is what checks the deployed pairing.
- **UI down means no page,** though the node is healthy. After the second step there is no page to fall back to without reverting it.
- **The contract now has a client we don't pin in production.** An API addition deploys before the page that needs it.
- One more small service on the bill, inside the same limit (ADR 0021). The cost is a guess until it runs.
- The page's per-address limits depend on the UI passing the edge's `X-Real-IP` on, which is safe only behind an edge that overwrites a caller's copy.
- Holdfast is still where the shared Stripe fake and the k6 storm come from.
