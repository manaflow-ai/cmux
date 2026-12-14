public import Foundation

/// A cloud speech-to-text provider cmux can transcribe with directly inside the composer.
public enum CloudDictationProvider: String, Equatable, Hashable, Sendable, CaseIterable {
    case openAI = "openai"
    case gemini = "gemini"

    /// Environment variables holding this provider's API key, in lookup priority order.
    /// Matches `AIProvider.apiKeyEnvironmentKeys` in `CmuxNextCodeRouter`.
    public var environmentKeys: [String] {
        switch self {
        case .openAI: ["OPENAI_API_KEY"]
        case .gemini: ["GEMINI_API_KEY", "GOOGLE_API_KEY"]
        }
    }

    /// Account name used by `KeychainProviderKeyStore` under `<bundle-id>.ai-provider-keys`.
    public var keychainAccount: String { rawValue }

    /// Product name (never localized).
    public var displayName: String {
        switch self {
        case .openAI: "ChatGPT"
        case .gemini: "Gemini"
        }
    }
}

/// An API credential for one cloud dictation provider.
///
/// The API key is redacted from string conversions so logs and diagnostics never expose it.
public struct CloudDictationCredential: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let provider: CloudDictationProvider
    public let apiKey: String

    public init(provider: CloudDictationProvider, apiKey: String) {
        self.provider = provider
        self.apiKey = apiKey
    }

    public var description: String {
        "CloudDictationCredential(provider: \(provider.rawValue), apiKey: <redacted>)"
    }

    public var debugDescription: String { description }
}

/// Resolves OpenAI and Gemini API credentials off the main actor.
public protocol CloudDictationCredentialResolving: Sendable {
    /// Providers for which a usable API key is configured (environment or cmux Keychain).
    /// Implementations should avoid decrypting Keychain secrets when only checking availability.
    func availableProviders() async -> Set<CloudDictationProvider>

    /// Returns the API credential for `provider`, or `nil` when none is configured.
    func credential(for provider: CloudDictationProvider) async -> CloudDictationCredential?
}
