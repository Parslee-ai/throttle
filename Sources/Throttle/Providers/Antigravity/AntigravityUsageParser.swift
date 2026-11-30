import Foundation

/// Turns `/v1internal:retrieveUserQuotaSummary` (and the fallback
/// `/v1internal:fetchAvailableModels`) payloads into display-ready
/// `UsageWindow`s.
///
/// Rules that match Claude and Codex:
/// - Window lengths and labels are derived from the reported `window` value,
///   never hardcoded.
/// - Group or model names come strictly from the payload's own `displayName`.
/// - Disabled buckets are skipped.
/// - When the summary contains multiple groups, the first group provides the
///   account's primary windows; each additional group becomes a model-scoped
///   window when it holds a single bucket, or collapsible `lane:` windows when
///   it holds multiple windows (matching OpenAI's `additional_rate_limits`),
///   so the menu bar stays unambiguous and aligned.
enum AntigravityUsageParser {
    static let defaultWindowSeconds = 18_000
    static let weeklySeconds = 604_800
    static let maxWindows = 12
    static let maxLabelLength = 80

    /// Parses a `RetrieveUserQuotaSummaryResponse` JSON body.
    static func parseSummary(_ data: Data) throws -> [UsageWindow] {
        let root = try decodeRootObject(data)
        var windows: [UsageWindow] = []
        var seenKeys = Set<String>()

        if let groups = root["groups"] as? [Any], !groups.isEmpty {
            var activeGroups: [(name: String?, buckets: [[String: Any]])] = []
            for rawGroup in groups {
                guard let group = rawGroup as? [String: Any],
                      let rawBuckets = group["buckets"] as? [Any] else { continue }
                let usable = rawBuckets.compactMap { $0 as? [String: Any] }
                    .filter { !isDisabled($0) }
                guard !usable.isEmpty else { continue }
                let name = boundedLabel(stringField(group, "displayName", "display_name"))
                activeGroups.append((name: name, buckets: usable))
            }

            for (groupIndex, group) in activeGroups.enumerated() {
                if groupIndex == 0 {
                    // Primary group: unscoped windows derived from duration.
                    let parsed = group.buckets.compactMap { parsePrimaryBucket($0) }
                        .sorted { $0.durationSeconds < $1.durationSeconds }
                    for window in parsed where seenKeys.insert(window.key).inserted {
                        windows.append(window)
                    }
                } else {
                    let groupName = group.name ?? "Group \(groupIndex + 1)"
                    if group.buckets.count == 1, let only = group.buckets.first {
                        if let window = parseScopedBucket(only, scopeName: groupName),
                           seenKeys.insert(window.key).inserted {
                            windows.append(window)
                        }
                    } else {
                        let lanes = group.buckets.compactMap { parseLaneBucket($0, groupName: groupName) }
                            .sorted { $0.durationSeconds < $1.durationSeconds }
                        for window in lanes where seenKeys.insert(window.key).inserted {
                            windows.append(window)
                        }
                    }
                }
            }
        }

        // Top-level `buckets` (when `groups` is absent or empty, or for any
        // extra top-level buckets not already represented).
        if windows.isEmpty, let rawBuckets = root["buckets"] as? [Any] {
            let active = rawBuckets.compactMap { $0 as? [String: Any] }
                .filter { !isDisabled($0) }
            let parsed = active.compactMap { parsePrimaryBucket($0) }
                .sorted { $0.durationSeconds < $1.durationSeconds }
            for window in parsed where seenKeys.insert(window.key).inserted {
                windows.append(window)
            }
        }

        guard !windows.isEmpty else {
            throw UsageError.invalidResponse("no usable windows")
        }
        return Array(windows.prefix(maxWindows))
    }

    /// Parses a fallback `FetchAvailableModelsResponse` JSON body whose
    /// `models` map carries per-model `quotaInfo` (`remainingFraction` and
    /// `resetTime`) and `displayName`. Models that share identical quota state
    /// are kept in deterministic key order and deduplicated by label.
    static func parseAvailableModels(_ data: Data) throws -> [UsageWindow] {
        let root = try decodeRootObject(data)
        guard let models = root["models"] as? [String: Any], !models.isEmpty else {
            throw UsageError.invalidResponse("no usable windows")
        }

        var windows: [UsageWindow] = []
        var seenKeys = Set<String>()

        for modelID in models.keys.sorted() {
            guard let model = models[modelID] as? [String: Any] else { continue }
            guard let quotaInfo = (model["quotaInfo"] as? [String: Any])
                ?? (model["quota_info"] as? [String: Any]) else { continue }
            guard let remaining = parseFraction(quotaInfo["remainingFraction"] ?? quotaInfo["remaining_fraction"]) else {
                continue
            }
            let resetField = presentField(quotaInfo, "resetTime", "reset_time")
            let resetsAt: Date?
            switch parseReset(resetField.value, present: resetField.present) {
            case .absent: resetsAt = nil
            case .date(let date): resetsAt = date
            case .malformed: continue
            }

            let duration = parseWindowDuration(stringField(quotaInfo, "window", "refreshWindowLabel", "refresh_window_label"))
                ?? defaultWindowSeconds
            let label = boundedLabel(stringField(model, "displayName", "display_name")) ?? boundedLabel(modelID) ?? "Model"
            let key = UsageWindow.scopedPrefix + label
            guard seenKeys.insert(key).inserted else { continue }

            let used = clampPercent((1.0 - remaining) * 100.0)
            windows.append(UsageWindow(
                key: key,
                label: label,
                usedPercent: used,
                resetsAt: resetsAt,
                durationSeconds: duration
            ))
        }

        guard !windows.isEmpty else {
            throw UsageError.invalidResponse("no usable windows")
        }
        return Array(windows.prefix(maxWindows))
    }

    // MARK: - Duration parsing

    /// Parses a provider window label into seconds: `"5h"` → 18000, `"7d"` /
    /// `"1w"` / `"weekly"` → 604800, `"24h"` / `"1d"` / `"daily"` → 86400,
    /// `"18000s"` → 18000, `"5 hours"` → 18000, etc. Returns `nil` when empty
    /// or unrecognized.
    static func parseWindowDuration(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        if trimmed == "weekly" || trimmed == "week" || trimmed == "1 week" || trimmed == "7-day" {
            return weeklySeconds
        }
        if trimmed == "daily" || trimmed == "day" || trimmed == "1 day" {
            return 86_400
        }
        if trimmed == "hourly" || trimmed == "hour" || trimmed == "1 hour" {
            return 3_600
        }

        // Match "<number> <unit>" or "<number><unit>"
        let pattern = #"^(\d+(?:\.\d+)?)\s*(s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days|w|wk|wks|week|weeks)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let numRange = Range(match.range(at: 1), in: trimmed),
              let unitRange = Range(match.range(at: 2), in: trimmed),
              let value = Double(trimmed[numRange]),
              value.isFinite, value > 0 else {
            return nil
        }

        let unit = String(trimmed[unitRange])
        let multiplier: Double
        switch unit {
        case "s", "sec", "secs", "second", "seconds": multiplier = 1
        case "m", "min", "mins", "minute", "minutes": multiplier = 60
        case "h", "hr", "hrs", "hour", "hours": multiplier = 3_600
        case "d", "day", "days": multiplier = 86_400
        case "w", "wk", "wks", "week", "weeks": multiplier = 604_800
        default: return nil
        }

        let seconds = (value * multiplier).rounded()
        guard seconds >= 60, seconds < Double(Int.max) else { return nil }
        return Int(seconds)
    }

    /// Stable key for a duration: `"5h"`, `"7d"`, or `<n>h` / `<n>d`.
    static func durationKey(forSeconds seconds: Int) -> String {
        if seconds == weeklySeconds { return "7d" }
        return UsageWindow.label(forDurationSeconds: seconds).lowercased()
    }

    // MARK: - Bucket builders

    private static func parsePrimaryBucket(_ bucket: [String: Any]) -> UsageWindow? {
        guard let core = parseBucketCore(bucket) else { return nil }
        let key = durationKey(forSeconds: core.duration)
        let label = UsageWindow.label(forDurationSeconds: core.duration)
        return UsageWindow(
            key: key,
            label: label,
            usedPercent: core.usedPercent,
            resetsAt: core.resetsAt,
            durationSeconds: core.duration
        )
    }

    private static func parseScopedBucket(_ bucket: [String: Any], scopeName: String) -> UsageWindow? {
        guard let core = parseBucketCore(bucket) else { return nil }
        return UsageWindow(
            key: UsageWindow.scopedPrefix + scopeName,
            label: scopeName,
            usedPercent: core.usedPercent,
            resetsAt: core.resetsAt,
            durationSeconds: core.duration
        )
    }

    private static func parseLaneBucket(_ bucket: [String: Any], groupName: String) -> UsageWindow? {
        guard let core = parseBucketCore(bucket) else { return nil }
        let suffixKey = durationKey(forSeconds: core.duration)
        let suffixLabel = UsageWindow.label(forDurationSeconds: core.duration)
        return UsageWindow(
            key: "\(UsageWindow.lanePrefix)\(groupName):\(suffixKey)",
            label: "\(groupName) \(suffixLabel)",
            usedPercent: core.usedPercent,
            resetsAt: core.resetsAt,
            durationSeconds: core.duration
        )
    }

    private struct BucketCore {
        let usedPercent: Double
        let resetsAt: Date?
        let duration: Int
    }

    private static func parseBucketCore(_ bucket: [String: Any]) -> BucketCore? {
        guard let remaining = parseFraction(bucket["remainingFraction"] ?? bucket["remaining_fraction"]) else {
            return nil
        }
        let resetField = presentField(bucket, "resetTime", "reset_time")
        let resetsAt: Date?
        switch parseReset(resetField.value, present: resetField.present) {
        case .absent: resetsAt = nil
        case .date(let date): resetsAt = date
        case .malformed: return nil
        }

        let windowText = stringField(bucket, "window", "refreshWindowLabel", "refresh_window_label")
        let duration = parseWindowDuration(windowText)
            ?? inferDuration(fromBucket: bucket)
            ?? defaultWindowSeconds

        return BucketCore(
            usedPercent: clampPercent((1.0 - remaining) * 100.0),
            resetsAt: resetsAt,
            duration: duration
        )
    }

    /// Secondary hint when `window` is omitted on a bucket: look for a clear
    /// duration token inside `bucketId` or `displayName` (such as `5h`, `7d`,
    /// `weekly`), never hardcoding a model or vendor lane name.
    private static func inferDuration(fromBucket bucket: [String: Any]) -> Int? {
        let candidates = [
            stringField(bucket, "bucketId", "bucket_id", "id"),
            stringField(bucket, "displayName", "display_name"),
        ].compactMap { $0?.lowercased() }
        for text in candidates {
            if text.contains("weekly") || text.contains("7d") || text.contains("7-day") {
                return weeklySeconds
            }
            if text.contains("5h") || text.contains("5-hour") {
                return 18_000
            }
            if text.contains("24h") || text.contains("daily") || text.contains("1d") {
                return 86_400
            }
        }
        return nil
    }

    // MARK: - Primitive parsers

    private static func decodeRootObject(_ data: Data) throws -> [String: Any] {
        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw UsageError.invalidResponse("malformed JSON")
        }
        guard let rawRoot = json as? [String: Any] else {
            throw UsageError.invalidResponse("root is not an object")
        }
        return (rawRoot["response"] as? [String: Any]) ?? rawRoot
    }

    private static func isDisabled(_ object: [String: Any]) -> Bool {
        guard let n = object["disabled"] as? NSNumber, isBoolean(n) else { return false }
        return n.boolValue
    }

    /// Parses a remaining fraction in `0.0...1.0`. Rejects booleans, NaN,
    /// infinity, and out-of-range values.
    static func parseFraction(_ value: Any?) -> Double? {
        let number: Double
        if let n = value as? NSNumber, !isBoolean(n) {
            number = n.doubleValue
        } else if let s = value as? String,
                  let parsed = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            number = parsed
        } else {
            return nil
        }
        guard number.isFinite, number >= 0, number <= 1 else { return nil }
        return number
    }

    enum ResetValue: Equatable {
        case absent
        case date(Date)
        case malformed

        var date: Date? {
            if case .date(let date) = self { return date }
            return nil
        }
    }

    static func parseReset(_ value: Any?, present: Bool) -> ResetValue {
        guard present, let value, !(value is NSNull) else { return .absent }
        if let n = value as? NSNumber, !isBoolean(n) {
            let raw = n.doubleValue
            guard raw.isFinite, raw > 0 else { return .malformed }
            let seconds = raw > 1e12 ? raw / 1000 : raw
            return .date(Date(timeIntervalSince1970: seconds))
        }
        if let s = value as? String {
            let text = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return .absent }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: text) { return .date(date) }
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let date = plain.date(from: text) { return .date(date) }
            return .malformed
        }
        return .malformed
    }

    private static func clampPercent(_ raw: Double) -> Double {
        guard raw.isFinite else { return 0 }
        return min(max(raw, 0), 100)
    }

    private static func boundedLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = Redactor.oneLine(raw, maxLength: maxLabelLength)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func stringField(_ object: [String: Any], _ keys: String...) -> String? {
        for key in keys {
            if let s = object[key] as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }

    private static func presentField(_ object: [String: Any], _ keys: String...) -> (present: Bool, value: Any?) {
        for key in keys where object.keys.contains(key) {
            return (true, object[key])
        }
        return (false, nil)
    }

    private static func isBoolean(_ n: NSNumber) -> Bool {
        CFGetTypeID(n) == CFBooleanGetTypeID()
    }
}
