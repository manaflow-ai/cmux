import CmuxNextDaemon
import Foundation
import Testing

/// One session under two builds in turn: this one, and the build before the head document
/// (`WindowRun(everyList: false)`), which writes every window with its lists to the whole `windows`
/// document on each change, keeps two of the lists in the window's record, and reads the whole
/// document alone. A swap either way reads what the other build wrote.
@Suite
struct WindowRecordBuildSwapTests {
    /// The window of a session the build before wrote, in the shape read from one on a Mac
    /// (2026-12-08): its record lists 1,498 workspace keys and 157 selected tabs. Here 157 of the
    /// workspaces were opened (a pane last focused, a selected tab), 16 of them on another machine.
    static func windowOfTheBuildBefore() -> WindowRecord {
        let keys = (0..<1_498).map { "key-\($0)" }
        var record = WindowRecord(id: "w1", workspaceKey: WorkspaceKey(rawValue: "key-7"),
                                  workspaceKeys: keys.map { WorkspaceKey(rawValue: $0) },
                                  frame: WindowFrame(x: 10, y: 20, width: 1_200, height: 800), sidebarWidth: 260, order: 0)
        record.focusedPane = "pane-7"
        for index in 0..<157 {
            record.focusedPanes["key-\(index)"] = "pane-\(index)"
            record.selectedTabs["pane-\(index)"] = "tab-\(index)"
            if index % 10 == 0 { record.workspaceMachines["key-\(index)"] = "machine-\(index % 7)" }
        }
        return record
    }

    /// A clock a test moves by hand.
    final class Minutes: @unchecked Sendable {
        private let lock = NSLock()
        private let start = ContinuousClock.now
        private var passed = 0
        func pass(_ minutes: Int) { lock.withLock { passed += minutes } }
        var now: ContinuousClock.Instant { lock.withLock { start.advanced(by: .seconds(60 * passed)) } }
    }

    @Test func aSessionTheBuildBeforeWroteIsReadWholeAndKeepsEveryListAfterTheFirstSave() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let before = WindowRun(projections: projections, records: records, everyList: false)
        let theirs = [Self.windowOfTheBuildBefore()]
        try await before.save(theirs, quit: true)
        #expect(await projections.revision("windows-head") == 0, "fixture: the build before wrote a head document")
        let stored = try #require(records.records["w1"]?.image)
        #expect(stored.workspaceKeys.count == 1_498)
        #expect(stored.selectedTabs.count == 157)
        #expect(stored.focusedPanes.isEmpty && stored.workspaceMachines.isEmpty && !stored.holdsEveryList,
                "fixture: the build before wrote more than two lists to the record")

        // This build opens the session: the whole document with every list, and no read of the records.
        let first = WindowRun(projections: projections, records: records)
        #expect(try await first.store.load().windows == theirs)
        #expect(first.listReads == 0)
        // Its first change writes the two lists the record lacked into it, and no whole document.
        var changed = theirs
        changed[0].workspaceKey = WorkspaceKey(rawValue: "key-900")
        changed[0].selectedTabs["pane-3"] = "tab-new"
        try await first.save(changed)
        #expect(await projections.revision("windows") == 1, "a change wrote the whole document")
        let moved = try #require(records.records["w1"]?.image)
        #expect(moved.holdsEveryList)
        #expect(moved.workspaceKeys.count == 1_498)
        #expect(moved.selectedTabs.count == 157)
        #expect(moved.focusedPanes.count == 157)
        #expect(moved.workspaceMachines.count == 16)

        // It stops without its quit: the launch after reads the head document and the records.
        let second = WindowRun(projections: projections, records: records)
        #expect(try await second.store.load().windows == changed)
        #expect(second.listReads == 1)
        // After a quit the whole document alone is read, and holds the same windows.
        try await second.save(changed, quit: true)
        let third = WindowRun(projections: projections, records: records)
        #expect(try await third.store.load().windows == changed)
        #expect(third.listReads == 0)
    }

    /// What the build before reads of a session this build wrote. After this build's quit: every
    /// window as it was left. After a stop without the quit (a crash, a kill): the windows of the
    /// last whole document, each whole and none half written, without what changed since that
    /// document was written (``theWholeDocumentIsWrittenAgainOnceItHasBeenBehindForFiveMinutes()``
    /// bounds that). What the build before then saves is what this build reads when it returns.
    @Test(arguments: [true, false]) func theBuildBeforeReadsTheLastWholeDocumentOfThisBuild(quit: Bool) async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let first = WindowRun(projections: projections, records: records)
        let atQuit = [Self.windowOfTheBuildBefore()]
        try await first.save(atQuit, quit: true)
        let second = WindowRun(projections: projections, records: records)
        _ = try await second.store.load()
        var changed = atQuit
        changed[0].workspaceKeys.append(WorkspaceKey(rawValue: "key-new"))
        changed[0].workspaceKey = WorkspaceKey(rawValue: "key-new")
        changed[0].selectedTabs["pane-3"] = "tab-new"
        try await second.save(changed, quit: quit)

        // The swap back: the build before reads the whole document.
        let before = WindowRun(projections: projections, records: records, everyList: false)
        let read = try await before.store.load().windows
        #expect(read == (quit ? changed : atQuit))
        // It saves a change of its own, whole, and its patch of the record takes the mark off.
        var theirs = read
        theirs[0].workspaceKey = WorkspaceKey(rawValue: "key-12")
        let wholeBefore = await projections.revision("windows")
        try await before.save(theirs)
        #expect(await projections.revision("windows") == wholeBefore + 1)
        #expect(records.records["w1"]?.image.holdsEveryList == false)
        #expect(records.records["w1"]?.image.workspaceKeys.count == theirs[0].workspaceKeys.count)

        // The swap forward again: this build reads what the build before saved, and goes on from it.
        let third = WindowRun(projections: projections, records: records)
        #expect(try await third.store.load().windows == theirs)
        var next = theirs
        next[0].selectedTabs["pane-5"] = "tab-next"
        try await third.save(next)
        let fourth = WindowRun(projections: projections, records: records)
        #expect(try await fourth.store.load().windows == next)
        #expect(fourth.listReads == 1)
    }

    /// The whole document is what the build before reads, and this build when the records cannot
    /// be read. A save writes it again once it has been behind for five minutes, so neither reads
    /// windows older than that after a stop without the quit.
    @Test func theWholeDocumentIsWrittenAgainOnceItHasBeenBehindForFiveMinutes() async throws {
        let (projections, records, clock) = (FakeWindowProjections(), FakeWindowRecords(), Minutes())
        let run = WindowRun(projections: projections, records: records, now: { clock.now })
        try await run.save([WindowRecordHeadDocumentTests.window(workspaces: 40)], quit: true)
        #expect(await projections.revision("windows") == 1)

        try await run.save([WindowRecordHeadDocumentTests.window(workspaces: 40, shown: 1)])
        clock.pass(4)
        try await run.save([WindowRecordHeadDocumentTests.window(workspaces: 40, shown: 2)])
        #expect(await projections.revision("windows") == 1, "a change wrote the whole document before it was five minutes behind")
        clock.pass(1)
        let late = [WindowRecordHeadDocumentTests.window(workspaces: 41, shown: 3)]
        try await run.save(late)
        #expect(await projections.revision("windows") == 2, "the whole document stayed behind past five minutes")
        let before = WindowRun(projections: projections, records: records, everyList: false)
        #expect(try await before.store.load().windows == late)

        // The five minutes start again at the next change.
        clock.pass(4)
        let last = [WindowRecordHeadDocumentTests.window(workspaces: 41, shown: 4)]
        try await run.save(last)
        #expect(await projections.revision("windows") == 2)
        // A launch after a stop here reads the head document, written against the newer whole one.
        let again = WindowRun(projections: projections, records: records)
        #expect(try await again.store.load().windows == last)
        #expect(again.listReads == 1)
    }

    /// Past its size limit the whole document cannot be written: the attempt is made once per five
    /// minutes, not on every save after them, and the save goes on without it.
    @Test func aWholeDocumentPastItsLimitIsTriedOncePerFiveMinutes() async throws {
        let (projections, records, clock) = (FakeWindowProjections(), FakeWindowRecords(), Minutes())
        let run = WindowRun(projections: projections, records: records, now: { clock.now })
        try await run.save([WindowRecordHeadDocumentTests.window(workspaces: 40)], quit: true)
        await projections.refusePuts(of: "windows")
        try await run.save([WindowRecordHeadDocumentTests.window(workspaces: 40, shown: 1)])
        clock.pass(5)
        let late = [WindowRecordHeadDocumentTests.window(workspaces: 40, shown: 2)]
        try await run.save(late)
        #expect(await projections.revision("windows") == 1)
        // The daemon takes the whole document again: the save right after does not write it.
        await projections.refusePuts(of: nil)
        let next = [WindowRecordHeadDocumentTests.window(workspaces: 40, shown: 3)]
        try await run.save(next)
        #expect(await projections.revision("windows") == 1, "a refused whole write was tried again at the next save")
        clock.pass(5)
        let last = [WindowRecordHeadDocumentTests.window(workspaces: 40, shown: 4)]
        try await run.save(last)
        #expect(await projections.revision("windows") == 2)
        let again = WindowRun(projections: projections, records: records)
        #expect(try await again.store.load().windows == last)
    }
}
