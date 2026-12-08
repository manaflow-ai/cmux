import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextCompat
@testable import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextFavicons
@testable import CmuxNextSettings
import CmuxNextTabs
import CmuxNextWakeupsTestSupport
import Foundation
import Observation
import Testing

/// Four values that every sidebar row (and every strip tab item) reads, each written as one shared value: one change
/// re-ran every reader. In Aziz's session of 1,451 workspaces each was a pass over every row on the main thread.
///
/// - `TabFaviconStore.images`: one icon that landed woke every row and tab item that shows any browser icon.
/// - `OriginFaviconKeeper.revision`: each site icon read back from disk at launch woke every reader of a kept icon.
/// - `SidebarStatusSeenStore.seen`: entering one workspace (a look marks its symbols seen) woke every row.
/// - `AgentCloudStartTitles`: each Cloud Send, start, open and end rewrote its dictionaries whole, waking every tab's
///   title and strip item.
/// - `SettingsController.snapshot`: an edit of any key of cmux-next.json, and each load that changed nothing, woke every
///   row's auto-name label (`WorkspaceAutoNameReader.enabled`).
///
/// The count: how many of N readers (one per row) ONE change wakes, with 200 rows and with 2,000. It must be the same
/// small number: the readers of what changed. Counts, no clock.
@MainActor @Suite(.serialized)
struct RowSharedSourcesWakeTests {
    /// The readers (by index) whose tracking fired.
    private nonisolated final class Woken: Sendable {
        private let state = Mutex<Set<Int>>([])
        var all: Set<Int> { state.withLock { $0 } }
        func fire(_ index: Int) { _ = state.withLock { $0.insert(index) } }
    }

    /// Arms one tracking per reader: reader `index` runs `read(index)`.
    private static func arm(_ readers: Int, _ woken: Woken, _ read: @escaping (Int) -> Void) {
        for index in 0..<readers {
            withObservationTracking { read(index) } onChange: { woken.fire(index) }
        }
    }

    /// Runs the main actor's queue until `fact` holds: yields, no wait for time to pass (the limit only ends a red run).
    private static func until(_ fact: () -> Bool) async -> Bool {
        let clock = ContinuousClock(), limit = clock.now.advanced(by: .seconds(60))
        while !fact() {
            guard clock.now < limit else { return false }
            await Task.yield()
        }
        return true
    }

    private static func icon() -> NSImage {
        let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        return NSImage(cgImage: context.makeImage()!, size: NSSize(width: 2, height: 2))
    }

    /// Every icon but `held` is in the shared cache already (each row reads it without a fetch, as a page that loaded
    /// its own icon); `held` is fetched, and its fetch waits for ``release()``.
    @MainActor private final class HeldLoader: BrowserFaviconLoading {
        let held: URL
        var calls = 0
        private var waiting: CheckedContinuation<Void, Never>?
        private var released = false

        init(held: URL) { self.held = held }

        func favicon(at url: URL, profile: BrowserProfileID) async -> NSImage? {
            calls += 1
            if url == held, !released { await withCheckedContinuation { waiting = $0 } }
            return RowSharedSourcesWakeTests.icon()
        }

        func cachedFavicon(at url: URL, profile: BrowserProfileID) -> NSImage? { url == held ? nil : RowSharedSourcesWakeTests.icon() }

        func release() {
            released = true
            waiting?.resume()
            waiting = nil
        }
    }

    /// One icon that lands wakes the one row that waits for it, not every row that shows an icon.
    @Test(.timeLimit(.minutes(2)), arguments: [200, 2_000])
    func anIconThatLandsWakesOnlyTheRowThatShowsIt(rows: Int) async throws {
        let held = "https://held.example/favicon.ico"
        let loader = HeldLoader(held: try #require(URL(string: held)))
        let store = TabFaviconStore(loader: loader)
        let addresses = (0..<rows).map { "https://site\($0).example/favicon.ico" } + [held]
        for address in addresses { _ = store.image(for: address, profile: .default) }
        try #require(await Self.until { loader.calls == 1 && store.isFetching(held, profile: .default) },
                     "fixture: \(loader.calls) fetches, not the held one alone")
        try #require(addresses.dropLast().allSatisfy { store.image(for: $0, profile: .default) != nil }, "fixture: a row has no icon")

        let woken = Woken()
        Self.arm(addresses.count, woken) { _ = store.image(for: addresses[$0], profile: .default) }
        loader.release()
        try #require(await Self.until { store.cachedImage(for: held, profile: .default) != nil }, "the held icon never landed")
        print("favicons, \(rows) rows: one landed icon woke \(woken.all.count) row readers (each reader of the whole cache: \(addresses.count))")
        #expect(woken.all == [rows], "with \(rows) rows, one landed icon woke \(woken.all.count) readers, not the one row that shows it")
    }

    /// A failed icon whose failure memory ends wakes the readers of that icon (they fetch it again), through
    /// ``TabFaviconStore/iconChanges(for:profile:)`` as through ``TabFaviconStore/image(for:profile:tab:)``; no other row.
    @Test(.timeLimit(.minutes(2)), arguments: [200, 2_000])
    func aFailureThatEndsWakesOnlyTheRowsOfThatIcon(rows: Int) async throws {
        let failing = "https://fails.example/favicon.ico"
        let loader = FailOneLoader(failing: try #require(URL(string: failing)))
        let clock = ManualClock()
        let store = TabFaviconStore(loader: loader, clock: clock)
        let addresses = (0..<rows).map { "https://site\($0).example/favicon.ico" } + [failing]
        for address in addresses { _ = store.image(for: address, profile: .default) }
        try #require(await Self.until { loader.calls == 1 && !store.isFetching(failing, profile: .default) },
                     "fixture: \(loader.calls) fetches, not the failing one alone")
        let images = Woken(), counts = Woken()
        Self.arm(addresses.count, images) { _ = store.image(for: addresses[$0], profile: .default) }
        Self.arm(addresses.count, counts) { _ = store.iconChanges(for: addresses[$0], profile: .default) }
        let before = store.iconChanges(for: failing, profile: .default)
        try? await clock.waitForSleeper()
        clock.advance(by: TabFaviconStore.failureMemory)
        try #require(await Self.until { store.iconChanges(for: failing, profile: .default) != before }, "the failure memory never ended")
        print("favicons, \(rows) rows: one ended failure woke \(images.all.count) image readers and \(counts.all.count) change readers")
        #expect(images.all == [rows], "with \(rows) rows, one ended failure woke \(images.all.count) image readers")
        #expect(counts.all == [rows], "with \(rows) rows, one ended failure woke \(counts.all.count) change readers")
    }

    /// Every icon but `failing` is in the shared cache (no fetch); `failing` is fetched and fails.
    @MainActor private final class FailOneLoader: BrowserFaviconLoading {
        let failing: URL
        var calls = 0
        init(failing: URL) { self.failing = failing }
        func favicon(at url: URL, profile: BrowserProfileID) async -> NSImage? {
            calls += 1
            return url == failing ? nil : RowSharedSourcesWakeTests.icon()
        }
        func cachedFavicon(at url: URL, profile: BrowserProfileID) -> NSImage? { url == failing ? nil : RowSharedSourcesWakeTests.icon() }
    }

    /// One site icon read back from disk wakes the readers of that site only.
    @Test(.timeLimit(.minutes(2)), arguments: [200, 2_000])
    func aKeptIconReadFromDiskWakesOnlyItsSitesReaders(rows: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "row-shared-keeper-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = "https://kept.example"
        let writer = OriginFaviconKeeper(directory: directory, persistWindow: 0.01)
        let image = TabImage(try #require(Self.icon().cgImage(forProposedRect: nil, context: nil, hints: nil)))
        writer.keep(image, origin: target, profile: .default, persist: true)
        await writer.settled()

        // A relaunch: a cold keeper over the same folder. Every row asks for its site's icon; only the target has one.
        let keeper = OriginFaviconKeeper(directory: directory)
        let origins = (0..<rows).map { "https://site\($0).example" } + [target]
        let woken = Woken()
        Self.arm(origins.count, woken) { _ = keeper.kept(origin: origins[$0], profile: .default) }
        try #require(await Self.until { keeper.revision == 1 }, "the target's icon never came back from disk")
        print("kept icons, \(rows) rows: one disk read woke \(woken.all.count) row readers (each reader of the store-wide revision: \(origins.count))")
        #expect(woken.all == [rows], "with \(rows) rows, one icon read from disk woke \(woken.all.count) readers, not its site's one")
        #expect(keeper.kept(origin: target, profile: .default) != nil)
    }

    /// A look at one workspace (its symbols seen) redraws that workspace's row only.
    @Test(arguments: [200, 2_000])
    func aLookAtOneWorkspaceWakesOnlyItsRow(rows: Int) {
        let store = SidebarStatusSeenStore()
        let report = StatusReport(id: "status:entry", source: .explicit, state: .error, label: "failed")
        let woken = Woken()
        Self.arm(rows, woken) { _ = store.visible([report], workspaceID: "ws-\($0)") }
        let looked = rows / 2
        #expect(store.markSeen([report], workspaceID: "ws-\(looked)"))
        print("status seen, \(rows) rows: one look woke \(woken.all.count) row readers")
        #expect(woken.all == [looked], "with \(rows) rows, one look woke \(woken.all.count) rows, not its own")
        #expect(store.visible([report], workspaceID: "ws-\(looked)").isEmpty)
        #expect(store.visible([report], workspaceID: "ws-0") == [report])
    }

    private static func settings(_ json: String) throws -> (SettingsController, URL, URL) {
        let home = FileManager.default.temporaryDirectory.appending(path: "row-shared-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let url = home.appending(path: "cmux-next.json")
        try Data(json.utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
                                          managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        return (settings, home, url)
    }

    /// Each row's auto-name label reads its one setting (`loaded(_:)`): a load that changed nothing and an edit of
    /// another key wake none of them; an edit of that key wakes each (they all show it).
    @Test(.timeLimit(.minutes(2)), arguments: [200, 2_000])
    func aSettingsEditWakesOnlyTheReadersOfTheValueItChanged(rows: Int) async throws {
        let (settings, home, url) = try Self.settings("{}")
        defer { try? FileManager.default.removeItem(at: home) }
        await settings.reload()
        let autoNames = settings.loaded(\.sidebarSections.autoNamesWorkspaces)
        #expect(autoNames)

        let labels = Woken(), wholeSnapshot = Woken()
        Self.arm(rows, labels) { _ in _ = settings.loaded(\.sidebarSections.autoNamesWorkspaces) }
        // What each label read before: the whole snapshot (how many would have woken, for the print).
        Self.arm(1, wholeSnapshot) { _ in _ = settings.snapshot.sidebarSections.autoNamesWorkspaces }

        await settings.reload()
        #expect(labels.all.isEmpty, "a load that changed nothing woke \(labels.all.count) of \(rows) labels")
        #expect(wholeSnapshot.all.isEmpty, "a load that changed nothing wrote the snapshot")

        try Data(#"{"shortcuts":{"showModifierHoldHints":false}}"#.utf8).write(to: url)
        await settings.reload()
        #expect(settings.snapshot.showModifierHoldHints == false, "fixture: the edit did not load")
        print("settings, \(rows) rows: an edit of another key woke \(labels.all.count) labels (reading the whole snapshot: \(wholeSnapshot.all.isEmpty ? 0 : rows))")
        #expect(wholeSnapshot.all == [0], "fixture: the edit did not change the snapshot")
        #expect(labels.all.isEmpty, "with \(rows) rows, an edit of another key woke \(labels.all.count) auto-name labels")

        try Data(#"{"shortcuts":{"showModifierHoldHints":false},"workspaces":{"autoName":false}}"#.utf8).write(to: url)
        await settings.reload()
        #expect(labels.all.count == rows, "the edit of the auto-name setting woke \(labels.all.count) of \(rows) labels")
        let autoNamesAfter = settings.loaded(\.sidebarSections.autoNamesWorkspaces)
        #expect(autoNamesAfter == false)
    }

    /// A Cloud chat start's every step (Send, start, open in place, end) wakes the title and strip item of its own tab.
    @Test(arguments: [200, 2_000])
    func aCloudStartWakesOnlyItsOwnTab(rows: Int) {
        let titles = AgentCloudStartTitles()
        let tabs = (0..<rows).map { TabModel(TabSnapshot(surface: SurfaceID(rawValue: UInt64($0 + 1)))) }
        // A start that ran before: its entries stay while other tabs read theirs.
        titles.begin(tabs[0], task: "an earlier start", untitled: "Untitled")
        let started = rows / 2
        var woken: [String: Set<Int>] = [:]
        func step(_ name: String, _ change: () -> Void) {
            let readers = Woken()
            Self.arm(rows, readers) { index in
                _ = titles.title(of: tabs[index])
                _ = titles.marksCloud(tabs[index], workspace: "ws-\(index)")
                _ = titles.inPlaceTitle(of: tabs[index])
            }
            change()
            woken[name] = readers.all
        }
        step("send") { titles.sending(tabs[started]) }
        step("start") { titles.begin(tabs[started], task: "summarize the logs", untitled: "Untitled") }
        step("open") { titles.opened(tabs[started]) }
        step("end") { titles.end(tabs[started]) }
        step("workspace") { titles.beginWorkspace("ws-\(started)") }
        print("cloud start titles, \(rows) tabs: woken per step \(woken.mapValues(\.count))")
        for (name, readers) in woken {
            // `end` of a tab that shows its chat in place keeps its title: it may wake nobody.
            #expect(name == "end" ? readers.isSubset(of: [started]) : readers == [started],
                    "with \(rows) tabs, the Cloud start's \(name) woke \(readers.count) tabs, not its own")
        }
        #expect(titles.title(of: tabs[started]) == nil, "in place, the tab reads as the chat")
        #expect(titles.inPlaceTitle(of: tabs[started]) != nil)
    }
}
