import CmuxNextCompat
public import Foundation

/// What detection needs from the system: a home directory (a fixture folder
/// in tests and test launches) and a way to find installed apps.
public struct ImportEnvironment: Sendable {
    public var homeDirectory: URL
    /// Finds an app by bundle id; nil when it is not installed.
    public var locateApp: @Sendable (String) -> URL?
    /// Finds an app by name ("Fellou" for Fellou.app), for registry rows
    /// whose bundle id is not verified; nil when it is not installed.
    public var locateAppNamed: @Sendable (String) -> URL?
    /// The browser storage Keychain items by name (never their passwords), so
    /// a browser the registry names no item for still finds its own.
    public var safeStorageNames: @Sendable () -> [SafeStorageName]
    /// Whether detection may look inside other apps' containers (Safari's cookies, a sandboxed browser's
    /// folder): never in a `cmux app try` copy (``OtherAppContainers``), so it raises no "Data Access" prompt.
    public var readsOtherAppContainers: Bool
    /// Safari's files the helper answered for (``resolvingProtectedAccess(_:)``), by path; any other
    /// file is probed in this process.
    public var protectedAccess: [String: FileAccess] = [:]

    public init(homeDirectory: URL, locateApp: @escaping @Sendable (String) -> URL?,
                locateAppNamed: @escaping @Sendable (String) -> URL? = { _ in nil },
                safeStorageNames: @escaping @Sendable () -> [SafeStorageName] = { [] },
                readsOtherAppContainers: Bool? = nil) {
        self.homeDirectory = homeDirectory
        self.locateApp = locateApp
        self.locateAppNamed = locateAppNamed
        self.safeStorageNames = safeStorageNames
        self.readsOtherAppContainers = readsOtherAppContainers ?? OtherAppContainers.mayRead  // nil: this build's own answer
    }

    /// Whether detection may look at `url`: outside other apps' containers, or in a build that may read them.
    public func mayLook(at url: URL) -> Bool {
        OtherAppContainers.mayLook(at: url, readsContainers: readsOtherAppContainers)
    }

    /// How `url` opens: the helper's answer when it gave one, else this process's.
    public func access(_ url: URL) -> FileAccess { protectedAccess[url.path] ?? FileAccess.probe(url) }

    /// This environment with Safari's files probed through `reader`: a file macOS refuses this app
    /// (no Full Disk Access for cmux) reads as the helper finds it, so a grant to the helper shows
    /// Safari's data with cmux still running.
    @concurrent public func resolvingProtectedAccess(_ reader: ProtectedFileReader = .shared) async -> ImportEnvironment {
        guard reader.holder != nil, mayLook(at: file("Library/Containers")) else { return self }
        let safari = ImportBrowser.offered.filter { $0.family == .safari }
        let files = safari.flatMap { browser -> [URL] in
            let folder = dataDirectory(browser)
            return ["Bookmarks.plist", "History.db"].map { folder.appending(path: $0) } + (browser.safariCookieFile.map { [file($0)] } ?? [])
        }
        var resolved = self
        for (url, access) in await reader.probe(files) { resolved.protectedAccess[url.path] = access }
        return resolved
    }

    /// `/Applications/<name>.app` or `~/Applications/<name>.app`.
    public static func applicationNamed(_ name: String) -> URL? {
        guard !name.isEmpty, !name.contains("/") else { return nil }
        let folders = [URL(fileURLWithPath: "/Applications", isDirectory: true),
                       FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications", directoryHint: .isDirectory)]
        return folders.map { $0.appending(path: "\(name).app", directoryHint: .isDirectory) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Environment variable that points import at a fixture home (test
    /// launches only; never the user's real profiles in tests).
    public static let fixtureHomeKey = "CMUX_NEXT_BROWSER_IMPORT_HOME"

    /// Whether this build honors the fixture seams (`fixtureHomeKey`,
    /// `FixtureSafeStorage.environmentKey`): DEBUG builds only, so a Release
    /// build always reads the real home and the login Keychain.
    public static var fixturesAllowed: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    /// The real home, or the fixture home from the environment (DEBUG
    /// builds). With a fixture home, apps are not looked up, so the result
    /// does not depend on what this Mac has installed.
    public static func live(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        allowsFixtures: Bool = fixturesAllowed,
        locateApp: @escaping @Sendable (String) -> URL?
    ) -> ImportEnvironment {
        if allowsFixtures, let fixture = environment[fixtureHomeKey], !fixture.isEmpty {
            // The fixture key file's services stand in for the Keychain's items.
            let names = FixtureSafeStorage(environment: environment)?.names ?? []
            return ImportEnvironment(homeDirectory: URL(fileURLWithPath: fixture, isDirectory: true), locateApp: { _ in nil },
                                     safeStorageNames: { names })
        }
        return ImportEnvironment(homeDirectory: FileManager.default.homeDirectoryForCurrentUser, locateApp: locateApp,
                                 locateAppNamed: applicationNamed, safeStorageNames: { KeychainSafeStorageNames().list() })
    }

    /// The browser's data folder in this home: the first registry folder
    /// that exists, else the first one.
    public func dataDirectory(_ browser: ImportBrowser) -> URL {
        let candidates = browser.dataDirectories.map { homeDirectory.appending(path: $0, directoryHint: .isDirectory) }
        return candidates.first { mayLook(at: $0) && FileManager.default.fileExists(atPath: $0.path) }
            ?? homeDirectory.appending(path: browser.dataDirectory, directoryHint: .isDirectory)
    }

    /// A home-relative registry path (Arc's sidebar, Safari's cookies) in this home.
    public func file(_ relative: String) -> URL {
        homeDirectory.appending(path: relative)
    }
}

/// How a file responds to an open attempt.
public enum FileAccess: Sendable, Equatable {
    case readable
    case missing
    /// EPERM/EACCES: macOS privacy protection (Full Disk Access) or permissions.
    case denied

    /// Opens the file read-only (and closes it) to learn whether it can be
    /// read. `access(2)` is not enough: it reports success for files that
    /// privacy protection (TCC) still blocks.
    public static func probe(_ url: URL) -> FileAccess {
        let fd = open(url.path, O_RDONLY)
        if fd >= 0 {
            close(fd)
            return .readable
        }
        switch errno {
        case EPERM, EACCES: return .denied
        default: return .missing
        }
    }
}
