#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// The agent chat's transcript runs on PagedList (`.up`, `PagedListEngineList`): a reader scrolled up
/// keeps the row they read while new turns land below, and those turns count as unseen until the
/// reader is back on the newest one.
@MainActor
@Suite(.serialized) struct ChatTranscriptPagedListTests {
    @MainActor struct Transcript {
        let controller: ChatTranscriptController
        let store: AgentChatStore
        let source: SmoothChatTests.Silent
        let surface: AgentChatSurface
        let scroll: UIScrollView
        let window: UIWindow

        /// Frames pass: the list's reloads and the store's reads run as main-actor tasks, which a
        /// run loop spun inside this test's own main-actor job never reaches (its reload count
        /// stayed 0 at the fleet, unit5): each frame awaits, so they run.
        func settle() async {
            for _ in 0 ..< 8 {
                try? await Task.sleep(for: .milliseconds(20))
                controller.view.layoutIfNeeded()
                CATransaction.flush()
            }
        }

        /// The window y of the first row whose top is under the reader's top edge.
        func reading() -> (id: String, y: CGFloat)? {
            let list = controller.transcriptList
            let top = scroll.contentOffset.y + scroll.adjustedContentInset.top
            for id in list.visibleRowIDs {
                guard let cell = list.cell(for: id), cell.frame.minY >= top - 0.5 else { continue }
                return (id, cell.frame.minY - scroll.contentOffset.y)
            }
            return nil
        }
    }

    /// Turns `turns` shown; with `earlier`, older history waits on the Mac.
    func transcript(turns: Range<Int> = 0 ..< 60, earlier: Bool = false) async throws -> Transcript {
        let source = SmoothChatTests.Silent()
        let store = AgentChatStore(source: source)
        store.nextFrame = nil
        if earlier { store.apply(.earlierHistory(true)) }
        store.apply(.batch(turns.flatMap { SmoothChatTests.turn($0) }))
        let surface = AgentChatSurface()
        let controller = ChatTranscriptController(
            placement: .owned, surface: surface, store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)), jump: nil
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let scroll = try #require(controller.view.subviews.lazy.compactMap { $0 as? ChatTranscriptCollectionView }.first)
        for _ in 0 ..< 100 where scroll.contentSize.height < 4000 {
            try? await Task.sleep(for: .milliseconds(20))
            controller.view.layoutIfNeeded()
        }
        try #require(scroll.contentSize.height >= 4000, "content measured \(scroll.contentSize.height)")
        return Transcript(controller: controller, store: store, source: source, surface: surface, scroll: scroll, window: window)
    }

    /// Review of #73142, finding 1: the layout holds its link to PagedList weakly, and the list freed it
    /// at init, so no correction or size the layout made reached the shift measure.
    @Test func theTranscriptsLayoutStaysLinkedToPagedList() async throws {
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        #expect(transcript.controller.transcriptList.layout.link != nil)
    }

    /// Re-review of #73143: a replaced session (a replay rebuilt from its start, the same turn ids)
    /// redraws its shown rows. It had just dropped their native layouts, so a reconfigure dequeued a
    /// SwiftUI cell for a row on screen as a native one, which UIKit throws on. They get new cells, and
    /// every shown row draws the new store's content.
    @Test func aReplacedSessionWithTheSameTurnsRedrawsWithNewCells() async throws {
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        let list = transcript.controller.transcriptList
        let shown = list.visibleRowIDs
        try #require(!shown.isEmpty)
        let cellsBefore = Dictionary(uniqueKeysWithValues: shown.compactMap { id in list.cell(for: id).map { (id, ObjectIdentifier($0)) } })
        let applies = list.snapshotApplies
        let replay = AgentChatStore(source: SmoothChatTests.Silent())
        replay.nextFrame = nil
        replay.apply(.batch((0..<60).flatMap { SmoothChatTests.turn($0) }))
        list.show(store: replay)
        await transcript.settle()
        #expect(list.snapshotApplies > applies, "the replaced session's rows are applied again")
        // UIKit may hand a reloaded row the same cell object back from its reuse pool: what counts is
        // that each shown row was dequeued and configured again for the new store (its pool is
        // recorded at configure, and the switch cleared every one).
        let unconfigured = list.visibleRowIDs.filter { list.lookup.shownPool[$0] == nil }
        let reused = list.visibleRowIDs.filter { id in list.cell(for: id).map { cellsBefore[id] == ObjectIdentifier($0) } ?? false }
        #expect(!list.visibleRowIDs.isEmpty, "the replayed session shows rows")
        #expect(unconfigured.isEmpty, "rows \(unconfigured) were not configured for the new session (same cell object: \(reused))")
    }

    /// Review r1 of #73143, findings 1 and 2: off screen (a screen pushed over the chat) PagedList
    /// holds each update and applies the latest on return. The layout kept installing the new items
    /// while the collection view still held the old rows (a layout pass then read rows that did not
    /// exist), and only the last reload's redraws reached the apply, so a replaced session's rows
    /// kept the old session's cells.
    @Test func updatesWhileOffScreenWaitAndApplyTogetherOnReturn() async throws {
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        let list = transcript.controller.transcriptList
        // The rows on screen now (the newest) are the rows on screen after the return: the replay
        // brings the same turns and opens on its end, so only the held redraws (not fresh cells for
        // new rows) can draw those cells for the new session (review r2 of #73143).
        let onScreen = Set(list.visibleRowIDs)
        try #require(!onScreen.isEmpty)
        let held = list.collectionView.numberOfItems(inSection: 0)
        // A screen is pushed over the chat: its view leaves the window.
        let cover = UIViewController()
        transcript.window.rootViewController = cover
        await transcript.settle()
        try #require(list.collectionView.window == nil)
        // Turns stream in, the session is replaced (a replay of the turns shown before, the same
        // ids), then a reload that changes nothing: three reloads while away.
        transcript.store.apply(.batch((60..<63).flatMap { SmoothChatTests.turn($0) }))
        await transcript.settle()
        let replay = AgentChatStore(source: SmoothChatTests.Silent())
        replay.nextFrame = nil
        replay.apply(.batch((0..<60).flatMap { SmoothChatTests.turn($0) }))
        list.show(store: replay)
        await transcript.settle()
        // Then a reload that changes nothing: the last update while away redraws no row itself, so
        // only the redraws kept from the replay's reload can draw the rows on screen.
        list.reload()
        await transcript.settle()
        #expect(list.layout.items.count == list.collectionView.numberOfItems(inSection: 0),
                "off screen the layout counts \(list.layout.items.count) rows, the collection view \(list.collectionView.numberOfItems(inSection: 0))")
        #expect(list.collectionView.numberOfItems(inSection: 0) == held, "nothing applied off screen")
        // Back on screen: the latest update applies, and every shown row is drawn for the new store.
        transcript.window.rootViewController = transcript.controller
        transcript.controller.view.layoutIfNeeded()
        await transcript.settle()
        #expect(list.layout.items.count == list.collectionView.numberOfItems(inSection: 0))
        #expect(list.collectionView.numberOfItems(inSection: 0) == held, "the replay shows the turns shown before")
        // Every row the reader saw before, still on screen, is drawn for the new session.
        let kept = list.visibleRowIDs.filter(onScreen.contains)
        #expect(!kept.isEmpty, "the reader's rows stay on screen (shown \(list.visibleRowIDs.prefix(4)))")
        let unconfigured = list.visibleRowIDs.filter { list.lookup.shownPool[$0] == nil }
        #expect(unconfigured.isEmpty, "rows \(unconfigured) still show the old session's cells")
    }

    /// Review r3 of #73143: a row that leaves and comes back while the chat is off screen (the
    /// working label: an answer chunk hides it, a finished tool call brings it back) is drawn for
    /// its new revision on return, not left with the cell of what it showed before it left.
    @Test func aRowThatLeavesAndComesBackWhileAwayIsDrawnAgain() async throws {
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        let list = transcript.controller.transcriptList
        transcript.store.apply(.batch([
            .userMessage(text: "run", promptId: "p60", turnId: "t60", attachments: [], at: SmoothChatTests.at),
            .turnStarted(turnId: "t60", at: SmoothChatTests.at),
        ]))
        transcript.controller.scrollTranscript(toTop: false, animated: false)
        await transcript.settle()
        try #require(list.cell(for: "w-t60") != nil, "the working row shows: \(list.visibleRowIDs.suffix(3))")
        let before = list.layout.shownState(of: "w-t60")?.revision
        transcript.window.rootViewController = UIViewController()
        await transcript.settle()
        try #require(list.collectionView.window == nil)
        transcript.store.apply(.update(.agentMessageChunk(text: "Looking.", messageId: "m60")))
        await transcript.settle()
        try #require(!list.shownIDs.contains("w-t60"), "an answer chunk hides the working row")
        transcript.store.apply(.update(.toolCall(ACPToolCall(id: "c60", title: "Read a.swift", kind: .read, status: .completed))))
        await transcript.settle()
        try #require(list.shownIDs.contains("w-t60"), "a finished tool call brings it back")
        transcript.window.rootViewController = transcript.controller
        transcript.controller.view.layoutIfNeeded()
        transcript.controller.scrollTranscript(toTop: false, animated: false)
        await transcript.settle()
        let cell = try #require(list.cell(for: "w-t60"), "the working row shows again")
        let shown = (cell as? ChatNativeRowCell)?.shown ?? (cell as? ChatRowCell)?.shown
        let now = list.layout.shownState(of: "w-t60")?.revision
        #expect(now != before, "the row that came back has a new revision")
        #expect(shown != nil && shown?.revision == now, "the working row's cell draws revision \(String(describing: shown?.revision)), not \(String(describing: now))")
    }

    @Test func anOlderPageAboveAReaderMovesNothingTheyRead() async throws {
        let transcript = try await transcript(turns: 30 ..< 90, earlier: true)
        defer { transcript.window.isHidden = true }
        transcript.controller.scrollTranscript(toContentY: transcript.scroll.contentSize.height / 3, animated: false)
        await transcript.settle()
        let before = try #require(transcript.reading())
        transcript.store.apply(.earlierPage((0 ..< 30).flatMap { SmoothChatTests.turn($0) }, hasEarlier: true))
        await transcript.settle()
        let after = try #require(transcript.controller.transcriptList.cell(for: before.id))
        let moved = (after.frame.minY - transcript.scroll.contentOffset.y) - before.y
        #expect(abs(moved) <= 0.5, "an older page moved the row being read \(moved) pt")
    }

    /// Review of #73142, finding 3: a page that brought no new turns left the older edge at `.loading`
    /// (nothing reloads after it), and PagedList asks for pages only at `.more`: reading ahead stopped.
    @Test func readingAheadGoesOnAfterAPageThatBroughtNothingNew() async throws {
        let transcript = try await transcript(turns: 0 ..< 40, earlier: true)
        defer { transcript.window.isHidden = true }
        transcript.controller.scrollTranscript(toContentY: 0, animated: false)
        await transcript.settle()
        let asked = transcript.source.earlierHistoryRequests
        #expect(asked > 0, "the reader at the oldest row asks for the page before it")
        // A streamed token reloads the list while that page is on its way.
        transcript.store.apply(.batch(SmoothChatTests.turn(40, finished: false)))
        await transcript.settle()
        transcript.store.apply(.earlierPage([], hasEarlier: true))
        await transcript.settle()
        transcript.scroll.contentOffset.y += 1
        await transcript.settle()
        #expect(transcript.source.earlierHistoryRequests > asked, "after an empty page the next scroll step asks again")
    }

    @Test func newTurnsBelowAReaderScrolledUpMoveNothingAndJumpShowsThem() async throws {
        let transcript = try await transcript()
        defer { transcript.window.isHidden = true }
        transcript.controller.scrollTranscript(toContentY: transcript.scroll.contentSize.height / 2, animated: false)
        await transcript.settle()
        #expect(!transcript.surface.following)
        let before = try #require(transcript.reading())
        let reloads = transcript.controller.transcriptList.applies
        transcript.store.apply(.batch((60..<63).flatMap { SmoothChatTests.turn($0) }))
        await transcript.settle()
        #expect(transcript.controller.transcriptList.shownIDs.contains("a-t62"),
                "the new turns reached the list (reloads \(transcript.controller.transcriptList.applies - reloads), store's last \(transcript.store.turns.last?.id ?? "-"), window \(transcript.scroll.window != nil))")
        let after = try #require(transcript.controller.transcriptList.cell(for: before.id))
        let moved = (after.frame.minY - transcript.scroll.contentOffset.y) - before.y
        #expect(abs(moved) <= 0.5, "the row being read moved \(moved) pt")
        // (The Jump control shows no count: what the reader sees is the jump bringing them on screen.)
        let list = transcript.controller.transcriptList
        #expect(!list.visibleRowIDs.contains("a-t62"), "the new turns land below the reader, off screen")
        transcript.controller.scrollTranscript(toTop: false, animated: false)
        await transcript.settle()
        #expect(transcript.surface.following)
        #expect(list.visibleRowIDs.contains("a-t62"), "Jump to latest shows the newest turn: \(list.visibleRowIDs.suffix(3))")
    }

    /// An older page's rows land at their estimates and take their native layouts later (in
    /// pieces, the slower the host the later): the rows above the reader grow then, and the row
    /// being read stays where it is.
    @Test func aRowAboveTheReaderLaidOutLateMovesNothingTheyRead() async throws {
        let transcript = try await transcript(turns: 30 ..< 90, earlier: true)
        defer { transcript.window.isHidden = true }
        let list = transcript.controller.transcriptList
        let layouts = list.lookup.layouts
        transcript.controller.scrollTranscript(toContentY: transcript.scroll.contentSize.height / 3, animated: false)
        await transcript.settle()
        // The older page's rows wait for their off-main layouts, as on a slow host: they land at
        // their estimates, PagedList keeps the reader through that apply, then the layouts land.
        layouts.hold = { _ in true }
        transcript.store.apply(.earlierPage((0 ..< 30).flatMap { SmoothChatTests.turn($0) }, hasEarlier: false))
        await transcript.settle()
        let before = try #require(transcript.reading())
        let readerTop = try #require(list.layout.top(of: before.id))
        let waiting = list.layout.items.filter { !$0.exact && (list.layout.top(of: $0.id) ?? .infinity) < readerTop }
        try #require(layouts.heldCount > 0 && !waiting.isEmpty,
                     "no row above the reader waits for its layout (held \(layouts.heldCount), estimated \(waiting.count))")
        let size = transcript.scroll.contentSize.height
        let applies = list.applies
        layouts.releaseHeld()
        // The transcript's own signal: every held layout landed (`pending` empties when a batch lands).
        for _ in 0 ..< 300 where layouts.pending > 0 { try? await Task.sleep(for: .milliseconds(10)) }
        try #require(layouts.pending == 0, "the held layouts never landed")
        await transcript.settle()
        let grew = transcript.scroll.contentSize.height - size
        try #require(abs(grew) > 1, "the rows laid out kept their estimated heights: the test changes nothing")
        let top = try #require(list.layout.top(of: before.id), "the row being read left the list")
        let moved = abs((top - transcript.scroll.contentOffset.y) - before.y)
        #expect(moved <= 0.5, "rows above the reader taking their real height (\(grew) pt, PagedList applies \(list.applies - applies)) moved the row being read \(moved) pt")
    }

    /// Each older page lands with its native layouts held back, a turn streams below the reader,
    /// and the layouts land while it goes on streaming: the rows above the reader grow after
    /// PagedList's landing apply, and the row being read stays where it is.
    @Test func olderPagesLaidOutLateWhileATurnStreamsBelowMoveNothingTheReaderReads() async throws {
        let transcript = try await transcript(turns: 30 ..< 90, earlier: true)
        defer { transcript.window.isHidden = true }
        let list = transcript.controller.transcriptList
        let layouts = list.lookup.layouts
        transcript.store.apply(.batch(SmoothChatTests.turn(90, finished: false)))
        await transcript.settle()
        transcript.controller.scrollTranscript(toContentY: transcript.scroll.contentSize.height / 3, animated: false)
        await transcript.settle()
        let before = try #require(transcript.reading())
        var log: [String] = []
        func moved(_ step: String) -> CGFloat {
            let y = list.layout.top(of: before.id).map { $0 - transcript.scroll.contentOffset.y } ?? .infinity
            log.append("\(step): readerY=\(String(format: "%.2f", y)) applies=\(list.applies) "
                + "held=\(layouts.heldCount) pending=\(layouts.pending) exact=\(list.layout.items.filter(\.exact).count)/\(list.layout.items.count)")
            return abs(y - before.y)
        }
        func stream(_ tag: String) {
            for n in 0 ..< 10 {
                transcript.store.apply(.update(.agentMessageChunk(text: " token \(tag)-\(n)\n\n- item \(n)", messageId: "m90")))
            }
        }
        var worst: CGFloat = 0
        var heldAny = 0
        for page in 0 ..< 3 {
            layouts.hold = { [weak list] id in list?.lookup.rows[id]?.turnID != "t90" }
            let first = 30 - (page + 1) * 10
            transcript.store.apply(.earlierPage((first ..< first + 10).flatMap { SmoothChatTests.turn($0) }, hasEarlier: page < 2))
            await transcript.settle()
            worst = max(worst, moved("page \(page) landed, layouts held"))
            let readerTop = try #require(list.layout.top(of: before.id), "page \(page): the row being read left the list")
            try #require(list.layout.items.contains { !$0.exact && (list.layout.top(of: $0.id) ?? .infinity) < readerTop },
                         "page \(page): no row above the reader waits for its layout")
            stream("\(page)a")
            await transcript.settle()
            worst = max(worst, moved("page \(page) streamed"))
            heldAny = max(heldAny, layouts.heldCount)
            // Where the row being read sits in the content: only rows above it move it (the stream is below).
            let above = try #require(list.layout.top(of: before.id))
            layouts.releaseHeld()
            stream("\(page)b")
            worst = max(worst, moved("page \(page) released, streamed again"))
            for _ in 0 ..< 300 where layouts.pending > 0 { try? await Task.sleep(for: .milliseconds(10)) }
            try #require(layouts.pending == 0, "page \(page): the held layouts never landed")
            await transcript.settle()
            worst = max(worst, moved("page \(page) layouts landed"))
            let grew = abs(try #require(list.layout.top(of: before.id)) - above)
            try #require(grew > 1, "page \(page): the held rows above the reader kept their estimated heights")
        }
        Attachment.record(log.joined(separator: "\n"), named: "late-layouts-stream-trace.txt")
        try #require(heldAny > 0, "no layout was held: the test changes nothing")
        #expect(worst <= 0.5, "older pages laid out late moved the row being read \(worst) pt\n\(log.joined(separator: "\n"))")
    }

    /// A memory warning while a turn streams below a reader scrolled up (a loaded host's simulator
    /// sends them): the turns above the reader go to disk, the list reads them back as the reader
    /// now sits at the top of what is shown, and the row being read stays through all of it.
    @Test func aMemoryWarningWhileATurnStreamsBelowMovesNothingTheReaderReads() async throws {
        let transcript = try await transcript(turns: 0 ..< 90)
        defer { transcript.window.isHidden = true }
        let list = transcript.controller.transcriptList
        transcript.store.apply(.batch(SmoothChatTests.turn(90, finished: false)))
        await transcript.settle()
        transcript.controller.scrollTranscript(toContentY: transcript.scroll.contentSize.height / 2, animated: false)
        await transcript.settle()
        let before = try #require(transcript.reading())
        var log: [String] = []
        func moved(_ step: String) -> CGFloat {
            let y = list.layout.top(of: before.id).map { $0 - transcript.scroll.contentOffset.y }
            log.append("\(step): readerY=\(y.map { String(format: "%.2f", $0) } ?? "gone") offset=\(String(format: "%.1f", transcript.scroll.contentOffset.y)) "
                + "applies=\(list.applies) layout=\(list.layout.items.count) turns=\(transcript.store.turns.first?.id ?? "-")..\(transcript.store.turns.last?.id ?? "-") "
                + "disk=\(transcript.store.turnsOnDisk) loadingEarlier=\(transcript.store.isLoadingEarlier)")
            return y.map { abs($0 - before.y) } ?? .infinity
        }
        var worst = moved("start")
        for n in 0 ..< 10 {
            transcript.store.apply(.update(.agentMessageChunk(text: " token \(n)\n\n- item \(n)", messageId: "m90")))
        }
        list.relieveMemoryPressure()
        let spilled = transcript.store.turnsOnDisk
        worst = max(worst, moved("memory warning"))
        for n in 10 ..< 20 {
            transcript.store.apply(.update(.agentMessageChunk(text: " token \(n)\n\n- item \(n)", messageId: "m90")))
        }
        await transcript.settle()
        worst = max(worst, moved("streamed"))
        // The store's own signal: the turns on disk came back (the reader reads at the top of the shown turns).
        for _ in 0 ..< 300 where transcript.store.turnsOnDisk > 0 || transcript.store.isLoadingEarlier {
            try? await Task.sleep(for: .milliseconds(10))
            transcript.controller.view.layoutIfNeeded()
            worst = max(worst, moved("reading back"))
        }
        await transcript.settle()
        worst = max(worst, moved("read back"))
        Attachment.record(log.joined(separator: "\n"), named: "memory-warning-trace.txt")
        try #require(spilled > 0, "the memory warning sent no turn to disk: the test changes nothing\n\(log.joined(separator: "\n"))")
        try #require(transcript.store.turnsOnDisk == 0 && !transcript.store.isLoadingEarlier,
                     "the turns on disk never came back\n\(log.joined(separator: "\n"))")
        #expect(worst <= 0.5, "a memory warning while a turn streamed moved the row being read \(worst) pt\n\(log.joined(separator: "\n"))")
    }

    /// Review r2 of #73143, finding 6: an older page lands above a reader scrolled up while a turn
    /// streams below them. The layout's own correction and PagedList's anchor both run then.
    /// Known library miss: 2 of 30 pinned runs on aws-m4pro-7 moved the reader 1.67 pt inside
    /// PagedList's own update (its landing probe), filed to the library as I10-4
    /// (cmuxterm-hq artifacts/infinite-lists/lib-requests/I10-4.md). A red here at 1.67 pt is that one.
    @Test func anOlderPageWhileATurnStreamsBelowMovesNothingTheReaderReads() async throws {
        let transcript = try await transcript(turns: 30 ..< 90, earlier: true)
        defer { transcript.window.isHidden = true }
        let list = transcript.controller.transcriptList
        // Every step is logged (a page landing, the stream appending, each frame's reader position,
        // and what PagedList says it did), pass or fail, so two hosts compare step by step.
        var log: [String] = []
        let probe = PagedListProbe()
        probe.pageLanded = { shift, rows in log.append("  probe pageLanded shift=\(String(format: "%.2f", shift)) rows=\(rows)") }
        probe.landingDetail = { shift, detail in log.append("  probe landingDetail shift=\(String(format: "%.2f", shift)) \(detail)") }
        probe.shiftDetail = { shift, detail in log.append("  probe shiftDetail shift=\(String(format: "%.2f", shift)) \(detail)") }
        list.paged.probe = probe
        func state(_ step: String, _ reading: String? = nil) {
            let y = reading.flatMap { list.layout.top(of: $0) }.map { $0 - transcript.scroll.contentOffset.y }
            log.append("\(step): offset=\(String(format: "%.1f", transcript.scroll.contentOffset.y)) size=\(String(format: "%.1f", transcript.scroll.contentSize.height)) "
                + "readerY=\(y.map { String(format: "%.2f", $0) } ?? "-") applies=\(list.applies) shown=\(list.shownIDs.count) "
                + "layout=\(list.layout.items.count) cv=\(list.collectionView.numberOfItems(inSection: 0)) exact=\(list.layout.items.filter(\.exact).count) "
                + "turns=\(transcript.store.turns.first?.id ?? "-")..\(transcript.store.turns.last?.id ?? "-") loadingEarlier=\(transcript.store.isLoadingEarlier) "
                + "following=\(transcript.surface.following) tracking=\(transcript.scroll.isTracking) decel=\(transcript.scroll.isDecelerating)")
        }
        transcript.store.apply(.batch(SmoothChatTests.turn(90, finished: false)))
        await transcript.settle()
        transcript.controller.scrollTranscript(toContentY: transcript.scroll.contentSize.height / 3, animated: false)
        await transcript.settle()
        let before = try #require(transcript.reading())
        log.append("reader \(before.id) at y=\(String(format: "%.2f", before.y))")
        state("start", before.id)
        var worst: CGFloat = 0
        for page in 0 ..< 3 {
            for n in 0 ..< 20 {
                transcript.store.apply(.update(.agentMessageChunk(text: " token \(page)-\(n)\n\n- item \(n)", messageId: "m90")))
            }
            state("page \(page) streamed", before.id)
            let first = 30 - (page + 1) * 10
            transcript.store.apply(.earlierPage((first ..< first + 10).flatMap { SmoothChatTests.turn($0) }, hasEarlier: page < 2))
            state("page \(page) landed in the store", before.id)
            for frame in 0 ..< 8 {
                try? await Task.sleep(for: .milliseconds(20))
                transcript.controller.view.layoutIfNeeded()
                CATransaction.flush()
                state("page \(page) frame \(frame)", before.id)
            }
            let top = try #require(list.layout.top(of: before.id),
                                   "page \(page): the row being read left the list\n\(log.joined(separator: "\n"))")
            let moved = abs((top - transcript.scroll.contentOffset.y) - before.y)
            worst = max(worst, moved)
        }
        Attachment.record(log.joined(separator: "\n"), named: "stream-prepend-trace.txt")
        #expect(transcript.store.turns.first?.id == "t0")
        #expect(worst <= 0.5, "an older page while a turn streamed moved the row being read \(worst) pt (trace attached)")
    }
}
#endif
