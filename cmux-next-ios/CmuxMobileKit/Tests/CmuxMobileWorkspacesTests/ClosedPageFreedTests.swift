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

    /// Diagnostic RA2, not for merge: 20 pages opened and closed in turn, each with its own store and
    /// window, beside the rest of the run. For a page held when the wait ended: does it go later, or never?
    @Test func aClosedWorkspacePageIsFreed() async throws {
        let clock = ContinuousClock(), start = clock.now
        var held = 0, never = 0, unshown = 0, notes: [String] = []
        for round in 0 ..< 20 {
            let store = AppStore.mock(tabMemory: .inMemory())
            let path = Path()
            let canaries = Canaries()
            let window = host(Stack(store: store, path: path, canaries: canaries))
            let began = clock.now
            let shown = await openAndClose(["ws-cmux"], store, path, canaries, in: window)
            if !shown || canaries.count == 0 { unshown += 1 }
            if canaries.alive != 0 {
                held += 1
                let ended = clock.now
                while canaries.alive != 0, ended.duration(to: clock.now) < .seconds(45) {
                    window.rootViewController?.view.layoutIfNeeded()
                    try? await Task.sleep(for: .milliseconds(10)) // test: lets a late teardown run
                }
                if canaries.alive != 0 { never += 1 }
                notes.append("r\(round) waited \(began.duration(to: ended)), \(canaries.alive) held \(ended.duration(to: clock.now)) later")
            }
            window.isHidden = true
        }
        Issue.record("DIAG rounds: held \(held) of 20, never freed \(never), unshown \(unshown), took \(start.duration(to: clock.now)) | \(notes.prefix(4).joined(separator: "; "))")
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

    /// The tab view's slot: a source while it shows, nil once it is taken out.
    @Observable @MainActor final class Slot { var source: PageSource? }

    struct Slotted: View {
        let slot: Slot
        var body: some View {
            if let source = slot.source { TabsView(source: source) } else { Color.clear }
        }
    }

    /// TabsKit on its own: a tab view taken out of the hierarchy (as a fold swaps the Workspaces
    /// container) frees its source. Its zoom driver's callbacks and card swipes held it.
    @Test func aRemovedTabsViewFreesItsSource() async throws {
        let slot = Slot()
        weak var weakSource: PageSource?
        do {
            let source = PageSource()
            weakSource = source
            slot.source = source
        }
        let window = host(Slotted(slot: slot))
        defer { window.isHidden = true }
        await settle(window) { (weakSource?.contentCalls ?? 0) > 0 }
        #expect((weakSource?.contentCalls ?? 0) > 0, "the tab view never rendered its page")

        slot.source = nil
        await settle(window) { weakSource == nil }
        #expect(weakSource == nil, "the removed tab view still holds its source")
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
