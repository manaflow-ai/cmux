#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// Records what a store asks its disk to write, and answers each write as told.
final class BrowserTabsDiskLog: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [NativeBrowserTabsDisk.Outcome]
    private var written: [NativeBrowserTabsDisk.Changes] = []

    init(_ answers: [NativeBrowserTabsDisk.Outcome]) { self.answers = answers }

    func write(_ changes: NativeBrowserTabsDisk.Changes) -> NativeBrowserTabsDisk.Outcome {
        lock.withLock { () -> NativeBrowserTabsDisk.Outcome in
            written.append(changes)
            return answers.isEmpty ? .saved : answers.removeFirst()
        }
    }

    var writes: [NativeBrowserTabsDisk.Changes] { lock.withLock { written } }
}

/// What `NativeBrowserTabs` keeps between launches: a SQLite database, a row a tab, never the
/// preferences (`NativeBrowserTabsDisk`).
extension BrowserPagePlacementTests {
    // MARK: A Mac with thousands of browser tabs (iPhone 17 Pro Max, 2026-12-07)

    /// A store on a database of its own, as the app's is, written no more often than `pace`
    /// (nil: each change at once).
    func onFile(_ url: URL, older: UserDefaults? = nil, pace: Duration? = .milliseconds(20), cap: Int = NativeBrowserTabs.placedCap) -> NativeBrowserTabs {
        let native = NativeBrowserTabs(disk: .database(url, olderIn: older, pace: pace), placedCap: cap)
        native.preference = { .phone }
        return native
    }

    /// The Mac's 3,000 browser tabs, fifty at a time, as the Workspaces list reads them while it scrolls.
    func pieces(of count: Int = 3_000) -> [(tabs: [(id: String, url: URL?)], resources: [String: String])] {
        stride(from: 0, to: count, by: 50).map { start in
            let ids = (start..<min(start + 50, count)).map { "s\(40_000 + $0)" }
            return (ids.map { (id: $0, url: URL(string: "https://example.org/\($0)")) },
                    Dictionary(uniqueKeysWithValues: ids.map { ($0, "tab_\($0)") }))
        }
    }

    /// The placed list held 1,000 tabs, oldest out first. Over that, a tab still open was dropped
    /// and placed again the next time it was listed, which dropped another: a scroll down and up
    /// the Workspaces list placed tabs without end, and each one wrote the whole list to the
    /// preferences (1,291 writes in 21 s on the phone). Each tab is placed once now, a list that
    /// changes nothing writes nothing, and nothing of it is in the preferences.
    @Test func aMacWithThousandsOfTabsPlacesEachOnce() async {
        let url = file()
        let preferences = defaults()
        let native = onFile(url, older: preferences)
        native.listed(macID: "mac", browserTabs: [])
        var placed = 0
        for piece in pieces() { placed += native.listed(macID: "mac", browserTabs: piece.tabs, resources: piece.resources).count }
        #expect(placed == 3_000)
        await native.saved()
        let writes = native.writes
        #expect(writes <= 3, "3,000 tabs new to this iPhone are a few writes, not one a tab: \(writes)")
        // Down and up the list twice more.
        for piece in pieces() + pieces().reversed() + pieces() {
            #expect(native.listed(macID: "mac", browserTabs: piece.tabs, resources: piece.resources).isEmpty)
        }
        await native.saved()
        #expect(native.writes == writes, "a list that changes nothing writes nothing")
        let kept = NativeBrowserTabsDisk.olderKeys.filter { preferences.object(forKey: $0) != nil }
        #expect(kept.isEmpty, "nothing of the tabs is in the preferences: \(kept)")
        // The next launch reads the database: every tab is still placed, under its tab id and its resource id.
        let relaunched = onFile(url, older: preferences)
        for piece in pieces() {
            #expect(relaunched.listed(macID: "mac", browserTabs: piece.tabs, resources: piece.resources).isEmpty)
        }
        #expect(relaunched.isNative(tab: "s40000", macID: "mac") && relaunched.isNative(tab: "s42999", macID: "mac"), "the pages shown on this iPhone are read back")
        await relaunched.saved()
        #expect(relaunched.writes == 0, "a launch that lists the tabs it knew writes nothing")
        let restored = pieces().map { piece in
            (piece.tabs.map { (id: "r" + $0.id, url: $0.url) }, Dictionary(uniqueKeysWithValues: piece.resources.map { ("r" + $0.key, $0.value) }))
        }
        for piece in restored {
            #expect(relaunched.listed(macID: "mac", browserTabs: piece.0, resources: piece.1) == piece.0.map(\.id),
                    "the Mac restarted: the same tabs under new ids, placed by the setting as before")
        }
        await relaunched.saved()
    }

    /// Past the cap the tabs not seen for longest go. A tab its Mac still lists is seen at each
    /// list, so it stays however many tabs open and close after it.
    @Test func aTabStillListedIsTheLastToGo() {
        let native = NativeBrowserTabs(disk: .unsaved, placedCap: 10)
        native.preference = { .phone }
        let keep = (id: "keep", url: URL(string: "https://example.com"))
        native.listed(macID: "mac", browserTabs: [keep])
        for turn in 1...40 {
            let new = (id: "new-\(turn)", url: URL(string: "https://example.org/\(turn)"))
            #expect(native.listed(macID: "mac", browserTabs: [keep, new]) == [new.id], "only the new tab is placed")
        }
        #expect(native.isPlaced(tab: "keep", macID: "mac"))
        #expect(native.isPlaced(tab: "new-40", macID: "mac"))
        #expect(!native.isPlaced(tab: "new-1", macID: "mac"), "a tab not listed since goes")
    }

    /// The same across launches: past half the cap a tab's first sight in a launch is written, so
    /// at a later launch the tabs its Mac listed last are not the ones to go.
    @Test func aTabSeenInTheLaunchBeforeOutlivesOnesNotSeenSince() {
        let url = file()
        func launch() -> NativeBrowserTabs { onFile(url, pace: nil, cap: 10) }
        let first = launch()
        first.listed(macID: "mac", browserTabs: [])
        let early = ["keep"] + (1...7).map { "gone-\($0)" }
        #expect(first.listed(macID: "mac", browserTabs: early.map { (id: $0, url: URL(string: "https://example.com/\($0)")) }).count == 8)
        // The next launch: the Mac lists only `keep`.
        #expect(launch().listed(macID: "mac", browserTabs: [(id: "keep", url: nil)]).isEmpty)
        // The one after: new tabs take the list past its cap before `keep` is listed again.
        let third = launch()
        #expect(third.listed(macID: "mac", browserTabs: (1...3).map { (id: "new-\($0)", url: URL(string: "https://example.org/\($0)")) }).count == 3)
        #expect(third.isPlaced(tab: "keep", macID: "mac"), "seen in the launch before: not the one to go")
        #expect(!third.isPlaced(tab: "gone-1", macID: "mac"), "not seen since the first launch: it goes")
        // And what went is gone from the database too.
        let fourth = launch()
        #expect(!fourth.isPlaced(tab: "gone-1", macID: "mac"))
        #expect(fourth.isPlaced(tab: "new-3", macID: "mac") && fourth.isPlaced(tab: "keep", macID: "mac"))
    }

    /// As builds before the database kept them: the pages as JSON, the placed tabs oldest first,
    /// the Macs listed, three values in the preferences.
    func olderBuild() throws -> UserDefaults {
        let older = defaults()
        let page = NativeBrowserTabs.key(tab: "page", macID: "mac")
        older.set(try JSONEncoder().encode([page: NativeBrowserTabs.Entry(url: "https://example.org", handOff: true)]), forKey: NativeBrowserTabsDisk.olderEntriesKey)
        older.set(["old", "resource:tab_old", "page", "resource:tab_page"].map { NativeBrowserTabs.key(tab: $0, macID: "mac") },
                  forKey: NativeBrowserTabsDisk.olderPlacedKey)
        older.set(["mac"], forKey: NativeBrowserTabsDisk.olderSeededKey)
        return older
    }

    /// The first launch with the database takes the three values an older build kept in the
    /// preferences, and removes them from there once the database holds them.
    @Test func theDatabaseTakesWhatAnOlderBuildKept() async throws {
        let older = try olderBuild()
        let url = file()
        let updated = onFile(url, older: older)
        #expect(updated.isNative(tab: "page", macID: "mac") && updated.isPlaced(tab: "old", macID: "mac"))
        await updated.saved()
        #expect(FileManager.default.fileExists(atPath: url.path))
        for key in NativeBrowserTabsDisk.olderKeys {
            #expect(older.object(forKey: key) == nil, "\(key) left the preferences")
        }
        // The launch after: the database alone.
        let next = onFile(url, older: older)
        #expect(next.isNative(tab: "page", macID: "mac"))
        // A build that kept no Open New Pages choice: its tabs are placed once by the setting (T118).
        #expect(next.listed(macID: "mac", browserTabs: [("old", URL(string: "https://example.com")), ("page", URL(string: "https://example.org"))],
                            resources: ["old": "tab_old", "page": "tab_page"]) == ["old", "page"])
        #expect(next.listed(macID: "mac", browserTabs: [("old", URL(string: "https://example.com")), ("page", URL(string: "https://example.org"))]).isEmpty,
                "placed under this choice: nothing moves")
        #expect(next.listed(macID: "mac", browserTabs: [("later", URL(string: "https://example.net"))]) == ["later"], "a new tab is placed")
        await next.saved()
    }

    /// A launch stopped before its first write leaves a database with nothing in it. The next
    /// launch does not take that for what the tabs keep: the older build's values are still read.
    @Test func aDatabaseNeverWrittenStillTakesWhatAnOlderBuildKept() async throws {
        let older = try olderBuild()
        let url = file()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        SQLiteFile(url: url)?.close()
        let updated = onFile(url, older: older)
        #expect(updated.isNative(tab: "page", macID: "mac") && updated.isPlaced(tab: "old", macID: "mac"))
        await updated.saved()
        #expect(older.object(forKey: NativeBrowserTabsDisk.olderPlacedKey) == nil)
        #expect(onFile(url).isPlaced(tab: "old", macID: "mac"))
    }

    /// A file that is not a database is replaced: the Mac is listed as if for the first time (its
    /// open tabs are placed by the setting), and what is kept after that is read back.
    @Test func aFileThatIsNotADatabaseIsReplaced() async throws {
        let url = file()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x78, count: 8_192).write(to: url)
        let native = onFile(url)
        #expect(native.listed(macID: "mac", browserTabs: [("open", URL(string: "https://example.com"))]) == ["open"], "a first list: placed by the setting")
        #expect(native.listed(macID: "mac", browserTabs: [("new", URL(string: "https://example.org"))]) == ["new"])
        await native.saved()
        let relaunched = onFile(url)
        #expect(relaunched.isPlaced(tab: "open", macID: "mac") && relaunched.isNative(tab: "new", macID: "mac"))
    }

    func onLog(_ log: BrowserTabsDiskLog, pace: Duration) -> NativeBrowserTabs {
        let native = NativeBrowserTabs(disk: NativeBrowserTabsDisk(load: { NativeBrowserTabsDisk.Loaded() }, save: { log.write($0) }, pace: pace))
        native.preference = { .phone }
        return native
    }

    /// A write names only the rows that changed. One that failed keeps its rows for the next
    /// write; a database that was lost gets every row again.
    @Test func aWriteThatFailedKeepsItsRowsForTheNext() async {
        let log = BrowserTabsDiskLog([.failed, .lost])
        let native = onLog(log, pace: .milliseconds(5))
        func key(_ tab: String) -> String { NativeBrowserTabs.key(tab: tab, macID: "mac") }
        func placed(_ write: Int) -> Set<String> { Set(log.writes[write].placed.map { $0.key }) }
        native.listed(macID: "mac", browserTabs: [])
        #expect(native.listed(macID: "mac", browserTabs: [("a", URL(string: "https://example.com"))]) == ["a"])
        await native.saved()
        #expect(log.writes.count == 1, "it failed: not tried again by itself")
        // The next change takes the rows that waited with it. The database is lost in that write:
        // every row is written again.
        #expect(native.listed(macID: "mac", browserTabs: [("a", nil), ("b", URL(string: "https://example.org"))]) == ["b"])
        await native.saved()
        #expect(log.writes.count == 3, "failed, lost, saved: \(log.writes.count)")
        guard log.writes.count == 3 else { return }
        #expect(placed(0) == [key("a")])
        #expect(placed(1) == [key("a"), key("b")])
        #expect(placed(2) == [key("a"), key("b")])
        #expect(log.writes.allSatisfy { $0.macs == ["mac"] })
        #expect(Set(log.writes[2].entries.map { $0.key }) == [key("a"), key("b")])
        // A third tab: its rows alone.
        #expect(native.listed(macID: "mac", browserTabs: [("a", nil), ("b", nil), ("c", URL(string: "https://example.net"))]) == ["c"])
        await native.saved()
        #expect(log.writes.count == 4)
        #expect(Set(log.writes.last?.placed.map { $0.key } ?? []) == [key("c")])
        #expect(log.writes.last?.macs.isEmpty == true, "the Mac's row was written before")
    }

    /// A disk that keeps failing is tried once per pace, never in a loop: going to the background
    /// (no pace to wait) tries once and stops.
    @Test func aWriteThatKeepsFailingIsNotTriedInALoop() async {
        let log = BrowserTabsDiskLog(Array(repeating: .failed, count: 100))
        let native = onLog(log, pace: .seconds(60))
        native.listed(macID: "mac", browserTabs: [])
        await native.saved()
        #expect(log.writes.count == 1)
        // The next change tries again, with the rows that waited.
        #expect(native.listed(macID: "mac", browserTabs: [("a", URL(string: "https://example.com"))]) == ["a"])
        await native.saved()
        #expect(log.writes.count == 2)
        #expect(log.writes.last?.macs == ["mac"], "the row that waited goes with the next write")
    }
}
#endif
