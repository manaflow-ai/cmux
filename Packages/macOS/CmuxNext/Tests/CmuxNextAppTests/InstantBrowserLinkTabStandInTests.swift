import AppKit
import CmuxNextBridge
import CmuxNextBrowser
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDaemonService
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// Leo 2026-12-12: opening a new tab from a web page (middle-click, Cmd-click, Cmd-Shift-click,
/// context menu) must reflect immediately in the top tab strip instead of waiting for the daemon
/// RPC round-trip. Verifies immediate stand-in placement in Chrome's opener slot, synchronous
/// strip sync without stealing selection for background opens, rapid consecutive click ordering,
/// adopted page handover (`moveBrowser`), cancellation, and end-to-end live-daemon execution.
@Suite(.closesItsWindows)
@MainActor struct InstantBrowserLinkTabStandInTests {
    private static func tree(_ surfaces: [UInt64]) -> DaemonTree {
        let tabs = surfaces.map {
            TabSnapshot(surface: SurfaceID(rawValue: $0), tabResourceID: ResourceID(rawValue: "tab_\($0)"),
                        kind: .browser, title: "https://example.com/\($0)", url: "https://example.com/\($0)",
                        browserRenderer: "frontend", browserEngine: "webkit")
        }
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: tabs)
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(PaneID(rawValue: 1)), panes: [pane])
        return DaemonTree(workspaces: [WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, name: "w1", screens: [screen])])
    }

    private static func connected() throws -> DaemonIdentity {
        let json = #"{"app":"cmux-tui","protocol":1,"session":"instant-link-standin-test","generation":"g1","capabilities":["frontend-browser-tabs-v1","frontend-browser-activate-v1","frontend-browser-insert-after-v1"]}"#
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    private static func browserAdded(_ surface: SurfaceID, at index: Int, url: String, sequence: UInt64) -> DaemonEventEnvelope {
        let entity = TabSnapshot(surface: surface, tabResourceID: ResourceID(rawValue: "tab_\(surface.rawValue)"), kind: .browser,
                                 title: url, url: url, browserRenderer: "frontend", browserEngine: "webkit")
        return DaemonEventEnvelope(sequence: sequence, event: .tabAdded(TabDelta(
            workspace: WorkspaceHandle(rawValue: 1), screen: ScreenID(rawValue: 1), pane: PaneID(rawValue: 1),
            surface: surface, index: index, entity: entity, clientTransactionID: nil)))
    }

    @MainActor private final class Shown {
        let services: AppServices
        let store: DaemonStore
        let model: PaneModel
        let pane: PaneController
        /// PaneController holds its WindowState weakly; the fixture owns it, as a window controller does.
        let state: WindowState
        let window: NSWindow

        init(surfaces: [UInt64] = [1, 2]) throws {
            _ = NSApplication.shared
            let services = AppServices(environment: AppEnvironment.current([:]))
            let store = services.daemon.store
            let id = try InstantBrowserLinkTabStandInTests.connected()
            store.noteHandshake(id)
            store.connectionState = .connected(id)
            store.apply(snapshot: InstantBrowserLinkTabStandInTests.tree(surfaces))
            let model = try #require(store.workspaces.first?.screens.first?.panes.first)
            let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8))
            let state = WindowState(record: record)
            let pane = PaneController(pane: model, daemon: services.daemon, layoutPaneID: LayoutPaneID(model.id),
                                      services: services, state: state)
            let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 300),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            pane.view.frame = NSRect(x: 0, y: 0, width: 900, height: 300)
            window.contentView = pane.view
            window.orderFrontRegardless()
            pane.syncStripFromStore()
            pane.view.stripView.syncFromModel()
            pane.view.layoutSubtreeIfNeeded()
            self.services = services; self.store = store; self.model = model; self.pane = pane; self.state = state; self.window = window
        }

        func close() {
            pane.teardown()
            window.close()
        }
    }

    @Test func rapidBackgroundStandInClicksChainInOrderAndSendExactDaemonAfterSurfaces() async throws {
        let fixture = try Shown(surfaces: [1, 2])
        defer { fixture.close() }
        let (services, store, model, pane) = (fixture.services, fixture.store, fixture.model, fixture.pane)
        let openers = services.cache.pageRequests.openers
        let opener = SurfaceID(rawValue: 1)

        // Three rapid middle-clicks before the daemon answers the first one.
        let p1 = ProvisionalTab(), p2 = ProvisionalTab(), p3 = ProvisionalTab()
        let a1 = openers.standInSlot(after: opener, foreground: false, provisional: p1.surface, in: model)
        #expect(a1 == opener)
        let pending1 = NewBrowserTabCommand(pane: model.handle, url: "https://one.example/", engine: "webkit", profile: nil, after: a1).intendNow(on: services.daemon, provisional: p1)
        let a2 = openers.standInSlot(after: opener, foreground: false, provisional: p2.surface, in: model)
        #expect(a2 == p1.surface)
        let pending2 = NewBrowserTabCommand(pane: model.handle, url: "https://two.example/", engine: "webkit", profile: nil, after: a2).intendNow(on: services.daemon, provisional: p2)
        let a3 = openers.standInSlot(after: opener, foreground: false, provisional: p3.surface, in: model)
        #expect(a3 == p2.surface)
        let pending3 = NewBrowserTabCommand(pane: model.handle, url: "https://three.example/", engine: "webkit", profile: nil, after: a3).intendNow(on: services.daemon, provisional: p3)

        // Synchronously synced to the strip: all three appear between tab 1 and tab 2, while tab 1 stays selected.
        pane.apply(pane.snapshot())
        pane.view.stripView.syncFromModel()
        #expect(pane.stripModel.selectedID?.rawValue == "tab_1")
        #expect(pane.orderedIDs.map(\.rawValue) == ["tab_1", p1.id, p2.id, p3.id, "tab_2"])
        #expect(pane.stripModel.tab(StripTabID(p1.id))?.title == "one.example")

        // Daemon RPCs run through openers.open in order: each must receive a real daemon `after` surface (never provisional!).
        var sentAfter: [SurfaceID?] = []
        services.cache.browserTabs.settled = { _ in }
        var nextSurface: UInt64 = 10
        var seq: UInt64 = 0
        @MainActor func fakeCreate(pending: NewBrowserTabCommand.Pending, provisional: SurfaceID, url: String) async throws -> SurfaceID {
            try await openers.open(opener, foreground: false, in: model, browserTabs: services.cache.browserTabs, replacing: provisional) { after in
                sentAfter.append(after)
                #expect(after.map { !ProvisionalTab.isProvisional(surface: $0) } ?? true, "must never send a provisional surface as after")
                return try await pending.send({
                    let s = SurfaceID(rawValue: nextSurface); nextSurface += 1; seq += 1
                    let idx = after.flatMap { a in model.tabs.filter { !ProvisionalTab.isProvisional(surface: $0.surface) }.firstIndex { $0.surface == a }.map { $0 + 1 } } ?? model.tabs.count
                    _ = store.apply(batch: [Self.browserAdded(s, at: idx, url: url, sequence: seq)])
                    return s
                }) { _ in }
            }
        }

        let d1 = try await fakeCreate(pending: pending1, provisional: p1.surface, url: "https://one.example/")
        let d2 = try await fakeCreate(pending: pending2, provisional: p2.surface, url: "https://two.example/")
        let d3 = try await fakeCreate(pending: pending3, provisional: p3.surface, url: "https://three.example/")
        #expect(sentAfter == [opener, d1, d2])
        #expect(model.tabs.map(\.surface) == [opener, d1, d2, d3, SurfaceID(rawValue: 2)])
        pane.apply(pane.snapshot())
        #expect(pane.orderedIDs.map(\.rawValue) == ["tab_1", "tab_10", "tab_11", "tab_12", "tab_2"])
        #expect(pane.stripModel.selectedID?.rawValue == "tab_1")
    }

    @Test func backgroundStandInAtTrailingEdgeAppearsAndAnimatesInVisibleStrip() throws {
        let fixture = try Shown(surfaces: Array(1...40))
        defer { fixture.close() }
        let (services, model, pane) = (fixture.services, fixture.model, fixture.pane)
        let strip = pane.view.stripView
        let opener = SurfaceID(rawValue: 40)

        strip.scrollOffset = max(0, strip.result.contentWidth - strip.viewportWidth)
        strip.layoutSubtreeIfNeeded()
        let offsetBeforeOpen = strip.scrollOffset
        let provisional = ProvisionalTab()
        _ = NewBrowserTabCommand(pane: model.handle, url: "https://trailing.example/", engine: "webkit", profile: nil,
                                 after: opener).intendNow(on: services.daemon, provisional: provisional)

        pane.apply(pane.snapshot())
        strip.syncFromModel()

        let provisionalID = StripTabID(provisional.id)
        #expect(strip.displayedOrder.contains(provisionalID))
        #expect(strip.cells[provisionalID] != nil)
        #expect(pane.stripModel.selectedID?.rawValue == "tab_1")
        #expect(strip.scrollOffset > offsetBeforeOpen, "a trailing background tab must reveal itself")
        #expect(!strip.movesInFlight.isEmpty, "a visible background tab must start the open animation")
    }

    @Test func adoptedPageInstallsOnStandInImmediatelyAndMovesToDaemonTabWithoutReload() async throws {
        let fixture = try Shown(surfaces: [1, 2])
        defer { fixture.close() }
        let (services, store, model, pane) = (fixture.services, fixture.store, fixture.model, fixture.pane)
        let cache = services.cache
        let child = MockBrowserEngine(kind: .webkit, completesNavigationsImmediately: false)
            .makeMockTab(BrowserTabConfiguration(id: .random(), profile: .default, initialURL: URL(string: "https://example.com/linked")))
        child.simulate(.started(child.makeNavigationID(), url: URL(string: "https://example.com/linked")))
        child.simulate(.titleChanged("Linked Article"))

        let p1 = ProvisionalTab()
        let pending = NewBrowserTabCommand(pane: model.handle, url: "https://example.com/linked", engine: "webkit", profile: nil,
                                           after: SurfaceID(rawValue: 1), title: child.state.title).intendNow(on: services.daemon, provisional: p1)
        cache.install(child, for: pending.tab)
        pane.apply(pane.snapshot())
        pane.view.stripView.syncFromModel()

        // Immediately visible in strip with title & loading spinner, without stealing selection from tab_1.
        let item = try #require(pane.stripModel.tab(StripTabID(pending.tab)))
        #expect(item.title == "Linked Article")
        #expect(item.isBusy)
        #expect(pane.stripModel.selectedID?.rawValue == "tab_1")
        #expect(cache.existingBrowser(pending.tab)?.tab === child)

        // Daemon answers: moveBrowser transfers the live adopted page to the daemon tab in place.
        var moved = false
        let d1 = SurfaceID(rawValue: 20)
        _ = try await pending.send({
            _ = store.apply(batch: [Self.browserAdded(d1, at: 1, url: "https://example.com/linked", sequence: 1)])
            return d1
        }) { surface in
            if let tab = store.tab(surface: surface) { moved = cache.moveBrowser(pending.tab, to: tab) }
        }
        #expect(moved)
        #expect(cache.existingBrowser(pending.tab) == nil)
        #expect(cache.existingBrowser("tab_20")?.tab === child)
        defer { cache.release("tab_20") }
    }

    @Test(.timeLimit(.minutes(2)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
    func middleClickOnLiveDaemonShowsStandInSynchronouslyBeforeReplyThenReplacesInPlace() async throws {
        try await PasswordManagerRouteTests.withApp { services, connection in
            let store = services.daemon.store
            let paneModel = try #require(store.workspaces.first?.screens.first?.panes.first)
            let pane = try #require(services.paneController(for: paneModel))
            let openerSurface = try await connection.newFrontendBrowserTab(url: "https://example.com/opener", engine: .webkit, in: paneModel.handle).surface
            let siblingSurface = try await connection.newFrontendBrowserTab(url: "https://example.com/sibling", engine: .webkit, in: paneModel.handle).surface
            try await PasswordManagerRouteTests.until({ store.tab(surface: siblingSurface) != nil })
            let openerTab = try #require(store.tab(surface: openerSurface))
            let siblingTab = try #require(store.tab(surface: siblingSurface))
            pane.select(StripTabID(openerTab.id))
            try await PasswordManagerRouteTests.until({ pane.stripModel.selectedID?.rawValue == openerTab.id })

            let targetURL = try #require(URL(string: "https://example.com/middle-clicked"))
            let opened = pane.newBrowserTab(url: targetURL, inherited: BrowserEngineTag.webkit.rawValue,
                                            background: true, opener: openerSurface)
            #expect(opened)

            // IMMEDIATELY (synchronously, zero awaits!): stand-in tab is in pane.tabs and strip right after opener, and opener stays selected.
            let standIns = paneModel.tabs.filter { ProvisionalTab.isProvisional(surface: $0.surface) }
            #expect(standIns.count == 1, "expected immediate stand-in tab before daemon reply")
            let standIn = try #require(standIns.first)
            let stripIDs = pane.orderedIDs.map(\.rawValue)
            let openerIdx = try #require(stripIDs.firstIndex(of: openerTab.id))
            let standInIdx = try #require(stripIDs.firstIndex(of: standIn.id))
            let siblingIdx = try #require(stripIDs.firstIndex(of: siblingTab.id))
            #expect(standInIdx == openerIdx + 1, "stand-in must open right after opener")
            #expect(siblingIdx == standInIdx + 1, "sibling must follow stand-in")
            #expect(pane.stripModel.selectedID?.rawValue == openerTab.id, "background open must not steal selection")

            // Once daemon replies, the stand-in is replaced in the exact same slot without stealing selection.
            try await PasswordManagerRouteTests.until({
                !paneModel.tabs.contains { ProvisionalTab.isProvisional(surface: $0.surface) }
                    && paneModel.tabs.contains { $0.url == targetURL.absoluteString }
            }, report: { "tabs: \(paneModel.tabs.map { "\($0.id):\($0.url ?? "-")" })" })
            let landed = try #require(paneModel.tabs.first { $0.url == targetURL.absoluteString })
            try await PasswordManagerRouteTests.until({ pane.orderedIDs.map(\.rawValue).contains(landed.id) })
            let finalIDs = pane.orderedIDs.map(\.rawValue)
            let finalOpenerIdx = try #require(finalIDs.firstIndex(of: openerTab.id))
            let finalLandedIdx = try #require(finalIDs.firstIndex(of: landed.id))
            let finalSiblingIdx = try #require(finalIDs.firstIndex(of: siblingTab.id))
            #expect(finalLandedIdx == finalOpenerIdx + 1)
            #expect(finalSiblingIdx == finalLandedIdx + 1)
            #expect(pane.stripModel.selectedID?.rawValue == openerTab.id)
        }
    }
}
