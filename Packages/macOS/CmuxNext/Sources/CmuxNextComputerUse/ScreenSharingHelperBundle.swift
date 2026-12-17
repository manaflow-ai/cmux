// SPDX-License-Identifier: GPL-3.0-or-later
import CmuxNextCompat
public import Foundation

/// The Screen Sharing helper this app carries (plans/cmux-next/screen-sharing-helper.md): the
/// signed `<app> Helper.app` in `Contents/Library` (`<app> Screen Sharing.app` in builds before
/// 2026-11-22), whose executable is cmux-rd-host's `cmux-rd`. It holds this Mac's grants for
/// screen sharing, pages' capture and Safari's import (Full Disk Access), so macOS names and
/// restarts the helper, never cmux.
public nonisolated struct ScreenSharingHelperBundle: Sendable, Equatable {
    /// The helper's executable inside its bundle.
    public static let executableName = "cmux-screen-sharing"
    /// Every channel's helper bundle ends with one of these, preferred first. Another bundle may
    /// end in " Helper.app": the helper is the one carrying ``executableName``.
    public static let bundleSuffixes = [" Helper.app", " Screen Sharing.app"]
    /// Development builds name a helper app elsewhere.
    public static let environmentKey = "CMUX_NEXT_SCREEN_HELPER_APP"

    /// The helper app.
    public var app: URL

    public init(app: URL) {
        self.app = app
    }

    /// The name System Settings lists it by: its bundle name without `.app`.
    public var name: String { app.deletingPathExtension().lastPathComponent }

    /// This build's helper, or nil when it carries none. A directory read: call it off the main actor.
    public static func bundled(_ bundle: Bundle = .main,
                               environment: [String: String] = ProcessInfo.processInfo.environment) -> ScreenSharingHelperBundle? {
        if let path = environment[environmentKey], !path.isEmpty {
            return ScreenSharingHelperBundle(app: URL(fileURLWithPath: path))
        }
        let library = bundle.bundleURL.appending(path: "Contents/Library", directoryHint: .isDirectory)
        guard let names = try? FileManager.checked.contentsOfDirectory(atPath: library.path) else { return nil }
        let sorted = names.sorted()
        for suffix in bundleSuffixes {
            for found in sorted where found.hasSuffix(suffix) {
                let app = library.appending(path: found, directoryHint: .isDirectory)
                if FileManager.checked.isExecutableFile(atPath: app.appending(path: "Contents/MacOS/\(executableName)").path) {
                    return ScreenSharingHelperBundle(app: app)
                }
            }
        }
        return nil
    }
}
