import Foundation

/// What `/v1internal:retrieveUserQuotaSummary`'s `bankedResets` block says
/// about one Antigravity account.
///
/// Time-free: it records what the payload reported. Expiration, spendability,
/// and the kinds a row shows are evaluated against the clock at the render or
/// click (`kinds(at:)`, `resolve(_:at:)`).
struct AntigravityResetGrants: Equatable, Sendable {
    /// Total remaining resets across valid entries, or `nil` when the payload
    /// carried no `bankedResets` block (or every entry was malformed).
    var count: Int?
    /// Valid banked-reset entries in payload order, with duplicated IDs dropped.
    var grants: [AntigravityResetParser.Grant] = []

    static let absent = AntigravityResetGrants(count: nil, grants: [])
}

/// The grant a chosen kind resolves to at the click, or why it cannot be spent.
enum AntigravityResetResolution: Equatable, Sendable {
    case grant(String)
    case blocked(ResetKind.Reason)
    /// The kind has no unexpired grant at all.
    case absent
}

/// Parses `bankedResets` from `RetrieveUserQuotaSummaryResponse` and answers
/// from the banked-reset claim endpoint.
///
/// Separate from `AntigravityUsageParser` on purpose: nothing in the banked
/// resets block can break the quota window reading.
enum AntigravityResetParser {
    struct Grant: Equatable, Sendable {
        let id: String
        let kind: ResetKind.Key
        let displayLabel: String
        let remainingCount: Int
        let expireTime: Date?
        let claimable: Bool
        let ineligibleReason: IneligibleReason
        let bucketIDs: [String]

        enum IneligibleReason: Equatable, Sendable {
            case none
            case usageBelowThreshold
            case other
        }
    }

    /// Parses `bankedResets` / `banked_resets` from a quota summary payload.
    /// Never throws: missing, empty, or unreadable blocks yield `.absent` so
    /// accounts without banked resets show no dead column.
    static func parse(_ data: Data) -> AntigravityResetGrants {
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let rawRoot = json as? [String: Any] else {
            return .absent
        }
        let root = (rawRoot["response"] as? [String: Any]) ?? rawRoot
        guard let rawList = (root["bankedResets"] as? [Any]) ?? (root["banked_resets"] as? [Any]),
              !rawList.isEmpty else {
            return .absent
        }

        var parsed: [Grant] = []
        for entry in rawList {
            if let grant = parseGrant(entry) {
                parsed.append(grant)
            }
        }
        // Drop every copy of a duplicated resetId so conflicting entries can
        // never be spent ambiguously.
        var idCounts: [String: Int] = [:]
        for grant in parsed { idCounts[grant.id, default: 0] += 1 }
        let unique = parsed.filter { idCounts[$0.id] == 1 }
        guard !unique.isEmpty else {
            return .absent
        }
        let total = unique.reduce(0) { $0 + $1.remainingCount }
        return AntigravityResetGrants(count: total, grants: unique)
    }

    private static func parseGrant(_ value: Any) -> Grant? {
        guard let object = value as? [String: Any] else { return nil }
        guard let id = ((object["resetId"] as? String) ?? (object["reset_id"] as? String)),
              AntigravityEndpoints.isValidResetID(id) else {
            return nil
        }
        guard let count = wholeNumber(object["remainingCount"] ?? object["remaining_count"]),
              count >= 0 else {
            return nil
        }
        guard let claimable = optionalBoolean(object["claimable"], absent: false) else {
            return nil
        }

        let expireField: (present: Bool, value: Any?)
        if object.keys.contains("expireTime") {
            expireField = (true, object["expireTime"])
        } else if object.keys.contains("expire_time") {
            expireField = (true, object["expire_time"])
        } else {
            expireField = (false, nil)
        }
        let parsedExpire = AntigravityUsageParser.parseReset(expireField.value, present: expireField.present)
        guard parsedExpire != .malformed else { return nil }

        let rawLabel = (object["displayLabel"] as? String) ?? (object["display_label"] as? String)
        let rawBuckets = (object["bucketIds"] as? [String]) ?? (object["bucket_ids"] as? [String]) ?? []
        let rawReason = (object["ineligibleReason"] as? String) ?? (object["ineligible_reason"] as? String)
        let reason = parseIneligibleReason(rawReason)

        let kind = classifyKind(displayLabel: rawLabel, bucketIDs: rawBuckets)
        let label = cleanedLabel(rawLabel, fallbackFor: kind)

        return Grant(
            id: id,
            kind: kind,
            displayLabel: label,
            remainingCount: count,
            expireTime: parsedExpire.date,
            claimable: claimable,
            ineligibleReason: reason,
            bucketIDs: rawBuckets
        )
    }

    static func classifyKind(displayLabel: String?, bucketIDs: [String]) -> ResetKind.Key {
        let text = (displayLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let buckets = bucketIDs.map { $0.lowercased() }

        if text.contains("full") || text.contains("all") {
            return .full
        }
        if text.contains("weekly") || text.contains("7-day") || text.contains("7d") {
            return .weekly
        }
        if text.contains("5-hour") || text.contains("5h") || text.contains("session") {
            return .session
        }
        if !buckets.isEmpty {
            if buckets.allSatisfy({ $0.contains("weekly") || $0.contains("7d") }) {
                return .weekly
            }
            if buckets.allSatisfy({ $0.contains("5h") || $0.contains("session") }) {
                return .session
            }
            return .modelRefill
        }
        if !text.isEmpty {
            return .modelRefill
        }
        return .other
    }

    static func cleanedLabel(_ raw: String?, fallbackFor kind: ResetKind.Key) -> String {
        if let raw {
            let cleaned = Redactor.oneLine(raw, maxLength: ResetKind.maxLabelLength)
            if !cleaned.isEmpty { return cleaned }
        }
        switch kind {
        case .full: return "Full reset"
        case .weekly: return "7-day reset"
        case .session: return "5-hour reset"
        case .modelRefill: return "Model reset"
        case .other: return ResetKind.fallbackLabel
        }
    }

    private static func parseIneligibleReason(_ raw: String?) -> Grant.IneligibleReason {
        guard let raw else { return .none }
        let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if upper.isEmpty || upper.hasSuffix("UNSPECIFIED") {
            return .none
        }
        if upper.contains("USAGE_BELOW_THRESHOLD") {
            return .usageBelowThreshold
        }
        return .other
    }

    // MARK: - Claim response mapping

    /// True when a 429 `RESOURCE_EXHAUSTED` body explicitly states that no
    /// banked resets or credits remain, rather than a generic request rate limit.
    static func isExplicitCreditExhaustion(body: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: body),
              let root = json as? [String: Any],
              let error = root["error"] as? [String: Any] else {
            return false
        }
        let status = ((error["status"] as? String) ?? "").uppercased()
        guard status == "RESOURCE_EXHAUSTED" else { return false }
        let message = ((error["message"] as? String) ?? "").lowercased()
        return message.contains("no remaining")
            || message.contains("no banked")
            || message.contains("no reset")
            || message.contains("no credit")
            || message.contains("out of reset")
    }

    /// Maps a banked-reset claim HTTP response onto a `ResetOutcome`, or
    /// returns `nil` when the caller should treat the status as a generic HTTP
    /// error (`UsageError.httpStatus`).
    static func claimOutcome(statusCode: Int, body: Data) -> ResetOutcome? {
        if (200...299).contains(statusCode) {
            guard let json = try? JSONSerialization.jsonObject(with: body),
                  let root = json as? [String: Any],
                  root["error"] == nil else {
                return .unexpected
            }
            return .reset
        }

        guard let json = try? JSONSerialization.jsonObject(with: body),
              let root = json as? [String: Any],
              let error = root["error"] as? [String: Any] else {
            return nil
        }
        let status = ((error["status"] as? String) ?? "").uppercased()
        let message = ((error["message"] as? String) ?? "").lowercased()

        switch status {
        case "ALREADY_EXISTS":
            // Same `requestId` already redeemed earlier — idempotent success.
            return .reset
        case "FAILED_PRECONDITION":
            if message.contains("below") || message.contains("threshold") || message.contains("nothing to reset") {
                return .nothingToReset
            }
            if message.contains("cooldown") {
                return .cooldown(until: nil)
            }
            return .notAvailable
        case "RESOURCE_EXHAUSTED":
            return .noCredit
        case "NOT_FOUND":
            return .notAvailable
        default:
            return nil
        }
    }

    // MARK: - Helpers

    fileprivate static func soonestExpiring(_ grants: [(offset: Int, element: Grant)]) -> Grant? {
        grants.min { a, b in
            switch (a.element.expireTime, b.element.expireTime) {
            case let (x?, y?): return x != y ? x < y : a.offset < b.offset
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.offset < b.offset
            }
        }?.element
    }

    private static func wholeNumber(_ value: Any?) -> Int? {
        guard let n = value as? NSNumber, !isBoolean(n) else { return nil }
        let d = n.doubleValue
        guard d.isFinite, d == d.rounded(), abs(d) < 1e9 else { return nil }
        return Int(d)
    }

    private static func optionalBoolean(_ value: Any?, absent: Bool) -> Bool? {
        guard let value, !(value is NSNull) else { return absent }
        guard let n = value as? NSNumber, isBoolean(n) else { return nil }
        return n.boolValue
    }

    private static func isBoolean(_ n: NSNumber) -> Bool {
        CFGetTypeID(n) == CFBooleanGetTypeID()
    }
}

// MARK: - Judging kinds against a clock

extension AntigravityResetGrants {
    /// The account's kinds as a row shows them at `now`, in fixed `ResetKind.Key`
    /// order. Returns `nil` when there are no unexpired grants.
    func kinds(at now: Date) -> [ResetKind]? {
        let live = unexpired(at: now)
        guard count != nil, !live.isEmpty else { return nil }
        let presentKeys = ResetKind.Key.allCases.filter { key in live.contains { $0.kind == key } }
        return presentKeys.map { key in
            let ofKind = live.filter { $0.kind == key }
            let label = ofKind.first?.displayLabel ?? AntigravityResetParser.cleanedLabel(nil, fallbackFor: key)
            return ResetKind(
                key: key,
                label: label,
                count: ofKind.reduce(0) { $0 + $1.remainingCount },
                reason: reason(for: ofKind)
            )
        }
    }

    /// Resolves `key` to the soonest-expiring spendable grant of that kind, or
    /// the reason it is blocked / absent.
    func resolve(_ key: ResetKind.Key, at now: Date) -> AntigravityResetResolution {
        let ofKind = unexpired(at: now).filter { $0.kind == key }
        guard !ofKind.isEmpty else { return .absent }
        if let reason = reason(for: ofKind) { return .blocked(reason) }
        let spendable = ofKind.enumerated().filter { blocker($0.element) == nil }
        return AntigravityResetParser.soonestExpiring(spendable).map { .grant($0.id) } ?? .absent
    }

    private func unexpired(at now: Date) -> [AntigravityResetParser.Grant] {
        grants.filter { grant in grant.expireTime.map { $0 > now } ?? true }
    }

    private func reason(for ofKind: [AntigravityResetParser.Grant]) -> ResetKind.Reason? {
        let holding = ofKind.filter { $0.remainingCount > 0 }
        guard !holding.isEmpty else { return .noneLeft }
        let blockers = holding.map { blocker($0) }
        if blockers.contains(where: { $0 == nil }) { return nil }
        return blockers.compactMap { $0 }.min(by: { rank($0) < rank($1) })
    }

    private func blocker(_ grant: AntigravityResetParser.Grant) -> ResetKind.Reason? {
        if grant.remainingCount == 0 { return .noneLeft }
        if grant.claimable { return nil }
        switch grant.ineligibleReason {
        case .usageBelowThreshold: return .usableOnlyAtLimit
        case .none, .other: return .notUsableNow
        }
    }

    private func rank(_ reason: ResetKind.Reason) -> Int {
        switch reason {
        case .cooldown: return 0
        case .noneLeft: return 1
        case .notStarted: return 2
        case .paused, .notUsableNow: return 3
        case .usableOnlyAtLimit: return 4
        case .nothingToGiveBack: return 5
        }
    }
}
