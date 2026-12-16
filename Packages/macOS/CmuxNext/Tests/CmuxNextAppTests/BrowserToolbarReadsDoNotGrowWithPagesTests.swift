import AppKit
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemoteLocalhostService
import CmuxNextTestSupport
import Foundation
import Observation
import Testing

/// Every live browser page has a toolbar and a chrome, each re-rendering on what it reads. When each one read a
/// value shared by every page (every page's media, the whole downloads list with each running download's bytes, every
/// workspace's tab lists), one change of one page woke every toolbar or chrome and each then walked every page:
/// pages x pages per change, which stalled the main thread in a 1,451-workspace session with 2,957 browser tabs.
/// These count, at 200 and at 2,000 pages, the toolbars or chromes that one change of one page wakes: the same small
/// number at both sizes. Each test also counts the read it replaced, to show the fixture sees the old cost.
@MainActor @Suite(.serialized)
struct BrowserToolbarReadsDoNotGrowWithPagesTests {
    nonisolated final class Counter: @unchecked Sendable { var value = 0 }

    /// Lets the main actor run what is queued: a fixed number of yields, no wait for time to pass.
    private static func drainMain() async {
        for _ in 0..<80 { await Task.yield() }
    }

    /// One tracking per toolbar (or chrome) `index`, each reading what that one reads; `counter` counts the trackings
    /// a change then wakes (each wakes at most once).
    private static func arm(_ count: Int, _ read: (Int) -> Void) -> Counter {
        let counter = Counter()
        for index in 0..<count {
            withObservationTracking { read(index) } onChange: { counter.value += 1 }
        }
        return counter
    }

    // MARK: Media hub

    @Test(arguments: [200, 2_000])
    func onePageChangeWakesNoMediaButton(pages count: Int) async {
        let cache = TabContentCache(daemon: DaemonService(), cef: CEFEngine(layout: nil, stores: .inMemory(), signInCallbacks: CEFSignInCallbacks()),
                                    fileInput: NoFileInput())
        let engine = MockBrowserEngine()
        let pages = (0..<count).map { _ in engine.makeMockTab(BrowserTabConfiguration()) }
        for (index, page) in pages.enumerated() { cache.install(page, for: "page-\(index)") }
        defer { for index in pages.indices { cache.release("page-\(index)") } }
        let media = cache.pageRequests.media
        // What each toolbar's media hub button reads (`BrowserToolbarHandlers.install`, `buttons.media`).
        let button = { media.toolbar.value }
        pages[0].simulate(.mediaChanged(BrowserMediaState(title: "track 1", isPlaying: true)))
        for _ in 0..<50 where button() != BrowserToolbarMedia(sessions: 1, isPlaying: true) { await Self.drainMain() }
        #expect(button() == BrowserToolbarMedia(sessions: 1, isPlaying: true))

        // A page-state tick of another page (mute; a load's progress or a title is the same kind of change).
        let buttons = Self.arm(count) { _ in _ = button() }
        let walks = Self.arm(count) { _ in for page in pages { _ = page.state.media } } // the read before: every page
        let wakes = ObservationWakes()
        ObservationWakes.$current.withValue(wakes) { pages[1].setAudioMuted(true) }
        await Self.drainMain()
        print("media, \(count) pages, one page-state tick: toolbars woken \(walks.value) by the old read (each walking \(count) pages), \(buttons.value) by the button's read; follows woken \(wakes.count)")
        #expect(walks.value == count, "fixture: the old read did not see the tick")
        #expect(buttons.value == 0, "a page-state tick that changes no media woke \(buttons.value) media buttons")
        // The changed page's own follows wake, once each (its media summary follow, and in the app's cache its loads
        // and its open-tab row): a number that does not depend on the pages.
        #expect(wakes.bySite.filter { $0.key.contains("BrowserToolbarMediaSummary.swift") }.values.reduce(0, +) == 1,
                "the changed page's media follow wakes once: \(wakes.bySite)")
        #expect(wakes.count <= 3 && wakes.bySite.values.allSatisfy { $0 == 1 }, "only the changed page's follows wake, once each: \(wakes.bySite)")

        // A media tick that keeps what the button shows (another track, still playing).
        let again = Self.arm(count) { _ in _ = button() }
        pages[0].simulate(.mediaChanged(BrowserMediaState(title: "track 2", isPlaying: true)))
        await Self.drainMain()
        #expect(again.value == 0, "a media tick that keeps the button woke \(again.value) media buttons")

        // A second page's session moves the summary once; closing the pages moves it back.
        pages[2].simulate(.mediaChanged(BrowserMediaState(title: "video", isPlaying: false)))
        for _ in 0..<50 where button().sessions != 2 { await Self.drainMain() }
        #expect(button() == BrowserToolbarMedia(sessions: 2, isPlaying: true))
        cache.release("page-2")
        cache.release("page-0")
        for _ in 0..<50 where button().sessions != 0 { await Self.drainMain() }
        #expect(button() == BrowserToolbarMedia(sessions: 0, isPlaying: false))
    }

    // MARK: Downloads

    @Test(arguments: [200, 2_000])
    func oneProgressReportWakesNoDownloadsButton(pages count: Int) async {
        let list = BrowserDownloadList()
        let running = BrowserDownload(sourceURL: URL(string: "https://example.com/big.zip"), filename: "big.zip")
        list.add(running, tab: "page-0") { _ in }
        running.update(received: 0, total: 1_000_000)
        await Self.drainMain()
        #expect(list.toolbarSummary(forTab: "page-0") == BrowserToolbarDownloads(count: 1, inProgress: true, progress: 0))

        // A progress report inside one whole percent: what every button shows stays the same.
        let buttons = Self.arm(count) { index in _ = list.toolbarSummary(forTab: "page-\(index)") }
        let walks = Self.arm(count) { _ in // the read before: the list, each running download's bytes
            let active = list.items.filter { $0.status == .inProgress }
            for item in active { _ = (item.receivedBytes, item.totalBytes) }
        }
        let wakes = ObservationWakes()
        ObservationWakes.$current.withValue(wakes) { running.update(received: 4_000, total: 1_000_000) }
        await Self.drainMain()
        print("downloads, \(count) pages, one progress report: toolbars woken \(walks.value) before, \(buttons.value) after; list trackings woken \(wakes.count)")
        #expect(walks.value == count, "fixture: the old read did not see the report")
        #expect(buttons.value == 0, "a progress report inside a percent woke \(buttons.value) Downloads buttons")
        #expect(wakes.count == 1, "only the list's one tracking wakes: \(wakes.bySite)")

        // A download from another tab wakes that tab's button only (its count; the running ring is unchanged).
        let counts = Self.arm(count) { index in _ = list.toolbarSummary(forTab: "page-\(index)") }
        list.add(BrowserDownload.ended(sourceURL: URL(string: "https://example.com/a.zip"), filename: "a.zip", destination: nil,
                                       status: .finished, receivedBytes: 1, totalBytes: 1), tab: "page-1") { _ in }
        await Self.drainMain()
        #expect(counts.value == 1, "one tab's new download woke \(counts.value) Downloads buttons")
        #expect(list.toolbarSummary(forTab: "page-1") == BrowserToolbarDownloads(count: 1, inProgress: true, progress: 0))

        // A whole-percent step moves the ring (every button draws it), and the end clears it.
        running.update(received: 20_000, total: 1_000_000)
        await Self.drainMain()
        #expect(list.toolbarSummary(forTab: "page-5").progress == 0.02)
        running.complete(.cancelled)
        #expect(list.toolbarSummary(forTab: "page-5") == BrowserToolbarDownloads(count: 0, inProgress: false, progress: nil))
        #expect(list.toolbarSummary(forTab: "page-0").count == 1)
    }

    // MARK: Omnibar machine chip

    @Test(arguments: [200, 2_000])
    func aTabListWriteWakesNoChromeLookup(pages count: Int) {
        let machines = MachineRegistry(local: DaemonService())
        let store = machines.local.store
        _ = store.apply(.connected(DaemonIdentity(generation: "toolbar-reads"), generationChanged: true))
        store.apply(snapshot: DaemonTree(workspaces: (1...count).map { index in
            let id = UInt64(index)
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: [
                TabSnapshot(surface: SurfaceID(rawValue: id), kind: .browser, url: "https://example.com/\(index)"),
            ])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: WorkspaceKey(rawValue: "ws-\(index)"), name: "w\(index)",
                                     screens: [ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(pane.id), panes: [pane])])
        }))
        let defaults = UserDefaults(testSuiteName: "toolbar-reads-\(UUID().uuidString)")!
        let service = RemoteLocalhostService(machines: machines, environment: [:], defaults: defaults)
        let panes = store.workspaces.map { $0.screens[0].panes[0] }
        let ids = panes.map { $0.tabs[0].id }
        #expect(ids.count == count)
        #expect(service.tab(id: ids[count - 1]) === panes[count - 1].tabs[0], "the lookup finds the tab")
        #expect(service.tab(id: "tab-nowhere") == nil)

        // Each chrome looks up its own tab (its omnibar chip); then one pane's tab list is written.
        let lookups = Self.arm(count) { index in _ = service.tab(id: ids[index]) }
        let walks = Self.arm(count) { index in // the read before: every workspace's screens, panes and tab lists
            _ = store.workspaces.lazy.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).first { $0.id == ids[index] }
        }
        panes[0].tabs = panes[0].tabs
        print("omnibar chip, \(count) chromes, one tab-list write: chromes woken \(walks.value) (each walking up to \(count) tabs) before, \(lookups.value) after")
        #expect(walks.value == count, "fixture: the old walk did not see the write")
        #expect(lookups.value == 0, "a tab-list write woke \(lookups.value) chrome lookups")
    }
}
