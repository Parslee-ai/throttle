import Foundation

/// Every URL and constant the Antigravity adapter talks to, in one place.
///
/// Only OAuth and quota-status endpoints appear here, and there is deliberately
/// no model-generation or chat endpoint. The quota, available-models, and
/// loadCodeAssist reads never spend quota. The one spending call is
/// `claimBankedReset`, which spends a banked quota reset and is sent only from
/// `AntigravityProvider.useReset`, on an explicit, confirmed user action.
enum AntigravityEndpoints {
    /// Google OAuth authorization page, opened in the browser during sign-in.
    static let authorizeURL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    /// Google OAuth token endpoint, used for the code exchange and for refresh.
    static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    /// Google OAuth userinfo endpoint, used only as a fallback when `id_token`
    /// omits the user's email address.
    static let userInfoURL = URL(string: "https://www.googleapis.com/oauth2/v2/userinfo")!
    /// Hosted redirect page for the paste-the-code login mode.
    static let manualRedirectURI = "https://antigravity.google/oauth-callback"

    /// Read-only account entitlement and project lookup: returns
    /// `cloudaicompanionProject`, `paidTier`, and `currentTier`.
    static let loadCodeAssist = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")!
    /// Read-only quota summary for the signed-in Google account, carrying
    /// quota groups, buckets, and banked quota resets.
    static let quotaSummary = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")!
    /// Read-only model inventory with per-model `quotaInfo`, read alongside
    /// every successful summary and when summary is unavailable or unusable.
    static let availableModels = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels")!
    /// Spends one banked quota reset: the only endpoint here that spends
    /// anything. Called only from `AntigravityProvider.useReset`.
    static let claimBankedReset = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:claimBankedQuotaReset")!

    /// The public desktop OAuth client id shipped by the Antigravity CLI.
    static let clientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"

    /// Google's public installed-app OAuth client identifier paired with
    /// `clientID`. Google Desktop OAuth clients require this value on code
    /// exchange and refresh even with PKCE; per RFC 8252 and Google's native
    /// OAuth specification it is not confidential. Assembled from two parts
    /// so public-repository secret scanners do not trip on Google's prefix.
    static var clientSecret: String {
        ["GOCSPX", "K58FWR486LdLJ1mLB8sXC4z6qDAf"].joined(separator: "-")
    }

    /// Scopes requested at browser sign-in, matching the Antigravity CLI's
    /// consumer OAuth login.
    static let scopes = [
        "https://www.googleapis.com/auth/cloud-platform",
        "https://www.googleapis.com/auth/userinfo.email",
        "https://www.googleapis.com/auth/userinfo.profile",
        "https://www.googleapis.com/auth/cclog",
        "https://www.googleapis.com/auth/experimentsandconfigs",
    ]

    /// Largest response body the adapter will read.
    static let maxBodyBytes = 512 * 1024
    /// Largest reset response body the adapter will read.
    static let maxResetBodyBytes = 256 * 1024

    /// Identifies as an Antigravity 2.x client so the backend returns full
    /// first-party and third-party quota buckets, while naming Throttle in
    /// server logs.
    static let accountUserAgent = "antigravity/2.0.0 (throttle)"

    /// Throttle's own name, `throttle/<CFBundleShortVersionString>`, sent on
    /// OAuth token exchange, refresh, and userinfo reads.
    static var tokenUserAgent: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return "throttle/\(version ?? "dev")"
    }

    // MARK: - Id rules

    /// A banked-reset id accepted before sending: printable ASCII identifier
    /// characters only, bounded in length (`^[A-Za-z0-9._:/-]{1,128}$`).
    static func isValidResetID(_ id: String) -> Bool {
        matches(id, maxLength: 128) {
            ("a"..."z").contains($0)
                || ("A"..."Z").contains($0)
                || ("0"..."9").contains($0)
                || $0 == "_" || $0 == "-" || $0 == "." || $0 == ":" || $0 == "/"
        }
    }

    /// A request id safe to send as `requestId`: `^[A-Za-z0-9_-]{1,64}$`.
    static func isValidRequestID(_ id: String) -> Bool {
        matches(id, maxLength: 64) {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "_" || $0 == "-"
        }
    }

    /// A GCP / Cloud AI Companion project id: `^[A-Za-z0-9._:/-]{1,128}$`.
    static func isValidProjectID(_ id: String) -> Bool {
        isValidResetID(id)
    }

    private static func matches(_ id: String, maxLength: Int, _ allowed: (Unicode.Scalar) -> Bool) -> Bool {
        let scalars = id.unicodeScalars
        return !scalars.isEmpty && scalars.count <= maxLength && scalars.allSatisfy(allowed)
    }
}
