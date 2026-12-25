public import CmuxNextCompat
public import Foundation

/// Whether cmux ran on this Mac before NEXT made its own settings file: classic cmux's settings or its
/// saved windows. NEXT keeps its settings in its own folder (``BuildStatePaths/configDirectory``), so the
/// first launch after an update from classic makes that file from nothing exactly as a new install does;
/// only this tells the two apart. An update keeps the window it had: a new install's defaults
/// (``WindowBackgroundSetting/freshInstallEdits(in:ghosttyMaterial:)``) are for new installs only.
///
/// The traces are the ones the classic import's probe counts (cmux-tui `classic_import_router.rs`
/// `settings_files_present`, `cmux-classic-import` `source.rs`): classic's `cmux.json` or `settings.json`,
/// a classic session file or its archive folder, and a classic channel's preferences other than this
/// app's own (NEXT may have written its own by the time this runs). A DEV build reads its own stand-in for
/// classic's folders and no other build's preferences, as its import does. Nothing is opened.
public nonisolated struct EarlierCmuxInstall {
    public nonisolated init() {}
    /// Whether any classic trace is there.
    ///
    /// - Parameters:
    ///   - paths: Where classic's folders are (``BuildStatePaths/classicSessionsDirectory(environment:)``).
    ///   - environment: The process environment (`CMUX_NEXT_CLASSIC_IMPORT_DIR` moves classic's folders).
    ///   - fileManager: Reads the folders.
    public static func found(paths: BuildStatePaths, environment: [String: String],
                             fileManager: FileManager = .default) -> Bool {
        let config = paths.classicDockConfigFile(environment: environment).deletingLastPathComponent()
        if ["cmux.json", "settings.json"].contains(where: { fileManager.fileExists(atPath: config.appending(path: $0).path) }) {
            return true
        }
        let sessions = (try? fileManager.contentsOfDirectory(atPath: paths.classicSessionsDirectory(environment: environment).path)) ?? []
        if sessions.contains(where: { $0 == "session-history" || ($0.hasPrefix("session-") && $0.hasSuffix(".json")) }) {
            return true
        }
        guard paths.importsOtherBuildsPreferences else { return false }
        let preferences = paths.userHome.appending(path: "Library/Preferences", directoryHint: .isDirectory)
        return ((try? fileManager.contentsOfDirectory(atPath: preferences.path)) ?? []).contains { name in
            guard name.hasSuffix(".plist") else { return false }
            let bundleID = String(name.dropLast(".plist".count))
            return bundleID != paths.build.bundleID && BuildIdentity.isClassicSessionBundleID(bundleID)
        }
    }
}
