import AppKit
@testable import CmuxNextApp
@testable import CmuxNextBrowserHost
import CmuxNextCompat
@testable import CmuxNextDaemon
import Darwin
import Foundation
import Testing

/// The browser host's tab list, at 200 and at 2,000 browser tabs. Before, the provider armed ONE Observation tracking
/// over every local browser tab (each tab's whole page state, its record's URL and title, its extension access, the
/// store-wide page-install revision), from launch and also with no host linked. Any page's load progress, title or
/// URL (many a second while pages load) re-read every tab, asked the access of every Chromium tab and compared every
/// tab with what the host knew: O(session) per change, 2,957 tabs in one person's session of 1,451 workspaces.
///
/// Now each listed tab has its own observation while a host is linked, and none without one. The test counts, never
/// times: one tab's record change must read that one tab (`ObservedItems.map`), pass over no list
/// (`ObservedItems.list`), report one tab to the provider (`BrowserHostProvider.tabs`) and send the host that tab's
/// event only, the same at both sizes.
@MainActor @Suite(.serialized)
struct BrowserHostPerTabObservationTests {
    /// The provider's access source, counted: forwards each ask to the app's source.
    @MainActor private final class CountedAccess: ProviderAccessSource {
        private let source: any ProviderAccessSource
        private(set) var asked = 0
        init(_ source: any ProviderAccessSource) { self.source = source }
        func access(forTab targetID: String) -> ProviderTabAccess {
            asked += 1
            return source.access(forTab: targetID)
        }
    }

    private static let endEvent = "test.per-tab.end"
    private static let tabsPerWorkspace = 10

    /// `tabs / 10` workspaces of 10 browser tabs each (Chromium and WebKit records in turn; no page is made).
    private static func tree(tabs: Int) -> DaemonTree {
        let workspaces = tabs / tabsPerWorkspace
        let snapshots = (1...workspaces).map { workspace -> WorkspaceSnapshot in
            let browserTabs = (0..<tabsPerWorkspace).map { index -> TabSnapshot in
                let surface = SurfaceID(rawValue: UInt64((workspace - 1) * tabsPerWorkspace + index + 1))
                return TabSnapshot(surface: surface, kind: .browser, url: "http://127.0.0.1:9/\(surface.rawValue)", browserRenderer: "frontend",
                                   browserEngine: index.isMultiple(of: 2) ? "cef" : "webkit")
            }
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(workspace)), tabs: browserTabs)
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(workspace)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(workspace)), key: WorkspaceKey(rawValue: "per-tab-ws-\(workspace)"),
                                     name: "workspace \(workspace)", screens: [screen])
        }
        var tree = DaemonTree(registryID: "s-local", workspaces: snapshots)
        tree.personal = PersonalState(workspaces: (1...workspaces).map {
            PersonalWorkspace(sessionID: "s-local", workspaceKey: WorkspaceKey(rawValue: "per-tab-ws-\($0)"), index: $0 - 1)
        })
        return tree
    }

    /// Lets the main actor run what is queued until `fact` holds. The limit only ends a run whose fact never comes.
    private static func until(_ fact: () -> Bool) async -> Bool {
        let clock = ContinuousClock(), limit = clock.now.advanced(by: .seconds(120))
        while !fact() {
            guard clock.now < limit else { return false }
            await Task.yield()
        }
        return true
    }

    @Test(.timeLimit(.minutes(5)), arguments: [200, 2_000])
    func oneTabsChangeReadsAndSendsThatTabOnly(tabs: Int) async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let store = services.daemon.store
        let host = try #require(services.browserHost, "fixture: the app services started no browser host")
        let provider = host.provider
        let attempts = provider.generation
        let identity = try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-local","generation":"g1"}"#.utf8))
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
        store.apply(snapshot: Self.tree(tabs: tabs))
        let listed = await Self.until { provider.generation > attempts && provider.status == .idle && host.tabs.providerTabs.count == tabs }
        try #require(listed, "fixture: the app's list has \(host.tabs.providerTabs.count) tabs, not \(tabs); status: \(provider.status)")

        // No host linked: nothing is observed for the provider.
        #expect(provider.latestTabs.isEmpty, "with no host linked, the provider keeps \(provider.latestTabs.count) tabs")

        // The link: one end of a socket pair. Its first list announces every tab and starts each tab's observation,
        // under the counter (the observations' tasks carry it).
        var fds: [Int32] = [-1, -1]
        let pairResult = socketpair(AF_UNIX, SOCK_STREAM, 0, &fds)
        let pairErrno = errno
        try #require(pairResult == 0, "fixture: socketpair failed (errno \(pairErrno))")
        let reader = PerTabLinkReader(fd: fds[1])
        let work = ObservationWork()
        ObservationWork.$current.withValue(work) {
            provider.connection = ProviderConnection(fd: fds[0])
            provider.refreshTabs()
        }
        try #require(provider.announced.count == tabs, "fixture: the new link announced \(provider.announced.count) tabs, not \(tabs)")
        let linkWork = work.byStep
        provider.send(.event(name: Self.endEvent, payload: .object([:])))
        _ = await reader.events(through: Self.endEvent)
        await LargeSessionWindowFixture.drainMain()

        // ONE tab's record changes its title (a tab with no page shows its record's title).
        let targetID = host.tabs.providerTabs[tabs / 2].targetID
        let model = try #require(store.tab(id: targetID, of: .browser)?.tab, "fixture: the store has no tab \(targetID)")
        let counted = CountedAccess(host.tabs)
        provider.accessSource = counted
        let passesBefore = provider.observation
        work.reset()
        model.titleText = "renamed \(tabs)"
        let sent = await Self.until { provider.announced[targetID]?.title == "renamed \(tabs)" }
        await LargeSessionWindowFixture.drainMain()
        let steps = work.byStep
        let passes = provider.observation - passesBefore, asked = counted.asked
        provider.accessSource = host.tabs
        provider.send(.event(name: Self.endEvent, payload: .object([:])))
        let events = await reader.events(through: Self.endEvent)
        print("browser host per tab, \(tabs) tabs: the link read \(linkWork); one tab's title change: \(passes) passes over the list, \(asked) access asks, \(steps), events \(events)")

        #expect(sent, "the host never heard the tab's new title")
        #expect(events == [PerTabLinkReader.Event(name: "tab.announced", target: targetID)],
                "one tab's title change sent the host more than that tab's announce: \(events)")
        #expect(passes == 0, "one tab's change started \(passes) passes over the whole list (\(tabs) tabs)")
        #expect(asked <= 1, "one tab's change asked the extension access of \(asked) tabs (\(tabs / 2) Chromium tabs in the session)")
        #expect(steps["ObservedItems.list", default: 0] == 0, "one tab's change passed over a list of \(steps["ObservedItems.list", default: 0]) tabs")
        #expect(steps["ObservedItems.map", default: 0] <= 2, "one tab's change read \(steps["ObservedItems.map", default: 0]) tabs (\(tabs) in the session)")
        #expect(steps["BrowserHostProvider.tabs", default: 0] <= 2, "one tab's change reported \(steps["BrowserHostProvider.tabs", default: 0]) tabs to the provider")
        #expect(work.count <= 4, "one tab's change cost \(work.count) visits at \(tabs) tabs: \(steps)")

        // The link drops: every tab's observation ends.
        provider.dropConnection(reason: "the test ended")
        #expect(provider.latestTabs.isEmpty, "the dropped link left the provider with \(provider.latestTabs.count) tabs")
        await reader.close()
    }
}

/// The host's end of the provider's link. Reads block on the actor's executor (off the main actor); the test ends
/// each read with a frame of its own, and the receive timeout only ends a run whose end frame never comes.
private actor PerTabLinkReader {
    struct Event: Sendable, Equatable {
        var name: String
        var target: String?
    }

    private let fd: Int32
    private var decoder = ProviderFrameDecoder()

    init(fd: Int32) {
        self.fd = fd
        var timeout = timeval(tv_sec: 120, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    /// The events read up to the first one named `last` (not included), or up to the link's end.
    func events(through last: String) -> [Event] {
        var seen: [Event] = []
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            while let frame = try? decoder.next() {
                guard case .event(let name, let payload) = frame else { continue }
                if name == last { return seen }
                var event = Event(name: name)
                if case .object(let fields) = payload, case .string(let id)? = fields["targetId"] { event.target = id }
                seen.append(event)
            }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            guard count > 0 else { return seen }
            buffer.withUnsafeBytes { decoder.push(UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
        }
    }

    func close() {
        Darwin.close(fd)
    }
}
