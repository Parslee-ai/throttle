# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Throttle is a native macOS menu bar app that reads subscription usage limits for
Claude, Codex, and Antigravity accounts and shows them at a glance. Polling is
read-only against all three providers: it never sends a prompt and never spends
quota to learn quota. The one exception is spending a banked limit reset, which
happens only when the user clicks **Use reset** in the detail window and confirms.

Swift 6 language mode, SwiftUI, `MenuBarExtra`, macOS 14 minimum. Bundle
identifier `ai.parslee.throttle`, `LSUIElement` true, so there is no Dock icon
and no main window. There are no third-party dependencies and none may be added.

### Development identity

The Debug configuration builds `ai.parslee.throttle.dev`. `AppIdentity` derives
everything a copy keeps from the running bundle's identifier: the Keychain
service, the data folder under Application Support (`Throttle` for the release,
`Throttle Dev` otherwise), and the update cache. Only the exact release
identifier gets the release's locations; anything else is a development build.
Nothing else in `Sources/` may name these (`IdentityLiteralTests`).

- A development build keeps its own accounts, Keychain items and settings. It
  never reads, migrates or copies the release's store, so it can never rotate a
  real token out from under the installed app.
- A development build never registers or unregisters launch at login, and never
  checks for, downloads or installs an update. Both controls are disabled with
  the reason "Not available in a development build".
- The unit tests run inside the Debug app, so `AppIdentity.current` is the
  development identity there. A test that models the release passes
  `AppIdentity.release` explicitly, as `ModelHarness` does.

## Commands

```bash
scripts/build.sh            # Release build -> build/Throttle.app
scripts/test.sh             # xcodebuild test on platform=macOS
scripts/package.sh          # productbuild -> build/Throttle-<version>.pkg
scripts/release.sh <ver>    # tag, build, sign, notarize, staple, gh release
```

`scripts/release.sh` is the only release entry point. It pulls the Developer ID
identities and notary credentials from Azure Key Vault into a scratch keychain
that is deleted on exit, then publishes the `.pkg` to GitHub Releases. Signing
material never lands in the repo or in GitHub secrets.

All scripts are bash. No other scripting runtime is permitted under `scripts/`
or `.github/`. CI (`.github/workflows/ci.yml`) runs build and test only.

## Layout

```
Sources/Throttle/App/        @main entry point and app-level wiring
Sources/Throttle/Models/     Account, AccountStatus, UsageWindow, Provider, Redactor
Sources/Throttle/Providers/  UsageProvider protocol and one adapter per vendor
Sources/Throttle/Store/      Keychain wrapper and the non-secret account store
Sources/Throttle/Polling/    PollScheduler and backoff policy
Sources/Throttle/UI/         Menu bar label and detail window
Tests/ThrottleTests/         Unit tests
Tests/Fixtures/              Captured provider payloads, secrets redacted
```

Both targets use file-system-synchronized groups, so adding a Swift file to a
directory under `Sources/Throttle` or `Tests/ThrottleTests` puts it in the build
with no change to `Throttle.xcodeproj`. Do not hand-edit the pbxproj to add
sources.

## Provider adapter architecture

Every vendor difference lives behind one protocol, `UsageProvider`. An adapter
owns its endpoint, its headers, its payload shape, its lane naming, and its
token refresh mechanics. It hands back an `AccountStatus`, which is the only
shape the polling engine and the UI ever see.

Rules that hold this seam in place:

- Nothing under `UI/` may name a vendor, an endpoint, or a payload key. The UI
  reads `Account`, `AccountStatus`, `UsageWindow`, and `Provider` only.
- Window labels are derived from the reported window length, never hardcoded.
  Providers have switched individual lanes off with no warning, and a hardcoded
  lane name turns that into a crash or a blank row.
- Model-scoped windows take their label from the payload's own display name.
  Never hardcode a model name.
- A provider can leave a retired window in its payload. Anthropic's `session`
  entry (legacy shape: `five_hour`) is suppressed by default, whatever its
  percent or reset. Only a per-account provider profile deriving `team 5x`
  admits a valid reported 5-hour window in either shape. Max 5x/20x, other
  plans and unavailable profiles stay suppressed; weekly windows still work
  when the bounded profile lookup fails. This policy lives in the adapter
  and parser, never the UI. Synthetic profile tests are not live entitlement
  evidence.
- Adding another provider means a new case on `Provider`, a registry entry in
  `ProviderRegistry`, and an adapter under `Providers/`. If it needs anything
  in `UI/` or `App/`, the seam has leaked.

### Banked resets

Spending a banked reset goes through the same seam: `UsageProvider.useReset`,
whose default means "not supported". The adapter owns the reset endpoint and
maps the provider's answer onto `ResetOutcome`; the reset paths may appear only
in each provider's endpoints file and adapter (`ForbiddenEndpointTests`).
`PollScheduler.useReset` is the only caller, and only the confirmed click in
the detail window reaches it; no poll, timer, wake, or launch does.

- **Kinds.** An account may hold more than one kind of reset (a full reset, a
  refill for one model). The user picks one, and the choice crosses the seam
  as a provider-neutral `ResetKind.Key`; the adapter resolves it to one of its
  own grants at the click and never spends another kind in its place.
- **Client name.** Claude account requests (usage, profile, reset) identify as
  the Claude Code CLI (`AnthropicEndpoints.accountUserAgent`), because the
  provider reports banked resets to that client only. Antigravity account
  requests identify as `antigravity/2.0.0 (throttle)`
  (`AntigravityEndpoints.accountUserAgent`). Both are undocumented and may stop
  working. OAuth token exchanges keep Throttle's own name.
- **No read inside a spend.** The adapter never reads usage to spend. With no
  reading this launch it sends nothing and answers `needsFreshReading`, and
  the scheduler reads the account through its normal path.
- **Idempotency key.** Every attempt carries an `attemptID`. A resend after a
  forced refresh, and a user retry after a couldn't-reach result, reuse it, so a
  reset that went through is never spent twice. For a provider with a
  `resetRetryWindow` (Claude and Antigravity: ten minutes from the first send),
  an unanswered attempt can be retried only inside it; past it, or once a retry
  is refused, nothing is offered until a later reading succeeds.
- **One reset per account at a time.** A second attempt while one runs sends
  nothing. Each send is bounded by `PollScheduler.resetTimeout`.
- **Auth.** The credential comes from the poller's resolver. A 401 forces one
  serialized refresh and one resend; a second 401 flips the account to
  `needsLogin` and keeps the row. A 429 on the reset never moves the poll
  backoff.
- **The re-read.** After a spend, or an answer that means the count is out of
  date, the scheduler reads that one account's usage once, through the normal
  fetch path, and only when neither the account nor its provider is under a
  backoff horizon. Otherwise the row keeps its last good reading with its age.
  The numbers shown are always the provider's; nothing subtracts a credit
  locally.

## Token handling

Tokens are the part of this app that can hurt a user, so the rules are strict.

- **Keychain only.** Access tokens, refresh tokens, expiry, and the provider
  account id live in the Keychain under service `ai.parslee.throttle` (a
  development build uses its own service), keyed by the account UUID. They
  never go in a plist, in `accounts.json`, in UserDefaults, in a log, or in a
  crash report. `Account` is the non-secret record and a unit test fails the
  build if a token-shaped key appears in it.
- **One store, never two.** Throttle owns its own login and its own Keychain
  items. It does not read or write another app's credentials outside the
  explicit, user-initiated import, which copies once and never writes back. Two
  stores racing on a token rotation is what bricks accounts.
- **Refresh is serialized per account.** Two concurrent fetches for one account
  must produce exactly one refresh request.
- **A refresh in flight is never cancelled.** The refresh task ignores the poll
  cycle's cancellation. A half-applied rotation invalidates the refresh token
  and locks the user out of an account that was working a second earlier.
- **Write the rotated pair back before anything else uses it.**
- **A failed refresh flips the account to `needsLogin` and keeps the row.** It
  never deletes the account and never shows stale numbers as if they were live.
- **Everything user-visible passes through `Redactor`.** Error strings can echo
  a request, and a request carries a bearer token. Reset messages are also
  flattened to one line and capped at 300 characters.
- **Reset ids stay out of storage.** A reset's attempt id, request id, grant
  id, credit id or organization id never goes in `accounts.json`,
  UserDefaults, the status cache, or a log line, the diagnostics log included.
  The kind key is not an id and is stored with the row's counts.

## Polling cadence

Five minutes per account by default, configurable but never under 60 seconds.
Requests to one provider are staggered. A 429 or 5xx arms exponential backoff
that honors `Retry-After`, up to 60 minutes; the Claude usage endpoint has been
seen returning a one-hour `Retry-After` after a single call following a quiet
period, so last-good data is always served with its age rather than refetched
aggressively. Poll cycles are single-flight: a cycle that starts while one is
running is skipped, not queued.

The menu bar rotation timer reads cached data only. It must never trigger a
network request, and a test asserts that.

Polling only reads. No poll cycle, timer tick, wake, launch, or Refresh ever
spends a reset; a reset is spent only on an explicit, confirmed click, and its
one follow-up read honors the same backoff horizons as a cycle.

## Repo hygiene

This repository is public. Nothing operator-specific belongs in it: no account
email, no account id, no token, no personal home path, no screenshot of a real
account. Accounts are added at runtime through the app, always.

Two rules for tests, both learned the hard way:

- **No token-shaped literal in a test.** Build fake tokens with
  `Tests/ThrottleTests/FakeToken.swift`, which assembles them at run time. A
  literal that looks like a real key trips secret scanners on this public
  repository and can block a push.
- **No test host left running.** The Debug build has its own identity and its
  own store, so a leftover host no longer reads real accounts, but it still holds a
  menu bar item and memory. After a test run, check that no
  `build/DerivedData/.../Throttle.app` process is still alive, and stop it.
