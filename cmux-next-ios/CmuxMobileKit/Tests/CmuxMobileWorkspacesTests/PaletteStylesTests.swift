import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS)
/// The command palette's prototype styles share one model: the same rows as the sheet, one-tap
/// suggestions led by what was run last, and the switch every style is picked with.
@MainActor @Suite(.serialized) struct PaletteStylesTests {
    func make() -> WorkspaceTabsSource {
        let store = AppStore.mock(tabMemory: .inMemory(["ws-cmux": "t-zsh"]))
        store.requestOpen(tabID: "t-zsh", in: "ws-cmux")
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux",
                                         creator: WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero)))
        source.openPalette()
        return source
    }

    func defaults() -> UserDefaults {
        let name = "PaletteStylesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// Empty, the full palette lists every action and no tab; typed, the matching actions come
    /// first, then what the text opens, then tabs from every workspace.
    @Test func rowsMatchTheSheet() {
        let source = make()
        let empty = source.paletteRows("", scope: .actions)
        #expect(empty.map(\.id) == source.paletteActionRows.map(\.id))
        let typed = source.paletteRows("bun dev", scope: .actions)
        #expect(typed.contains { $0.id == "tab.ws-web.t-dev" })
        let sections = typed.map(\.section)
        #expect(sections == sections.sorted())
        // Search Tabs… opens on tabs alone, as the sheet's does.
        source.palette = nil
        source.openPalette(.tabs)
        let tabs = source.paletteRows("", scope: .tabs)
        #expect(!tabs.isEmpty && tabs.allSatisfy { $0.section == .tabs })
    }

    /// Suggestions: enabled, never destructive, each once; the new-tab options and Search Tabs are
    /// among them when nothing was run yet.
    @Test func suggestionsAreOneTapSafe() {
        let source = make()
        let rows = source.paletteSuggestions(limit: 8)
        #expect(rows.count == min(8, source.paletteActionRows.filter { $0.isEnabled && !$0.isDestructive }.count))
        #expect(rows.allSatisfy { $0.isEnabled && !$0.isDestructive })
        #expect(Set(rows.map(\.id)).count == rows.count)
        #expect(rows.contains { $0.id.hasPrefix("new.") })
    }

    /// The last run actions lead, newest first; tabs and typed text are not remembered.
    @Test func recentsLeadNewestFirst() {
        let store = defaults()
        PaletteRecents.note("menu.rename", store)
        PaletteRecents.note("tab.search", store)
        PaletteRecents.note("tab.ws-web.t-dev", store)
        PaletteRecents.note("menu.rename", store)
        #expect(PaletteRecents.ids(store) == ["menu.rename", "tab.search"])
        for i in 0..<10 { PaletteRecents.note("menu.x\(i)", store) }
        #expect(PaletteRecents.ids(store).count == PaletteRecents.limit)
    }

    /// Every style is on the switch; release builds would draw the sheet whatever is stored.
    @Test func everyStyleIsOnTheSwitch() {
        for style in PaletteStyle.allCases { #expect(DevSwitch.paletteStyle.allows(style.rawValue)) }
        #expect(DevSwitch.paletteStyle.defaultValue == PaletteStyle.sheet.rawValue)
        #expect(PaletteStyle.sheet.usesSheet && PaletteStyle.detent.usesSheet)
        #expect(!PaletteStyle.spotlight.usesSheet && !PaletteStyle.thumb.usesSheet && !PaletteStyle.grid.usesSheet)
        #expect(PaletteStyle.named("nonsense") == .sheet)
    }
}
#endif
