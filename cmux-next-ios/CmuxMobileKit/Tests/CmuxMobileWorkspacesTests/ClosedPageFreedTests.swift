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

    /// Diagnostic: which page stays held, for how long, and what of it outlives the window and the store.
    @Test func diagWhichPageIsHeld() async throws {
        for round in 0 ..< 6 {
            var store: AppStore? = AppStore.mock(tabMemory: .inMemory())
            let path = Path()
            let canaries = Canaries()
            var window: UIWindow? = host(Stack(store: store!, path: path, canaries: canaries))
            let ids = Array(store!.workspaces.filter { store!.openingTab(for: $0) != nil }.prefix(3).map(\.id))
            var steps: [String] = ["before \(DebugLive.alive())"]
            for id in ids {
                path.ids = [id]
                await settle(window!) { store!.lastTabByWorkspace[id] != nil }
                steps.append("open \(id) \(canaries.mask)")
                path.ids = []
                let start = ContinuousClock.now
                await settle(window!) { canaries.alive == 0 }
                steps.append("close \(canaries.mask) \(ContinuousClock.now - start)")
            }
            let held = ContinuousClock.now
            for _ in 0 ..< 1000 where canaries.alive > 0 {
                window!.rootViewController?.view.layoutIfNeeded()
                try? await Task.sleep(for: .milliseconds(10)) // diagnostic
            }
            steps.append("waited \(ContinuousClock.now - held) \(canaries.mask) \(DebugLive.alive())")
            window!.isHidden = true
            window!.rootViewController = nil
            window = nil
            for _ in 0 ..< 100 where canaries.alive > 0 { try? await Task.sleep(for: .milliseconds(10)) } // diagnostic
            steps.append("windowGone \(canaries.mask) \(DebugLive.alive())")
            store = nil
            for _ in 0 ..< 100 where canaries.alive > 0 { try? await Task.sleep(for: .milliseconds(10)) } // diagnostic
            steps.append("storeGone \(canaries.mask) \(DebugLive.alive()) counts \(DebugLive.countsText)")
            if canaries.alive > 0 {
                let sources = DebugLive.living("Source").compactMap { $0 as? WorkspaceTabsSource }
                steps.append("sources \(sources.map { "\($0.workspaceID) rc \(CFGetRetainCount($0))" })")
                for source in sources { source.openWorkspace = nil }
                for _ in 0 ..< 50 where canaries.alive > 0 { try? await Task.sleep(for: .milliseconds(10)) } // diagnostic
                steps.append("sourceLetGo \(canaries.mask)")
                FirstResponderProbe.found = nil
                UIApplication.shared.sendAction(#selector(UIResponder.diagReportFirstResponder), to: nil, from: nil, for: nil)
                var chain: [String] = []
                var r: UIResponder? = FirstResponderProbe.found
                while let x = r, chain.count < 40 { chain.append("\(type(of: x))"); r = x.next }
                steps.append("firstResponder \(chain.prefix(3).joined(separator: ">"))...\(chain.suffix(4).joined(separator: ">")) len \(chain.count)")
                steps.append("windows \(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).map { "\(type(of: $0)) hidden \($0.isHidden)" })")
                for live in DebugLive.living("GridCardLive") {
                    let grid = Mirror(reflecting: live).children.first { $0.label == "grid" }?.value
                    let gridSet = grid.map { Mirror(reflecting: $0).children.isEmpty == false } ?? false
                    steps.append("gridLive gridSet \(gridSet) rc \(CFGetRetainCount(live))")
                }
                steps.append("counts \(DebugLive.countsText)")
                for driver in DebugLive.living("TabZoomDriver").compactMap({ $0 as? TabZoomDriver }) {
                    steps.append("driver settleSet \(driver.onSettle != nil) headingSet \(driver.onHeadingToPage != nil) phase \(driver.state.phase) rc \(CFGetRetainCount(driver))")
                }
                for controller in DebugLive.living("PageStageController").compactMap({ $0 as? UIViewController }) {
                    var vcs: [String] = []
                    var vc: UIViewController? = controller
                    while let c = vc { vcs.append("\(type(of: c))"); vc = c.parent }
                    var views: [String] = []
                    var v: UIView? = controller.viewIfLoaded
                    while let u = v { views.append("\(type(of: u))"); v = u.superview }
                    steps.append("stageVC rc \(CFGetRetainCount(controller)) window \(controller.viewIfLoaded?.window != nil) parents \(vcs.joined(separator: ">")) views \(views.suffix(6).joined(separator: ">")) nav \(controller.navigationController.map { "\(type(of: $0)) rc \(CFGetRetainCount($0)) vcs \($0.viewControllers.count) top \($0.topViewController.map { "\(type(of: $0))" } ?? "-") transition \($0.transitionCoordinator != nil)" } ?? "-")")
                }
            }
            Issue.record("DIAG round \(round): \(steps.joined(separator: " | "))")
        }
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

    /// The tab view's slot with the grid's binding, to take the view out while its page zooms.
    @Observable @MainActor final class ZoomSlot { var source: PageSource?; var grid = false }

    struct ZoomSlotted: View {
        @Bindable var slot: ZoomSlot
        var body: some View {
            if let source = slot.source { TabsView(source: source, isShowingOverview: $slot.grid) } else { Color.clear }
        }
    }

    /// A tab view taken out while its page zooms to the grid, a neighbour's page kept built beside
    /// it: the page stage lets go of every page and the flight, so the source is freed.
    @Test func aTabsViewRemovedMidZoomFreesItsSource() async throws {
        let slot = ZoomSlot()
        weak var weakSource: PageSource?
        do {
            let source = PageSource()
            source.tabs.append(TabsKitTab(id: "u", kind: .web, title: "U", address: .title("U"), features: [.pageMenu]))
            weakSource = source
            slot.source = source
        }
        let window = host(ZoomSlotted(slot: slot))
        defer { window.isHidden = true }
        await settle(window) { (weakSource?.contentCalls ?? 0) > 0 }
        #expect((weakSource?.contentCalls ?? 0) > 0, "the tab view never rendered its page")

        slot.grid = true
        // Two frames into the zoom: the flight is the render server's, the page still on its way.
        for _ in 0 ..< 2 {
            window.rootViewController?.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16)) // test: lets the zoom's first frames run
        }
        slot.source = nil
        await settle(window) { weakSource == nil }
        #expect(weakSource == nil, "the tab view removed mid-zoom still holds its source")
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
@MainActor enum FirstResponderProbe { static weak var found: UIResponder? }
extension UIResponder {
    @objc func diagReportFirstResponder() { FirstResponderProbe.found = self }
}
#endif
