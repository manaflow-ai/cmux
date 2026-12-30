import AppKit
@testable import CmuxNextApp
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextHibernation
import Foundation
import Testing

@MainActor
private final class HibernatableTestProvider: InternalPageProvider {
    let page: InternalPageID
    let title = "Hibernatable Test Page"
    let symbol = "doc"
    var allowHibernation: Bool
    private(set) var makeCount = 0
    private(set) var hibernateReleaseCount = 0
    private(set) var closeCount = 0
    private var routes: [String: String] = [:]

    init(_ id: String, allowHibernation: Bool = true) {
        self.page = InternalPageID(rawValue: id)
        self.allowHibernation = allowHibernation
    }

    func makeView(for key: String, in window: WindowController?) -> NSView {
        makeCount += 1
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        view.identifier = NSUserInterfaceItemIdentifier("make-\(makeCount)-\(routes[key] ?? "none")")
        return view
    }

    func route(for key: String) -> String? { routes[key] }
    func restore(_ route: String, for key: String) { routes[key] = route }
    func canHibernateView(for key: String) -> Bool { allowHibernation }
    func releaseViewForHibernation(_ key: String) { hibernateReleaseCount += 1 }
    func tabClosed(_ key: String) {
        closeCount += 1
        routes[key] = nil
    }
}

private final class ManualDeadline: WorkspaceHibernationDeadline, @unchecked Sendable {
    var isScheduled = false
    func schedule(after delay: Duration, _ action: @escaping @isolated(any) @Sendable () async -> Void) { isScheduled = true }
    func cancel() { isScheduled = false }
}

@MainActor
@Suite(.serialized, .closesItsWindows)
struct InternalPageHibernationTests {
    @Test func hiddenOptInInternalPageTabHibernatesSafelyAndRebuildsPreservingRoute() throws {
        _ = NSApplication.shared
        let store = InternalPageTabStore()
        let provider = HibernatableTestProvider("test.hibernatable")
        store.register(provider)

        var clock = ContinuousClock.now
        var displaced: [String] = []
        let deadline = ManualDeadline()
        let hibernation = InternalPageHibernation(store: store, deadline: deadline)
        hibernation.now = { clock }
        hibernation.displace = { displaced.append($0) }

        let key = store.open(provider.page, in: "pane-1", of: DaemonStore(), window: nil)
        provider.restore("#/section/memory", for: key)
        let firstView = try #require(store.view(for: key))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        container.addSubview(firstView)
        firstView.isHidden = true

        #expect(provider.makeCount == 1)
        #expect(store.existingView(key) === firstView)

        // Idle past 300s -> hibernates safely, detaches from container, preserves tab in pane and route.
        clock += .seconds(310)
        hibernation.pages.replan()

        #expect(store.existingView(key) == nil)
        #expect(firstView.superview == nil)
        #expect(provider.hibernateReleaseCount == 1)
        #expect(provider.closeCount == 0)
        #expect(displaced == [key])
        #expect(store.tabIDs(in: "pane-1") == [key])
        #expect(provider.route(for: key) == "#/section/memory")

        // Next show rebuilds cleanly with the exact preserved route.
        let rebuilt = try #require(store.view(for: key))
        #expect(rebuilt !== firstView)
        #expect(provider.makeCount == 2)
        #expect(rebuilt.content.identifier?.rawValue == "make-2-#/section/memory")
    }

    @Test func optOutAndVisibleOnScreenInternalPagesNeverHibernate() throws {
        _ = NSApplication.shared
        let store = InternalPageTabStore()
        let optOut = HibernatableTestProvider("test.stateful", allowHibernation: false)
        let optIn = HibernatableTestProvider("test.visible", allowHibernation: true)
        store.register(optOut)
        store.register(optIn)

        var clock = ContinuousClock.now
        let hibernation = InternalPageHibernation(store: store, deadline: ManualDeadline())
        hibernation.now = { clock }

        let statefulKey = store.open(optOut.page, in: "pane-1", of: DaemonStore(), window: nil)
        _ = try #require(store.view(for: statefulKey))

        let visibleKey = store.open(optIn.page, in: "pane-1", of: DaemonStore(), window: nil)
        let visibleView = try #require(store.view(for: visibleKey))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView?.addSubview(visibleView)
        visibleView.isHidden = false

        clock += .seconds(1000)
        hibernation.pages.update(pressure: .critical)
        hibernation.releaseForWorkspace(statefulKey)
        hibernation.releaseForWorkspace(visibleKey)

        #expect(store.existingView(statefulKey) != nil, "opt-out stateful provider must never hibernate")
        #expect(store.existingView(visibleKey) === visibleView, "on-screen visible page must never hibernate")
        #expect(optOut.hibernateReleaseCount == 0)
        #expect(optIn.hibernateReleaseCount == 0)
    }

    @Test func topPageHostHibernatesHiddenWebTopPagesUnderIdleAndPressureAndRebuildsOnReopen() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let p1 = HibernatableTestProvider("test.top1")
        let p2 = HibernatableTestProvider("test.top2")
        let p3 = HibernatableTestProvider("test.top3")
        services.pages.register(p1)
        services.pages.register(p2)
        services.pages.register(p3)

        let record = try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"top-hib","workspace_key":"w1"}"#.utf8))
        let windowController = WindowController(state: WindowState(record: record), services: services,
                                                frame: NSRect(x: 200, y: 200, width: 900, height: 600))
        defer { windowController.close() }

        var clock = ContinuousClock.now
        let host = TopPageHost(services: services, deadline: ManualDeadline())
        host.now = { clock }

        // Visit 3 top pages in order, leaving all 3 hidden at the end.
        let r1 = TopPageRoute.page(p1.page)
        let r2 = TopPageRoute.page(p2.page)
        let r3 = TopPageRoute.page(p3.page)
        let v1 = try #require(host.view(for: r1, in: windowController))
        host.noteShown(r1)
        clock += .seconds(1)
        _ = try #require(host.view(for: r2, in: windowController))
        host.noteShown(r2)
        clock += .seconds(1)
        let v3 = try #require(host.view(for: r3, in: windowController))
        host.noteShown(r3)

        // While r3 is currently shown, r3 must never hibernate even under critical pressure.
        host.pressureDidChange(.critical)
        #expect(host.views[r1] == nil, "hidden r1 should hibernate under critical pressure")
        #expect(host.views[r2] == nil, "hidden r2 should hibernate under critical pressure")
        #expect(host.views[r3] === v3, "shown top page r3 must stay alive")
        #expect(p1.hibernateReleaseCount == 1)
        #expect(p2.hibernateReleaseCount == 1)
        #expect(p3.hibernateReleaseCount == 0)

        // Reopening hibernated r1 creates a fresh view seamlessly.
        let v1Rebuilt = try #require(host.view(for: r1, in: windowController))
        #expect(v1Rebuilt !== v1)
        #expect(p1.makeCount == 2)

        // Leaving all top pages allows r3 to hibernate once pressure is critical.
        host.noteAllHidden()
        host.hibernation.replan()
        #expect(host.views[r3] == nil)
        #expect(p3.hibernateReleaseCount == 1)
        host.teardown()
    }
}
