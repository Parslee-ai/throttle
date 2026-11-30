import Foundation

/// What `/v1internal:loadCodeAssist` reports for an Antigravity account.
///
/// `projectID` stays in memory for this launch only; it is never persisted to
/// `accounts.json`, UserDefaults, the status cache, or diagnostics.
struct AntigravityProfile: Equatable, Sendable {
    let projectID: String?
    let planLabel: String?
}

/// Parses the `/v1internal:loadCodeAssist` JSON payload (camelCase or
/// snake_case) into `AntigravityProfile`.
enum AntigravityProfileParser {
    /// Returns `nil` only when the body is not a JSON object. Missing project
    /// or tier fields yield `nil` properties on a valid profile.
    static func parse(_ data: Data) -> AntigravityProfile? {
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let rawRoot = json as? [String: Any] else {
            return nil
        }
        let root = (rawRoot["response"] as? [String: Any]) ?? rawRoot

        let rawProject = nonEmpty(
            (root["cloudaicompanionProject"] as? String)
                ?? (root["cloudaicompanion_project"] as? String)
        )
        let projectID = rawProject.flatMap { AntigravityEndpoints.isValidProjectID($0) ? $0 : nil }

        let paidTier = (root["paidTier"] as? [String: Any]) ?? (root["paid_tier"] as? [String: Any])
        let currentTier = (root["currentTier"] as? [String: Any]) ?? (root["current_tier"] as? [String: Any])

        let plan = planLabel(from: paidTier) ?? planLabel(from: currentTier)
        return AntigravityProfile(projectID: projectID, planLabel: plan)
    }

    /// Derives a concise, plan-shaped label from a tier object (`id` and/or
    /// `name`), e.g. `"Google AI Pro"` / `"g1-pro-tier"` → `"AI Pro"`,
    /// `"Google AI Ultra"` / `"g1-ultra-tier"` → `"AI Ultra"`,
    /// `"free-tier"` → `"Free"`, `"standard-tier"` → `"Standard"`.
    static func planLabel(from tier: [String: Any]?) -> String? {
        guard let tier else { return nil }
        if let id = nonEmpty(tier["id"] as? String), let mapped = planLabel(fromTierID: id) {
            return mapped
        }
        if let name = nonEmpty(tier["name"] as? String) {
            return normalizePlanName(name)
        }
        return nil
    }

    static func planLabel(fromTierID raw: String) -> String? {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "g1-ultra-tier", "ultra-tier", "google-ai-ultra":
            return "AI Ultra"
        case "g1-pro-tier", "pro-tier", "google-ai-pro":
            return "AI Pro"
        case "free-tier", "legacy-tier":
            return "Free"
        case "standard-tier":
            return "Standard"
        case "agy-business-paygo-tier", "business-paygo-tier":
            return "Business"
        default:
            return nil
        }
    }

    private static func normalizePlanName(_ raw: String) -> String? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased().hasPrefix("google ") {
            cleaned = String(cleaned.dropFirst("google ".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let collapsed = cleaned
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard !collapsed.isEmpty, collapsed.count <= 32 else { return nil }
        // Only accept plan-shaped strings (letters, digits, _, -, single spaces)
        // so prose descriptions never end up in the plan subtitle.
        let pattern = #"^[\p{L}\p{N}_-]+( [\p{L}\p{N}_-]+)*$"#
        guard collapsed.range(of: pattern, options: .regularExpression) != nil else { return nil }
        return collapsed
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
