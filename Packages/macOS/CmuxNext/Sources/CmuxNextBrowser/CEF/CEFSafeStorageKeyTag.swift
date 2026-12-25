import Foundation

/// One key Chromium has encrypted cmux's Safe Storage values with on macOS: the 3-byte prefix it writes before each
/// value and the PBKDF2 salt it derives the AES key with from the password in cmux's own keychain item.
nonisolated struct CEFSafeStorageKey: Hashable, Sendable, CustomStringConvertible {
    let tag: Data
    let salt: Data

    init(tag: String, salt: String) {
        self.tag = Data(tag.utf8)
        self.salt = Data(salt.utf8)
    }

    var description: String { String(decoding: tag, as: UTF8.self) }
}

/// Which Safe Storage key cmux's Chromium encrypts with, and every key a shipped cmux Chromium ever wrote.
///
/// Chromium deletes a cookie it cannot decrypt whenever any key is available, and the fork's
/// `cmux_cookies_keep_undecryptable` keeps one only while no key encrypts at all. So a build whose Chromium picks
/// another key than the build before it signs the person out of every site at its first launch. That happened twice:
///
/// - #75865 (CEF 159, 2026-12-07) turned on Chromium 159's `KeychainKeyProviderUserDataDirProtection`. cmux's root
///   was not `GetDefaultUserDataDirectory()` (no `CrProductDirName`), so Chromium replaced `"v10"` (`saltysalt`) with
///   `UnavailableKeyProvider("v10")`, wrote `"v11"` (`pepper`) and dropped every `"v10"` cookie.
/// - #76493 set `CrProductDirName`, so Chromium picked `"v10"` again, had no `"v11"` provider and dropped every
///   `"v11"` cookie of the 159 window.
///
/// ``active(root:productDirName:applicationSupport:switches:)`` predicts the key from the same inputs Chromium reads,
/// and ``CEFKeyTagMigration`` moves every value under another ``known`` key to it before `CefInitialize`, whichever
/// way the key changed. ``verifiedChromiumMajor`` names the Chromium whose key choice this was checked against;
/// `CEFSafeStorageKeyTagTests` fails a CEF roll to another major until someone checks the new one.
nonisolated enum CEFSafeStorageKeyTag {
    /// Chromium's macOS key since the first release: `keychain_key_provider.mm`.
    static let v10 = CEFSafeStorageKey(tag: "v10", salt: "saltysalt")
    /// Chromium 159's key for a user data dir that is not the default one (`browser_process_impl.cc`).
    static let v11 = CEFSafeStorageKey(tag: "v11", salt: "pepper")
    /// Every key a shipped cmux Chromium wrote with cmux's own item. Never remove one: rows under it can still be on
    /// disk, and a key missing here is a key whose rows Chromium deletes. A roll that adds a key adds it here.
    static let known: [CEFSafeStorageKey] = [v10, v11]
    /// The Chromium major whose key choice (``active(root:productDirName:applicationSupport:switches:)``) and key
    /// list (``known``) were read from its source. Raise it only after reading the new Chromium's
    /// `components/os_crypt/async/browser/keychain_key_provider.mm`, `chrome/browser/browser_process_impl.cc`
    /// (`KeychainKeyProviderUserDataDirProtection`) and `chrome/common/chrome_paths*.cc` (`IsUsingDefaultDataDirectory`).
    static let verifiedChromiumMajor = 159
    /// Chromium 159's feature that switches a non-default user data dir to ``v11``.
    static let userDataDirProtection = "KeychainKeyProviderUserDataDirProtection"

    /// The key Chromium 159 encrypts with for `root`: ``v11`` when `KeychainKeyProviderUserDataDirProtection` is on
    /// and `DIR_USER_DATA` is not `GetDefaultUserDataDirectory()` (Application Support with the outer bundle's
    /// `CrProductDirName` appended), else ``v10``. Chromium compares the two as `FilePath`s: exact strings, a trailing
    /// slash of the name included, so this compares the paths as written, never standardized (`standardizedFileURL`
    /// drops `/private` from `/private/var`). Nil when a symlink is on `root`'s path: whether Chromium resolves it
    /// before comparing decides the key, and a wrong guess moves every value to the key Chromium deletes, so no value
    /// moves then.
    static func active(root: URL, productDirName: String?, applicationSupport: URL?, switches: [String]) -> CEFSafeStorageKey? {
        if featureList(switches, "disable-features").contains(userDataDirProtection) { return v10 }
        guard let productDirName, !productDirName.isEmpty, let applicationSupport else { return v11 }
        let written = trimmedPath(root)
        if let resolved = resolvedPath(written), resolved != written { return nil }
        return trimmedPath(applicationSupport) + "/" + productDirName == written ? v10 : v11
    }

    /// This app's `CrProductDirName` (the outer bundle's, which Chromium reads: `chrome_paths_mac.mm`).
    static var appProductDirName: String? { Bundle.main.object(forInfoDictionaryKey: "CrProductDirName") as? String }

    /// This user's Application Support folder, the parent Chromium puts `CrProductDirName` in.
    static var userApplicationSupport: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    /// The features one kind of Chromium feature switch (`disable-features`) lists, across every such switch.
    private static func featureList(_ switches: [String], _ name: String) -> Set<String> {
        let prefixes = [name + "=", "--" + name + "="]
        var result: Set<String> = []
        for argument in switches {
            guard let prefix = prefixes.first(where: { argument.hasPrefix($0) }) else { continue }
            for item in argument.dropFirst(prefix.count).split(separator: ",") {
                result.insert(String(item.split(separator: ":").first ?? item))
            }
        }
        return result
    }

    /// `path` with every symlink resolved (`realpath`), or nil when it does not exist yet.
    private static func resolvedPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// `url`'s path without a trailing slash (`FilePath::Append` strips the base's before it appends).
    private static func trimmedPath(_ url: URL) -> String {
        var path = url.path(percentEncoded: false)
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}
