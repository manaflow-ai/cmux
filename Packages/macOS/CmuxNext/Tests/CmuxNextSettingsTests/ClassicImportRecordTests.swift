import CmuxNextActions
import CmuxNextDesign
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// Stable, RC and NIGHTLY share one settings file but not their UserDefaults. Classic's settings come into that file
/// once: a second channel's import never brings back a value the person removed (``ClassicImportRecord``).
@MainActor @Suite(.serialized) struct ClassicImportRecordTests {
    static let classicJSON = ##"{ "sidebar": { "showBranchDirectory": true }, "app": { "newWorkspacePlacement": "end" }, "paneBorderColor": "#112233" }"##
    static let folder = ["sidebar", "workspaceRow", "directory"]
    static let progress = ["sidebar", "workspaceRow", "progress"]
    static let toggle = ["shortcuts", "bindings", "toggleSidebar"]

    /// A Mac with classic's settings and one NEXT settings file; each channel is its own defaults over that file.
    @MainActor final class Mac {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-classic-record-\(UUID().uuidString)")
        var classic: URL { home.appending(path: "cmux.json") }
        var record: URL { home.appending(path: "cmux-next.json.\(ClassicImportRecord.suffix)") }
        private var names: [String] = []

        init() throws {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try Data("{}\n".utf8).write(to: home.appending(path: "cmux-next.json"))
            try Data(classicJSON.utf8).write(to: classic)
        }

        deinit {
            try? FileManager.default.removeItem(at: home)
            for name in names { UserDefaults().removePersistentDomain(forName: name) }
        }

        func channel() throws -> UserDefaults {
            let name = "cn-classic-record-\(UUID().uuidString)"
            names.append(name)
            return try #require(UserDefaults(testSuiteName: name))
        }

        /// Classic's own preferences: a Settings window choice and a recorded shortcut.
        func classicPreferences() throws -> UserDefaults {
            let defaults = try channel()
            defaults.set(false, forKey: "sidebarShowProgress")
            defaults.set(try ClassicShortcutsUpgradeTests.stored("e", command: true, option: true, control: true), forKey: "shortcut.toggleSidebar")
            return defaults
        }

        func launch(writer: any SettingsFileWriter = TestSettingsWriter()) async -> SettingsController {
            let settings = SettingsController(writer: writer, registry: .standard(), design: DesignSettings(), fileURL: home.appending(path: "cmux-next.json"),
                                              managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
            await settings.reload()
            return settings
        }
    }

    /// The daemon wrote the edit, then its connection dropped before the answer.
    nonisolated struct AnswerLost: SettingsFileWriter {
        func edit(_ edits: [SettingsFileEdit], file: URL) async throws -> [Int] {
            _ = try await TestSettingsWriter().edit(edits, file: file)
            throw SettingsWriterDisconnected()
        }
    }

    /// No daemon took the edit.
    nonisolated struct Refused: SettingsFileWriter {
        func edit(_: [SettingsFileEdit], file _: URL) async throws -> [Int] { throw SettingsWriterDisconnected() }
    }

    /// The app's whole import, as `AppDelegate` and the migration run it.
    func importAll(_ settings: SettingsController, mac: Mac, channel: UserDefaults, others: [UserDefaults]) async throws {
        try await settings.importClassicConfig(marker: channel, channels: others, classicURL: mac.classic)
        try await settings.importClassicShortcuts(from: [channel] + others, marker: channel)
        try await settings.importClassicPreferences(from: [channel] + others, marker: channel)
        try await settings.applyClassicUpgradeDefaults(marker: channel, channels: others)
    }

    /// Every value the import brought, set back to default by the person.
    func removeAll(_ settings: SettingsController) async throws {
        for path in [Self.folder, Self.progress, Self.toggle, ["paneBorderColor"], ["layout", "paneBorderColor"], NewTabTemplate.configPath, ["shortcuts", "bindings", "splitBrowserRight"]] {
            try await settings.file.remove(path)
        }
    }

    func expectNothingBack(_ settings: SettingsController) async throws {
        for path in [Self.folder, Self.progress, Self.toggle, ["layout", "paneBorderColor"], NewTabTemplate.configPath, ["shortcuts", "bindings", "splitBrowserRight"]] {
            #expect(try await settings.file.value(at: path) == nil, "\(path.joined(separator: ".")) came back")
        }
    }

    @Test func aFirstUpdateImportsEverythingAndASecondChannelBringsNothingBack() async throws {
        let mac = try Mac()
        let (classic, nightly, rc) = (try mac.classicPreferences(), try mac.channel(), try mac.channel())
        let first = await mac.launch()
        try await importAll(first, mac: mac, channel: nightly, others: [classic])
        #expect(try await first.file.value(at: Self.folder) == .bool(true))
        #expect(try await first.file.value(at: Self.progress) == .bool(false))
        #expect(try await first.file.value(at: Self.toggle) != nil)
        #expect(try await first.file.value(at: ["layout", "paneBorderColor"]) == .string("#112233"))
        #expect(try await first.file.value(at: ["workspaces", "newPlacement"]) == .string("bottom"))
        #expect(try await first.file.value(at: NewTabTemplate.configPath) == .string("terminal"))
        #expect(try await first.file.value(at: ["shortcuts", "bindings", "splitBrowserRight"]) == .string("cmd+opt+d"))

        try await removeAll(first)
        let before = try await first.file.source()
        // Not even NIGHTLY's defaults are readable: the record beside the file is enough.
        let second = await mac.launch()
        try await importAll(second, mac: mac, channel: rc, others: [classic])
        try await expectNothingBack(second)
        #expect(try await second.file.source() == before)
    }

    /// NIGHTLY imported with a build that left no record: its markers count, whether it launches first or not.
    @Test(arguments: [true, false]) func anImportFromBeforeTheRecordCounts(nightlyLaunchesFirst: Bool) async throws {
        let mac = try Mac()
        let (classic, nightly, rc) = (try mac.classicPreferences(), try mac.channel(), try mac.channel())
        let settings = await mac.launch()
        try await importAll(settings, mac: mac, channel: nightly, others: [classic])
        try await removeAll(settings)
        try FileManager.default.removeItem(at: mac.record)
        nightly.removeObject(forKey: ClassicImportRecord.ownerKey)

        // The launch pass's step, with classic's file given. The shortcut was recorded in another channel's classic.
        if nightlyLaunchesFirst {
            try await ClassicImportLedger(settings, marker: nightly, channels: [classic], classicURL: mac.classic).record()
            #expect(FileManager.default.fileExists(atPath: mac.record.path))
        }
        try await importAll(settings, mac: mac, channel: rc, others: nightlyLaunchesFirst ? [classic] : [classic, nightly])
        try await expectNothingBack(settings)
    }

    /// Two channels recorded different shortcuts in classic. Only NIGHTLY imported: its shortcut counts, RC's does not.
    @Test func onlyTheImportingChannelsShortcutsCount() async throws {
        let mac = try Mac()
        let (nightly, rc) = (try mac.classicPreferences(), try mac.channel())
        rc.set(try ClassicShortcutsUpgradeTests.stored("y", command: true, option: true, control: true), forKey: "shortcut.showWindowHints")
        nightly.set(true, forKey: ClassicShortcutImport.importedKey)
        let settings = await mac.launch()
        let record = try #require(try await ClassicImportLedger(settings, marker: rc, channels: [nightly, rc]).record())
        #expect(record.keys[.shortcuts] == [Self.toggle.joined(separator: ".")])
        #expect(!rc.bool(forKey: ClassicImportRecord.ownerKey))
        try await settings.importClassicShortcuts(from: [rc, nightly], marker: rc)
        #expect(try await settings.file.value(at: ["shortcuts", "bindings", "hints.show"]) != nil)
        #expect(try await settings.file.value(at: Self.toggle) == nil)
    }

    /// Two apps on one file record at the same moment: neither drops the other's keys.
    @Test func recordsMadeAtTheSameTimeKeepEveryKey() async throws {
        let mac = try Mac()
        let url = mac.home.appending(path: "cmux-next.json")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<40 {
                group.addTask { _ = try await CmuxConfigFile(url: url).recordClassicImport([.config: ["key\(index)"]]) }
            }
            try await group.waitForAll()
        }
        #expect(await CmuxConfigFile(url: url).classicImportRecord()?.keys[.config]?.count == 40)
    }

    @Test func everyShippingAppOnTheFileCounts() {
        let own = UserDefaults.standard
        #expect(UserDefaults.classicImportChannels(own: own, bundleIdentifier: "com.cmuxterm.app.rc").count == 6)
        #expect(UserDefaults.classicImportChannels(own: own, bundleIdentifier: "com.cmuxterm.app.debug.tag") == [own])
    }

    @Test func aRefusedImportLeavesNoRecordAndRetries() async throws {
        let mac = try Mac()
        let (classic, nightly) = (try mac.classicPreferences(), try mac.channel())
        let refused = await mac.launch(writer: Refused())
        await #expect(throws: SettingsWriterDisconnected.self) { try await refused.importClassicConfig(marker: nightly, classicURL: mac.classic) }
        await #expect(throws: SettingsWriterDisconnected.self) { try await refused.importClassicShortcuts(from: [classic], marker: nightly) }
        await #expect(throws: SettingsWriterDisconnected.self) { try await refused.importClassicPreferences(from: [classic], marker: nightly) }
        #expect(!FileManager.default.fileExists(atPath: mac.record.path))

        let settings = await mac.launch()
        try await importAll(settings, mac: mac, channel: nightly, others: [classic])
        for path in [Self.folder, Self.progress, Self.toggle, NewTabTemplate.configPath] {
            #expect(try await settings.file.value(at: path) != nil, "\(path.joined(separator: "."))")
        }
    }

    /// The values are in the file but the import failed, so no marker says so: the retry finishes the rest and leaves
    /// what the person removed in between.
    @Test func aWriteThatLandedWithoutItsAnswerIsNotRepeated() async throws {
        let mac = try Mac()
        let (classic, rc) = (try mac.classicPreferences(), try mac.channel())
        let dropped = await mac.launch(writer: AnswerLost())
        await #expect(throws: SettingsWriterDisconnected.self) { try await dropped.importClassicConfig(marker: rc, classicURL: mac.classic) }
        await #expect(throws: SettingsWriterDisconnected.self) { try await dropped.importClassicShortcuts(from: [classic], marker: rc) }
        await #expect(throws: SettingsWriterDisconnected.self) { try await dropped.importClassicPreferences(from: [classic], marker: rc) }
        #expect(!rc.bool(forKey: SettingsController.classicConfigImportedKey))
        #expect(rc.stringArray(forKey: ClassicPreferenceImport.importedKey) == nil)

        let settings = await mac.launch()
        #expect(try await settings.file.value(at: Self.toggle) != nil)
        for path in [["paneBorderColor"], Self.progress, Self.toggle] { try await settings.file.remove(path) }
        try await importAll(settings, mac: mac, channel: rc, others: [classic])
        for path in [["layout", "paneBorderColor"], Self.progress, Self.toggle] {
            #expect(try await settings.file.value(at: path) == nil, "\(path.joined(separator: ".")) came back")
        }
        // The rest of the import still finishes: the key migration, the marker and the upgrade's own defaults.
        #expect(try await settings.file.value(at: Self.folder) == .bool(true))
        #expect(rc.bool(forKey: SettingsController.classicConfigImportedKey))
        #expect(try await settings.file.value(at: NewTabTemplate.configPath) == .string("terminal"))
    }

    /// The record lists keys, so one it does not name (a later build's table row, a key classic gained) comes over once.
    @Test func aKeyTheRecordDoesNotNameComesOverOnce() async throws {
        let mac = try Mac()
        let (classic, nightly, rc) = (try mac.classicPreferences(), try mac.channel(), try mac.channel())
        let settings = await mac.launch()
        try await importAll(settings, mac: mac, channel: nightly, others: [classic])
        try await removeAll(settings)
        // As left by a build whose tables had neither the progress row nor the sidebar shortcut.
        var record = try #require(await settings.file.classicImportRecord())
        record.keys[.preferences]?.remove(Self.progress.joined(separator: "."))
        record.keys[.shortcuts]?.remove(Self.toggle.joined(separator: "."))
        try Data(record.text.utf8).write(to: mac.record)
        try Data(##"{ "sidebar": { "showBranchDirectory": true, "showLog": true }, "paneBorderColor": "#112233" }"##.utf8).write(to: mac.classic)

        try await importAll(settings, mac: mac, channel: rc, others: [classic])
        #expect(try await settings.file.value(at: Self.progress) == .bool(false))
        #expect(try await settings.file.value(at: Self.toggle) != nil)
        #expect(try await settings.file.value(at: ["sidebar", "workspaceRow", "log"]) == .bool(true))
        #expect(try await settings.file.value(at: Self.folder) == nil)
        #expect(try await settings.file.value(at: ["layout", "paneBorderColor"]) == nil)

        try await removeAll(settings)
        try await importAll(settings, mac: mac, channel: try mac.channel(), others: [classic])
        try await expectNothingBack(settings)
    }
}
