import Foundation

/// The one place that knows which concrete adapter, login flow, and import
/// source belong to each `Provider` case.
///
/// `App/` and `UI/` ask the registry by case and never name an adapter, so a
/// third provider is added here and in `Providers/` only (ISC-39, ISC-41).
struct ProviderRegistry: Sendable {
    private let anthropic: AnthropicProvider
    private let openAI: OpenAIProvider
    private let antigravity: AntigravityProvider

    init(client: HTTPClient = URLSessionHTTPClient(), diagnostics: Diagnostics? = nil) {
        anthropic = AnthropicProvider(client: client, diagnostics: diagnostics)
        openAI = OpenAIProvider(client: client, diagnostics: diagnostics)
        antigravity = AntigravityProvider(client: client, diagnostics: diagnostics)
    }

    /// The usage adapter for a provider.
    func usageProvider(for provider: Provider) -> any UsageProvider {
        switch provider {
        case .anthropic: return anthropic
        case .openai: return openAI
        case .antigravity: return antigravity
        }
    }

    /// Every adapter keyed by case, for the poll scheduler.
    var usageProviders: [Provider: any UsageProvider] {
        Dictionary(uniqueKeysWithValues: Provider.allCases.map { ($0, usageProvider(for: $0)) })
    }

    /// The browser login flow for a provider.
    func login(for provider: Provider, client: HTTPClient) -> any OAuthLogin {
        switch provider {
        case .anthropic: return AnthropicLogin(client: client, provider: anthropic)
        case .openai: return OpenAILogin(client: client, provider: openAI)
        case .antigravity: return AntigravityLogin(client: client, provider: antigravity)
        }
    }

    /// Whether the provider's import source could exist on this Mac. A
    /// file-existence check at most; nothing is read until the user imports
    /// (ISC-137). Keychain-backed sources (Claude Code, Antigravity CLI) are
    /// always offered because checking the Keychain is the same as reading it.
    func importSourceExists(for provider: Provider) -> Bool {
        switch provider {
        case .anthropic, .antigravity:
            return true
        case .openai:
            let file = CredentialImport.codexAuthFile(
                environment: ProcessInfo.processInfo.environment,
                home: FileManager.default.homeDirectoryForCurrentUser
            )
            return FileManager.default.fileExists(atPath: file.path)
        }
    }

    /// Reads the other tool's login now. Called only from the import action.
    func importCandidates(for provider: Provider) -> [ImportCandidate] {
        switch provider {
        case .anthropic: return CredentialImport.claudeCodeCandidates()
        case .openai: return CredentialImport.codexCandidates()
        case .antigravity: return CredentialImport.antigravityCandidates()
        }
    }
}
