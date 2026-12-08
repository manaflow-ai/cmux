import AppKit
@testable import CmuxNextActions
import CmuxNextChiefPetWiring
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextFloating
@testable import CmuxNextHomeEngine
@testable import CmuxNextSettings
import Foundation
import Testing

/// Leo 2026-10-21: "the nine avatars, we need to be able to just swap them out, just how ChatGPT
/// does." The pet's settings rows (ChiefPetSettingsRows) show every character at once (the nine, and Mochi since #25213), the current one
/// checked; one click swaps the pet's character (`home.chiefPetMascot`) and leaves Show Chief Pet
/// (`home.chiefPetEnabled`) alone.
@MainActor @Suite(.serialized) struct ChiefPetPopoverPickerTests {
    struct Harness {
        /// Where the rows were added: every row the rows offer (the V3 Chief popover keeps only the switch).
        let host: NSView
        let rows: ChiefPetSettingsRows
        let settings: SettingsController
        let url: URL

        /// The `home` object as cmux.json holds it now.
        func savedHome() -> [String: Any]? {
            guard let data = try? Data(contentsOf: url), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return root["home"] as? [String: Any]
        }

        func tearDown() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        /// Waits for `condition` up to a deadline: the settings write and reload run on other tasks.
        func until(_ condition: () -> Bool, within timeout: Duration = .seconds(5)) async {
            let deadline = ContinuousClock.now + timeout
            while !condition(), ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        /// The rows' controls a person picks a character with: one per character, by its name.
        func characters() -> [NSButton] {
            let names = Set(ChiefPetPopoverPickerTests.names())
            return ChiefPetPopoverPickerTests.descendants(of: host).compactMap { $0 as? NSButton }
                .filter { $0.isAccessibilityElement() && names.contains($0.accessibilityLabel() ?? "") }
        }

        func checked() -> [String] { characters().filter { $0.state == .on }.compactMap { $0.accessibilityLabel() } }
    }

    /// The characters' names as the Settings page shows them, in its order.
    static func names() -> [String] {
        guard case .choice(let choices)? = SettingsSchema.descriptor(for: HomeChiefPetSetting.mascotPath)?.kind else { return [] }
        return choices.map(\.title)
    }

    /// The characters' ids as the Settings page offers them, in its order.
    static func ids() -> [String] {
        guard case .choice(let choices)? = SettingsSchema.descriptor(for: HomeChiefPetSetting.mascotPath)?.kind else { return [] }
        return choices.map(\.value)
    }

    static func name(of id: String) -> String? {
        guard case .choice(let choices)? = SettingsSchema.descriptor(for: HomeChiefPetSetting.mascotPath)?.kind else { return nil }
        return choices.first { $0.value == id }?.title
    }

    static func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(descendants)
    }

    /// The rows installed in a plain column that keeps every row they add: the V3 Chief popover
    /// (`HomeChiefSettingsView.addAppearanceRow`) keeps only Show Chief Pet's switch and leaves the
    /// character grid to Settings > Chief (#77080), so `inPopover` installs them there instead.
    func make(_ json: String, inPopover: Bool = false) async throws -> Harness {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appending(path: "cnc-chief-pet-picker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "cmux.json")
        try Data(json.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        let home = directory.appending(path: "brain")
        let popover = HomeChiefSettingsView(muxHome: home, source: HomeChiefLocalEngine(files: HomeChiefFiles(muxHome: home), connection: { nil }))
        let rows = ChiefPetSettingsRows(settings: { settings }, homes: ChiefPetHomes(),
                                        picks: ChiefMascotPicks(defaults: nil, defaultChief: HomeChiefAvatars.defaultChief))
        if inPopover {
            rows.install(in: popover, addRow: { popover.addAppearanceRow($0, control: $1) }, open: { false })
            return Harness(host: popover, rows: rows, settings: settings, url: url)
        }
        let column = NSStackView()
        column.orientation = .vertical
        rows.install(in: column, addRow: { _, control in column.addArrangedSubview(control) }, open: { false })
        return Harness(host: column, rows: rows, settings: settings, url: url)
    }

    /// The V3 Chief popover keeps Show Chief Pet and cuts the character grid (#77080): it stays in Settings > Chief.
    @Test func theV3PopoverKeepsOnlyTheSwitch() async throws {
        let h = try await make(#"{"home":{"chiefPetMascot":"moon"}}"#, inPopover: true)
        defer { h.tearDown() }
        #expect(h.characters().isEmpty)
        #expect(Self.descendants(of: h.host).contains { $0 is NSSwitch })
    }

    @Test func theRowsOfferEveryCharacterWithTheCurrentOneChecked() async throws {
        let h = try await make(#"{"home":{"chiefPetMascot":"moon"}}"#)
        defer { h.tearDown() }
        let moon = try #require(Self.name(of: "moon"))
        await h.until { h.checked() == [moon] }
        // Every character the pet can wear, in the Settings page's order; no hard-coded count.
        #expect(Self.ids() == ChiefPetMascot.allCases.map(\.rawValue))
        #expect(Self.ids() == HomeChiefPetSetting.mascotValues)
        #expect(h.characters().compactMap { $0.accessibilityLabel() } == Self.names())
        #expect(h.characters().allSatisfy { $0.image != nil }, "each character shows its picture")
        #expect(h.checked() == [moon])
    }

    @Test func oneClickSwapsTheCharacterAndLeavesThePetOff() async throws {
        let h = try await make("{}")
        defer { h.tearDown() }
        let orb = try #require(Self.name(of: "orb"))
        let fox = try #require(Self.name(of: "fox"))
        await h.until { h.checked() == [orb] }
        #expect(h.checked() == [orb], "orb is the default")
        let button = try #require(h.characters().first { $0.accessibilityLabel() == fox })
        button.performClick(nil)
        await h.until { h.settings.snapshot.homeChiefPetMascot == "fox" && h.checked() == [fox] }
        #expect(h.settings.snapshot.homeChiefPetMascot == "fox")
        #expect(h.savedHome()?["chiefPetMascot"] as? String == "fox")
        #expect(h.checked() == [fox])
        // Choosing a character never turns the pet on.
        #expect(h.savedHome()?["chiefPetEnabled"] == nil)
        #expect(!h.settings.snapshot.homeChiefPetEnabled)
    }
}
