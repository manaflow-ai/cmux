import Foundation
import Security

/// Optional API 44 DBSC shim symbols resolved once when `libcmux_cef_shim` loads (CMUX-2534).
nonisolated struct CEFShimDBSC: @unchecked Sendable {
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
/// Only groups actually granted by the running binary's signed entitlements are
/// returned so unsigned/ad-hoc test binaries never pass a fabricated group that
/// macOS would reject with `errSecMissingEntitlement` (-34018).
public nonisolated struct CEFUnexportableKeyGroup: Sendable {
    public init() {}

    /// Reads the current signed process's entitlements and returns the exact
    /// `<teamID>.<bundleID>` access group if granted.
    public static func current(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> String? {
        resolve(bundleIdentifier: bundleIdentifier, entitlements: currentProcessEntitlements())
    }

    /// Pure selection logic: prefers an exact `<prefix>.<bundleID>` entry in
    /// `keychain-access-groups` (ignoring wildcards and `.webauthn`/`.shared`
    /// sub-groups), then falls back to an exact `com.apple.application-identifier`
    /// matching `<prefix>.<bundleID>`.
    public static func resolve(bundleIdentifier: String?, entitlements: [String: Any]?) -> String? {
        guard let bundleID = bundleIdentifier, !bundleID.isEmpty, let entitlements else { return nil }
        let suffix = "." + bundleID
        if let groups = entitlements["keychain-access-groups"] as? [String] {
            for group in groups where !group.contains("*") && group.hasSuffix(suffix) && group.count > suffix.count {
                return group
            }
        }
        if let appID = entitlements["com.apple.application-identifier"] as? String,
           !appID.contains("*"), appID.hasSuffix(suffix), appID.count > suffix.count {
            return appID
        }
        return nil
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

    private static func currentProcessEntitlements() -> [String: Any]? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
    }
}
