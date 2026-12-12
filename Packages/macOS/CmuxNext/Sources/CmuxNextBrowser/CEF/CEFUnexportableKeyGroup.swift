import Foundation
import Security

/// Optional API 44 DBSC shim symbols resolved once when `libcmux_cef_shim` loads (CMUX-2534).
nonisolated struct CEFShimDBSC: Sendable {
    let setUnexportableKeyAccessGroup: (@convention(c) (UnsafePointer<CChar>?) -> Int32)?
    let dbscIsSupported: (@convention(c) () -> Int32)?

    init(_ r: CEFShimLibrary.Resolver) {
        setUnexportableKeyAccessGroup = r.optional("cmux_shim_set_unexportable_key_access_group")
        dbscIsSupported = r.optional("cmux_shim_dbsc_is_supported")
    }
}

/// Resolves and applies the running app's signed macOS keychain access group for
/// Chromium's Secure Enclave unexportable keys used by Device Bound Session
/// Credentials (DBSC, CMUX-2534, CEF fork API 44).
///
/// Only groups actually granted by a team-signed binary's entitlements are
/// returned so unsigned/ad-hoc binaries never pass a fabricated group that
/// macOS would reject with `errSecMissingEntitlement` (-34018).
public nonisolated struct CEFUnexportableKeyGroup: Sendable {
    public init() {}

    /// Minimum CEF fork API version exporting DBSC keychain group hooks.
    public static let minimumForkAPIVersion: Int32 = 44

    /// Reads the current team-signed process's entitlements (cached once) and returns
    /// the exact `<teamID>.<bundleID>` access group if granted.
    public static func current() -> String? {
        current(bundleIdentifier: Bundle.main.bundleIdentifier)
    }

    public static func current(bundleIdentifier: String?) -> String? {
        guard let snapshot = cachedProcessEntitlements else { return nil }
        return resolve(
            bundleIdentifier: bundleIdentifier,
            keychainAccessGroups: snapshot.keychainAccessGroups,
            applicationIdentifier: snapshot.applicationIdentifier
        )
    }

    /// Pure selection logic: prefers an exact `<teamPrefix>.<bundleID>` entry in
    /// `keychain-access-groups` where `<teamPrefix>` is a single ASCII alphanumeric
    /// label (ignoring wildcards, placeholders, multi-dot prefixes, and `.webauthn`/
    /// `.shared` sub-groups), then falls back to `com.apple.application-identifier`.
    public static func resolve(bundleIdentifier: String?, entitlements: [String: Any]?) -> String? {
        guard let entitlements else { return nil }
        return resolve(
            bundleIdentifier: bundleIdentifier,
            keychainAccessGroups: entitlements["keychain-access-groups"] as? [String],
            applicationIdentifier: entitlements["com.apple.application-identifier"] as? String
        )
    }

    private static func resolve(
        bundleIdentifier: String?,
        keychainAccessGroups: [String]?,
        applicationIdentifier: String?
    ) -> String? {
        guard let bundleID = bundleIdentifier,
              !bundleID.isEmpty,
              !bundleID.contains("*"),
              !bundleID.contains(where: \.isWhitespace) else { return nil }
        let suffix = "." + bundleID
        func matches(_ candidate: String) -> Bool {
            guard candidate.hasSuffix(suffix), candidate.count > suffix.count else { return false }
            let prefix = candidate.dropLast(suffix.count)
            return !prefix.isEmpty && prefix.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        }
        if let groups = keychainAccessGroups {
            for group in groups where matches(group) {
                return group
            }
        }
        if let appID = applicationIdentifier, matches(appID) {
            return appID
        }
        return nil
    }

    /// Lazy entrypoint used by `CEFRuntime.initialize`: gates on real keychain,
    /// API >= 44, and resolved shim symbol BEFORE calling `SecCodeCopySelf` so DEV
    /// and pre-API-44 launches perform zero main-thread codesign I/O.
    @discardableResult
    static func configureIfSupported(
        useMockKeychain: Bool,
        forkAPIVersion: Int32,
        set: (@convention(c) (UnsafePointer<CChar>?) -> Int32)?
    ) -> Bool {
        guard !useMockKeychain, forkAPIVersion >= minimumForkAPIVersion, let set else { return false }
        return apply(group: current(), useMockKeychain: false, set: set)
    }

    /// Passes `group` to the CEF fork before `CefInitialize`. No-ops on mock
    /// keychain builds, unsigned builds (`group == nil`), or CEF < API 44.
    @discardableResult
    static func apply(
        group: String?,
        useMockKeychain: Bool,
        set: (@convention(c) (UnsafePointer<CChar>?) -> Int32)?
    ) -> Bool {
        guard !useMockKeychain, let group, !group.isEmpty, let set else { return false }
        return group.withCString { set($0) } == 1
    }

    private struct ProcessEntitlementsSnapshot: Sendable {
        let keychainAccessGroups: [String]?
        let applicationIdentifier: String?
    }

    private static let cachedProcessEntitlements: ProcessEntitlementsSnapshot? = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let team = dict[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty,
              let entitlements = dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any] else { return nil }
        return ProcessEntitlementsSnapshot(
            keychainAccessGroups: entitlements["keychain-access-groups"] as? [String],
            applicationIdentifier: entitlements["com.apple.application-identifier"] as? String
        )
    }()
}
