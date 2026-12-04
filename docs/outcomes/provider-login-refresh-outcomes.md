# Provider login and refresh outcomes

## Account owners

- Browser login for Antigravity offers account selection while retaining consent, offline access, PKCE and state. Selecting a second account adds a distinct, correctly identified row; both rows survive a restart.
- Login requires a usable email from the completed provider exchange or authenticated userinfo. Missing or malformed identity fails visibly before persistence rather than sharing a placeholder that could overwrite an existing account. Cancellation must not return credentials for persistence. Repeating the same email case-insensitively updates only that account.
- An eligible Refresh displays the provider's latest reported windows for the correct account. A newer Updated timestamp alone does not establish changed percentages or upstream freshness.
- A provider profile deriving `team 5x` permits a valid reported Claude 5-hour window in current `session` and legacy `five_hour` payloads. Eligibility never invents a window. Max 5x/20x, other plans and unavailable profiles retain session suppression.

## Test boundaries

- Exercise both browser authorization modes and OAuth completion through isolated account and recording credential stores. Verify unknown identity cannot overwrite an existing placeholder account or its synthetic credentials.
- Drive the real Antigravity adapter through the scheduler and app model's Refresh entry point with differing summary replies for two accounts. Confirm changed percentages, reset times and fetch times without cross-account leakage; profile caching must not cache summaries.
- Cover transport errors, 401, 429 and provider errors. Preserve last-good readings with their age or needs-login state, and honor provider/account backoff.
- Pair synthetic Claude profiles and usage payloads across both shapes. Cover zero/nonzero usage, valid/nil resets, malformed data, missing/session-only payloads, per-account eligibility caches and sign-in invalidation. Weekly windows remain usable when the bounded profile lookup fails.
- Retain ordering, other-provider Refresh and source-audit regressions. Do not change polling cadence, single-flight behavior, Retry-After or cache-only menu rotation.

## Safety

- Login and Refresh send no prompt, generation request or banked-reset spend.
- Tests assemble synthetic credentials with `FakeToken`; no real credentials, account identifiers, personal paths or account screenshots belong in public evidence.
- Debug uses only development accounts, Keychain service, settings and caches. It never reads or migrates release credentials, registers login items or installs updates.

## Verification status and limits

- Standalone targeted tests cover the provider, identity, refresh propagation, ordering and source-audit boundaries. The initial final targeted run passed 126 tests with zero failures or skips; a subsequent independent verification reported 217 standalone tests passing.
- Independent review covered correctness, identity isolation and provider parsing/regression, with no blocking findings reported.
- The full hosted test command did not pass: the Xcode test launch was blocked in Launch Services/device setup. A complete standalone run was not equivalent to a hosted pass: it ran 896 tests with 19 skips and two assertions failing because the standalone runner was not the Debug app identity.
- Live Antigravity browser verification confirmed two separate account rows, persistence across restart and a newer Refresh timestamp. Changed live percentages and upstream freshness remain unproven. No production refresh change is claimed; the existing adapter already retrieves a summary for each eligible poll.
- Claude Team 5x eligibility is based on a deliberately narrow synthetic profile matrix, not a live account or entitlement capture. Live verification was explicitly waived for this release pending account-owner feedback. If the real profile derives another identity, confirm that evidence before changing the policy.
- Version 0.8.2 is prepared for release. This document does not claim a completed package, install or deployment.

## Exclusions

No account migration, recovery of previously overwritten credentials, import redesign, account-ID deduplication redesign, new provider, quota endpoint, cache-busting, faster polling, universal restoration of retired Claude session windows, synthesized quota values, titlebar change, new screen or dependency is included.

## Antigravity model quota correction (2026-12-04)

- Refresh reads both the summary and model inventory for the same resolved credential/project. Named groups, including the first, remain scoped; distinct reported durations remain distinct. The inventory is not hidden by a valid partial summary.
- Inventory quotaInfo is a proto3 message: a missing remaining_fraction scalar inside a present valid object means zero remaining. Missing quotaInfo is no reading; explicit null, boolean, malformed or out-of-range fraction is invalid. Summary remaining is a oneof and does not inherit this default.
- Inventory provides no window duration. Persist zero as the provider-neutral unknown-duration sentinel; show a generic model label, not an invented five-hour or weekly label. Existing positive-duration cached windows still decode unchanged. Never infer duration from reset dates.
- Deduplicate aliases only when label and quota state are equivalent. Keep differing same-name readings distinct, cap output deterministically and prioritize exhausted lanes over healthy lanes.
- Both reads must succeed before publishing an OK reading. Inventory auth/rate-limit/transport/parser failures use existing scheduler semantics and retain last-good readings with their age. Summary unavailable (404/501) or unusable (200) may still use successful inventory. Profile caching, polling cadence and summary-derived banked-reset semantics remain unchanged.
- Evidence requires hostile-fake two-account adapter → scheduler → AppModel Refresh with changed inventory, failure/backoff coverage, formatting/cache/reset regressions and an actual native Refresh click showing depleted named model quota in the isolated Debug app. Screenshots and real account information stay private.
- A depleted unknown-duration inventory meter is not proof of exact parity with the official app’s weekly and five-hour meters. That mapping remains unproven; no hardcoded family mapping, speculative forceRefresh or quota-spending probe is allowed.

Local correction evidence: paired scalar/scope tests reproduced 19 failures
before implementation. A real Debug Refresh click subsequently displayed named
depleted model readings in existing development accounts; screenshots remain
private. This proves depleted unknown-duration inventory reaches the row, not
exact official-client weekly/five-hour parity. Independent review, hosted CI and
shipping remain pending. Normal poll 401 responses still become needs-login;
only pre-fetch expiry resolution rotates tokens, while reset 401 retry semantics
remain unchanged.
