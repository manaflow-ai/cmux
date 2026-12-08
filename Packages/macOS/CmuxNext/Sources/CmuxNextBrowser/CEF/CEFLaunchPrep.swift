import CmuxNextCompat
import Foundation

/// What `CefInitialize` needs read from disk first, read off the main thread by the launch prep
/// (`CEFRuntime.beginLaunchPrep`), so the main thread's start reads none of it (CMUX-571).
nonisolated struct CEFLaunchPrep: Equatable, Sendable {
    /// The Chromium location of the person's own uBlock Origin, or nil (``CEFBuiltInExtensions/personAdBlocker(profiles:fileManager:)``).
    var person: Int?
    /// Whether the app's built-in uBlock Origin manifest is in `resources`.
    var builtInManifest: Bool
    /// Whether `storage.root` already holds Chromium profile state (`Local State` or a `Cookies` database
    /// under `Default` / `Profile-*`). Used before `CefInitialize` so any keychain fallback preserves
    /// persisted cookies on disk instead of booting with the mock `"peanuts"` key.
    var hasExistingProfile: Bool
    /// Whether `storage.root` matches `<Application Support>/<CrProductDirName>` (Chromium 159's
    /// `IsUsingDefaultDataDirectory()` check), computed off the main thread before `CefInitialize`.
    var matchesDefaultUserDataDirectory: Bool

    /// Makes the profile root, keeps the last run's log, then reads the person's ad blocker and the built-in manifest.
    /// Blocking file work: never on the main thread at launch (the debug window's synchronous start is the exception).
    init(preparing storage: CEFProfileStorage, resources: URL?, crProductDirName: String? = nil) {
        storage.prepareForLaunch()
        self.init(reading: storage, resources: resources, crProductDirName: crProductDirName)
    }

    /// The reads alone: the profile root and the log are left as they are (a prep already ran or is running).
    init(reading storage: CEFProfileStorage, resources: URL?, crProductDirName: String? = nil) {
        person = CEFBuiltInExtensions.personAdBlocker(profiles: storage.root)
        builtInManifest = resources.map {
            FileManager.checked.fileExists(atPath: CEFBuiltInExtensions.adBlockerManifest(resources: $0).path)
        } ?? false
        hasExistingProfile = Self.detectExistingProfile(in: storage.root)
        matchesDefaultUserDataDirectory = storage.matchesDefaultUserDataDirectory(
            crProductDirName: crProductDirName, applicationSupport: BuildStatePaths.current.applicationSupport
        )
    }

    /// True when `root` holds `Local State` or any profile directory (`Default` or `Profile-*`) with a `Cookies` database.
    static func detectExistingProfile(in root: URL, fileManager: FileManager = .default) -> Bool {
        if CEFKeychainMigration.hasProfile(root: root, fileManager: fileManager) { return true }
        guard let entries = try? fileManager.contentsOfDirectory(atPath: root.path) else { return false }
        return entries.contains { name in
            (name == "Default" || name.hasPrefix("Profile-"))
                && fileManager.fileExists(atPath: root.appending(path: name).appending(path: "Cookies").path)
        }
    }

    /// The plan the prep read for (`fileExists` answers the built-in manifest from the prep, with no disk read).
    func plan(_ extensions: CEFBuiltInExtensions, resources: URL?) -> CEFBuiltInExtensions.Plan {
        let manifest = builtInManifest
        return extensions.plan(resources: resources, person: person, fileExists: { _ in manifest })
    }
}
