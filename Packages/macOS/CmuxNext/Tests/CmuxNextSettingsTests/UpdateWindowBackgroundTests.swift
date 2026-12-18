import CmuxNextActions
import CmuxNextCompat
import CmuxNextDesign
@testable import CmuxNextSettings
import Foundation
import Testing

/// cmux 2.0.0 (build 117): people who updated from classic found their window semi-transparent. NEXT keeps
/// its settings in its own folder, so the first launch after the update made `cmux-next.json` from nothing,
/// the launch took that for a new install and wrote Material Glass. The launch now starts only a new install
/// on Glass (`LaunchFile.isNewInstall`, ``EarlierCmuxInstall``), and an update's next launch takes back the
/// Glass an earlier build wrote, once (`CmuxConfigFile.updateRepairMarker`).
@MainActor @Suite(.serialized) struct UpdateWindowBackgroundTests {
    static let material = WindowBackgroundSetting.materialPath

    /// A scratch home; `classic` adds the trace a classic install leaves at that path under it.
    static func home(classic: String? = nil) throws -> URL {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-update-glass-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        if let classic {
            let trace = home.appending(path: classic)
            try FileManager.default.createDirectory(at: trace.deletingLastPathComponent(), withIntermediateDirectories: true)
            if classic.hasSuffix("session-history") {
                try FileManager.default.createDirectory(at: trace, withIntermediateDirectories: true)
            } else {
                try Data("{}\n".utf8).write(to: trace)
            }
        }
        return home
    }

    /// Classic's folders under `home`, as the stable app (`bundleID`) sees them.
    static func paths(_ home: URL, bundleID: String = "com.cmuxterm.app") -> BuildStatePaths {
        BuildStatePaths(build: BuildIdentity(bundleID: bundleID, bundledTag: nil), userHome: home,
                        applicationSupport: home.appending(path: "Library/Application Support"), caches: home.appending(path: "Library/Caches"))
    }

    static func prepare(_ home: URL) throws -> CmuxConfigFile.LaunchFile {
        try CmuxConfigFile.prepareLaunchFile(home: home, environment: [:], classic: paths(home), repairs: true)
    }

    /// Launches settings over `file` as the app does (`readAtLaunch`, `start`) and waits for its launch write.
    static func launch(_ file: CmuxConfigFile.LaunchFile, ghosttyBlur: Int = 0) async throws -> JSONValue {
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(),
                                          fileURL: file.url, managedReader: FixedManagedPreferenceReader(ManagedPreferences()),
                                          managedWatchFiles: [], launch: SettingsController.readAtLaunch(file: file))
        settings.ghosttyBackgroundBlur = { ghosttyBlur }
        settings.start()
        defer { settings.stop() }
        await settings.launchWindowBackgroundWrite?.value
        return try JSONC.parse(String(contentsOf: file.url, encoding: .utf8))
    }

    nonisolated static let classicTraces = [
        ".config/cmux/cmux.json",
        "Library/Application Support/cmux/session-com.cmuxterm.app.json",
        "Library/Application Support/cmux/session-com.cmuxterm.app.nightly-previous.json",
        "Library/Application Support/cmux/session-history",
        "Library/Preferences/com.cmuxterm.app.rc.plist",
    ]

    /// The reported bug: the first launch after an update from classic keeps the window opaque.
    @Test(arguments: classicTraces)
    func theFirstLaunchAfterAnUpdateFromClassicKeepsTheWindowOpaque(trace: String) async throws {
        let home = try Self.home(classic: trace)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = try Self.prepare(home)
        #expect(file.createdEmpty)
        #expect(!file.isNewInstall)
        let root = try await Self.launch(file)
        #expect(root.value(at: Self.material) == nil, "an update took Glass: \(root)")
    }

    /// A new install still starts on Glass (Leo, 2026-11-05).
    @Test func aNewInstallStillStartsOnGlass() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = try Self.prepare(home)
        #expect(file.isNewInstall)
        let root = try await Self.launch(file)
        #expect(root.value(at: Self.material) == .string(WindowBackgroundSetting.freshInstallMaterial.rawValue))
    }

    /// Only the classic preferences of another channel count: this app's own may be from this launch.
    @Test func thisAppsOwnPreferencesAreNoEarlierInstall() throws {
        let home = try Self.home(classic: "Library/Preferences/com.cmuxterm.app.plist")
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(!EarlierCmuxInstall.found(paths: Self.paths(home), environment: [:]))
        #expect(EarlierCmuxInstall.found(paths: Self.paths(home, bundleID: "com.cmuxterm.app.nightly"), environment: [:]))
    }

    /// An update that already got Glass from build 117 gets its opaque window back on the next launch, once.
    @Test func anUpdateThatGotGlassIsRepairedOnce() async throws {
        let home = try Self.home(classic: "Library/Application Support/cmux/session-com.cmuxterm.app.json")
        defer { try? FileManager.default.removeItem(at: home) }
        let url = CmuxConfigFile.defaultURL(home: home, environment: [:])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let glass = #"{ "appearance": { "backgroundBlur": "glass", "density": "cozy" } }"#
        try Data(glass.utf8).write(to: url)

        let first = try Self.prepare(home)
        #expect(first.repairsUpdatedWindowBackground)
        let repaired = try await Self.launch(first)
        #expect(repaired.value(at: Self.material) == nil, "the update's Glass stayed: \(repaired)")
        #expect(repaired.value(at: ["appearance", "density"]) == .string("cozy"))

        // Glass the person picks after the repair stays, in every channel: the marker is beside the shared file.
        try Data(glass.utf8).write(to: url)
        let next = try Self.prepare(home)
        #expect(!next.repairsUpdatedWindowBackground)
        #expect(try await Self.launch(next).value(at: Self.material) == .string("glass"))
    }

    /// The repair takes back only that write's result: an Opacity or another material is the person's.
    @Test func theRepairKeepsAWindowBackgroundThePersonSet() {
        let chosen: [JSONValue] = [
            .object(["appearance": .object(["backgroundBlur": .string("glass"), "backgroundOpacity": .number(0.8)])]),
            .object(["appearance": .object(["backgroundBlur": .string("frosted")])]),
            .object(["appearance": .object(["backgroundOpacity": .number(0.9)])]),
            .object([:]),
        ]
        for root in chosen { #expect(WindowBackgroundSetting.updateRepairEdits(in: root).isEmpty, "\(root)") }
        let glass = JSONValue.object(["appearance": .object(["backgroundBlur": .string("glass")])])
        #expect(WindowBackgroundSetting.updateRepairEdits(in: glass) == [.resetUnchanged(Self.material, .string("glass"))])
    }

    /// A new install, or an update whose file this launch made, has nothing to repair on later launches.
    @Test func aFileMadeAtLaunchIsNeverRepairedLater() throws {
        for trace in [nil, "Library/Application Support/cmux/session-com.cmuxterm.app.json"] {
            let home = try Self.home(classic: trace)
            defer { try? FileManager.default.removeItem(at: home) }
                _ = try Self.prepare(home)
            #expect(try !Self.prepare(home).repairsUpdatedWindowBackground)
        }
    }

    /// Glass beside a Ghostty blur was the person's own (build 117 never wrote it then): it stays.
    @Test func theRepairKeepsGlassBesideAGhosttyBlur() async throws {
        let home = try Self.home(classic: "Library/Application Support/cmux/session-com.cmuxterm.app.json")
        defer { try? FileManager.default.removeItem(at: home) }
        let url = CmuxConfigFile.defaultURL(home: home, environment: [:])
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{ "appearance": { "backgroundBlur": "glass" } }"#.utf8).write(to: url)
        let file = try Self.prepare(home)
        #expect(file.repairsUpdatedWindowBackground)
        #expect(try await Self.launch(file, ghosttyBlur: 20).value(at: Self.material) == .string("glass"))
    }
}
