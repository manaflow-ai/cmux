@testable import CmuxNextUpdater
import Foundation
import os
import Testing

/// Open cmux Classic: the first open copies Classic's data to its id beside this app, once, and nothing of the app
/// that carries it. The rules are Rust's (cmux-app-ffi, src/updater/classic_app_tests.rs); these cover the paths
/// Swift hands over and the preferences, which go through cfprefsd.
@Suite(.enabled(if: UpdaterRust.knows("classic_app.inspect"), "the pinned cmux-app-ffi release predates classic_app"))
struct ClassicAppTests {
    /// A home and an app that carries an unsigned stand-in Classic: its data copies, then staging refuses it.
    private struct Mac {
        let root = FileManager.default.temporaryDirectory.appending(path: "classic-app-\(UUID().uuidString)", directoryHint: .isDirectory)
        var home: URL { root.appending(path: "home", directoryHint: .isDirectory) }
        var bundle: URL { root.appending(path: "cmux.app", directoryHint: .isDirectory) }
        var support: URL { home.appending(path: "Library/Application Support/cmux", directoryHint: .isDirectory) }

        init(carriesClassic: Bool = true) throws {
            try write(["CFBundleIdentifier": "com.cmuxterm.app"], to: bundle)
            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            try Data("windows".utf8).write(to: support.appending(path: "session-com.cmuxterm.app.json"))
            guard carriesClassic else { return }
            try write(["CFBundleIdentifier": "com.cmuxterm.app.staging.classic", "CFBundleName": "cmux Classic",
                       "CFBundleExecutable": "cmux", "CMUXClassicHostBundleIdentifier": "com.cmuxterm.app"],
                      to: bundle.appending(path: "Contents/Library/cmux Classic.app", directoryHint: .isDirectory))
        }

        private func write(_ info: [String: Any], to app: URL) throws {
            let contents = app.appending(path: "Contents", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appending(path: "Info.plist"))
        }
    }

    @Test func theDataComesOverOnceEvenWhenTheAppCannotOpen() throws {
        let mac = try Mac()
        defer { try? FileManager.default.removeItem(at: mac.root) }
        let moved = OSAllocatedUnfairLock(initialState: [String]())
        let preferences = ClassicPreferences { source, target in moved.withLock { $0.append("\(source) -> \(target)") } }
        for _ in 0..<2 {
            let classic = try #require(ClassicApp(bundle: mac.bundle, home: mac.home))
            #expect { try classic.prepare(preferencesOf: "com.cmuxterm.app", preferences: preferences) } throws: { error in
                if case ClassicAppError.open = error { true } else { false }
            }
        }
        #expect(moved.withLock { $0 } == ["com.cmuxterm.app -> com.cmuxterm.app.staging.classic"])
        #expect(ClassicApp(bundle: mac.bundle, home: mac.home)?.copied == true)
        let copy = mac.support.appending(path: "session-com.cmuxterm.app.staging.classic.json")
        #expect(try String(contentsOf: copy, encoding: .utf8) == "windows")
    }

    @Test func preferencesThatDoNotCopyLeaveTheCopyUnfinished() throws {
        let mac = try Mac()
        defer { try? FileManager.default.removeItem(at: mac.root) }
        let classic = try #require(ClassicApp(bundle: mac.bundle, home: mac.home))
        #expect(throws: ClassicAppError.copy("no")) {
            try classic.prepare(preferencesOf: "com.cmuxterm.app", preferences: ClassicPreferences { _, _ in throw ClassicAppError.copy("no") })
        }
        #expect(ClassicApp(bundle: mac.bundle, home: mac.home)?.copied == false)
    }

    @Test func aBuildWithoutClassicOffersNone() throws {
        let mac = try Mac(carriesClassic: false)
        defer { try? FileManager.default.removeItem(at: mac.root) }
        #expect(!ClassicApp.isCarried(by: mac.bundle))
        #expect(ClassicApp(bundle: mac.bundle, home: mac.home) == nil)
    }

    @Test func classicsSettingsMoveAndThisAppsStay() throws {
        let id = "com.cmuxterm.test.classic-app.\(UUID().uuidString)"
        let source = try #require(UserDefaults(suiteName: id)), target = try #require(UserDefaults(suiteName: "\(id).classic"))
        defer { source.removePersistentDomain(forName: id); target.removePersistentDomain(forName: "\(id).classic") }
        source.set("dark", forKey: "appearanceMode")
        source.set(true, forKey: "systemWideHotkey.enabled")
        source.set(true, forKey: "SUAutomaticallyUpdate")
        source.synchronize()
        try ClassicPreferences.system.copy(id, "\(id).classic")
        let moved = target.persistentDomain(forName: "\(id).classic") ?? [:]
        #expect(moved["appearanceMode"] as? String == "dark")
        #expect(moved["SUAutomaticallyUpdate"] == nil)
        #expect(moved["systemWideHotkey.enabled"] as? Bool == false)
        #expect(source.bool(forKey: "systemWideHotkey.enabled"))
    }
}
