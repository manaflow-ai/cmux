#if os(iOS)
import CmuxMobileModel
import CmuxMobileSupport
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Jump to top with turns before the first one shown still on the Mac. The jump used to go on
/// through each older page as it landed (2026-12-06), then (a chosen route) read the chat's first
/// page from the Mac and held the reader until it came (2026-12-08 to 2026-12-14). Now it goes to the
/// top of the pages the reader has been through: the oldest turn this phone holds, on its disk or in
/// memory, at once (Aziz, 2026-12-15: "jump to top should jump to the top of the highest traversed page
/// (as reflected by the scroll knob and indicator) instead of trying to traverse through all pages
/// forcibly and with delay"). It asks the Mac for nothing, neither the first page nor an older page,
/// and no page is read in above the reader until they scroll themselves.
@MainActor
@Suite(.serialized) struct ChatJumpToTopOlderPageTests {
    final class Paging: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "codex", agentName: "Codex", cwd: "~", workspaceTitle: "w", macName: "m")
        var asks = 0
        var firstPageAsks = 0
        var forwardAsks = 0
        var left = 0
        var readsFirstPage: Bool { true }
        func loadFirstPage() { firstPageAsks += 1 }
        func loadAfterFirstPage() { forwardAsks += 1 }
        func leaveFirstPage() { left += 1 }
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
        func loadEarlierHistory() { asks += 1 }
        /// What was asked for of a turn whose steps are not all read.
        var stepAsks: [MissingSteps] = []
        func loadMissingSteps(turnID: String, _ missing: MissingSteps) { stepAsks.append(missing) }
    }

    @MainActor struct Chat {
        let source: Paging
        let store: AgentChatStore
        let controller: ChatTranscriptController
        let scroll: ChatTranscriptCollectionView
        let window: UIWindow

        func frames(_ count: Int = 1) async {
            for _ in 0 ..< count {
                try? await Task.sleep(for: .milliseconds(16))
                controller.view.layoutIfNeeded()
            }
        }

        /// Points between the reader and the top of the content.
        var fromTop: CGFloat { scroll.contentOffset.y + scroll.adjustedContentInset.top }

        /// Points between the reader and where the list rests at its top (`ChatTranscriptList.topRest`:
        /// the rows' top, with the edge's block above them while older turns are on the Mac).
        var fromTopRest: CGFloat { abs(fromTop - controller.transcriptList.topRest) }

        /// Frames until the content is at least `height` tall (an older page is in the list).
        func until(taller height: CGFloat) async {
            for _ in 0 ..< 400 where scroll.contentSize.height < height { await frames() }
        }

        var following: Bool { controller.surface.following }

        /// Points between the reader and the newest row (what the list draws now).
        var fromBottom: CGFloat {
            scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom - scroll.contentOffset.y
        }

        /// A finger goes down on the transcript, as the scroll view reports one (the bench's own hook).
        func fingerDown() {
            scroll.benchDecelerating = false
            scroll.benchTracking = true
            scroll.delegate?.scrollViewWillBeginDragging?(scroll)
        }

        /// The finger lifts; `decelerating`: the page goes on gliding.
        func fingerUp(decelerating: Bool = false) {
            scroll.benchTracking = false
            scroll.benchDecelerating = decelerating
            scroll.delegate?.scrollViewDidEndDragging?(scroll, willDecelerate: decelerating)
        }

        /// The glide ends.
        func glideEnds() {
            guard scroll.benchDecelerating else { return }
            scroll.benchDecelerating = false
            scroll.delegate?.scrollViewDidEndDecelerating?(scroll)
        }

        /// The reader's own scroll moves the offset by `points` (positive: toward newer rows), a frame at a time.
        func drag(by points: CGFloat, steps: Int = 6) async {
            for _ in 0 ..< steps {
                scroll.contentOffset.y += points / CGFloat(steps)
                await frames()
            }
        }

        /// A running turn after the 60 shown starts streaming.
        func startStreaming() async {
            store.apply(.batch(SmoothChatTests.turn(120, finished: false)))
            await frames(60)
        }

        /// One short paragraph of the streaming answer.
        func stream(_ line: Int) {
            store.receive(.update(.agentMessageChunk(text: "Streamed line \(line).\n\n", messageId: "m120")))
        }
    }

    /// Turns 60 to 119 of a chat whose first 60 are still on the Mac, many screens tall.
    func chat() async throws -> Chat {
        let source = Paging()
        let store = AgentChatStore(source: source)
        store.nextFrame = nil
        store.apply(.earlierHistory(true))
        store.apply(.batch((60..<120).flatMap { SmoothChatTests.turn($0) }))
        let controller = ChatTranscriptController(
            placement: .owned, surface: AgentChatSurface(), store: store,
            empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)), jump: nil
        )
        controller.reducesMotion = { false }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let scroll = try #require(controller.view.subviews.lazy.compactMap { $0 as? ChatTranscriptCollectionView }.first)
        let chat = Chat(source: source, store: store, controller: controller, scroll: scroll, window: window)
        await chat.until(taller: 4000)
        try #require(scroll.contentSize.height >= 4000, "content measured \(scroll.contentSize.height)")
        try? await Task.sleep(for: .seconds(ChatFollowChase.openSeconds + 0.3))
        controller.view.layoutIfNeeded()
        return chat
    }

    /// Frames until `done`.
    func until(_ chat: Chat, _ done: () -> Bool) async {
        for _ in 0 ..< 400 where !done() { await chat.frames() }
    }

    /// The jump to the oldest turn held exists on the list the app runs (`ChatTranscriptList.showOldest`
    /// needs the steady list); a unit test gets it only when it says so: it runs the classic list
    /// (`ChatListEngine.isSteady`) by default. `route`: how it moves (`ChatJumpTop.Route`), which never
    /// changes where it lands.
    ///
    /// The list ignores memory warnings: other suites of the full kit
    /// run post the system's warning, and one landing mid-test spilled the 60 turns to the newest
    /// 20 (`AgentChatStore.pressureKeep`), so the window started at t100 before any jump.
    private func onTheSteadyList(_ route: ChatJumpTop.Route, _ body: () async throws -> Void) async throws {
        try await ChatListEngine.$steadyInThisTest.withValue(true) {
            try await ChatJumpTop.$routeInThisTest.withValue(route) {
                try await ChatListMemoryPressure.$ignoredInThisTest.withValue(true) { try await body() }
            }
        }
    }

    /// The oldest turn held is in memory (t60), the Mac has t0 to t59: the jump lands on t60 and asks
    /// the Mac for nothing, on the default route and on a chosen one.
    @Test(arguments: [ChatJumpTop.Route.pages, .cut])
    func theJumpLandsOnTheOldestTurnInMemoryAndAsksTheMacForNothing(route: ChatJumpTop.Route) async throws {
        try await onTheSteadyList(route) { try await landsOnTheOldestTurnInMemory() }
    }

    private func landsOnTheOldestTurnInMemory() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        try #require(chat.fromTop > 1500, "the reader starts on the newest rows, \(chat.fromTop) pt below the top")
        let asksBefore = chat.source.asks
        chat.controller.scrollTranscript(toTop: true, animated: false)
        await until(chat) { chat.fromTopRest < 2 }
        // A second of rest at the top: the edge's read-ahead would have asked for the page before by now.
        await chat.frames(60)
        #expect(chat.fromTopRest < 2, "the reader is \(chat.fromTop) pt below the top, the list rests at \(chat.controller.transcriptList.topRest)")
        #expect(chat.store.shownTurns.first?.id == "t60", "the oldest turn held is the list's first")
        #expect(chat.store.hasEarlierHistory, "the Mac's older turns are still there, not read")
        #expect(chat.source.firstPageAsks == 0, "the jump asked the Mac for the chat's first page")
        #expect(chat.source.asks == asksBefore, "the jump asked the Mac for an older page")
        #expect(chat.store.turnsSeen == 60)
        #expect(!chat.controller.surface.topHolds, "the jump held the reader for something")

        // The reader's own scroll up from there pages back as from any page.
        chat.fingerDown()
        await chat.drag(by: -40, steps: 4)
        chat.fingerUp()
        await until(chat) { chat.source.asks > asksBefore }
        #expect(chat.source.asks > asksBefore, "the reader's own scroll at the top reads the page before")
    }

    // MARK: The top of the loaded history is never a dead end (T113)

    /// Whether the edge's "Load earlier messages" control is drawn where the reader sees it.
    private func offersLoadEarlier(_ chat: Chat) -> Bool {
        guard let frame = chat.controller.transcriptList.edgeSpinners.loadEarlierFrame else { return false }
        let inset = chat.scroll.adjustedContentInset
        let seen = CGRect(x: 0, y: chat.scroll.contentOffset.y + inset.top, width: chat.scroll.bounds.width,
                          height: chat.scroll.bounds.height - inset.top - inset.bottom)
        return seen.intersects(frame)
    }

    /// Aziz, 2026-12-17: at the top of the only page loaded, an empty block and nothing to load more
    /// with. Jump to top rests there and reads nothing above the reader (2026-12-15), and nothing else
    /// asks: the block above the first turn stayed empty until a drag. Now the block offers
    /// "Load earlier messages", and a tap reads the page before.
    @Test func theTopAfterJumpToTopOffersLoadEarlierAndATapReadsThePageBefore() async throws {
        try await onTheSteadyList(.pages) {
            let chat = try await chat()
            defer { chat.window.isHidden = true }
            let asksBefore = chat.source.asks
            chat.controller.scrollTranscript(toTop: true, animated: false)
            await until(chat) { chat.fromTopRest < 2 }
            await chat.frames(60)
            try #require(chat.source.asks == asksBefore, "the jump read nothing above the reader")
            #expect(chat.store.hasEarlierHistory)
            #expect(offersLoadEarlier(chat), "the top of the loaded history offers nothing: the block above t60 is empty")
            chat.controller.transcriptList.edgeSpinners.tapLoadEarlier()
            await until(chat) { chat.source.asks > asksBefore }
            #expect(chat.source.asks == asksBefore + 1, "the tap read the page before")
            await chat.frames(4)
            #expect(!offersLoadEarlier(chat), "the control stays while the page is read")
            #expect(chat.controller.transcriptList.edgeSpinners.isShowing(.top), "the spinner shows while the Mac reads")
        }
    }

    /// The reader scrolls up to the top and lets go; the page they asked for fails (the source answers
    /// with nothing and older turns still on the Mac). Nothing reads while the list is still: the top
    /// of the list carries "Load earlier messages" in the block above the first row.
    @Test func aFailedPageAtTheTopOffersLoadEarlier() async throws {
        try await onTheSteadyList(.pages) {
            let chat = try await chat()
            defer { chat.window.isHidden = true }
            chat.fingerDown()
            await chat.drag(by: -(chat.scroll.contentOffset.y + chat.scroll.adjustedContentInset.top), steps: 8)
            chat.fingerUp()
            await until(chat) { chat.store.isLoadingEarlier }
            try #require(chat.store.isLoadingEarlier, "the scroll up asked for the page before")
            let asks = chat.source.asks
            chat.store.apply(.earlierPage([], hasEarlier: true))
            await chat.frames(60)
            guard chat.source.asks == asks else { return }  // Asked again on its own: not a dead end either.
            // Above the reader, where the next scroll up reaches it (a scroll there asks again on its own too).
            let list = chat.controller.transcriptList
            let frame = list.edgeSpinners.loadEarlierFrame
            #expect(list.offersLoadEarlier && frame != nil, """
                the failed page left the top with nothing to load more with: offers \(list.offersLoadEarlier) \
                frame \(String(describing: frame)) fromTop \(chat.fromTop) loading \(chat.store.isLoadingEarlier)
                """)
            if let frame, let first = list.layout.items.first, let top = list.layout.top(of: first.id) {
                #expect(frame.maxY <= top, "the control is over the first row: \(frame), rows from \(top)")
            }
            chat.controller.transcriptList.edgeSpinners.tapLoadEarlier()
            await until(chat) { chat.source.asks > asks }
            #expect(chat.source.asks == asks + 1)
        }
    }

    /// The reader paged up through t30 (read from the Mac), and went back to the newest rows: t30 to t59
    /// went to this phone's disk. The jump shows that page off disk, the top of what the reader went
    /// through, and asks the Mac for nothing: t0 to t29 stay there.
    @Test(arguments: [ChatJumpTop.Route.pages, .cut])
    func theJumpLandsOnTheOldestPageOnDiskAndAsksTheMacForNothing(route: ChatJumpTop.Route) async throws {
        try await onTheSteadyList(route) { try await landsOnTheOldestPageOnDisk() }
    }

    private func landsOnTheOldestPageOnDisk() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        let directory = FileManager.default.temporaryDirectory.appending(path: "jumptop-\(UUID().uuidString)")
        chat.store.makeSpill = { RowSpill(directory: directory, pageSize: 20, maxRows: 100_000) }
        chat.store.makeNewerSpill = { RowSpill(directory: directory.appending(path: "newer"), pageSize: 20, maxRows: 100_000) }
        // The page the reader read from the Mac, then their way back down to the newest rows: the window spills.
        chat.store.apply(.earlierPage((30..<60).flatMap { SmoothChatTests.turn($0) }, hasEarlier: true))
        await chat.frames(20)
        try #require(chat.store.turns.first?.id == "t30")
        try #require(chat.store.spillOlder(keeping: 20) > 0)
        await chat.frames(20)
        try #require(chat.store.turnsOnDisk > 0 && chat.store.oldestOnDisk, "t30 went to disk: \(chat.store.turnsOnDisk)")
        let asksBefore = chat.source.asks

        chat.controller.scrollTranscript(toTop: true, animated: false)
        await until(chat) { chat.store.shownTurns.first?.id == "t30" && chat.fromTopRest < 2 && !chat.store.isLoadingNewer }
        await chat.frames(60)
        #expect(chat.store.shownTurns.first?.id == "t30", "the list starts at the oldest turn read: \(chat.store.shownTurns.first?.id ?? "-")")
        #expect(chat.fromTopRest < 2, "the reader is \(chat.fromTop) pt below the top, the list rests at \(chat.controller.transcriptList.topRest)")
        #expect(chat.store.turnsOnDisk == 0, "nothing held is before the reader")
        #expect(chat.store.hasEarlierHistory, "t0 to t29 are still on the Mac")
        #expect(chat.store.turnsSeen == 90, "every turn read is held: \(chat.store.turnsSeen)")
        #expect(chat.source.asks == asksBefore, "the jump asked the Mac for an older page")
        #expect(chat.source.firstPageAsks == 0, "the jump asked the Mac for the chat's first page")
        #expect(!chat.controller.surface.topHolds)

        // Back to the newest row and up again: the same place, still nothing asked of the Mac.
        chat.controller.scrollTranscript(toTop: false, animated: false)
        await until(chat) { chat.following && !chat.store.hasNewerHistory && !chat.store.isLoadingNewer && !chat.store.isLoadingEarlier }
        await chat.frames(20)
        if chat.store.spillOlder(keeping: 20) > 0 { await chat.frames(20) }
        chat.controller.scrollTranscript(toTop: true, animated: false)
        await until(chat) { chat.store.shownTurns.first?.id == "t30" && chat.fromTopRest < 2 && !chat.store.isLoadingNewer }
        await chat.frames(30)
        #expect(chat.store.shownTurns.first?.id == "t30")
        #expect(chat.fromTopRest < 2)
        #expect(chat.source.asks == asksBefore)
        #expect(chat.source.firstPageAsks == 0)
    }

    // MARK: Jump to top asked again and again

    /// Aziz, 2026-12-15: "hitting jump to top in consecutive fashion in chief makes the app hang and crash".
    /// Ten asks a frame or two apart (a status bar tapped again and again), while the first is still moving
    /// the oldest page held off disk and after: an ask while a jump lands joins it, and none piles work on
    /// it. Every ask returns at once, the reader ends on the oldest turn held, every turn read is still held
    /// once, in order, and nothing waits after.
    @Test(arguments: [ChatJumpTop.Route.pages, .swap])
    func jumpToTopAskedAgainAndAgainLandsOnceAndKeepsEveryTurn(route: ChatJumpTop.Route) async throws {
        try await onTheSteadyList(route) { try await asksAgainAndAgain(fromDisk: true) }
    }

    @Test(arguments: [ChatJumpTop.Route.pages, .swap])
    func jumpToTopAskedAgainAndAgainFromTurnsInMemoryLandsOnce(route: ChatJumpTop.Route) async throws {
        try await onTheSteadyList(route) { try await asksAgainAndAgain(fromDisk: false) }
    }

    private func asksAgainAndAgain(fromDisk: Bool) async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        var oldest = "t60"
        if fromDisk {
            let directory = FileManager.default.temporaryDirectory.appending(path: "jumprapid-\(UUID().uuidString)")
            chat.store.makeSpill = { RowSpill(directory: directory, pageSize: 20, maxRows: 100_000) }
            chat.store.makeNewerSpill = { RowSpill(directory: directory.appending(path: "newer"), pageSize: 20, maxRows: 100_000) }
            chat.store.apply(.earlierPage((30..<60).flatMap { SmoothChatTests.turn($0) }, hasEarlier: true))
            await chat.frames(20)
            try #require(chat.store.spillOlder(keeping: 20) > 0)
            await chat.frames(20)
            try #require(chat.store.oldestOnDisk, "t30 went to disk: \(chat.store.turnsOnDisk)")
            oldest = "t30"
        }
        let seen = chat.store.turnsSeen
        let asksBefore = chat.source.asks
        var slowestAskMs = 0.0
        for ask in 0 ..< 10 {
            let began = CACurrentMediaTime()
            chat.controller.scrollTranscript(toTop: true, animated: true)
            slowestAskMs = max(slowestAskMs, (CACurrentMediaTime() - began) * 1000)
            // 16 to 48 ms between asks: inside the first ask's page move and its motion, and after.
            await chat.frames(1 + ask % 3)
        }
        await until(chat) {
            chat.store.shownTurns.first?.id == oldest && chat.fromTopRest < 2 && !chat.store.isLoadingNewer
                && !chat.controller.surface.topHolds && chat.controller.transcriptList.steadyWaitingTurns == 0
        }
        await chat.frames(60)
        let ids = chat.store.turns.map(\.id)
        #expect(chat.store.shownTurns.first?.id == oldest, "the list starts at \(chat.store.shownTurns.first?.id ?? "-"), not \(oldest)")
        #expect(chat.fromTopRest < 2, "the reader is \(chat.fromTop) pt below the top, the list rests at \(chat.controller.transcriptList.topRest)")
        #expect(!chat.controller.surface.topHolds, "a jump still holds the reader")
        #expect(!chat.following, "the chat took up following after the jumps")
        #expect(chat.store.turnsSeen == seen, "turns held went from \(seen) to \(chat.store.turnsSeen)")
        #expect(Set(ids).count == ids.count, "a turn is in memory twice: \(ids)")
        #expect(ids == ids.sorted { Int($0.dropFirst())! < Int($1.dropFirst())! }, "the turns in memory are out of order: \(ids)")
        #expect(chat.source.asks == asksBefore, "the jumps asked the Mac for an older page")
        #expect(slowestAskMs < 100, "an ask held the main thread \(slowestAskMs) ms")
    }

    // MARK: The reader's page: a reader waiting for the older page stays where they are

    /// TestFlight 20261209140028.1 (Aziz, 2026-12-09): "when I scroll up to wait for a new page, it
    /// scrolls back to the very bottom of the chat after loading the new page, very suddenly". The
    /// list puts the older page above the reader and moves the offset by its height inside its own
    /// update, before the controller has the new content height. In a chat whose page is about as tall
    /// as all it has loaded, the new offset read as "within 80 pt of the newest row" against the old
    /// height, the chat took up following, and its next pass put the reader on the newest row.
    @Test func aReaderWaitingAtTheTopStaysThereWhenAPageAsTallAsTheLoadedChatLands() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        // A finger drags to the top of what is loaded and lifts: the reader rests there, not following.
        chat.fingerDown()
        await chat.drag(by: -(chat.scroll.contentOffset.y + chat.scroll.adjustedContentInset.top), steps: 8)
        chat.fingerUp()
        await chat.frames(20)
        try #require(chat.fromTop < 2, "the reader is \(chat.fromTop) pt from the top")
        try #require(!chat.following)
        let height = chat.scroll.contentSize.height
        // Sixty turns before the sixty loaded: a page as tall as everything loaded.
        chat.store.apply(.earlierPage((0..<60).flatMap { SmoothChatTests.turn($0) }, hasEarlier: false))
        await chat.until(taller: height * 1.8)
        await chat.frames(40)
        try #require(chat.scroll.contentSize.height >= height * 1.8, "the page went in: \(height) -> \(chat.scroll.contentSize.height)")
        #expect(!chat.following, "the chat took up following while the reader waits at the top")
        #expect(chat.fromBottom > 1500, "the reader was put \(chat.fromBottom) pt from the newest row")
    }

    /// The same wait, pulled past the top with the page still gliding (the rubber band).
    @Test func aReaderPulledPastTheTopStaysThereWhenAPageAsTallAsTheLoadedChatLands() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        chat.fingerDown()
        await chat.drag(by: -(chat.scroll.contentOffset.y + chat.scroll.adjustedContentInset.top + 40), steps: 8)
        chat.fingerUp(decelerating: true)
        await chat.frames(10)
        try #require(!chat.following)
        let height = chat.scroll.contentSize.height
        chat.store.apply(.earlierPage((0..<60).flatMap { SmoothChatTests.turn($0) }, hasEarlier: false))
        await chat.until(taller: height * 1.8)
        await chat.frames(40)
        try #require(chat.scroll.contentSize.height >= height * 1.8)
        #expect(!chat.following, "the chat took up following while the reader is pulled past the top")
        #expect(chat.fromBottom > 1500, "the reader was put \(chat.fromBottom) pt from the newest row")
    }

    // MARK: Following still works where the distance is read

    /// A finger nudging on the newest row while a turn streams: each nudge reads whether the reader
    /// is within 80 pt of the newest row, as it is drawn then.
    @Test func aFingerOnTheNewestRowFollowsWhileTheStreamedLineIsWithin80PointsAndNotBeyond() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        await chat.startStreaming()
        try #require(chat.following)
        try #require(abs(chat.fromBottom) < 2, "the reader is \(chat.fromBottom) pt from the newest row")
        chat.fingerDown()
        var checked = (within: 0, beyond: 0)
        for line in 0..<14 {
            chat.stream(line)
            await chat.frames(2)
            chat.scroll.contentOffset.y += 1
            await chat.frames()
            let distance = chat.fromBottom
            guard abs(distance - 80) > 12 else { continue }
            #expect(chat.following == (distance < 80), "\(distance) pt from the newest row, following \(chat.following)")
            if distance < 80 { checked.within += 1 } else { checked.beyond += 1 }
        }
        chat.fingerUp()
        #expect(checked.within >= 1 && checked.beyond >= 1, "the nudges covered both sides of 80 pt: \(checked)")
    }

    /// A reader who scrolled up and drags back down to the streaming newest row, the finger still on
    /// it: within 80 pt of the row as it is drawn now, the chat follows again, and the follow then
    /// carries them with the answer.
    @Test func aReaderDraggingBackDownToTheStreamingNewestRowFollowsAgain() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        await chat.startStreaming()
        chat.fingerDown()
        await chat.drag(by: -2500)
        chat.fingerUp()
        await chat.frames(10)
        try #require(!chat.following)
        try #require(chat.fromBottom > 2000)
        chat.fingerDown()
        var line = 0
        for _ in 0..<60 where chat.fromBottom > 100 {
            chat.stream(line); line += 1
            chat.scroll.contentOffset.y += min(200, chat.fromBottom - 40)
            await chat.frames()
        }
        try #require(chat.fromBottom < 80, "the reader is \(chat.fromBottom) pt from the newest row")
        #expect(chat.following, "within 80 pt of the newest row with a finger down: following")
        chat.fingerUp()
        for i in 0..<5 { chat.stream(line + i); await chat.frames(4) }
        await chat.frames(60)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "the follow carries the reader with the answer: \(chat.fromBottom) pt from the newest row")
    }

    /// The same, arriving as a fling (the glide, no finger).
    @Test func aFlingArrivingAtTheStreamingNewestRowFollowsAgain() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        await chat.startStreaming()
        chat.fingerDown()
        await chat.drag(by: -2500)
        chat.fingerUp()
        await chat.frames(10)
        try #require(!chat.following)
        chat.fingerDown()
        chat.fingerUp(decelerating: true)
        var line = 0
        for _ in 0..<60 where chat.fromBottom > 100 {
            chat.stream(line); line += 1
            chat.scroll.contentOffset.y += min(300, chat.fromBottom - 40)
            await chat.frames()
        }
        try #require(chat.fromBottom < 80, "the glide is \(chat.fromBottom) pt from the newest row")
        #expect(chat.following, "gliding to within 80 pt of the newest row: following")
        chat.glideEnds()
        for i in 0..<5 { chat.stream(line + i); await chat.frames(4) }
        await chat.frames(60)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "the follow carries the reader with the answer: \(chat.fromBottom) pt from the newest row")
    }

    /// Sending: a reader on the newest row stays on it as the turn comes in, and a reader scrolled up is
    /// brought to it (Jump to bottom's motion).
    @Test func sendingLandsAtTheBottomFromTheNewestRowAndFromScrolledUp() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        // On the newest row.
        chat.store.apply(.batch(SmoothChatTests.turn(120, finished: false)))
        chat.controller.surface.sentPrompt()
        await chat.frames(60)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "from the newest row the new turn is \(chat.fromBottom) pt away")
        // Scrolled up a long way, then a prompt is sent.
        chat.fingerDown()
        await chat.drag(by: -3000)
        chat.fingerUp()
        await chat.frames(10)
        try #require(!chat.following)
        try #require(chat.fromBottom > 2500)
        chat.store.apply(.batch(SmoothChatTests.turn(121, finished: false)))
        chat.controller.surface.sentPrompt()
        await chat.frames(120)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "from scrolled up the new turn is \(chat.fromBottom) pt away")
    }

    /// Jump to bottom lands, from the middle, and from the top with an older page in flight.
    @Test func jumpToBottomLandsFromTheMiddleAndFromTheTopWithAPageInFlight() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        chat.fingerDown()
        await chat.drag(by: -2800)
        chat.fingerUp()
        await chat.frames(10)
        try #require(chat.fromBottom > 2500)
        chat.controller.scrollTranscript(toTop: false, animated: true)
        await chat.frames(120)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "from the middle: \(chat.fromBottom) pt from the newest row")
        // From the top of what is loaded, the page before it landing while the jump runs.
        chat.fingerDown()
        await chat.drag(by: -(chat.scroll.contentOffset.y + chat.scroll.adjustedContentInset.top), steps: 8)
        chat.fingerUp()
        await chat.frames(10)
        try #require(!chat.following)
        chat.controller.scrollTranscript(toTop: false, animated: true)
        chat.store.apply(.earlierPage((0..<60).flatMap { SmoothChatTests.turn($0) }, hasEarlier: false))
        await chat.frames(160)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "from the top: \(chat.fromBottom) pt from the newest row")
    }

    /// The list's width changes while the reader scrolls (a rotation, a fold): the read of the distance
    /// prepares the layout at the new width, and it takes nobody to the newest row nor leaves it.
    @Test func aWidthChangeWhileScrollingKeepsTheReaderWhereTheyAre() async throws {
        let chat = try await chat()
        defer { chat.window.isHidden = true }
        // A reader in the middle, finger down, the width changes under their scroll.
        chat.fingerDown()
        await chat.drag(by: -2000)
        let before = chat.fromBottom
        chat.window.frame = CGRect(x: 0, y: 0, width: 874, height: 402)
        chat.controller.view.layoutIfNeeded()
        await chat.drag(by: -400, steps: 8)
        chat.fingerUp()
        await chat.frames(20)
        #expect(!chat.following, "scrolled up (\(before) pt from the newest row) and now following in landscape")
        #expect(chat.fromBottom > 300, "the reader is \(chat.fromBottom) pt from the newest row after the rotation")
        chat.window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        chat.controller.view.layoutIfNeeded()
        await chat.frames(20)
        #expect(!chat.following, "following again after the rotation back")
        #expect(chat.fromBottom > 300, "the reader is \(chat.fromBottom) pt from the newest row after the rotation back")
        // The reader on the newest row stays on it through the same change, and follows the answer after it.
        chat.controller.scrollTranscript(toTop: false, animated: false)
        await chat.frames(20)
        try #require(chat.following)
        chat.window.frame = CGRect(x: 0, y: 0, width: 874, height: 402)
        chat.controller.view.layoutIfNeeded()
        await chat.frames(30)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "on the newest row: \(chat.fromBottom) pt away in landscape")
        chat.store.apply(.batch(SmoothChatTests.turn(120, finished: false)))
        await chat.frames(60)
        #expect(chat.following)
        #expect(abs(chat.fromBottom) < 2, "on the newest row with a new turn: \(chat.fromBottom) pt away")
    }
}
#endif
