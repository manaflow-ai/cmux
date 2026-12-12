import CmuxNextDaemon
import Foundation
import Testing

/// The saved windows are written as what changed (`WindowStateStore.save`, `WindowHeadDocument`). The
/// whole document held every window's lists and was put whole on each change: 53 bytes a workspace
/// measured on one Mac (2026-12-07), about 800 KB at 15,000 workspaces, refused past 1 MiB.
@Suite
struct WindowRecordHeadDocumentTests {
    /// A window of `count` workspaces: each with a pane last focused and a selected tab, one in
    /// ten on another machine, showing workspace `shown`.
    static func window(_ id: String = "w1", workspaces count: Int, shown: Int = 0, tab: String = "tab-a", order: Int = 0) -> WindowRecord {
        let keys = (0..<count).map { "key-\($0)" }
        var record = WindowRecord(id: id, workspaceKey: keys.indices.contains(shown) ? WorkspaceKey(rawValue: "key-\(shown)") : nil,
                                  workspaceKeys: keys.map { WorkspaceKey(rawValue: $0) },
                                  frame: WindowFrame(x: 10, y: 20, width: 1_200, height: 800), sidebarWidth: 260, order: order)
        record.focusedPane = "pane-\(shown)"
        for index in 0..<count {
            record.focusedPanes["key-\(index)"] = "pane-\(index)"
            record.selectedTabs["pane-\(index)"] = index == shown ? tab : "tab-\(index)"
            if index % 10 == 0 { record.workspaceMachines["key-\(index)"] = "machine-\(index % 7)" }
        }
        return record
    }

    static func bytes(_ patches: [JSONValue]) -> Int { patches.reduce(0) { $0 + FakeWindowProjections.bytes($1) } }

    @Test func aChangeWritesTheSameBytesAt96_1500And15000Workspaces() async throws {
        var measured: [(size: Int, subjects: [String], head: Int, switchPatches: Int, switchBytes: Int, tabBytes: Int, whole: Int)] = []
        for size in [96, 1_500, 15_000] {
            let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
            let run = WindowRun(projections: projections, records: records)
            #expect(try await run.save([Self.window(workspaces: size)]) == nil)
            #expect(records.records["w1"]?.image.workspaceKeys.count == size)
            #expect(records.records["w1"]?.image.focusedPanes.count == size)
            #expect(records.records["w1"]?.image.holdsEveryList == true)
            let whole = FakeWindowProjections.bytes(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(await run.store.document)))

            // The window shows another workspace, whose pane takes the focus.
            await projections.forgetPuts()
            records.patches = []
            #expect(try await run.save([Self.window(workspaces: size, shown: 3)]) == nil)
            let puts = await projections.puts
            let (switchPatches, switchBytes) = (records.patches.count, Self.bytes(records.patches))

            // The shown pane selects another tab: its record's one entry, and no document.
            await projections.forgetPuts()
            records.patches = []
            #expect(try await run.save([Self.window(workspaces: size, shown: 3, tab: "tab-b")]) == nil)
            #expect(await projections.puts.isEmpty, "a tab switch wrote a document at \(size) workspaces")
            #expect(records.patches == [.object(["selected_tabs": .object(["set": .object(["pane-3": .string("tab-b")])])])])
            let tabBytes = Self.bytes(records.patches)

            // Nothing changed: nothing is written.
            records.patches = []
            #expect(try await run.save([Self.window(workspaces: size, shown: 3, tab: "tab-b")]) == nil)
            #expect(await projections.puts.isEmpty && records.patches.isEmpty)

            measured.append((size, puts.map { $0.subject }, puts.first?.bytes ?? 0, switchPatches, switchBytes, tabBytes, whole))
            print("window_head_cost: workspaces=\(size) switch_documents=\(puts.map { $0.subject }) switch_head_bytes=\(puts.first?.bytes ?? 0) "
                + "switch_patches=\(switchPatches) switch_patch_bytes=\(switchBytes) tab_patch_bytes=\(tabBytes) "
                + "whole_document_bytes_before=\(whole)")
        }
        let small = try #require(measured.first)
        #expect(small.subjects == ["windows-head"], "a workspace switch writes the head document and no other")
        #expect(small.switchPatches == 1)
        for other in measured.dropFirst() {
            #expect(other.subjects == small.subjects, "\(other.size) workspaces")
            #expect(other.head == small.head, "the head document of a window of \(other.size) workspaces is \(other.head) bytes, of \(small.size) \(small.head)")
            #expect(other.switchPatches == small.switchPatches && other.switchBytes == small.switchBytes,
                    "a switch in a window of \(other.size) workspaces patched \(other.switchBytes) bytes, in one of \(small.size) \(small.switchBytes)")
            #expect(other.tabBytes == small.tabBytes)
            #expect(other.whole > small.whole, "fixture: the whole document grows with the window")
        }
    }

    @Test func aSessionPastTheWholeDocumentsLimitIsSavedAndRestored() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let window = Self.window(workspaces: 20_000, shown: 7)
        let first = WindowRun(projections: projections, records: records)
        // The quit's save: the whole document is refused for its size, and the save is stored.
        #expect(try await first.save([window], quit: true) == nil)
        let whole = FakeWindowProjections.bytes(try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(await first.store.document)))
        #expect(whole > 1 << 20, "fixture: the whole document is \(whole) bytes, within the limit")
        #expect(await projections.revision("windows") == 0, "the whole document was written")
        #expect(await projections.puts.map { $0.subject } == ["windows-head"])

        let next = WindowRun(projections: projections, records: records)
        #expect(try await next.store.load().windows == [window])
        // And it changes at the price of a small window's change.
        await projections.forgetPuts()
        records.patches = []
        try await next.save([Self.window(workspaces: 20_000, shown: 8)])
        #expect(await projections.puts.map { $0.subject } == ["windows-head"])
        #expect(records.patches.count == 1 && Self.bytes(records.patches) < 400)
    }

    @Test func theLaunchReadsTheHeadDocumentWhenTheAppStoppedWithoutItsQuit() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let first = WindowRun(projections: projections, records: records)
        try await first.save([Self.window(workspaces: 40)], quit: true)
        #expect(await projections.revision("windows") == 1)
        // The next run changes its windows and stops without a quit (a crash, a kill, a power cut).
        let second = WindowRun(projections: projections, records: records)
        #expect(try await second.store.load().windows == [Self.window(workspaces: 40)])
        #expect(second.listReads == 0, "the launch after a quit read the window records: the whole document is the newest")
        let changed = [Self.window(workspaces: 41, shown: 5, tab: "tab-z"), Self.window("w2", workspaces: 3, order: 1)]
        try await second.save(changed)
        #expect(await projections.revision("windows") == 1, "a change wrote the whole document")

        let third = WindowRun(projections: projections, records: records)
        #expect(try await third.store.load().windows == changed)
        #expect(third.listReads == 1)
        // Its quit writes the whole document, which the launch after reads alone.
        try await third.save(changed, quit: true)
        #expect(await projections.revision("windows") == 2)
        let fourth = WindowRun(projections: projections, records: records)
        #expect(try await fourth.store.load().windows == changed)
        #expect(fourth.listReads == 0)
    }

    @Test func aWholeDocumentWrittenSinceIsTheNewest() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let new = WindowRun(projections: projections, records: records)
        try await new.save([Self.window(workspaces: 20)])
        // A build from before the head document runs on the same daemon and saves its windows whole.
        let older = WindowRun(projections: projections, records: records, everyList: false)
        _ = try await older.store.load()
        let theirs = [Self.window(workspaces: 12, shown: 2)]
        try await older.save(theirs)
        #expect(await projections.revision("windows") == 1)
        #expect(records.records["w1"]?.image.holdsEveryList == false, "the older build's patch left the record marked as holding every list")

        let again = WindowRun(projections: projections, records: records)
        #expect(try await again.store.load().windows == theirs)
    }

    /// `patches`: the other build writes a record as patches (it keeps two lists there), or puts it
    /// whole (a build from before patches).
    @Test(arguments: [true, false]) func aRecordAnotherBuildWroteLastIsNotReadWithTheHeadDocument(patches: Bool) async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let first = WindowRun(projections: projections, records: records)
        let quit = [Self.window(workspaces: 20)]
        try await first.save(quit, quit: true)
        let second = WindowRun(projections: projections, records: records)
        try await second.save([Self.window(workspaces: 25, shown: 4)])
        // The other build opens the windows of the whole document and writes their records, and no
        // document (its windows are the stored ones).
        let older = WindowRun(projections: projections, records: records, everyList: false, patches: patches)
        #expect(try await older.store.load().windows == quit)
        try await older.save(quit)
        #expect(await projections.revision("windows") == 1, "fixture: the older build wrote the whole document")
        #expect(records.records["w1"]?.image.workspaceKeys.count == 20)

        // The head document is as new as the whole one by its revision, and its lists are gone.
        let again = WindowRun(projections: projections, records: records)
        #expect(try await again.store.load().windows == quit)
    }

    @Test func aHeadDocumentNeverNamesAWindowWhoseRecordIsGone() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let run = WindowRun(projections: projections, records: records)
        let (one, two) = (Self.window(workspaces: 5), Self.window("w2", workspaces: 4, order: 1))
        try await run.save([one, two])
        try await run.save([one])
        #expect(records.records["w2"] == nil, "fixture: the gone window's record stayed")
        // When the lists were written, and the gone window's record deleted, the head document had stopped naming it.
        #expect(run.headBeforeLists.last == ["w1"])
        let next = WindowRun(projections: projections, records: records)
        #expect(try await next.store.load().windows == [one])
    }

    @Test func aHeadDocumentAnotherAppWroteIsReadBeforeItIsReplaced() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let one = WindowRun(projections: projections, records: records)
        try await one.save([Self.window(workspaces: 6)])
        // A second app on this daemon writes the head document and the record.
        let two = WindowRun(projections: projections, records: records)
        try await two.save([Self.window(workspaces: 7, shown: 2)])
        // The first one's next save meets both at another revision than it wrote: it reads them and
        // writes from there.
        let last = [Self.window(workspaces: 8, shown: 5, tab: "tab-k")]
        #expect(try await one.save(last) == nil)
        let next = WindowRun(projections: projections, records: records)
        #expect(try await next.store.load().windows == last)
    }

    @Test func aSaveThatStoppedBeforeItsHeadDocumentIsReadWithWhatItsRecordsHold() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let first = WindowRun(projections: projections, records: records)
        let before = Self.window(workspaces: 12)
        try await first.save([before])
        // The window stops listing the workspace it shows, shows another and moves. The app stops
        // after the record's patch, before the head document.
        var changed = Self.window(workspaces: 12, shown: 5, tab: "tab-q")
        changed.workspaceKeys.removeFirst()
        changed.focusedPanes["key-0"] = nil
        changed.selectedTabs["pane-0"] = nil
        changed.workspaceMachines["key-0"] = nil
        changed.frame = WindowFrame(x: 500, y: 60, width: 800, height: 600)
        await projections.losePuts(of: "windows-head")
        let stopped = changed
        await #expect(throws: DaemonError.self) { try await first.save([stopped]) }
        await projections.losePuts(of: nil)

        // The patch wrote the list and the shown workspace at once, so the window read is one the
        // window was: the workspace it shows is one it lists. Its frame is the head document's.
        let next = WindowRun(projections: projections, records: records)
        var expected = changed
        expected.frame = before.frame
        #expect(try await next.store.load().windows == [expected])
        // And the next save stores the rest.
        try await next.save([changed])
        let last = WindowRun(projections: projections, records: records)
        #expect(try await last.store.load().windows == [changed])
    }

    @Test func aReadOfTheRecordsThatFailedThrowsRatherThanAnsweringTheOlderDocument() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let first = WindowRun(projections: projections, records: records)
        let quit = [Self.window(workspaces: 9)]
        try await first.save(quit, quit: true)
        let second = WindowRun(projections: projections, records: records)
        let changed = [Self.window(workspaces: 9, shown: 1)]
        try await second.save(changed)

        // The head document is the newer state and its records cannot be read: the launch asks again
        // (`SavedWindowsRead`) or opens nothing saved and saves nothing, and the older whole document
        // is not opened in its place (the first save after it would replace the newer windows).
        let reads = WindowRun.Counter()
        let launch = WindowRun(projections: projections, records: records, reads: reads)
        reads.fail(DaemonError.timedOut("window_record.list"))
        await #expect(throws: DaemonError.self) { try await launch.store.load() }
        reads.fail(DaemonError.command(cmd: "window_record.list", message: "busy", code: "operation.failed"))
        await #expect(throws: DaemonError.self) { try await launch.store.load() }
        reads.fail(nil)
        #expect(try await launch.store.load().windows == changed)
    }

    @Test func aWholeWriteWhoseAnswerWasLostIsReadBeforeTheNextSave() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let run = WindowRun(projections: projections, records: records)
        try await run.save([Self.window(workspaces: 8)], quit: true)
        #expect(await projections.revision("windows") == 1)
        // The next whole write is stored, and its answer is lost with the connection.
        let second = [Self.window(workspaces: 9, shown: 2)]
        await projections.loseAnswers(of: "windows")
        try await run.save(second, quit: true)
        await projections.loseAnswers(of: nil)
        #expect(await projections.revision("windows") == 2, "fixture: the unanswered write was not stored")
        // The save after it reads the revision the daemon holds, so its head document is written
        // against that one and a launch reads it.
        let third = [Self.window(workspaces: 10, shown: 4, tab: "tab-q")]
        try await run.save(third)
        #expect(await projections.revision("windows") == 2, "a change wrote the whole document")
        let next = WindowRun(projections: projections, records: records)
        #expect(try await next.store.load().windows == third)
    }

    @Test func aQuitWhoseWholeWriteFailsAfterAConflictStillStoresItsWindows() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let run = WindowRun(projections: projections, records: records)
        let before = [Self.window(workspaces: 5)]
        try await run.save(before)
        // Another writer stores the whole document (a second app on this daemon).
        let other = WindowRun(projections: projections, records: records)
        try await other.store.update { $0.lastDisplay = "display-2" }
        // The quit's whole write meets that revision, reads the stored windows again, and is then
        // refused: the save goes on with the head document, which holds this run's windows.
        let quit = [Self.window(workspaces: 6, shown: 3), Self.window("w2", workspaces: 2, order: 1)]
        await projections.refusePuts(of: "windows")
        #expect(try await run.save(quit, quit: true) == nil)
        await projections.refusePuts(of: nil)
        let next = WindowRun(projections: projections, records: records)
        let loaded = try await next.store.load()
        #expect(loaded.windows == quit && loaded.lastDisplay == "display-2")
    }

    @Test func aWholeWriteOfTheBodyTheDaemonHoldsIsFollowedByTheHeadDocument() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let first = WindowRun(projections: projections, records: records)
        let start = Self.window(workspaces: 8)
        try await first.save([start], quit: true)
        // The window moves and shows another workspace, then is as it was when the app quits. The
        // daemon holds that very whole document, so its revision stays, and the head document of
        // the move is still the one a launch reads: the quit writes it too.
        let run = WindowRun(projections: projections, records: records)
        var moved = Self.window(workspaces: 8, shown: 3)
        moved.frame = WindowFrame(x: 300, y: 40, width: 900, height: 700)
        try await run.save([moved])
        await projections.forgetPuts()
        try await run.save([start], quit: true)
        #expect(await projections.revision("windows") == 1, "fixture: the same body moved the revision")
        #expect(await projections.puts.map { $0.subject } == ["windows-head"])
        let next = WindowRun(projections: projections, records: records)
        #expect(try await next.store.load().windows == [start])

        // A quit with nothing changed since the whole document was written writes nothing, and the
        // launch after it reads that one document.
        let quiet = WindowRun(projections: projections, records: records)
        try await quiet.save([start, Self.window("w2", workspaces: 2, order: 1)], quit: true)
        let again = WindowRun(projections: projections, records: records)
        _ = try await again.store.load()
        await projections.forgetPuts()
        try await again.save([start, Self.window("w2", workspaces: 2, order: 1)], quit: true)
        #expect(await projections.puts.isEmpty)
        let last = WindowRun(projections: projections, records: records)
        _ = try await last.store.load()
        #expect(last.listReads == 0)
    }

    @Test func aWholeWriteOnItsWayDoesNotRunIntoASave() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let run = WindowRun(projections: projections, records: records)
        try await run.save([Self.window(workspaces: 6)])
        // Another caller writes the whole document for one field (`AgentTabImport`), and a save
        // starts while that request is on its way. The save waits for it: run before its answer,
        // it would write its head document against the revision that write then replaces, and a
        // launch would read the whole document of before the save.
        await projections.hold("windows")
        let update = Task { try await run.store.update { $0.lastDisplay = "display-2" } }
        await projections.heldPutArrived()
        let changed = [Self.window(workspaces: 7, shown: 3)]
        let save = Task { try await run.save(changed) }
        for _ in 0..<20 { await Task.yield() }
        #expect(await projections.revision("windows-head") == 1, "the save wrote while the whole write was on its way")
        await projections.release()
        _ = try await update.value
        _ = try await save.value
        let next = WindowRun(projections: projections, records: records)
        let loaded = try await next.store.load()
        #expect(loaded.windows == changed && loaded.lastDisplay == "display-2")
    }

    @Test func aChangeThatTakesSeveralPatchesWritesTheWholeDocumentFirst() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let run = WindowRun(projections: projections, records: records)
        let before = Self.window(workspaces: 700)
        try await run.save([before])
        // 400 workspaces close at once: more entries than one patch takes. The app stops after the
        // first patch.
        var changed = Self.window(workspaces: 700, shown: 650)
        changed.workspaceKeys.removeFirst(400)
        for index in 0..<400 {
            changed.focusedPanes["key-\(index)"] = nil
            changed.selectedTabs["pane-\(index)"] = nil
            changed.workspaceMachines["key-\(index)"] = nil
        }
        records.patchesBeforeStop = 1
        #expect(try await run.save([changed]) != nil)
        records.patchesBeforeStop = nil
        #expect(records.records["w1"]?.image.workspaceKeys.count != changed.workspaceKeys.count, "fixture: one patch held the whole change")
        // The whole document was stored before the first patch: the launch reads the window as
        // it is, not the record's list between two patches.
        #expect(await projections.revision("windows") == 1)
        let next = WindowRun(projections: projections, records: records)
        #expect(try await next.store.load().windows == [changed])
        #expect(next.listReads == 0)
        // And its first save writes the rest of the record.
        #expect(try await next.save([changed]) == nil)
        #expect(records.records["w1"]?.image.workspaceKeys == changed.workspaceKeys.map(\.rawValue))
    }

    @Test func pastTheWholeDocumentsLimitAStopBetweenTwoPatchesLosesNoWorkspace() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let run = WindowRun(projections: projections, records: records)
        let before = Self.window(workspaces: 700)
        try await run.save([before])
        // The whole document cannot be stored (a session past 1 MiB), so nothing is stored before
        // the patches; the app stops after the first one.
        await projections.refusePuts(of: "windows")
        var changed = Self.window(workspaces: 700, shown: 650)
        changed.workspaceKeys.removeFirst(400)
        records.patchesBeforeStop = 1
        _ = try? await run.save([changed])
        records.patchesBeforeStop = nil
        // The launch reads the record between the two patches: part of the change, every workspace
        // the window keeps, and one it shows.
        let next = WindowRun(projections: projections, records: records)
        let read = try #require(try await next.store.load().windows.first)
        #expect(Set(read.workspaceKeys).isSuperset(of: changed.workspaceKeys))
        #expect(read.workspaceKeys.count < before.workspaceKeys.count)
        #expect(read.workspaceKey.map { read.workspaceKeys.contains($0) } == true)
        // And the next save finishes it.
        #expect(try await next.save([changed]) == nil)
        let last = WindowRun(projections: projections, records: records)
        #expect(try await last.store.load().windows == [changed])
    }

    @Test func aWindowThatShowsAnotherWindowsWorkspaceKeepsIt() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let run = WindowRun(projections: projections, records: records)
        // Two windows share a space: the second shows a workspace the first lists, and its own
        // record lists only its own. The launch reads it shown there, not moved to one it lists.
        var second = Self.window("w2", workspaces: 3, order: 1)
        second.workspaceKeys = second.workspaceKeys.map { WorkspaceKey(rawValue: "other-" + $0.rawValue) }
        second.workspaceKey = WorkspaceKey(rawValue: "key-6")
        let windows = [Self.window(workspaces: 8, shown: 2), second]
        try await run.save(windows)
        let next = WindowRun(projections: projections, records: records)
        #expect(try await next.store.load().windows == windows)
        #expect(next.listReads == 1, "fixture: the launch read the whole document, not the records")
    }

    @Test func aDaemonThatRestartedIsReadBeforeItsRecordsCountAsStored() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let run = WindowRun(projections: projections, records: records)
        let windows = [Self.window(workspaces: 12, shown: 2)]
        try await run.save(windows)
        // The app's connection reconnects to a daemon that does not hold the records (another
        // registry, or one restored from before them). What the run remembers as written is not
        // what this daemon holds: the next save reads it, and writes the records again.
        records.records = [:]
        records.boot = "daemon-2"
        var moved = windows
        moved[0].frame = WindowFrame(x: 40, y: 40, width: 900, height: 700)
        #expect(try await run.save(moved) == nil)
        #expect(records.records["w1"]?.image.workspaceKeys.count == 12)
        let next = WindowRun(projections: projections, records: records)
        #expect(try await next.store.load().windows == moved)
    }

    @Test func theRecordsHoldTheWindowsTheDocumentsHold() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let run = WindowRun(projections: projections, records: records)
        // A save keeps the workspaces that exist, and a window with none left is not saved: the
        // records get those windows, so a launch reads the same from them as from the documents.
        let live = Set((0..<5).map { WorkspaceKey(rawValue: "key-\($0)") })
        let kept = WindowStateDocument.kept([Self.window(workspaces: 8, shown: 6), Self.window("w2", workspaces: 0, order: 1)], liveWorkspaces: live)
        #expect(kept.map(\.id) == ["w1"] && kept.first?.workspaceKeys.count == 5 && kept.first?.workspaceKey?.rawValue == "key-0")
        try await run.save(kept)
        #expect(records.records["w1"]?.image.workspaceKeys == (0..<5).map { "key-\($0)" })
        #expect(records.records["w1"]?.image.workspaceMachines.keys.sorted() == ["key-0"])
        #expect(records.records["w2"] == nil)
        let next = WindowRun(projections: projections, records: records)
        #expect(try await next.store.load().windows == kept)
    }

    @Test func aDaemonWithoutTheListsWritesTheWholeDocumentAsBefore() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let run = WindowRun(projections: projections, records: records, everyList: false)
        try await run.save([Self.window(workspaces: 30)])
        try await run.save([Self.window(workspaces: 30, shown: 2)])
        #expect(await projections.puts.map { $0.subject } == ["windows", "windows"])
        #expect(records.records["w1"]?.image.focusedPanes.isEmpty == true)
        let next = WindowRun(projections: projections, records: records, everyList: false)
        #expect(try await next.store.load().windows == [Self.window(workspaces: 30, shown: 2)])
        #expect(next.listReads == 0)
    }

    @Test func aListTheDaemonRefusedIsSavedInTheWholeDocument() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let run = WindowRun(projections: projections, records: records)
        try await run.save([Self.window(workspaces: 10)])
        records.refusal = DaemonError.command(cmd: "window_record.put", message: "refused", code: "validation.invalid")
        let changed = [Self.window(workspaces: 11, shown: 3)]
        // The save answers the refusal, and its windows are stored: in the whole document.
        #expect(try await run.save(changed) != nil)
        #expect(await projections.puts.last?.subject == "windows")
        let next = WindowRun(projections: projections, records: records)
        #expect(try await next.store.load().windows == changed)
        // Once the daemon takes the lists again, the head document is the one written.
        records.refusal = nil
        await projections.forgetPuts()
        let more = [Self.window(workspaces: 12, shown: 3)]
        #expect(try await next.save(more) == nil)
        #expect(await projections.puts.map { $0.subject } == ["windows-head"])
        let last = WindowRun(projections: projections, records: records)
        #expect(try await last.store.load().windows == more)
    }

    @Test func aWriteOfTheWholeDocumentKeepsTheNewerWindows() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let first = WindowRun(projections: projections, records: records)
        try await first.store.update { $0.collapsedGroups = ["group": true] }
        let windows = [Self.window(workspaces: 6, shown: 2)]
        try await first.save(windows)
        // A store that has read nothing (a reconnect) writes the whole document for one field
        // (`AgentTabImport`): the windows it writes are the head document's, not the older whole one's.
        let second = WindowRun(projections: projections, records: records)
        #expect(try await second.store.saved().windows == windows)
        try await second.store.update { $0.lastDisplay = "display-2" }
        let third = WindowRun(projections: projections, records: records)
        let loaded = try await third.store.load()
        #expect(loaded.windows == windows && loaded.lastDisplay == "display-2" && loaded.collapsedGroups == ["group": true])
        // And a save before any read keeps the fields it does not state.
        let fourth = WindowRun(projections: projections, records: records)
        try await fourth.save([Self.window(workspaces: 7)])
        #expect(await fourth.store.document.collapsedGroups == ["group": true])
        let fifth = WindowRun(projections: projections, records: records)
        #expect(try await fifth.store.load().collapsedGroups == ["group": true])
    }

    @Test func theFirstFrameTakesTheHeadDocumentsWindowsFromTheLaunchSnapshot() async throws {
        let (projections, records) = (FakeWindowProjections(), FakeWindowRecords())
        let first = WindowRun(projections: projections, records: records)
        try await first.save([Self.window(workspaces: 8)], quit: true)
        let second = WindowRun(projections: projections, records: records)
        var moved = Self.window(workspaces: 9, shown: 4)
        moved.frame = WindowFrame(x: 300, y: 40, width: 900, height: 700)
        try await second.save([moved, Self.window("w2", workspaces: 2, order: 1)])

        // The file the daemon writes when the app's connection closes: both documents, no window record.
        func file(_ subjects: [String]) async throws -> Data {
            var stored: [JSONValue] = []
            for subject in subjects {
                stored.append(.object(["frontend": .string(DaemonConnection.origin), "scope": .string("personal"), "subject_key": .string(subject),
                                       "schema_version": .number(1), "projection_revision": .number(Double(await projections.revision(subject))),
                                       "projection": await projections.value(subject)]))
            }
            return try JSONEncoder().encode(JSONValue.object(["schema_version": .number(1), "session": .string("cmux-app"),
                                                              "tree": .object(["workspaces": .array([])]), "frontend_projections": .array(stored)]))
        }
        let snapshot = try #require(LaunchSnapshot.decode(try await file(["windows", "windows-head"]), session: "cmux-app"))
        let windows = try #require(snapshot.windows?.windows)
        #expect(windows.map(\.id) == ["w1", "w2"])
        // The moved window's frame and shown workspace, with the lists the whole document has of it.
        #expect(windows.first?.frame == moved.frame && windows.first?.workspaceKey == moved.workspaceKey)
        #expect(windows.first?.workspaceKeys.count == 8 && windows.last?.workspaceKeys.isEmpty == true)
        // A file from before the head document reads as it did.
        let before = try #require(LaunchSnapshot.decode(try await file(["windows"]), session: "cmux-app"))
        #expect(before.windows?.windows == [Self.window(workspaces: 8)])
        // After the quit's write the whole document is the newest again.
        try await second.save([moved], quit: true)
        let quit = try #require(LaunchSnapshot.decode(try await file(["windows", "windows-head"]), session: "cmux-app"))
        #expect(quit.windows?.windows == [moved])
    }
}
