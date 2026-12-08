public import Foundation
import Security

/// Where the app keeps its `FrontendInstallKey`, one per daemon session.
/// Only unsigned or ad-hoc builds have one: a 0600 file in the build's 0700
/// state directory (or `<nextSupport>/sessions/<session>` when the daemon uses
/// cmux-tui's default root, as an unsigned `com.cmuxterm.app` does; the known
/// DEV gap in identity.md). A signed build has none: its daemon accepts only
/// the code signature, so a key would grant nothing, and no Keychain item or
/// file is created.
public protocol FrontendInstallKeyStore: Sendable {
    /// The stored key, created on first use. Nil when it cannot be read or
    /// written: the app then proves nothing.
    func loadOrCreate() -> FrontendInstallKey?
}

public struct FrontendInstallKeyStores {
    public init() {}

    /// The store for this app process, or nil. `team` is this process's Team
    /// ID: a signed build gets no store, whatever sits in its state directory.
    public static func forApp(stateDirectory: URL?,
                              session: String? = nil,
                              nextSupport: URL? = nil,
                              team: String? = CodeSigningTeam.current()) -> (any FrontendInstallKeyStore)? {
        guard team == nil else { return nil }
        let directory: URL?
        if let stateDirectory {
            directory = stateDirectory
        } else if let session, let nextSupport {
            directory = nextSupport.appendingPathComponent("sessions/\(session)", isDirectory: true)
        } else {
            directory = nil
        }
        guard let directory else { return nil }
        return FileFrontendInstallKeyStore(file: directory.appendingPathComponent("frontend-install-key"))
    }
}

/// This process's code signing Team ID, if it has one.
public struct CodeSigningTeam {
    public init() {}

    /// Read once per process: the signature of a running process does not change. Three
    /// callers asked at launch on the main thread (the daemon prestart, CloudService and the
    /// Chief's launcher), three SecCode reads each, which Security reports as main-thread
    /// calls that "may lead to UI unresponsiveness".
    public static func current() -> String? { cached }

    private static let cached: String? = read()

    private static func read() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let dictionary: [String: Any] = information as? [String: Any] else { return nil }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }
}
