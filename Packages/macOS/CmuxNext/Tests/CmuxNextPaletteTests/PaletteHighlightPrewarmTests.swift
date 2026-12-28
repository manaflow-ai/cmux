import AppKit
import CmuxNextActions
@testable import CmuxNextPalette
import CmuxNextTestSupport
import Testing

/// Highlighting an open workspace or tab row in Cmd-P, Search Tabs (including direct `show(page:)`),
/// Sessions, or Search Everything notifies `PaletteSources.onHighlightTarget` immediately on open and
/// as selection moves, while keeping theme-picker `page.onHighlight` initial suppression intact and
/// always clearing `onHighlightTarget(nil)` on leave/hide/Return commit.
@MainActor
@Suite(.paletteRanker, .closesItsWindows)
struct PaletteHighlightPrewarmTests {
    @MainActor private final class Store: PaletteWorkspaceSource, PaletteTabSource, PaletteNavigationSource, TabSearchSource {
        let workspaces: [PaletteWorkspace] = [
            PaletteWorkspace(id: "ws-1", title: "Alpha"),
            PaletteWorkspace(id: "ws-2", title: "Beta"),
        ]
        let tabs: [PaletteTab] = [
            PaletteTab(id: "tab-1", title: "Terminal 1", workspaceTitle: "Alpha"),
            PaletteTab(id: "tab-2", title: "Browser 2", workspaceTitle: "Beta"),
        ]
        var selectedWorkspaces: [String] = []
        func navigationEntries() -> [PaletteNavigationEntry] {
            tabs.map { PaletteNavigationEntry(id: $0.id, kind: .tab(.terminal), title: $0.title, workspaceTitle: $0.workspaceTitle, workspaceID: "ws-1") }
        }
        func tabSearchEntries() -> [TabSearchEntry] {
            [
                TabSearchEntry(id: "tab-1", kind: .terminal, title: "Terminal 1", workspaceTitle: "Alpha", state: .open(isCurrent: true, lastActive: Date())),
                TabSearchEntry(id: "tab-2", kind: .browser, title: "Browser 2", workspaceTitle: "Beta", state: .open(isCurrent: false, lastActive: Date())),
                TabSearchEntry(id: "closed-1", kind: .browser, title: "Closed Page", workspaceTitle: "Beta", state: .closed(closedAt: Date())),
            ]
        }
        func selectWorkspace(id: String) { selectedWorkspaces.append(id) }
        func renameWorkspace(id: String, to title: String) {}
        func closeWorkspace(id: String) {}
        func selectTab(id: String) {}
        func renameTab(id: String, to title: String) {}
        func closeTab(id: String) {}
        func open(_ entry: PaletteNavigationEntry) {}
        func focusTab(id: String) {}
        func reopenClosedTab(id: String) {}
        func forgetClosedTab(id: String) {}
        func changes() -> AsyncStream<Void> { AsyncStream { _ in } }
    }

    @Test func actionRefNavigationTargetFiltersToOpenWorkspaceAndTabSwitches() {
        let ws = ActionTargetRef(kind: .workspace, id: "ws-9")
        let tab = ActionTargetRef(kind: .tab, id: "tab-9")
        #expect(PaletteActionRef("goToWorkspace", arguments: ["workspace": .target(ws)]).navigationTarget == ws)
        #expect(PaletteActionRef("tab.focus", target: tab).navigationTarget == tab)
        #expect(PaletteActionRef("closeTab", target: tab, isDestructive: true).navigationTarget == nil)
        #expect(PaletteActionRef("history.reopen", arguments: ["id": .string("closed-1")]).navigationTarget == nil)
        #expect(PaletteActionRef("pane.focus", target: ActionTargetRef(kind: .pane, id: "p-1")).navigationTarget == nil)
    }

    @Test func workspacesPagePrewarmsDefaultResultOnOpenAndClearsOnCommit() async throws {
        _ = NSApplication.shared
        let store = Store()
        var targets: [ActionTargetRef?] = []
        var sources = PaletteSources(workspaces: store, tabs: store, navigation: store)
        sources.onHighlightTarget = { target, _ in targets.append(target) }
        let palette = PaletteController(registry: ActionRegistry.standard(), sources: sources, frecencyPersistence: nil)
        let page = try #require(palette.workspacesPage())
        palette.model.reset(to: page)
        await palette.model.settle()

        // Default initial highlighted workspace starts prewarming without waiting for an arrow key.
        let initial = try #require(targets.last ?? nil)
        #expect(initial.kind == .workspace)

        // Moving selection updates the target.
        palette.model.handle(.moveDown)
        let moved = try #require(targets.last ?? nil)
        #expect(moved.kind == .workspace)
        #expect(moved != initial)

        // Accepting with Return commits the page and still clears hover/prewarm cleanup on hide.
        palette.model.onDismiss = { [weak palette] in palette?.model.didHide() }
        palette.model.handle(.confirm)
        #expect(store.selectedWorkspaces == [moved.id])
        #expect((targets.last ?? nil) == nil)
    }

    @Test func plainTabSearchPagePrewarmsWithoutPageWrapperAndSkipsClosedTabs() async throws {
        _ = NSApplication.shared
        let store = Store()
        var targets: [ActionTargetRef?] = []
        var sources = PaletteSources(workspaces: store, tabs: store, navigation: store)
        sources.onHighlightTarget = { target, _ in targets.append(target) }
        let palette = PaletteController(registry: ActionRegistry.standard(), sources: sources, frecencyPersistence: nil)
        // Mirrors TabSearchHandlers calling show(page: PalettePageSpec.tabSearch(source:)) directly.
        palette.model.reset(to: PalettePageSpec.tabSearch(source: store))
        await palette.model.settle()

        // Default emptyQuerySelection (tab-2, most recent non-current tab) prewarms immediately on open.
        #expect(targets.last == ActionTargetRef(kind: .tab, id: "tab-2"))

        // Moving onto a closed tab row clears prewarm instead of warming a closed tab.
        palette.model.pointerMoved(over: "closed:closed-1")
        #expect((targets.last ?? nil) == nil)

        // Moving onto an open tab prewarms it, and hiding clears it.
        palette.model.pointerMoved(over: "tab:tab-1")
        #expect(targets.last == ActionTargetRef(kind: .tab, id: "tab-1"))
        palette.model.didHide()
        #expect((targets.last ?? nil) == nil)
    }

    @Test func themePickerStillSuppressesInitialLivePreviewWhenPrewarmHookIsInstalled() async throws {
        _ = NSApplication.shared
        var previews: [String?] = []
        var sources = PaletteSources()
        sources.onHighlightTarget = { _, _ in }
        let palette = PaletteController(registry: ActionRegistry.standard(), sources: sources, frecencyPersistence: nil)
        let items = ["a", "b"].map { id in
            PaletteItem(id: id, title: id, primary: PaletteCommand(id: "pick", title: "Pick", symbol: "return", effect: .perform {}))
        }
        palette.model.reset(to: PalettePageSpec(
            id: "theme", title: "Theme", placeholder: "",
            providers: [StaticPaletteProvider(id: "themes", items: items)],
            keepsSectionOrder: true, onHighlight: { previews.append($0?.id) }))
        await palette.model.settle()

        #expect(previews.isEmpty)
        palette.model.handle(.moveDown)
        #expect(previews == ["b"])
    }
}
