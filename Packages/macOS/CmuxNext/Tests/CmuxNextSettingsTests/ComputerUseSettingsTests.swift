@testable import CmuxNextSettings
import CmuxNextActions
import CmuxNextDesign
import Foundation
import Testing

/// cmux Computer Use's settings (`computerUse.*`): on by default with Full access, the engine's
/// deny list as the default, an old `"enabled": false` read as mode "off" until the person picks
/// a mode, the retired keys refused, and no key an agent may set.
@MainActor @Suite(.serialized) struct ComputerUseSettingsTests {
    private func computerUse(_ root: JSONValue) -> ComputerUseSettings {
        CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: []).computerUse
    }

    private func controller(_ json: String) throws -> (SettingsController, URL) {
        let home = FileManager.default.temporaryDirectory.appending(path: "cn-computer-use-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let url = home.appending(path: "cmux-next.json")
        try Data(json.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        settings.personGate.ask = { _ in true } // the person says yes to a protected setting
        return (settings, home)
    }

    @Test func theDefaultIsFullAccessWithTheEngineDenyList() {
        let settings = computerUse(.object([:]))
        #expect(settings.mode == .fullAccess)
        #expect(settings.deniedApps == ComputerUseSettings.defaultDeniedApps)
        #expect(settings.allowOwnMachines && settings.pauseOnTakeover && settings.showCursor && settings.livePreview)
        #expect(!settings.allowForeground)
        #expect(!settings.floatingPreview)
        let row = SettingsSchema.descriptor(for: ComputerUseSettings.modePath)
        #expect(row?.defaultValue == .string("fullAccess"))
    }

    /// A file written by an earlier Computer Use development build (`"mode": "standard"`, found in
    /// a real cmux-next.json) reads as the nearest mode today, with no invalid-value warning.
    @Test func earlierBuildModesReadAsTheNearestModeWithoutAWarning() {
        let cases: [(String, ComputerUseMode)] = [
            ("standard", .fullAccess), ("unrestricted", .fullAccess), ("bounded", .approvedApps), ("ask", .askEveryTime),
        ]
        for (raw, mode) in cases {
            let snapshot = CmuxConfigSnapshot.parse(.object(["computerUse": .object(["mode": .string(raw)])]),
                                                    validDensities: [], validMetrics: [])
            #expect(snapshot.computerUse.mode == mode, "\(raw)")
            #expect(!snapshot.diagnostics.contains { $0.path.hasPrefix("computerUse") }, "\(raw)")
        }
    }

    /// The Swift copy of the deny list is the engine's, entry for entry and in order.
    /// The quoted entries of `fn` in the engine's `policy.rs`, in order.
    private func engineList(_ fn: String) throws -> [String] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appending(path: "cmux-tui/crates/cmux-computer-use/src/policy.rs"), encoding: .utf8)
        let start = try #require(source.range(of: "pub fn \(fn)()"))
        let end = try #require(source.range(of: "\n}\n", range: start.upperBound..<source.endIndex))
        let body = source[start.upperBound..<end.lowerBound]
        return body.split(separator: "\n").compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("\""), let close = trimmed.dropFirst().firstIndex(of: "\"") else { return nil }
            return String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
        }
    }

    @Test func theDefaultDenyListMatchesTheEngine() throws {
        let engine = try engineList("default_denied_apps")
        #expect(!engine.isEmpty)
        #expect(ComputerUseSettings.defaultDeniedApps == engine)
        let retired = try engineList("retired_default_denied_apps")
        #expect(ComputerUseSettings.retiredDefaultDeniedApps == retired)
    }

    /// Leo, 2026-11-22, on "Computer Use isn't allowed to act there.": "why not. it should be able
    /// to". Agents act in cmux and in terminals by default; password managers and System Settings
    /// stay denied.
    @Test func agentsMayActInCmuxAndTerminalsByDefault() {
        let denied = ComputerUseSettings.defaultDeniedApps
        for id in ComputerUseSettings.retiredDefaultDeniedApps { #expect(!denied.contains(id), "\(id) is still denied by default") }
        for id in ["com.apple.systempreferences", "com.1password.*", "com.apple.keychainaccess", "com.bitwarden.*"] {
            #expect(denied.contains(id), "\(id) is no longer denied by default")
        }
    }

    /// An install whose file stores a copy of the earlier default (any edit of the list stored all of
    /// it) gets today's at launch, keeping the person's own entries; a list the person shaped, or no
    /// stored list, is left as it is.
    @Test func aStoredCopyOfTheEarlierDefaultGetsTheNewOneAndKeepsThePersonsEntries() async throws {
        func json(_ list: [String]) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: ["computerUse": ["deniedApps": list]])
            return String(decoding: data, as: UTF8.self)
        }
        let earlier = ComputerUseSettings.defaultDeniedApps + ComputerUseSettings.retiredDefaultDeniedApps

        // A copy of the earlier default, plus one entry the person added.
        let (added, home1) = try controller(json(earlier + ["com.example.mine"]))
        defer { try? FileManager.default.removeItem(at: home1) }
        await added.reload()
        #expect(try await added.migrateComputerUseDeniedApps())
        #expect(added.snapshot.computerUse.deniedApps == ComputerUseSettings.defaultDeniedApps + ["com.example.mine"])
        #expect(!(try await added.migrateComputerUseDeniedApps()), "a second launch changes nothing")

        // An unedited copy is removed, so the key follows the default again.
        let (plain, home2) = try controller(json(earlier))
        defer { try? FileManager.default.removeItem(at: home2) }
        await plain.reload()
        #expect(try await plain.migrateComputerUseDeniedApps())
        #expect(plain.snapshot.computerUse.deniedApps == ComputerUseSettings.defaultDeniedApps)
        let stored = try JSONSerialization.jsonObject(with: Data(contentsOf: home2.appending(path: "cmux-next.json"))) as? [String: Any]
        #expect((stored?["computerUse"] as? [String: Any])?["deniedApps"] == nil)

        // A list the person shaped (they removed Ghostty and kept Terminal) stays exactly as it is.
        let shaped = earlier.filter { $0 != "com.mitchellh.ghostty" }
        let (kept, home3) = try controller(json(shaped))
        defer { try? FileManager.default.removeItem(at: home3) }
        await kept.reload()
        #expect(!(try await kept.migrateComputerUseDeniedApps()))
        #expect(kept.snapshot.computerUse.deniedApps == shaped)
    }

    @Test(arguments: ComputerUseMode.allCases)
    func aModeInTheFileApplies(_ mode: ComputerUseMode) {
        let settings = computerUse(.object(["computerUse": .object(["mode": .string(mode.rawValue), "enabled": .bool(false)])]))
        #expect(settings.mode == mode, "a mode the person picked wins over the retired switch")
    }

    @Test func theRetiredSwitchOffIsModeOff() {
        #expect(computerUse(.object(["computerUse": .object(["enabled": .bool(false)])])).mode == .off)
        #expect(computerUse(.object(["computerUse": .object(["enabled": .bool(true)])])).mode == .fullAccess)
        let root = JSONValue.object(["computerUse": .object(["enabled": .bool(false)])])
        let row = SettingsSchema.descriptor(for: ComputerUseSettings.modePath)
        #expect(row?.storedValue(in: root) == .string("off"), "Settings shows the old switch as mode Off")
        #expect(row?.storedValue(in: .object(["computerUse": .object(["enabled": .bool(true)])])) == nil)
    }

    @Test func aDeniedAppsListReplacesTheDefaultAndABadOneKeepsIt() {
        let mine = computerUse(.object(["computerUse": .object(["deniedApps": .array([.string("com.example.a"), .string("com.example.a"), .string("name:Notes")])])]))
        #expect(mine.deniedApps == ["com.example.a", "name:Notes"])
        let snapshot = CmuxConfigSnapshot.parse(.object(["computerUse": .object(["deniedApps": .array([.number(1)])])]),
                                                validDensities: [], validMetrics: [])
        #expect(snapshot.computerUse.deniedApps == ComputerUseSettings.defaultDeniedApps)
        #expect(snapshot.diagnostics.contains { $0.path == "computerUse.deniedApps" })
        #expect(computerUse(.object(["computerUse": .object(["deniedApps": .array([])])])).deniedApps.isEmpty)
    }

    /// Picking a mode removes the old switch, so it never applies again behind a reset.
    @Test func writingTheModeRemovesTheRetiredSwitch() async throws {
        let (settings, home) = try controller(#"{ "computerUse": { "enabled": false, "driver": "legacy" } }"#)
        defer { try? FileManager.default.removeItem(at: home) }
        await settings.reload()
        #expect(settings.snapshot.computerUse.mode == .off)
        #expect(settings.snapshot.retiredKeys == ["computerUse.driver", "computerUse.enabled"])
        try await settings.setSetting(at: ComputerUseSettings.modePath, to: .string("lookOnly"), by: .user)
        #expect(try await settings.file.value(at: ComputerUseSettings.enabledPath) == nil)
        #expect(try await settings.file.value(at: ComputerUseSettings.modePath) == .string("lookOnly"))
        try await settings.setSetting(at: ComputerUseSettings.modePath, to: nil, by: .user)
        await settings.reload()
        #expect(settings.snapshot.computerUse.mode == .fullAccess)
    }

    @Test func theRetiredKeysAreRefused() async throws {
        let (settings, home) = try controller("{}")
        defer { try? FileManager.default.removeItem(at: home) }
        await settings.reload()
        for path in [ComputerUseSettings.enabledPath, ComputerUseSettings.driverPath] {
            #expect(SettingsSchema.isRetired(path))
            #expect(SettingsSchema.descriptor(for: path) == nil)
            await #expect(throws: SettingRetired.self) { try await settings.setSetting(at: path, to: .bool(true), by: .user) }
        }
    }

    /// No agent, CLI or MCP caller may change any computerUse.* key; the person may.
    @Test func everyComputerUseKeyIsTheUsersAlone() async throws {
        let keys = SettingsSchema.all.filter { $0.path.first == "computerUse" }
        #expect(Set(keys.map(\.id)) == ["computerUse.mode", "computerUse.deniedApps", "computerUse.allowOwnMachines",
                                         "computerUse.pauseOnTakeover", "computerUse.allowForeground", "computerUse.showCursor",
                                         "computerUse.cursorTag", "computerUse.settle", "computerUse.livePreview",
                                         "computerUse.floatingPreview", "computerUse.menus", "computerUse.whileLocked"])
        let (settings, home) = try controller("{}")
        defer { try? FileManager.default.removeItem(at: home) }
        await settings.reload()
        for row in keys {
            #expect(SettingsSchema.agentRefusedKeys[row.id] == .person, Comment(rawValue: row.id))
            #expect(!SettingsSchema.agentSettableKeys.contains(row.id))
            let value = try #require(row.defaultValue)
            await #expect(throws: SettingUserOnly.self) { try await settings.setSetting(row, to: value, by: .caller("mcp")) }
        }
        try await settings.setSetting(at: ComputerUseSettings.modePath, to: .string("off"), by: .user)
        await settings.reload()
        #expect(settings.snapshot.computerUse.mode == .off)
    }

    @Test func thePolicyConfigIsTheEnginesShape() throws {
        var settings = ComputerUseSettings()
        settings.mode = .approvedApps
        settings.deniedApps = ["com.example.a"]
        settings.allowForeground = true
        let object = try #require(try JSONSerialization.jsonObject(with: settings.policyConfigJSON()) as? [String: Any])
        #expect(Set(object.keys) == ["mode", "deniedApps", "allowOwnMachines", "pauseOnTakeover", "allowForeground", "showCursor",
                                     "cursorTag", "settle", "cloudVm", "menus", "livePreview", "whileLocked"])
        #expect(object["cursorTag"] as? String == "hover")
        #expect(object["settle"] as? String == "openai")
        #expect(object["mode"] as? String == "approvedApps")
        #expect(object["deniedApps"] as? [String] == ["com.example.a"])
        #expect(object["allowForeground"] as? Bool == true)
        #expect(object["cloudVm"] as? Bool == false)
        #expect(object["menus"] as? String == "open")
        #expect(object["livePreview"] as? Bool == true)
        #expect(object["whileLocked"] as? Bool == false)
    }

    /// `computerUse.whileLocked` (off by default) reaches the engine (locked.rs) as `whileLocked`.
    /// The app's push replaces the policy the daemon read from cmux.json, so before this key was in
    /// the push, turning it on in the file changed nothing on a Mac.
    @Test func whileLockedIsOffByDefaultAndReachesTheEngine() throws {
        #expect(computerUse(.object([:])).whileLocked == false)
        #expect(SettingsSchema.descriptor(for: ComputerUseSettings.whileLockedPath)?.defaultValue == .bool(false))
        let on = computerUse(.object(["computerUse": .object(["whileLocked": .bool(true)])]))
        #expect(on.whileLocked)
        let object = try #require(try JSONSerialization.jsonObject(with: on.policyConfigJSON()) as? [String: Any])
        #expect(object["whileLocked"] as? Bool == true)
    }

    /// `computerUse.livePreview` reaches the engine (preview.rs): off, the worker streams no window
    /// and every card goes. Before, the policy left it out, so the setting changed nothing.
    @Test func livePreviewReachesTheEngine() throws {
        let off = computerUse(.object(["computerUse": .object(["livePreview": .bool(false)])]))
        let object = try #require(try JSONSerialization.jsonObject(with: off.policyConfigJSON()) as? [String: Any])
        #expect(object["livePreview"] as? Bool == false)
    }

    /// `computerUse.floatingPreview` (prototype) is off by default and reads a boolean; it is the
    /// App's panel only, so the engine's policy does not carry it.
    @Test func floatingPreviewIsOffByDefaultAndReadsABool() throws {
        #expect(SettingsSchema.descriptor(for: ComputerUseSettings.floatingPreviewPath)?.defaultValue == .bool(false))
        let on = computerUse(.object(["computerUse": .object(["floatingPreview": .bool(true)])]))
        #expect(on.floatingPreview)
        let object = try #require(try JSONSerialization.jsonObject(with: on.policyConfigJSON()) as? [String: Any])
        #expect(object["floatingPreview"] == nil)
    }

    /// `computerUse.menus` reads `open` or `refuse` (default `open`); another value keeps the default
    /// with a diagnostic, and the engine gets the value as `menus`.
    @Test func menusReadsOpenOrRefuse() throws {
        #expect(computerUse(.object([:])).menus == .open)
        #expect(SettingsSchema.descriptor(for: ComputerUseSettings.menusPath)?.defaultValue == .string("open"))
        let settings = computerUse(.object(["computerUse": .object(["menus": .string("refuse")])]))
        #expect(settings.menus == .refuse)
        let object = try #require(try JSONSerialization.jsonObject(with: settings.policyConfigJSON()) as? [String: Any])
        #expect(object["menus"] as? String == "refuse")
        let odd = CmuxConfigSnapshot.parse(.object(["computerUse": .object(["menus": .string("sometimes")])]),
                                           validDensities: [], validMetrics: [])
        #expect(odd.computerUse.menus == .open)
        #expect(odd.diagnostics.contains { $0.path == "computerUse.menus" })
    }

    /// The agent cursor's tag (hover by default) and what agents wait for after each action
    /// (openai, no wait, by default): rows with their choices, read from the file, sent in the policy as
    /// `cursorTag` and `settle`; an unknown value keeps the default and says so.
    @Test func theCursorTagAndSettleRowsReachThePolicy() throws {
        let defaults = computerUse(.object([:]))
        #expect(defaults.cursorTag == .hover && defaults.settle == .openai)
        let tag = try #require(SettingsSchema.descriptor(for: ComputerUseSettings.cursorTagPath))
        #expect(tag.defaultValue == .string("hover"))
        #expect(tag.title == "Agent Cursor Tag")
        guard case .choice(let tags) = tag.kind else { throw CancellationError() }
        #expect(tags.map(\.value) == ["hover", "always", "never"])
        let settle = try #require(SettingsSchema.descriptor(for: ComputerUseSettings.settlePath))
        #expect(settle.title == "After Each Action")
        guard case .choice(let settles) = settle.kind else { throw CancellationError() }
        #expect(settles.map(\.value) == ["adaptive", "anthropic", "openai"])
        #expect(settles.map(\.title) == ["Wait for the change (adaptive)", "Fixed 2 s, then screenshot (Anthropic)",
                                                    "Screenshot at once (OpenAI)"])
        let picked = computerUse(.object(["computerUse": .object(["cursorTag": .string("always"), "settle": .string("openai")])]))
        #expect(picked.cursorTag == .always && picked.settle == .openai)
        let object = try #require(try JSONSerialization.jsonObject(with: picked.policyConfigJSON()) as? [String: Any])
        #expect(object["cursorTag"] as? String == "always" && object["settle"] as? String == "openai")
        let bad = CmuxConfigSnapshot.parse(.object(["computerUse": .object(["cursorTag": .string("blink"), "settle": .string("soon")])]),
                                           validDensities: [], validMetrics: [])
        #expect(bad.computerUse.cursorTag == .hover && bad.computerUse.settle == .openai)
        #expect(bad.diagnostics.contains { $0.path == "computerUse.cursorTag" })
        #expect(bad.diagnostics.contains { $0.path == "computerUse.settle" })
    }

    @Test func remoteEnabledIsRetired() {
        #expect(SettingsSchema.retiredKeys["remote.enabled"] != nil)
        #expect(!SettingsSchema.all.contains { $0.path == ["remote", "enabled"] })
    }
}
