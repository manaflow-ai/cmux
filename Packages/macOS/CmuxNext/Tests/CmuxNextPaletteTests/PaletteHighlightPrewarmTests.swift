import AppKit
import CmuxNextActions
@testable import CmuxNextPalette
import CmuxNextTestSupport
import Testing

/// Highlighting an open workspace or tab row in Cmd-P, Search Tabs, Sessions, or Search Everything
/// notifies `PaletteSources.onHighlightTarget` so the host can prewarm its surfaces ahead of Return,
/// and clears it with `nil` when leaving the page or highlighting a non-navigation row.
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
        func selectWorkspace(id: String) {}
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

    @Test func workspacesPagePrewarmsHighlightedWorkspaceAndClearsOnHide() async throws {
        _ = NSApplication.shared
        let store = Store()
        var targets: [ActionTargetRef?] = []
        var sources = PaletteSources(workspaces: store, tabs: store, navigation: store)
        sources.onHighlightTarget = { target, _ in targets.append(target) }
        let palette = PaletteController(registry: ActionRegistry.standard(), sources: sources, frecencyPersistence: nil)
        let page = try #require(palette.workspacesPage())
        palette.model.reset(to: page)
        await palette.model.settle()

        palette.model.handle(.moveDown)
        let highlighted = try #require(targets.last ?? nil)
        #expect(highlighted.kind == .workspace)

        palette.model.didHide()
        #expect((targets.last ?? nil) == nil)
        #expect(!targets.isEmpty)
    }

    @Test func tabSearchScopePrewarmsOpenTabsSkipsClosedTabsAndClearsOnHide() async throws {
        _ = NSApplication.shared
        let store = Store()
        var targets: [ActionTargetRef?] = []
        var sources = PaletteSources(workspaces: store, tabs: store, navigation: store)
        sources.actionPages["tab.search"] = { PalettePageSpec.tabSearch(source: store) }
        sources.onHighlightTarget = { target, _ in targets.append(target) }
        let palette = PaletteController(registry: ActionRegistry.standard(), sources: sources, frecencyPersistence: nil)
        let page = try #require(palette.page(forScope: PaletteScopeID.tabs, context: nil))
        palette.model.reset(to: page)
        await palette.model.settle()

        // Move onto an open tab row (emptyQuerySelection starts on the non-current tab-2).
        palette.model.pointerMoved(over: "tab:tab-1")
        #expect(targets.last == ActionTargetRef(kind: .tab, id: "tab-1"))

        // Move onto a closed tab row: clears prewarm target instead of warming a closed tab.
        palette.model.pointerMoved(over: "closed:closed-1")
        #expect((targets.last ?? nil) == nil)
        #expect(!targets.isEmpty)

        // Move onto another open tab, then hide: clears prewarm target.
        palette.model.pointerMoved(over: "tab:tab-2")
        #expect(targets.last == ActionTargetRef(kind: .tab, id: "tab-2"))
        palette.model.didHide()
        #expect((targets.last ?? nil) == nil)
        #expect(!targets.isEmpty)
    }

    @Test func sessionsPagePrewarmsHighlightedTabAndClearsOnHide() async throws {
        _ = NSApplication.shared
        let store = Store()
        var targets: [ActionTargetRef?] = []
        var sources = PaletteSources(workspaces: store, tabs: store, navigation: store)
        sources.onHighlightTarget = { target, _ in targets.append(target) }
        let palette = PaletteController(registry: ActionRegistry.standard(), sources: sources, frecencyPersistence: nil)
        palette.model.reset(to: palette.sessionsPage())
        await palette.model.settle()

        palette.model.handle(.moveDown)
        let highlighted = try #require(targets.last ?? nil)
        #expect(highlighted.kind == .tab)

        palette.model.didHide()
        #expect((targets.last ?? nil) == nil)
        #expect(!targets.isEmpty)
    }
}
