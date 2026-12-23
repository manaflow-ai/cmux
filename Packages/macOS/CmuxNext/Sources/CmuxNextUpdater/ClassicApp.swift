import CmuxNextCompat
import CmuxNextWakeups
public import Foundation

/// cmux Classic beside cmux NEXT: the Classic this app carries (`Contents/Library/cmux Classic.app`,
/// scripts/cmux-next/bundle-classic.sh; plans/cmux-next/classic-side-by-side.md). It has its own bundle id, so its
/// preferences, sign-in, session and control socket are its own and both apps stay open.
///
/// Rust decides and does the file work (cmux-app-ffi, src/updater/classic_app.rs); this hands over the paths, moves
/// the preferences, which only cfprefsd may write, and asks macOS to open the app.
nonisolated struct ClassicApp: Sendable {
    /// The app that carries Classic.
    let bundle: URL
    let home: URL
    /// Classic's bundle id beside this app.
    let bundleIdentifier: String
    let version: String
    /// The app that opens: a copy outside this app's bundle, so an update of this app leaves a running Classic whole.
    let app: URL
    /// Whether an earlier open already brought Classic's data over.
    let copied: Bool

    /// Whether `bundle` carries a Classic at all (one stat: menus ask it).
    static func isCarried(by bundle: URL = Bundle.main.bundleURL) -> Bool {
        FileManager.default.fileExists(atPath: bundle.appending(path: "Contents/Library/cmux Classic.app/Contents/Info.plist").path)
    }

    /// The Classic `bundle` carries; nil when it has none, or one that would share this app's data.
    init?(bundle: URL = Bundle.main.bundleURL, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        let reply = UpdaterRust.call("classic_app.inspect", ["home": home.path, "bundle": bundle.path]) as? [String: Any]
        guard let reply, let id = reply["bundleIdentifier"] as? String, let app = reply["app"] as? String else { return nil }
        self.bundle = bundle
        self.home = home
        bundleIdentifier = id
        version = reply["version"] as? String ?? ""
        self.app = URL(filePath: app, directoryHint: .isDirectory)
        copied = reply["copied"] as? Bool ?? false
    }

    /// Brings the data over the first time, then answers the app to open. Blocking: files and `codesign`.
    func prepare(preferencesOf source: String?, preferences: ClassicPreferences = .system) throws -> URL {
        if !copied {
            let files = try run("classic_app.copy_data")["copied"] as? [String] ?? []
            if let source { try preferences.copy(source, bundleIdentifier) }
            guard UpdaterRust.call("classic_app.finish_copy", request(["items": files])) as? Bool == true else {
                throw ClassicAppError.copy("the copy could not be recorded")
            }
        }
        guard let app = try run("classic_app.stage")["app"] as? String else { throw ClassicAppError.open("no app was staged") }
        return URL(filePath: app, directoryHint: .isDirectory)
    }

    private func request(_ more: [String: Any] = [:]) -> [String: Any] {
        more.merging(["home": home.path, "bundle": bundle.path]) { $1 }
    }

    private func run(_ op: String) throws -> [String: Any] {
        let reply = UpdaterRust.call(op, request()) as? [String: Any] ?? [:]
        if reply["ok"] as? Bool == true { return reply }
        let reason = reply["error"] as? String ?? "\(op) gave no answer"
        throw op == "classic_app.stage" ? ClassicAppError.open(reason) : ClassicAppError.copy(reason)
    }
}

/// Why Classic did not open: its data did not come over, or its app could not be made ready. The log keeps the reason.
nonisolated enum ClassicAppError: Error, Equatable {
    case copy(String)
    case open(String)
}

/// Moves Classic's preferences from one bundle id's domain to another's.
nonisolated struct ClassicPreferences: Sendable {
    /// `(source, target)` bundle ids.
    var copy: @Sendable (String, String) throws -> Void

    static let system = ClassicPreferences { source, target in
        let user = kCFPreferencesCurrentUser, host = kCFPreferencesAnyHost
        let keys = CFPreferencesCopyKeyList(source as CFString, user, host) as? [String] ?? []
        guard let plan = UpdaterRust.call("classic_app.preferences", ["keys": keys]) as? [String: Any],
              let wanted = plan["copy"] as? [String], let set = plan["set"] as? [String: Any]
        else { throw ClassicAppError.copy("the preferences plan gave no answer") }
        var values = CFPreferencesCopyMultiple(wanted as CFArray, source as CFString, user, host) as? [String: Any] ?? [:]
        values.merge(set) { $1 }
        CFPreferencesSetMultiple(values as CFDictionary, nil, target as CFString, user, host)
        guard CFPreferencesSynchronize(target as CFString, user, host) else {
            throw ClassicAppError.copy("the preferences could not be written")
        }
    }
}
