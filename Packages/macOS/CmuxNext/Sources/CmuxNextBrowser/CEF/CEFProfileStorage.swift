public import CmuxNextCompat
public import Foundation

/// Chromium storage paths, keyed by the daemon's profile id
/// (plans/cmux-next/browser.md, "Per-profile data dirs").
///
/// `root_cache_path` is `<Application Support>/<bundle id>/Chromium`. Every
/// cmux profile, the default one included, gets its own request context in
/// `Profile-<uuid>`: Chromium 136+ refuses remote debugging on the default user
/// data dir, and it keeps extensions and cookies per profile. Chrome style
/// requires each profile directory to be a direct child of the root; any
/// other path silently becomes an off-the-record profile.
///
/// `Resources/Info.plist` sets `CrProductDirName` to
/// `$(PRODUCT_BUNDLE_IDENTIFIER)/Chromium` (and channel identity scripts keep
/// it synced when rewriting `CFBundleIdentifier`) so Chromium 159+'s
/// `GetDefaultUserDataDirectory()` matches `root` for canonical launches (`v10`
/// Keychain encryption) while isolating any foreign `--user-data-dir` (`v11`).
/// For all shipped channels and standard tagged DEV builds,
/// `BuildIdentity.stateFolderName(for:)` equals the bundle ID; DEV-only copies
/// whose `CMUX_TAG` differs from their bundle ID suffix use `<bundleID>--<tag>`
/// and already pass `--use-mock-keychain`. Keep `root` and `CrProductDirName`
/// in sync (see `plans/cmux-next/browser.md`).
public nonisolated struct CEFProfileStorage: Hashable, Sendable {
    public var root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Storage for the running app: `<Application Support>/<folder>/Chromium`, the folder the bundle id's
    /// (``BuildIdentity/stateFolderName(for:)`` of `build`, this process's by default), so a DEV build's
    /// cookies and logins never mix with release data or another copy's.
    public static func forApplication(
        bundleIdentifier: String?,
        build: BuildIdentity = BuildStatePaths.current.build,
        applicationSupport: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    ) -> CEFProfileStorage {
        let support = applicationSupport ?? URL(filePath: NSTemporaryDirectory())
        let bundle = build.stateFolderName(for: bundleIdentifier) ?? "com.cmuxterm.app.next"
        return CEFProfileStorage(root: support.appending(path: bundle).appending(path: "Chromium"))
    }

    public func cachePath(for profile: BrowserProfileID) -> URL {
        root.appending(path: "Profile-" + profile.rawValue.uuidString)
    }

    /// The directory name Chromium starts in (`CEFSwitches.initialProfileDirectory`): the default cmux
    /// profile's, so Chromium opens no separate `Default` profile at launch.
    public var initialProfileDirectory: String {
        cachePath(for: startupProfile).lastPathComponent
    }

    /// The profile `initialProfileDirectory` names: Chromium has it open from startup on.
    public var startupProfile: BrowserProfileID { .default }

    /// The remote-localhost derived store of `profile` for one machine
    /// (plans/cmux-next/remote-localhost.md section 3), a sibling of the
    /// profile directory because Chrome style needs direct children of the
    /// root. `machineKey` must be lowercase hex; anything else gets the
    /// profile's own path.
    public func cachePath(for profile: BrowserProfileID, machineKey: String?) -> URL {
        guard let machineKey, !machineKey.isEmpty, machineKey.utf8.count <= 32,
              machineKey.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else {
            return cachePath(for: profile)
        }
        return root.appending(path: "Profile-" + profile.rawValue.uuidString + "-m-" + machineKey)
    }

    /// Prefix of an off-the-record context key (the shim's
    /// `kOffTheRecordPrefix`): an in-memory Chromium profile, no directory.
    public static let offTheRecordPrefix = "cmux-otr:"

    /// The shim's request context key of a store: its directory for a
    /// persistent profile, an off-the-record key for an incognito window's
    /// profile (a remote-localhost derived store included, so it keeps its
    /// own proxy).
    public func contextKey(for profile: BrowserProfileID, machineKey: String?, offTheRecord: Bool) -> String {
        guard offTheRecord else { return cachePath(for: profile, machineKey: machineKey).path }
        var key = Self.offTheRecordPrefix + profile.rawValue.uuidString.lowercased()
        if let machineKey, cachePath(for: profile, machineKey: machineKey) != cachePath(for: profile) {
            key += "-m-" + machineKey
        }
        return key
    }

    /// True when `path` is a persistent cmux profile directory (a direct
    /// child `Profile-*` of the root). Chromium reports an off-the-record
    /// profile by its parent's path, which is not one.
    public func isPersistentProfilePath(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let url = URL(filePath: path).standardizedFileURL.resolvingSymlinksInPath()
        return url.deletingLastPathComponent().path == root.standardizedFileURL.resolvingSymlinksInPath().path
            && url.lastPathComponent.hasPrefix("Profile-")
    }

    /// The cmux profile of a persistent store directory (`Profile-<UUID>`
    /// or one of its remote-localhost stores `Profile-<UUID>-m-<key>`).
    public func profile(forPath path: String) -> BrowserProfileID? {
        guard isPersistentProfilePath(path) else { return nil }
        let name = URL(filePath: path).lastPathComponent.dropFirst("Profile-".count)
        return UUID(uuidString: String(name.prefix(36))).map(BrowserProfileID.init(rawValue:))
    }

    public var logFile: URL { root.appending(path: "cef.log") }

    /// The previous run's `cef.log` (plans/cmux-next/crash-elimination.md
    /// section 4). Chromium starts `cef.log` afresh at each launch, which
    /// would lose the FATAL line of a run that crashed.
    public var previousLogFile: URL { root.appending(path: "cef.previous.log") }

    /// Moves `cef.log` to `cef.previous.log`, replacing an older one, before
    /// Chromium starts. One rename: false when there was no log to keep.
    @discardableResult
    public func keepPreviousLog() -> Bool {
        rename(logFile.path, previousLogFile.path) == 0
    }

    /// True when `root` matches Chromium's macOS default user data directory
    /// (`<Application Support>/<CrProductDirName>`, `chrome/common/chrome_paths_mac.mm`),
    /// which `chrome::IsUsingDefaultDataDirectory()` checks to decide whether Chromium 159's
    /// `KeychainKeyProviderUserDataDirProtection` keeps `"v10"` (`saltysalt`) or switches to `"v11"` (`pepper`).
    public func matchesDefaultUserDataDirectory(
        crProductDirName: String?,
        applicationSupport: URL = BuildStatePaths.current.applicationSupport
    ) -> Bool {
        guard let dirName = crProductDirName, !dirName.isEmpty, !dirName.hasPrefix("/"),
              !dirName.split(separator: "/").contains("..") else { return false }
        let expected = applicationSupport.appending(path: dirName).standardizedFileURL.path
        return expected == root.standardizedFileURL.path
    }

    /// Right before Chromium starts: the root exists and the last run's log is kept.
    public func prepareForLaunch() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        keepPreviousLog()
    }
}
