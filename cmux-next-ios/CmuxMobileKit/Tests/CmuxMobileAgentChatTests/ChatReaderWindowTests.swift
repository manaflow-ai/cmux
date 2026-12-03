#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// MEM-CAP for the agent chat transcript (L6, acceptance amendment "MEM-CAP"): a reader who scrolls
/// up through a long chat holds a window of turns around the one they read, not every turn they
/// paged through. Before, scrolling up through 10,000 turns put all 10,000 back in memory: the
/// window only dropped older turns while the reader rested on the newest one.
@MainActor
@Suite(.serialized) struct ChatReaderWindowTests {
    static func store() -> AgentChatStore {
        let store = AgentChatSpillTests.store()
        let directory = FileManager.default.temporaryDirectory.appending(path: "agentspill-newer-\(UUID().uuidString)")
        store.makeNewerSpill = { RowSpill(directory: directory, pageSize: AgentChatStore.spillPageSize, maxRows: 100_000) }
        return store
    }

    /// A chat of `count` ended turns, opened on its newest: the rest wait on disk, as a long chat the
    /// reader rested on keeps them (`ChatTranscriptList.spillIfResting`).
    static func longChat(_ count: Int, replyBytes: Int = 64) -> AgentChatStore {
        let store = store()
        var first = 0
        while first < count {
            let batch = min(500, count - first)
            AgentChatSpillTests.fill(store, count: batch, replyBytes: replyBytes, from: first)
            store.spillOlder(keeping: AgentChatStore.windowKeep)
            first += batch
        }
        return store
    }

    static func index(_ turn: AgentTurn) -> Int { Int(turn.id.dropFirst())! }

    /// The turns in memory are one run with no turn twice or out of order: the window's (shown)
    /// and, behind the newer spill, the newest ones.
    static func expectInOrder(_ store: AgentChatStore, _ step: String) {
        let shown = store.shownTurns.map(index)
        let all = store.turns.map(index)
        #expect(zip(shown, shown.dropFirst()).allSatisfy { $1 == $0 + 1 }, "shown turns out of order \(step)")
        #expect(zip(all, all.dropFirst()).allSatisfy { $1 > $0 }, "turns out of order \(step)")
        if store.showsNewest { #expect(shown == all, "every turn in memory shows \(step)") }
    }

    @Test func scrollingUpTenThousandTurnsHoldsTheCapAndFlatMemory() async {
        let store = Self.longChat(10_000)
        #expect(store.turns.count == AgentChatStore.windowKeep)
        #expect(store.turnsOnDisk == 10_000 - AgentChatStore.windowKeep)
        let startBytes = store.residentBytes()
        var held = store.turns.count
        var bytes: [Int] = []
        var pages = 0
        // The reader scrolls up: they read the oldest turn shown, and the page before it lands.
        while store.turnsOnDisk > 0 {
            let reading = store.shownTurns[0].id
            await store.loadEarlierFromDisk()
            store.keepWindow(around: reading)
            held = max(held, store.turns.count)
            pages += 1
            if pages % 25 == 0 {
                bytes.append(store.residentBytes())
                Self.expectInOrder(store, "at page \(pages)")
            }
        }
        #expect(store.shownTurns.first?.id == "t0", "the reader reached the chat's first turn")
        #expect(held <= AgentChatStore.turnsCap, "turns held \(held) > cap \(AgentChatStore.turnsCap)")
        #expect(store.turnsOnDiskNewer > 9_000, "the turns below the reader went to disk")
        // Flat: what the chat holds at the top is what it held at the bottom, give or take the window.
        let most = bytes.max() ?? 0
        #expect(most <= startBytes * 4, "resident bytes grew from \(startBytes) to \(most)")
        #expect((bytes.last ?? 0) <= (bytes.first ?? 0) * 3 / 2 + 1, "resident bytes kept growing: \(bytes.first ?? 0) to \(bytes.last ?? 0)")
        Self.expectInOrder(store, "at the top")
        let upHeld = held

        // And back down: the turns below come back in order, and the window still holds.
        held = 0
        while !store.showsNewest {
            let reading = store.shownTurns[store.shownTurns.count - 1].id
            await store.loadNewerNow()
            store.keepWindow(around: reading)
            held = max(held, store.turns.count)
        }
        #expect(held <= AgentChatStore.turnsCap, "turns held \(held) > cap scrolling down")
        #expect(store.turns.last?.id == "t9999")
        #expect(store.turnsOnDiskNewer == 0)
        Self.expectInOrder(store, "back at the newest turn")
        // The numbers for the evidence report (one line, read from the fleet log).
        Attachment.record("MEMCAP chat turns=10000 pages=\(pages) heldUp=\(upHeld) heldDown=\(held) cap=\(AgentChatStore.turnsCap) startBytes=\(startBytes) bytes=\(bytes.map(String.init).joined(separator: ","))", named: "memcap-chat.txt")
    }

    @Test func jumpToLatestShowsTheNewestTurnsAndScrollingUpReadsEveryTurnInOrder() async {
        let store = Self.longChat(1_000)
        // Up to about the middle.
        while (store.shownTurns.first.map(Self.index) ?? 0) > 500 {
            let reading = store.shownTurns[0].id
            await store.loadEarlierFromDisk()
            store.keepWindow(around: reading)
        }
        #expect(!store.showsNewest)
        #expect(store.turns.last?.id == "t999", "the newest turns stay in memory behind the window")
        #expect(store.shownTurns.last.map(Self.index).map { $0 < 900 } == true)

        await store.showNewestNow()
        #expect(store.showsNewest)
        #expect(store.shownTurns.last?.id == "t999")
        #expect(store.turnsOnDiskNewer == 0)
        #expect(store.turns.count <= AgentChatStore.windowKeep)
        // Scrolling up from the newest turn reads every turn back, newest first, none twice or lost.
        var seen = store.turns.map(Self.index)
        while store.turnsOnDisk > 0 {
            let reading = store.shownTurns[0].id
            let first = Self.index(store.turns[0])
            await store.loadEarlierFromDisk()
            store.keepWindow(around: reading)
            let back = store.turns.map(Self.index).filter { $0 < first }
            #expect(back == Array((first - back.count)..<first), "a page came back out of order: \(back)")
            seen += back
        }
        #expect(Set(seen) == Set(0..<1_000), "every turn came back")
        #expect(seen.count == 1_000, "no turn came back twice")
    }

    @Test func aTurnThatArrivesBehindTheWindowStaysLiveAndCounts() async {
        let store = Self.longChat(600)
        while (store.shownTurns.first.map(Self.index) ?? 0) > 200 {
            let reading = store.shownTurns[0].id
            await store.loadEarlierFromDisk()
            store.keepWindow(around: reading)
        }
        #expect(!store.showsNewest)
        let shown = store.shownTurns
        store.apply(.batch(SmoothChatTests.turn(600, finished: false)))
        #expect(store.isRunning, "the new turn runs")
        #expect(store.turns.last?.id == "t600")
        #expect(store.shownTurns == shown, "the window the reader reads is unchanged")
        #expect(store.arrivedBehindWindow == 1)
        store.apply(.update(.agentMessageChunk(text: " more", messageId: "m600")))
        #expect(store.turns.last?.answerMarkdown.hasSuffix("more") == true, "its stream finds it in memory")
        await store.showNewestNow()
        #expect(store.shownTurns.last?.id == "t600")
        #expect(store.arrivedBehindWindow == 0)
    }

    @Test func aReplayOfTurnsOnTheNewerDiskChangesNothing() async throws {
        let store = Self.longChat(400)
        while (store.shownTurns.first.map(Self.index) ?? 0) > 100 {
            let reading = store.shownTurns[0].id
            await store.loadEarlierFromDisk()
            store.keepWindow(around: reading)
        }
        let turns = store.turns
        #expect(store.turnsOnDiskNewer > 0)
        // A reattach replays the turns on the newer disk (those between the window and the newest).
        let lastShown = Self.index(store.shownTurns[store.shownTurns.count - 1])
        let firstNewest = try #require(store.turns.map(Self.index).first { $0 > lastShown })
        #expect(firstNewest - lastShown - 1 == store.turnsOnDiskNewer)
        AgentChatSpillTests.fill(store, count: firstNewest - lastShown - 1, from: lastShown + 1)
        #expect(store.turns == turns, "a replay of turns on disk added or changed turns in memory")
    }

    @Test func aMemoryWarningUnderAWindowKeepsTheReadersTurnAndTheOrder() async {
        let store = Self.longChat(800)
        while (store.shownTurns.first.map(Self.index) ?? 0) > 300 {
            let reading = store.shownTurns[0].id
            await store.loadEarlierFromDisk()
            store.keepWindow(around: reading)
        }
        let reading = store.shownTurns[10].id
        store.spillOlder(keeping: AgentChatStore.pressureKeep, protecting: reading)
        #expect(store.shownTurns.first?.id == reading)
        Self.expectInOrder(store, "after a memory warning")
        await store.showNewestNow()
        var seen = store.turns.map(Self.index)
        while store.turnsOnDisk > 0 {
            let first = Self.index(store.turns[0])
            await store.loadEarlierFromDisk()
            seen += store.turns.map(Self.index).filter { $0 < first }
            store.keepWindow(around: store.turns[0].id)
        }
        #expect(Set(seen) == Set(0..<800) && seen.count == 800, "a turn went missing or came back twice")
    }

    /// Scrolls up from the newest turn until the reader reads about turn `turn`.
    static func scrollUp(_ store: AgentChatStore, to turn: Int) async {
        while (store.shownTurns.first.map(index) ?? 0) > turn, store.turnsOnDisk > 0 {
            let reading = store.shownTurns[0].id
            await store.loadEarlierFromDisk()
            store.keepWindow(around: reading)
        }
    }

    /// Every turn, read from the top: the older disk paged back above what is in memory.
    static func readAll(_ store: AgentChatStore) async -> [Int] {
        var seen = store.turns.map(index)
        while store.turnsOnDisk > 0 {
            let first = index(store.turns[0])
            await store.loadEarlierFromDisk()
            seen = store.turns.map(index).filter { $0 < first } + seen
            store.keepWindow(around: store.turns[0].id)
        }
        return seen
    }

    @Test func jumpToLatestDuringANewerPageLoadReadsEveryTurnOnce() async {
        // Review of #73491: a newer page on its way and the jump's move both popped the newer disk,
        // so a page went to memory below the window after the jump, or twice.
        let store = Self.longChat(1_000)
        await Self.scrollUp(store, to: 300)
        #expect(store.turnsOnDiskNewer > 100)
        // The list asks for newer pages while the jump waits for the one on its way: every load
        // that starts before the jump moves the newer disk must land first.
        store.loadNewer()
        let jump = Task { @MainActor in await store.showNewest() }
        var asks = 0
        while store.newerDrain == nil, !store.showsNewest || store.isLoadingNewer, asks < 200 {
            await Task.yield()
            store.loadNewer()
            asks += 1
        }
        #expect(await jump.value)
        await store.showNewestNow()
        #expect(store.showsNewest)
        #expect(store.turnsOnDiskNewer == 0)
        Self.expectInOrder(store, "after the jump")
        let seen = await Self.readAll(store)
        #expect(seen == Array(0..<1_000), "a turn went missing, came back twice or out of order")
    }

    @Test func turnsArrivingBehindAWindowPastTheKeepGoToDiskInOrder() async {
        // Review of #73491: a queue that runs while the reader reads history grew the newest turns
        // behind the window without bound.
        let store = Self.longChat(600)
        await Self.scrollUp(store, to: 200)
        #expect(!store.showsNewest)
        var held = store.turns.count
        for first in stride(from: 600, to: 1_600, by: 10) {
            AgentChatSpillTests.fill(store, count: 10, from: first)
            held = max(held, store.turns.count)
        }
        #expect(held <= AgentChatStore.turnsCap, "turns held \(held) > cap while turns arrived behind the window")
        #expect(store.turns.last?.id == "t1599")
        #expect(store.arrivedBehindWindow == 1_000)
        Self.expectInOrder(store, "after the arrivals")
        // Scrolling down reads every turn below the window once, in order.
        var read = store.shownTurns.map(Self.index)
        while !store.showsNewest {
            let reading = store.shownTurns[store.shownTurns.count - 1].id
            await store.loadNewerNow()
            let last = read.last ?? 0
            read += store.shownTurns.map(Self.index).filter { $0 > last }
            store.keepWindow(around: reading)
            held = max(held, store.turns.count)
        }
        #expect(held <= AgentChatStore.turnsCap, "turns held \(held) > cap scrolling down")
        let first = read.first ?? 0
        #expect(read == Array(first..<1_600), "scrolling down read the turns out of order or lost one")
        // Unseen until the reader is on the newest turn.
        #expect(store.arrivedBehindWindow == 1_000, "the turns read back are not seen until the reader follows")
        store.newestSeen()
        #expect(store.arrivedBehindWindow == 0)
        // And the jump after more arrivals still reads every turn once.
        await Self.scrollUp(store, to: 900)
        AgentChatSpillTests.fill(store, count: 300, from: 1_600)
        await store.showNewestNow()
        let seen = await Self.readAll(store)
        #expect(seen == Array(0..<1_900), "a turn went missing, came back twice or out of order after the jump")
    }

    @Test func anEditAfterTheWindowForksAfterTheTurnOnTheNewerDisk() async throws {
        // Review of #73491: the turn right after the gap took the window's last shown turn as its
        // predecessor, though the turns between went to the newer disk.
        let store = Self.longChat(600)
        await Self.scrollUp(store, to: 200)
        let gapLast = try #require(store.shownTurns.last)
        let after = try #require(store.turns.first { Self.index($0) > Self.index(gapLast) })
        #expect(Self.index(after) > Self.index(gapLast) + 1, "turns between the window and the newest went to disk")
        let at = try #require(store.turns.firstIndex { $0.id == after.id })
        let predecessor = "t\(Self.index(after) - 1)"
        #expect(store.turnBefore(at)?.id == predecessor, "the edit forks after \(predecessor), not \(gapLast.id)")
        // During the jump's move (the newer disk still on its way under the older one), the first
        // newest turn follows the newest on the newer disk too.
        #expect(await store.showNewest())
        try #require(store.newerDrain != nil, "the move runs after the jump returns")
        #expect(store.turns.first?.id == after.id)
        #expect(store.turnBefore(0)?.id == predecessor, "during the move the edit forks after \(predecessor)")
        await store.showNewestNow()
        #expect(store.turnBefore(0)?.id == predecessor, "after the move the edit forks after \(predecessor)")
    }

    // (A chat runs one turn at a time: the running turn is the newest, so the trim keeps it; what
    // can break is the cap while a queue runs behind the window, and the stream finding its turn.)
    @Test func aTurnRunningAfterAQueueBehindTheWindowStreamsAndTheCapHolds() async throws {
        let store = Self.longChat(600)
        await Self.scrollUp(store, to: 200)
        // A queue runs 300 turns behind the window (the trim moves them to disk as they end), then
        // one that streams: the trim never takes it, and its chunks find it.
        AgentChatSpillTests.fill(store, count: 300, from: 600)
        store.apply(.batch(SmoothChatTests.turn(900, finished: false)))
        for _ in 0 ..< 3 {
            store.apply(.update(.agentMessageChunk(text: " more", messageId: "m900")))
            #expect(store.turns.last?.id == "t900", "the running turn went to disk")
        }
        #expect(store.turns.last?.answerMarkdown.hasSuffix("more") == true, "its stream found it")
        #expect(store.turns.count <= AgentChatStore.turnsCap, "turns held \(store.turns.count) > cap while it ran")
        store.apply(.turnResult(turnId: "t900", status: .completed, errorText: nil, at: Date(timeIntervalSince1970: 1_000_000)))
        AgentChatSpillTests.fill(store, count: 10, from: 901)
        #expect(store.turns.count <= AgentChatStore.turnsCap, "turns held \(store.turns.count) > cap once the turn ended")
        Self.expectInOrder(store, "after the running turn ended")
        await store.showNewestNow()
        #expect(await Self.readAll(store) == Array(0..<911), "a turn went missing, came back twice or out of order")
    }

    // MARK: The list

    @MainActor struct Transcript {
        let controller: ChatTranscriptController
        let store: AgentChatStore
        let surface: AgentChatSurface
        let scroll: UIScrollView
        let window: UIWindow

        /// Frames pass, awaited: the list's reloads and the store's disk reads are main-actor tasks a
        /// run loop spun inside this test's own job never runs.
        func settle(until done: () -> Bool = { false }) async {
            for _ in 0 ..< 50 {
                try? await Task.sleep(for: .milliseconds(20))
                controller.view.layoutIfNeeded()
                CATransaction.flush()
                if done() { return }
            }
        }

        /// The first row under the reader's top edge and its window y.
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

    func transcript(_ store: AgentChatStore) async throws -> Transcript {
        store.nextFrame = nil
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
        let transcript = Transcript(controller: controller, store: store, surface: surface, scroll: scroll, window: window)
        await transcript.settle { scroll.contentSize.height > 2000 }
        return transcript
    }

    @Test func aReaderScrollingUpThroughTheListHoldsTheWindowAndNothingTheyReadMoves() async throws {
        // Turns taller than the read-ahead's share of a screen, so the list keeps the store's own
        // minimum on each side (shorter turns keep every turn within the read-ahead).
        let store = Self.longChat(500, replyBytes: 900)
        let transcript = try await transcript(store)
        defer { transcript.window.isHidden = true }
        var held = store.turns.count
        var worst: CGFloat = 0
        for _ in 0 ..< 200 where store.turnsOnDisk > 0 {
            transcript.controller.scrollTranscript(toContentY: 0, animated: false)
            await transcript.settle()
            guard let before = transcript.reading() else { continue }
            // The page lands and the window trims below, with the reader at rest.
            let onDisk = store.turnsOnDisk
            await transcript.settle { store.turnsOnDisk < onDisk }
            await transcript.settle()
            held = max(held, store.turns.count)
            if let cell = transcript.controller.transcriptList.cell(for: before.id) {
                worst = max(worst, abs((cell.frame.minY - transcript.scroll.contentOffset.y) - before.y))
            }
        }
        #expect(store.turnsOnDisk == 0, "the reader reached the first turn")
        #expect(held <= AgentChatStore.turnsCap, "turns held \(held) > cap")
        #expect(store.turnsOnDiskNewer > 0, "turns below the reader went to disk")
        #expect(!transcript.surface.following, "the bottom of a reader's window is not the newest turn")
        #expect(worst <= 0.5, "a page or a trim moved the row being read \(worst) pt")

        // A turn that lands behind the window counts on the indicator; turns read back from the
        // newer disk as the reader scrolls down do not.
        let list = transcript.controller.transcriptList
        let unseen = list.newest.unseen
        store.apply(.batch(SmoothChatTests.turn(500)))
        await transcript.settle()
        #expect(list.newest.unseen == unseen + 1, "the turn behind the window counts (\(unseen) then \(list.newest.unseen))")
        let newerBefore = store.turnsOnDiskNewer
        transcript.controller.scrollTranscript(toContentY: transcript.scroll.contentSize.height, animated: false)
        await transcript.settle { store.turnsOnDiskNewer < newerBefore }
        await transcript.settle()
        #expect(store.turnsOnDiskNewer < newerBefore, "near the bottom of the window the newer page reads back")
        #expect(list.newest.unseen == unseen + 1, "turns read back from disk counted as new (\(list.newest.unseen))")

        // Jump to latest brings the newest turn on screen.
        transcript.controller.scrollTranscript(toTop: false, animated: false)
        await transcript.settle { store.showsNewest && transcript.surface.following }
        await transcript.settle()
        #expect(store.showsNewest)
        #expect(transcript.surface.following)
        #expect(list.newest.unseen == 0, "back on the newest turn nothing is unseen")
        let turns = list.visibleRowIDs.compactMap { list.row($0)?.turnID }
        #expect(turns.contains("t500"), "the newest turn shows after the jump: \(turns.suffix(3))")
    }
}
#endif
