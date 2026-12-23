#if os(iOS)
import CmuxMobileModel
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces
@testable import CmuxTabsKit

/// A closed workspace page frees what it held: its source, its tabs' views and the dock's stills.
/// Closures the page stored in objects that its own `@State` keeps (the source's `exit`, the zoom
/// driver's two callbacks, the card swipes' list check) held the page, and through it those
/// objects: nothing was freed. Every page closed on an iPhone stayed in memory, and on iPhone Duo
/// every fold and unfold, which builds the open page again, added another (about 25 MB a cycle).
@MainActor @Suite(.serialized) struct ClosedPageFreedTests {
    /// Held by a page and nothing else, so it goes when the page goes.
    final class Canary {}

    /// The canaries the pages were given, held weakly.
    @MainActor final class Canaries {
        private var made: [() -> Canary?] = []
        func make() -> Canary {
            let canary = Canary()
            made.append { [weak canary] in canary }
            return canary
        }
        var count: Int { made.count }
        var alive: Int { made.count { $0() != nil } }
        /// Diagnostic: which canaries live, in the order they were made.
        var mask: String { made.map { $0() != nil ? "1" : "0" }.joined() }
    }

    @Observable @MainActor final class Path { var ids: [String] = [] }

    /// Workspaces as the phone layout shows them: the list, and a workspace pushed over it.
    struct Stack: View {
        let store: AppStore
        @Bindable var path: Path
        let canaries: Canaries

        var body: some View {
            NavigationStack(path: $path.ids) {
                Color.clear.navigationDestination(for: String.self) { id in
                    let canary = canaries.make()
                    WorkspaceScreen(store: store, workspaceID: id, openWorkspace: { _ in withExtendedLifetime(canary) {} })
                }
            }
        }
    }

    func host(_ view: some View) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        return window
    }

    /// Lays the window out each turn until `done`, for 3 s at most.
    func settle(_ window: UIWindow, until done: () -> Bool) async {
        for _ in 0 ..< 300 where !done() {
            window.rootViewController?.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(10)) // test: lets SwiftUI's updates and UIKit's push and pop run
        }
    }

    /// Opens each workspace and goes back; true when every open showed its page.
    func openAndClose(_ ids: [String], _ store: AppStore, _ path: Path, _ canaries: Canaries, in window: UIWindow) async -> Bool {
        var shown = true
        for id in ids {
            path.ids = [id]
            // The page appeared: its source remembered the open tab (`WorkspaceTabsSource.opened`).
            await settle(window) { store.lastTabByWorkspace[id] != nil }
            shown = shown && store.lastTabByWorkspace[id] != nil
            path.ids = []
            await settle(window) { canaries.alive == 0 }
        }
        return shown
    }

    /// Back from a workspace to the list (the iPhone's Back): the page and its source are freed.
    @Test func aClosedWorkspacePageIsFreed() async throws {
        let store = AppStore.mock(tabMemory: .inMemory())
        try #require(store.workspace(id: "ws-cmux") != nil)
        let path = Path()
        let canaries = Canaries()
        let window = host(Stack(store: store, path: path, canaries: canaries))
        defer { window.isHidden = true }

        #expect(await openAndClose(["ws-cmux"], store, path, canaries, in: window), "the workspace page never showed")
        #expect(canaries.count > 0)
        #expect(canaries.alive == 0, "\(canaries.alive) of \(canaries.count) pages still held after Back")
    }

    /// Three workspaces opened and closed in turn: nothing from any of their pages is kept.
    @Test func reopeningKeepsNoClosedPage() async throws {
        let store = AppStore.mock(tabMemory: .inMemory())
        let path = Path()
        let canaries = Canaries()
        let window = host(Stack(store: store, path: path, canaries: canaries))
        defer { window.isHidden = true }

        // The first three listed workspaces that open on a tab (a page with something on it).
        let ids = Array(store.workspaces.filter { store.openingTab(for: $0) != nil }.prefix(3).map(\.id))
        try #require(ids.count == 3)
        #expect(await openAndClose(ids, store, path, canaries, in: window), "a workspace page never showed")
        #expect(canaries.count >= 3)
        #expect(canaries.alive == 0, "\(canaries.alive) of \(canaries.count) pages still held")
    }

<<<<<<< da631ae4254a330c97f3999389017573913b2417
    /// The tab view's slot: a source while it shows, nil once it is taken out; and whether its grid shows.
    @Observable @MainActor final class Slot {
        var source: PageSource?
        var grid = false
    }
=======
    /// Diagnostic: which page stays held, for how long, and whether the window's teardown frees it.
    @Test func diagWhichPageIsHeld() async throws {
        for round in 0 ..< 5 {
            let store = AppStore.mock(tabMemory: .inMemory())
            let path = Path()
            let canaries = Canaries()
            var window: UIWindow? = host(Stack(store: store, path: path, canaries: canaries))
            let ids = Array(store.workspaces.filter { store.openingTab(for: $0) != nil }.prefix(3).map(\.id))
            var steps: [String] = []
            for id in ids {
                path.ids = [id]
                await settle(window!) { store.lastTabByWorkspace[id] != nil }
                steps.append("open \(id) \(canaries.mask)")
                path.ids = []
                let start = ContinuousClock.now
                await settle(window!) { canaries.alive == 0 }
                steps.append("close \(canaries.mask) \(ContinuousClock.now - start)")
            }
            for _ in 0 ..< 500 where canaries.alive > 0 {
                window!.rootViewController?.view.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(10)) // diagnostic
            }
            steps.append("+5s \(canaries.mask)")
            window!.isHidden = true
            window!.rootViewController = nil
            window = nil
            for _ in 0 ..< 100 where canaries.alive > 0 { try? await Task.sleep(for: .milliseconds(10)) } // diagnostic
            steps.append("windowGone \(canaries.mask)")
            Issue.record("DIAG round \(round): \(steps.joined(separator: " | "))")
        }
    }

    /// The tab view's slot: a source while it shows, nil once it is taken out.
    @Observable @MainActor final class Slot { var source: PageSource? }
>>>>>>> d6c0ea1edd5d86197ae72bfaa9efd1e2f983e1bd

    struct Slotted: View {
        @Bindable var slot: Slot
        var body: some View {
            if let source = slot.source { TabsView(source: source, isShowingOverview: $slot.grid) } else { Color.clear }
        }
    }

    /// Where the tab view is when it is taken out.
    enum Leaving { case onThePage, onTheGrid, midZoom }

    /// A tab view taken out `leaving` as asked; true when its source was freed.
    func removedTabsViewFreesItsSource(_ leaving: Leaving) async -> (rendered: Bool, freed: Bool) {
        let slot = Slot()
        slot.grid = leaving == .onTheGrid
        weak var weakSource: PageSource?
        do {
            let source = PageSource()
            weakSource = source
            slot.source = source
        }
        let window = host(Slotted(slot: slot))
        defer { window.isHidden = true }
        await settle(window) { (weakSource?.contentCalls ?? 0) > 0 }
        let rendered = (weakSource?.contentCalls ?? 0) > 0
        if leaving == .midZoom {
            // The zoom to the grid starts and has run a turn, not its 0.4 s.
            slot.grid = true
            window.rootViewController?.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(30)) // test: lets the zoom's first frames run
        }
        slot.source = nil
        await settle(window) { weakSource == nil }
        return (rendered, weakSource == nil)
    }

    /// TabsKit on its own: a tab view taken out of the hierarchy (as a fold swaps the Workspaces
    /// container) frees its source. Its zoom driver's callbacks and card swipes held it.
    @Test func aRemovedTabsViewFreesItsSource() async throws {
        let (rendered, freed) = await removedTabsViewFreesItsSource(.onThePage)
        #expect(rendered, "the tab view never rendered its page")
        #expect(freed, "the removed tab view still holds its source")
    }

    /// The same with its grid open: the grid's cards hold their context (`GridCardLive`), which the
    /// grid's own state keeps; a copy of the grid in it held the grid, its source and its state.
    @Test func aTabsViewRemovedOnItsGridFreesItsSource() async throws {
        let (rendered, freed) = await removedTabsViewFreesItsSource(.onTheGrid)
        #expect(rendered, "the tab view never rendered its page")
        #expect(freed, "the tab view removed on its grid still holds its source")
    }

    /// The same while the zoom to the grid runs.
    @Test func aTabsViewRemovedMidZoomFreesItsSource() async throws {
        let (rendered, freed) = await removedTabsViewFreesItsSource(.midZoom)
        #expect(rendered, "the tab view never rendered its page")
        #expect(freed, "the tab view removed mid-zoom still holds its source")
    }

    @Observable @MainActor final class PageSource: TabsDataSource {
        var tabs = [TabsKitTab(id: "t", kind: .web, title: "T", address: .title("T"), features: [.pageMenu])]
        var activeTabID: TabsKitTab.ID? = "t"
        var newTabOptions = [TabsKitNewTabOption(id: "web", title: "New Tab", systemImage: "plus", kind: .web)]
        @ObservationIgnored var contentCalls = 0

        func activate(_ id: TabsKitTab.ID) { activeTabID = id }
        func close(_ id: TabsKitTab.ID) async -> Bool { false }
        func createTab(_ option: TabsKitNewTabOption) async -> TabsKitTab.ID? { nil }
        func content(for tab: TabsKitTab, context: TabsKitContentContext) -> some View {
            contentCalls += 1
            return Color.clear
        }
    }
}
#endif
