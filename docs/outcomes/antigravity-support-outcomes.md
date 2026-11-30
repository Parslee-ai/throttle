# Antigravity support: outcomes

Throttle reads subscription usage limits for Google Antigravity accounts at the same level as Claude and Codex: browser OAuth login with loopback and paste-code fallback, one-time read-only import from the Antigravity CLI, automatic serialized token refresh, rolling usage windows in the menu bar and detail window, plan badges, banked quota reset counts and confirmed spending, and full security hardening.

Everything already true for Claude and Codex stays unchanged.

## Who uses this and how each outcome is confirmed

| Who | Surface | Confirmed by |
|---|---|---|
| The account owner | Menu bar, detail window, Add account menu | Live Debug build driven via `throttle-verify.sh` (Add account menu lists Antigravity alongside Claude and Codex, with browser login, paste code, and CLI import); hosted-view `PopupSnapshotTests` in dark and light for rows with Antigravity windows, lanes, plan badges, and banked resets. |
| The machine | Antigravity adapter, OAuth login, CLI import, scheduler, hardening audits | Named unit tests against stub HTTP clients and captured-shape fixtures, repository text audits (`TEST_RUNNER_THROTTLE_REPO_AUDIT=1`), and zero-warning Release build. |
| Shipping it | Branch, PR, release `0.7.0` | Green suite and CI, fresh-context verifier pass, signed/notarized/stapled `.pkg` verified by `pkgutil` and `spctl`, published on GitHub Releases. |

## A. Provider seam & UI

- `Provider` adds `case antigravity` (`rawValue = "antigravity"`, `displayName = "Antigravity"`, `symbolName = "atom"`, `supportsManualCode = true`, `importSourceName = "Antigravity CLI"`).
- Nothing under `Sources/Throttle/UI/` or `Sources/Throttle/App/` names `.antigravity` or any Antigravity endpoint, payload key, or model name.
- `Add account` automatically lists **Antigravity** alongside **Claude** and **Codex**, with **Log in with browser**, **Paste code instead…**, and **Import from Antigravity CLI…**.
- The detail window groups Antigravity accounts in their own provider section with 1-based numbering shared with menu bar rotation, monospaced names, plan subtitle, usage bars, optional collapsible lanes, and banked resets.
- The menu bar renders Antigravity's glyph (`atom`), 1-based index, and compact window tags without ever leaking email, nickname, account id, or tokens.

## B. OAuth login, token refresh & CLI import

- Browser login uses Authorization Code + PKCE (S256) against `https://accounts.google.com/o/oauth2/v2/auth` and `https://oauth2.googleapis.com/token` with Antigravity's consumer OAuth client and scopes (`cloud-platform`, `userinfo.email`, `userinfo.profile`, `cclog`, `experimentsandconfigs`), requesting `access_type=offline` and `prompt=consent`.
- Loopback mode binds `127.0.0.1` only (never wildcard) on preferred ports (`51121...51125`) at `/auth/callback`, verifies `state`, and shuts down after receiving the callback.
- Manual-code mode redirects to `https://antigravity.google/oauth-callback` and parses raw codes, `CODE#STATE`, or pasted full callback URLs, rejecting mismatched state.
- Email is read from `id_token` JWT claims, falling back to `https://www.googleapis.com/oauth2/v2/userinfo` and finally `"Antigravity account"`. Plan label is read best-effort from `loadCodeAssist` without failing login.
- Refresh posts `grant_type=refresh_token` to `https://oauth2.googleapis.com/token` with no cancellation checks, preserves the existing refresh token when Google omits a new one, and maps `invalid_grant` / 400 / 401 to `UsageError.needsLogin`.
- One-time CLI import reads Antigravity CLI's `StoredToken` from macOS Keychain or `~/.gemini/jetski-standalone-oauth-token` only when the user clicks Import, copies once into Throttle's Keychain, and never writes back.
- `Redactor` strips Google access tokens (`ya29.…`) and Google refresh tokens (`1//…`) in addition to Bearer headers, `sk-` keys, and JWTs.

## C. Usage reading & plan discovery

- `AntigravityProvider.fetchStatus` reads `POST https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary` using `Authorization: Bearer <token>` and `User-Agent: antigravity/2.0.0 (throttle)`.
- Project ID (`cloudaicompanionProject`) and plan badge (`paidTier` / `currentTier`) are discovered once per account per launch from `POST https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist`, bounded by `FetchBudget`, held on refusal, forgotten on sign-in, and kept in memory only (project ID is never written to `accounts.json`, status cache, or logs).
- `AntigravityUsageParser` parses both camelCase and snake_case protobuf JSON, handles top-level `buckets` and `groups`, derives window durations and labels dynamically from `window` (never hardcoding model names), skips disabled buckets, puts multi-window secondary groups into collapsible `lane:` entries, and falls back to `POST /v1internal:fetchAvailableModels` when `retrieveUserQuotaSummary` returns 404/501 or no usable buckets.
- HTTP error mapping matches Claude and Codex: 401 → `needsLogin`, 403 permission error → `forbidden(reason:)` (24 h per-account hold), other 403 → `needsLogin`, 429 → `rateLimited(retryAfter:)` (per-account backoff scope), 3xx → `redirect`, other non-2xx → `invalidResponse`.

## D. Banked resets

- `AntigravityResetParser` reads `bankedResets` from `retrieveUserQuotaSummary` (unexpired entries, validated IDs, deduplicated IDs, non-negative counts) and maps them onto provider-neutral `ResetKind`s (`full`, `weekly`, `session`, `modelRefill`, `other`), mapping `QUOTA_SUMMARY_BANKED_RESET_INELIGIBLE_REASON_USAGE_BELOW_THRESHOLD` to `.usableOnlyAtLimit` and other non-claimable states to `.notUsableNow`.
- `AntigravityProvider.useReset` spends via `POST https://daily-cloudcode-pa.googleapis.com/v1internal:claimBankedQuotaReset` with `project`, `resetId`, and `requestId` (`attemptID`), never reads usage inside a spend, pins `(resetId, projectID, choice)` to `attemptID` before sending, scrubs `projectID`, `resetId`, and `requestID` from diagnostics, uses a 10-minute `resetRetryWindow`, and maps 2xx / `ALREADY_EXISTS` / `FAILED_PRECONDITION` / `RESOURCE_EXHAUSTED` / `NOT_FOUND` / 401 / 403 / 429 / 5xx onto `ResetOutcome` and `UsageError`.

## E. Hardening, docs & release

- `URLAllowlistTests` permits only the five Antigravity HTTPS hosts (`accounts.google.com`, `oauth2.googleapis.com`, `www.googleapis.com`, `daily-cloudcode-pa.googleapis.com`, `antigravity.google`) in addition to the existing hosts.
- `ForbiddenEndpointTests` forbids Antigravity prompt/generation endpoints (`:generateContent`, `:streamGenerateContent`, `:generateChat`, `:streamGenerateChat`, `:completeCode`, `:tabChat`, `:internalAtomicAgenticChat`) everywhere under `Sources/`, and restricts `claimBankedQuotaReset` to `AntigravityEndpoints.swift` and `AntigravityProvider.swift`.
- `NoForeignWritesTests` asserts nothing writes to `jetski-standalone-oauth-token`.
- `CLAUDE.md`, `README.md` (≤150 lines), `scripts/release.sh` release notes, and `.claude/skills/verify-throttle/` describe all three providers truthfully.
- Released as signed, notarized, stapled `v0.7.0` via `scripts/release.sh 0.7.0`.
