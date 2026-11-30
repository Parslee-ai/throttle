import Foundation

/// Decides which accounts the scheduler must leave alone this cycle, and for
/// how long, based on what happened on previous attempts.
///
/// Two horizons exist, and a value type keeps both testable without a clock:
///
/// - **Provider-wide rate limit (ISC-99).** A 429 from Anthropic arms a horizon
///   for every Anthropic account, because the limit is on the caller, not the
///   account, and one more request from a sibling account only extends it. The
///   horizon is `Retry-After` when the provider sent one, otherwise 5 min
///   doubling on each consecutive 429 to a 60 min cap. A success from any
///   Anthropic account resets the doubling. OpenAI limits per account, so its
///   429 arms only the offending account's horizon, on the same schedule.
/// - **Per-account error backoff (ISC-100).** A 5xx, a transport failure, a
///   timeout, or an unusable payload arms a horizon for that account only:
///   60 s doubling on each consecutive failure to a 15 min cap, reset by the
///   next success.
///
/// - **Per-account forbidden hold (D-33).** A 403 that says the organization
///   does not allow this client arms a fixed 24 h horizon for that account
///   only. Nothing the app can do changes the answer, and repeating the
///   request is what earns the secondary 429, so the hold is long, does not
///   double, and is not cleared by the retry-now override. Only a success
///   (or removing the account) ends it early.
///
/// `needsLogin` arms nothing: the account is retried each cycle so that a
/// re-login takes effect on the next pass, and the request is cheap.
struct BackoffPolicy: Hashable, Sendable {
    /// What a fetch attempt produced, in the terms the policy cares about.
    enum Outcome: Hashable, Sendable {
        case success
        /// The provider returned 429. `retryAfter` is its own hint, if any.
        case rateLimited(retryAfter: TimeInterval?)
        /// 5xx, network failure, timeout, or unusable response.
        case failure
        /// Auth rejected. No backoff, no reset.
        case needsLogin
        /// The organization refuses this client. A 24 h per-account hold.
        case forbidden
    }

    /// Schedule for 429 without `Retry-After`: 5 min doubling to 60 min.
    static let rateLimitBase: TimeInterval = 300
    static let rateLimitCap: TimeInterval = 3_600
    /// Schedule for errors: 60 s doubling to 15 min.
    static let errorBase: TimeInterval = 60
    static let errorCap: TimeInterval = 900
    /// Hold after a permission refusal: 24 h, per account, no doubling.
    static let forbiddenHold: TimeInterval = 86_400

    private var providerRateLimitUntil: [Provider: Date] = [:]
    private var providerRateLimitStreak: [Provider: Int] = [:]
    private var accountRateLimitUntil: [UUID: Date] = [:]
    private var accountRateLimitStreak: [UUID: Int] = [:]
    private var accountErrorUntil: [UUID: Date] = [:]
    private var accountErrorStreak: [UUID: Int] = [:]
    private var accountForbiddenUntil: [UUID: Date] = [:]

    init() {}

    /// The time until which this account must not be fetched, or `nil` when a
    /// fetch is allowed now. Takes the latest of every horizon that applies.
    func shouldSkip(account: UUID, provider: Provider, now: Date) -> Date? {
        let horizons = [
            providerRateLimitUntil[provider],
            accountRateLimitUntil[account],
            accountErrorUntil[account],
            accountForbiddenUntil[account],
        ].compactMap { $0 }.filter { $0 > now }
        return horizons.max()
    }

    /// The active rate-limit horizon for this account, if the reason it is
    /// skipped is a 429 rather than an error. Lets the cache show the row as
    /// rate limited rather than merely backed off.
    func rateLimitedUntil(account: UUID, provider: Provider, now: Date) -> Date? {
        let horizons = [
            providerRateLimitUntil[provider],
            accountRateLimitUntil[account],
        ].compactMap { $0 }.filter { $0 > now }
        return horizons.max()
    }

    /// Updates the horizons after an attempt. Returns the horizon the outcome
    /// armed, if any, so the caller can show it without a second lookup.
    @discardableResult
    mutating func record(outcome: Outcome, for account: UUID, provider: Provider, now: Date) -> Date? {
        switch outcome {
        case .success:
            providerRateLimitUntil[provider] = nil
            providerRateLimitStreak[provider] = nil
            accountRateLimitUntil[account] = nil
            accountRateLimitStreak[account] = nil
            accountErrorUntil[account] = nil
            accountErrorStreak[account] = nil
            accountForbiddenUntil[account] = nil
            return nil

        case .rateLimited(let retryAfter):
            switch Self.rateLimitScope(for: provider) {
            case .provider:
                let streak = (providerRateLimitStreak[provider] ?? 0) + 1
                providerRateLimitStreak[provider] = streak
                let until = now.addingTimeInterval(Self.rateLimitDelay(retryAfter: retryAfter, streak: streak))
                providerRateLimitUntil[provider] = until
                return until
            case .account:
                let streak = (accountRateLimitStreak[account] ?? 0) + 1
                accountRateLimitStreak[account] = streak
                let until = now.addingTimeInterval(Self.rateLimitDelay(retryAfter: retryAfter, streak: streak))
                accountRateLimitUntil[account] = until
                return until
            }

        case .failure:
            let streak = (accountErrorStreak[account] ?? 0) + 1
            accountErrorStreak[account] = streak
            let until = now.addingTimeInterval(Self.errorDelay(streak: streak))
            accountErrorUntil[account] = until
            return until

        case .needsLogin:
            return nil

        case .forbidden:
            let until = now.addingTimeInterval(Self.forbiddenHold)
            accountForbiddenUntil[account] = until
            return until
        }
    }

    /// The active forbidden hold for this account, if any. Lets the scheduler
    /// keep the row's forbidden state while it skips the account.
    func forbiddenUntil(account: UUID, now: Date) -> Date? {
        guard let until = accountForbiddenUntil[account], until > now else { return nil }
        return until
    }

    /// Drops the provider-wide rate-limit horizon and its doubling streak,
    /// plus the per-account rate-limit horizons of the given accounts (the
    /// scope OpenAI uses). The user's "retry now" override: the next cycle
    /// fetches these accounts whatever `Retry-After` said. Error backoff is
    /// left alone; it is short and not what the override is for. A forbidden
    /// hold is left alone too: the provider's answer will not have changed,
    /// and one more request is what earns the 429 (D-33).
    mutating func clearHorizon(provider: Provider, accounts: [UUID] = []) {
        providerRateLimitUntil[provider] = nil
        providerRateLimitStreak[provider] = nil
        for account in accounts {
            accountRateLimitUntil[account] = nil
            accountRateLimitStreak[account] = nil
        }
    }

    // MARK: Persistence (ISC-99 across relaunches)

    /// The provider-wide rate-limit horizons still in the future. These are
    /// the only horizons worth carrying across a relaunch: per-account error
    /// backoff is short, and another request after a provider-wide 429 is what
    /// extends the penalty.
    func providerHorizons(now: Date) -> [Provider: Date] {
        providerRateLimitUntil.filter { $0.value > now }
    }

    /// Restores provider-wide horizons saved by a previous run. Expired ones
    /// are dropped, and a horizon already known is only ever extended, never
    /// shortened. The doubling streak is not restored: the next 429 without
    /// `Retry-After` starts again at the base delay.
    mutating func seed(providerHorizons: [Provider: Date], now: Date) {
        for (provider, until) in providerHorizons where until > now {
            if let existing = providerRateLimitUntil[provider], existing >= until { continue }
            providerRateLimitUntil[provider] = until
        }
    }

    // MARK: Schedules

    private enum RateLimitScope {
        case provider
        case account
    }

    /// Anthropic rate limits the caller, so its 429 is provider-wide. OpenAI
    /// and Antigravity rate limit the account (ISC-99).
    private static func rateLimitScope(for provider: Provider) -> RateLimitScope {
        switch provider {
        case .anthropic: return .provider
        case .openai, .antigravity: return .account
        }
    }

    /// `Retry-After` wins when present (still capped, so a hostile header can
    /// not park an account for a day). Otherwise 5 min doubling per streak.
    static func rateLimitDelay(retryAfter: TimeInterval?, streak: Int) -> TimeInterval {
        if let retryAfter, retryAfter.isFinite, retryAfter > 0 {
            return min(retryAfter, rateLimitCap)
        }
        return doubling(base: rateLimitBase, cap: rateLimitCap, streak: streak)
    }

    /// 60 s doubling per streak to 15 min.
    static func errorDelay(streak: Int) -> TimeInterval {
        doubling(base: errorBase, cap: errorCap, streak: streak)
    }

    private static func doubling(base: TimeInterval, cap: TimeInterval, streak: Int) -> TimeInterval {
        let exponent = max(0, min(streak - 1, 16))
        return min(base * pow(2, Double(exponent)), cap)
    }
}
