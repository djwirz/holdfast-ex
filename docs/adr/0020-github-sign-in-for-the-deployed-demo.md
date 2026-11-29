# 20. Deployed, anyone can watch, and bidding needs GitHub sign-in

Date: 2026-11-29
Status: Accepted

## Context
v1 left real sign-in out (spec §2) and built the contract's dev sign-in, which takes any name. A public deploy needs a way in that is easy for a visitor and not an open door: each signed-in user can create a Stripe test Customer and place holds, and spends hosting. No money is at risk (test mode), and logins are never shown to others (aliases).

The page we serve offers two controls: a "Sign in with GitHub" link to `/api/auth/github` when `githubSignIn` is true, and a name field when `devSignIn` is true. It has no field for a passcode.

## Options considered
1. **Watch without signing in; bid with GitHub.** One click for anyone with an account, no password stored, and each bidder costs an attacker a real account. Someone without GitHub can only watch. It needs OAuth routes, an app registration and a client secret.
2. **Dev sign-in, any name, with rate limits.** Already built and the least friction, but a script can make users and Stripe Customers without end.
3. **Dev sign-in behind a passcode.** The page has no place to type one, so it would need a changed page or a second gate in front of it.

## Decision
Option 1.
- Auctions, snapshots and event streams stay open to anyone.
- Production offers GitHub sign-in and refuses to start with dev sign-in on. Local runs, tests and storms keep dev sign-in.
- Only the public profile is read: no scopes. The user row keeps GitHub's numeric id and login.

## Why
It is the least a visitor can be asked while still making abuse cost something, and it uses a control the page already has.

## Consequences
- Slice 6 adds the sign-in start and callback routes with a `state` check, and the user's GitHub id. It checks GitHub's current OAuth documentation, PKCE included, before building.
- Dan registers a GitHub OAuth app. Its secret lives in the host's secret store.
- A bidder also saves a Stripe test card, which the page explains.
- Rate limits per user and per address stay.
