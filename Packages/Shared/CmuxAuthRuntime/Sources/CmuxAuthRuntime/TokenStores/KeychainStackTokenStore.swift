import Foundation
#if canImport(Security)
import Security
#endif

/// Data-protection-keychain token store.
///
/// On macOS this is the primary store on Release builds (which carry a
/// keychain-access-groups entitlement). Ad-hoc Debug builds fail keychain
/// writes with `errSecMissingEntitlement`; ``FallbackTokenStore`` detects that
/// and routes to ``FileStackTokenStore`` instead.
///
/// ```swift
/// let store = KeychainStackTokenStore(
///     service: KeychainStackTokenStore.serviceName(bundleIdentifier: Bundle.main.bundleIdentifier)
/// )
/// ```
public actor KeychainStackTokenStore: StackAuthTokenStoreProtocol {
    private static let accessTokenAccount = "cmux-auth-access-token"
    private static let refreshTokenAccount = "cmux-auth-refresh-token"
    #if canImport(Security)
    static let keychainAccessibility = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String
    #endif
    private let service: String
    private let accessGroup: String?
    private let legacyProjectID: String?
    private let log = AuthDebugLog()

    private var cachedAccessToken: String?
    private var cachedRefreshToken: String?
    /// Reads that failed with a keychain error rather than finding the item
    /// or definitively not finding it (`errSecItemNotFound`). See
    /// ``TokenReadFailureReporting``.
    private var readFailures: UInt64 = 0
    /// The token bytes per account this store last saw stored with
    /// ``keychainAccessibility`` (it wrote them, or a read moved them there).
    /// A read of the same bytes skips the accessibility update: on air-blue
    /// (NIGHTLY 87d1cac, idle) every token read also wrote the item, about 26
    /// reads a second, which kept secd and coreauthd near a core between them.
    /// Other bytes (another process of this bundle rewrote the item) still
    /// get the update once.
    private var hardenedTokens: [String: Data] = [:]
    /// Accessibility updates a read ran (tests: a repeat read runs none).
    private var readAccessibilityUpdates: UInt64 = 0

    /// Creates a Keychain store writing under one exact signed access group.
    ///
    /// - Parameters:
    ///   - service: The bundle-scoped Keychain service.
    ///   - accessGroup: The app's exact signed Keychain access group.
    ///   - legacyProjectID: The Stack project whose older account-only items
    ///     may be adopted from this same access group.
    public init(
        service: String,
        accessGroup: String? = nil,
        legacyProjectID: String? = nil
    ) {
        self.service = service
        self.accessGroup = accessGroup
        self.legacyProjectID = legacyProjectID
    }

    /// How many token reads failed with a keychain error (for example
    /// `errSecInteractionNotAllowed` or a refused read) instead of answering
    /// found or not found. A nil token from a read that bumped this is
    /// unknown, not absent.
    public func tokenReadFailureCount() async -> UInt64 { readFailures }

    /// How many accessibility updates token reads ran in this store.
    func readAccessibilityUpdateCount() -> UInt64 { readAccessibilityUpdates }

    /// Whether a read of `data` must still move the item to
    /// ``keychainAccessibility``: only bytes this store has not already seen
    /// stored that way.
    static func readNeedsAccessibilityUpdate(_ data: Data, hardened: Data?) -> Bool {
        hardened != data
    }

    /// Whether a keychain status says "not readable right now" rather than
    /// "nothing here" or a refusal that repeats on every read:
    /// `errSecInteractionNotAllowed` (-25308, locked or no UI allowed),
    /// `errSecAuthFailed` (-25293, the read refused in hq#8831) and
    /// `errSecNotAvailable` (-25291, no keychain available yet).
    static func isTransientReadFailure(_ status: Int32) -> Bool {
        status == -25308 || status == -25293 || status == -25291
    }

    /// The keychain service name auth tokens are stored under, namespaced by
    /// bundle id so tagged dev builds don't clobber the stable app's session.
    /// - Parameter bundleIdentifier: The app's bundle identifier (the caller
    ///   reads `Bundle.main`; this type never does).
    public static func serviceName(bundleIdentifier: String?) -> String {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else {
            return "com.cmuxterm.app.auth"
        }
        return "\(bundleIdentifier).auth"
    }

    public func getStoredAccessToken() async -> String? {
        if let cachedAccessToken { return cachedAccessToken }
        return readOrAdoptLegacyToken(
            account: Self.accessTokenAccount,
            legacyAccount: legacyProjectID.map { "stack-auth-access-\($0)" }
        )
    }

    public func getStoredRefreshToken() async -> String? {
        if let cachedRefreshToken { return cachedRefreshToken }
        return readOrAdoptLegacyToken(
            account: Self.refreshTokenAccount,
            legacyAccount: legacyProjectID.map { "stack-auth-refresh-\($0)" }
        )
    }

    public func setTokens(accessToken: String?, refreshToken: String?) async {
        _ = await trySetTokens(accessToken: accessToken, refreshToken: refreshToken)
    }

    /// Same as `setTokens` but returns whether every keychain operation
    /// actually succeeded. Used by ``FallbackTokenStore`` to decide when to
    /// give up on Keychain and route to the file store.
    public func trySetTokens(accessToken: String?, refreshToken: String?) async -> Bool {
        log.log("keychain.setTokens: hasAccess=\(accessToken?.isEmpty == false) hasRefresh=\(refreshToken?.isEmpty == false)")
        cachedAccessToken = (accessToken?.isEmpty == false) ? accessToken : nil
        cachedRefreshToken = (refreshToken?.isEmpty == false) ? refreshToken : nil

        var allOK = true
        if let accessToken, !accessToken.isEmpty {
            allOK = keychainWrite(accessToken, account: Self.accessTokenAccount) && allOK
        } else {
            keychainDelete(account: Self.accessTokenAccount)
        }
        if let refreshToken, !refreshToken.isEmpty {
            allOK = keychainWrite(refreshToken, account: Self.refreshTokenAccount) && allOK
        } else {
            keychainDelete(account: Self.refreshTokenAccount)
        }
        return allOK
    }

    public func clearTokens() async {
        log.log("clearTokens called")
        cachedAccessToken = nil
        cachedRefreshToken = nil
        if !hardenTokensBeforeClear() {
            log.log("clearTokens continuing after one or more accessibility preflights failed")
        }
        keychainDelete(account: Self.accessTokenAccount)
        keychainDelete(account: Self.refreshTokenAccount)
        deleteLegacyTokens()
    }

    @discardableResult
    public func clearTokensIfCurrent(accessToken: String?, refreshToken: String?) async -> Bool {
        let snapshot = AuthTokenSnapshot(
            accessToken: readOrAdoptLegacyToken(
                account: Self.accessTokenAccount,
                legacyAccount: legacyProjectID.map { "stack-auth-access-\($0)" }
            ),
            refreshToken: readOrAdoptLegacyToken(
                account: Self.refreshTokenAccount,
                legacyAccount: legacyProjectID.map { "stack-auth-refresh-\($0)" }
            )
        )
        guard snapshot.matches(expectedAccessToken: accessToken, expectedRefreshToken: refreshToken) else {
            log.log("keychain.clearTokensIfCurrent: skipped stale clear")
            return false
        }
        log.log("keychain.clearTokensIfCurrent: cleared matching tokens")
        await clearTokens()
        return true
    }

    /// Replaces tokens only while the stored refresh token is still `compareRefreshToken`.
    ///
    /// The compare value is the staleness guard. A double-nil replacement is the
    /// Stack SDK's `RefreshOutcome.definitivelyRejected` clear, and must delete
    /// the persisted session once the current refresh token still matches.
    public func compareAndSet(
        compareRefreshToken: String,
        newRefreshToken: String?,
        newAccessToken: String?
    ) async {
        let current = readOrAdoptLegacyToken(
            account: Self.refreshTokenAccount,
            legacyAccount: legacyProjectID.map { "stack-auth-refresh-\($0)" }
        )
        let matches = current == compareRefreshToken
        log.log("keychain.compareAndSet: matches=\(matches) hasNewRefresh=\(newRefreshToken?.isEmpty == false) hasNewAccess=\(newAccessToken?.isEmpty == false) \(AccessTokenLifetime.logFields(newAccessToken))")
        guard matches else { return }
        if newRefreshToken == nil && newAccessToken == nil {
            log.log("keychain.compareAndSet: refresh failed with a definitive rejection; cleared the stored session")
        }
        await setTokens(accessToken: newAccessToken, refreshToken: newRefreshToken)
    }

#if canImport(Security)
    private func readOrAdoptLegacyToken(
        account: String,
        legacyAccount: String?
    ) -> String? {
        if let current = keychainRead(account: account) {
            if accessGroup != nil,
               let legacyAccount,
               !hardenLegacyTokenIfPresent(account: legacyAccount, deleteAfterHardening: true) {
                return nil
            }
            return current
        }
        // Legacy account-only items are ambiguous without the exact signed
        // access group. Never let a caller using the current-token-only API
        // adopt another installed cmux bundle's Stack session.
        guard accessGroup != nil,
              let legacyAccount,
              let legacy = keychainReadLegacy(account: legacyAccount),
              keychainWrite(legacy, account: account) else {
            return nil
        }
        _ = keychainDeleteLegacy(account: legacyAccount)
        return legacy
    }

    private func deleteLegacyTokens() {
        guard accessGroup != nil, let legacyProjectID else { return }
        _ = keychainDeleteLegacy(account: "stack-auth-access-\(legacyProjectID)")
        _ = keychainDeleteLegacy(account: "stack-auth-refresh-\(legacyProjectID)")
    }

    private func hardenTokensBeforeClear() -> Bool {
        var allOK = true
        allOK = hardenCurrentTokenIfPresent(account: Self.accessTokenAccount) && allOK
        allOK = hardenCurrentTokenIfPresent(account: Self.refreshTokenAccount) && allOK
        guard accessGroup != nil, let legacyProjectID else { return allOK }
        allOK = hardenLegacyTokenIfPresent(
            account: "stack-auth-access-\(legacyProjectID)",
            deleteAfterHardening: false
        ) && allOK
        allOK = hardenLegacyTokenIfPresent(
            account: "stack-auth-refresh-\(legacyProjectID)",
            deleteAfterHardening: false
        ) && allOK
        return allOK
    }

    private func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    /// No data-protection flag: the legacy Stack SDK's items. These calls run only with an access group,
    /// which only the iOS app passes, where every item is data-protection; a macOS login-Keychain read
    /// would need the app's `LoginKeychain` switch, which the no-prompt context does not reach.
    private func legacyBaseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            // The legacy Stack SDK omitted this attribute when adding items,
            // which Keychain persists as the empty service. An omitted query
            // attribute is a wildcard and could match another credential.
            kSecAttrService as String: "",
            kSecAttrAccount as String: account,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    /// Counts a read that failed for a moment: the keychain answered that it
    /// could not be read now, not that it holds nothing. A permanent refusal
    /// (`errSecMissingEntitlement` on an ad-hoc build, a bad query) is not
    /// counted: it answers the same on every read, so counting it would keep
    /// a dead session signed in for good.
    private func noteReadStatus(_ status: OSStatus) {
        if Self.isTransientReadFailure(status) { readFailures &+= 1 }
    }

    // Every call below carries a no-prompt context: a Keychain that would ask answers
    // errSecInteractionNotAllowed, a transient read failure (no session is cleared or adopted).
    private func keychainRead(account: String) -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(KeychainNoPromptContext.applied(to: query) as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            if status != errSecItemNotFound {
                noteReadStatus(status)
                log.log("keychain READ status=\(status) account=\(account)")
            }
            return nil
        }
        guard Self.readNeedsAccessibilityUpdate(data, hardened: hardenedTokens[account]) else {
            return String(data: data, encoding: .utf8)
        }
        readAccessibilityUpdates &+= 1
        let migrationStatus = SecItemUpdate(
            KeychainNoPromptContext.applied(to: baseQuery(account: account)) as CFDictionary,
            [kSecAttrAccessible as String: Self.keychainAccessibility] as CFDictionary
        )
        guard migrationStatus == errSecSuccess else {
            // The item exists; withholding it is not "no session".
            noteReadStatus(migrationStatus)
            log.log("keychain ACCESSIBILITY UPDATE status=\(migrationStatus) account=\(account)")
            return nil
        }
        hardenedTokens[account] = data
        return String(data: data, encoding: .utf8)
    }

    private func keychainWrite(_ value: String, account: String) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }
        let lookup = baseQuery(account: account)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: Self.keychainAccessibility,
        ]
        let updateStatus = SecItemUpdate(
            KeychainNoPromptContext.applied(to: lookup) as CFDictionary,
            attributes as CFDictionary
        )
        if updateStatus == errSecSuccess {
            hardenedTokens[account] = data
            return true
        }
        if updateStatus != errSecItemNotFound {
            log.log("keychain UPDATE status=\(updateStatus) account=\(account)")
        }
        var insert = lookup
        insert.merge(attributes) { _, new in new }
        let addStatus = SecItemAdd(KeychainNoPromptContext.applied(to: insert) as CFDictionary, nil)
        if addStatus != errSecSuccess {
            log.log("keychain ADD status=\(addStatus) account=\(account)")
            return false
        }
        hardenedTokens[account] = data
        return true
    }

    private func keychainDelete(account: String) {
        hardenedTokens[account] = nil
        _ = SecItemDelete(KeychainNoPromptContext.applied(to: baseQuery(account: account)) as CFDictionary)
    }

    private func keychainReadLegacy(account: String) -> String? {
        var query = legacyBaseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(KeychainNoPromptContext.applied(to: query) as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            if status != errSecItemNotFound {
                noteReadStatus(status)
                log.log("keychain legacy READ status=\(status) account=\(account)")
            }
            return nil
        }
        guard hardenLegacyTokenIfPresent(account: account, deleteAfterHardening: false) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func hardenLegacyTokenIfPresent(account: String, deleteAfterHardening: Bool) -> Bool {
        guard accessGroup != nil else { return false }
        let query = legacyBaseQuery(account: account)
        let status = SecItemUpdate(
            KeychainNoPromptContext.applied(to: query) as CFDictionary,
            [kSecAttrAccessible as String: Self.keychainAccessibility] as CFDictionary
        )
        if status == errSecItemNotFound { return true }
        guard status == errSecSuccess else {
            // The legacy item exists; a refused update withholds it, which is not "no session".
            noteReadStatus(status)
            log.log("keychain legacy ACCESSIBILITY UPDATE status=\(status) account=\(account)")
            return false
        }
        if deleteAfterHardening { _ = keychainDeleteLegacy(account: account) }
        return true
    }

    private func hardenCurrentTokenIfPresent(account: String) -> Bool {
        let status = SecItemUpdate(
            KeychainNoPromptContext.applied(to: baseQuery(account: account)) as CFDictionary,
            [kSecAttrAccessible as String: Self.keychainAccessibility] as CFDictionary
        )
        if status == errSecItemNotFound { return true }
        guard status == errSecSuccess else {
            log.log("keychain ACCESSIBILITY PREFLIGHT status=\(status) account=\(account)")
            return false
        }
        return true
    }

    @discardableResult
    private func keychainDeleteLegacy(account: String) -> Bool {
        let status = SecItemDelete(KeychainNoPromptContext.applied(to: legacyBaseQuery(account: account)) as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound {
            log.log("keychain legacy DELETE status=\(status) account=\(account)")
            return false
        }
        return true
    }
#else
    private func hardenTokensBeforeClear() -> Bool { true }
    private func readOrAdoptLegacyToken(account: String, legacyAccount: String?) -> String? { nil }
    private func deleteLegacyTokens() {}
    private func keychainRead(account: String) -> String? { nil }
    private func keychainWrite(_ value: String, account: String) -> Bool { false }
    private func keychainDelete(account: String) {}
#endif
}
