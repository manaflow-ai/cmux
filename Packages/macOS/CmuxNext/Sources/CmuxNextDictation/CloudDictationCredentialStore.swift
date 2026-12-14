import CmuxNextCompat
public import Foundation
#if canImport(Security)
import Security
#endif

/// Resolves OpenAI and Gemini API keys from the process environment and cmux's
/// `<bundle-id>.ai-provider-keys` Keychain store without touching the main actor
/// or showing Keychain UI prompts.
public actor SystemCloudDictationCredentialStore: CloudDictationCredentialResolving {
    public typealias EnvironmentProvider = @Sendable () -> [String: String]
    public typealias KeychainSavedProbe = @Sendable () -> Set<CloudDictationProvider>
    public typealias KeychainKeyReader = @Sendable (CloudDictationProvider) -> String?

    private let environment: EnvironmentProvider
    private let keychainSaved: KeychainSavedProbe
    private let keychainRead: KeychainKeyReader

    public init(
        environment: @escaping EnvironmentProvider = SystemCloudDictationCredentialStore.defaultEnvironment,
        keychainSaved: @escaping KeychainSavedProbe = SystemCloudDictationCredentialStore.defaultSavedKeychainProviders,
        keychainRead: @escaping KeychainKeyReader = SystemCloudDictationCredentialStore.defaultReadKeychainKey
    ) {
        self.environment = environment
        self.keychainSaved = keychainSaved
        self.keychainRead = keychainRead
    }

    public func availableProviders() async -> Set<CloudDictationProvider> {
        let env = environment()
        var available: Set<CloudDictationProvider> = []
        for provider in CloudDictationProvider.allCases {
            if Self.environmentKey(for: provider, in: env) != nil {
                available.insert(provider)
            }
        }
        if available.count < CloudDictationProvider.allCases.count {
            available.formUnion(keychainSaved())
        }
        return available
    }

    public func credential(for provider: CloudDictationProvider) async -> CloudDictationCredential? {
        if let envKey = Self.environmentKey(for: provider, in: environment()) {
            return CloudDictationCredential(provider: provider, apiKey: envKey)
        }
        guard let stored = keychainRead(provider)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              Self.looksLikeAPIKey(stored) else {
            return nil
        }
        return CloudDictationCredential(provider: provider, apiKey: stored)
    }

    /// Keychain service matching `KeychainProviderKeyStore.service(bundleID:)`.
    public static func keychainService(bundleID: String?) -> String {
        let trimmed = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = (trimmed?.isEmpty == false ? trimmed : nil) ?? "com.cmuxterm.app.next"
        return "\(id).ai-provider-keys"
    }

    /// Matches `CredentialResolver.looksLikeKey`: one printable ASCII token of plausible length.
    public static func looksLikeAPIKey(_ value: String) -> Bool {
        (16...4096).contains(value.count)
            && value.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
    }

    static func environmentKey(for provider: CloudDictationProvider, in environment: [String: String]) -> String? {
        for name in provider.environmentKeys {
            guard let raw = environment[name]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { continue }
            return looksLikeAPIKey(raw) ? raw : nil
        }
        return nil
    }

    public static func defaultEnvironment() -> [String: String] {
        ProcessInfo.processInfo.environment
    }

    /// Presence check by Keychain attributes only (never decrypts secrets, never prompts).
    public static func defaultSavedKeychainProviders() -> Set<CloudDictationProvider> {
        #if canImport(Security)
        let service = keychainService(bundleID: Bundle.main.bundleIdentifier)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        let query = KeychainNoPromptContext.applied(to: baseQuery)
        var result: CFTypeRef?
        let status = LoginKeychain().withoutUI {
            SecItemCopyMatching(query as CFDictionary, &result)
        }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            return []
        }
        var found: Set<CloudDictationProvider> = []
        for item in items {
            if let account = item[kSecAttrAccount as String] as? String,
               let provider = CloudDictationProvider(rawValue: account) {
                found.insert(provider)
            }
        }
        return found
        #else
        return []
        #endif
    }

    /// Reads one saved provider key from cmux's Keychain without prompting.
    public static func defaultReadKeychainKey(_ provider: CloudDictationProvider) -> String? {
        #if canImport(Security)
        let service = keychainService(bundleID: Bundle.main.bundleIdentifier)
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: provider.keychainAccount,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        let query = KeychainNoPromptContext.applied(to: baseQuery)
        var result: CFTypeRef?
        let status = LoginKeychain().withoutUI {
            SecItemCopyMatching(query as CFDictionary, &result)
        }
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
        #else
        return nil
        #endif
    }
}
