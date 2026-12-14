import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The open chat's older pages are read ahead to disk, newest older page first, as the link's
/// lowest class (Aziz, 2026-12-11): never beside the Workspaces list's full read, the chat's own
/// turn or the reader's own scroll, one page at a time, and never a page twice.
@MainActor
@Suite(.timeLimit(.minutes(2))) struct ChatPagePrefetcherTests {
    /// A Mac's log of one chat and a link to it with its own clock: a page takes the round trip
    /// plus its bytes at the link's rate, and a rest moves the clock.
    @MainActor final class Rig {
        /// Records oldest first, with each one's size on the wire.
        var records: [(seq: Int, value: JSONValue, bytes: Int)] = []
        var stamp = 0
        /// `false`: an older Mac, which says no `logStamp`.
        var saysStamp = true
        var conditions = ChatPrefetchConditions()
        /// Every read asked of the Mac, in order.
        var asked: [(before: Int, maxBytes: Int, at: Duration)] = []
        var failing = false
        /// Holds each read until `release()` (nil: answered at once).
        var held: [CheckedContinuation<Void, Never>]?
        var time: Duration = .zero
        var rests = 0
        var rate = 1_000_000.0
        var roundTrip: Duration = .zero
        var onRest: (@MainActor (Rig) -> Void)?
        let directory = FileManager.default.temporaryDirectory.appending(path: "pages-ahead-\(UUID().uuidString)", directoryHint: .isDirectory)
        lazy var cache = AgentChatPageCache(directory: directory, freeBytes: { _ in nil })

        /// `turns` turns of a prompt, an answer of `answerBytes` and a result: seqs from 1.
        init(turns: Int, answerBytes: Int = 600) {
            for turn in 0 ..< turns {
                let seq = turn * 3 + 1
                add(seq, "user_message", ["turnId": .string("t\(turn)"), "text": .string("prompt \(turn)")])
                add(seq + 1, "agent_message_chunk", ["text": .string(String(repeating: "a", count: answerBytes))])
                add(seq + 2, "turn_result", ["turnId": .string("t\(turn)"), "status": .string("completed")])
            }
        }

        private func add(_ seq: Int, _ kind: String, _ msg: [String: JSONValue]) {
            let value = JSONValue.object(["seq": .number(Double(seq)), "kind": .string(kind), "msg": .object(msg)])
            records.append((seq, value, (try? JSONEncoder().encode(value).count) ?? 0))
        }

        var lastSeq: Int { records.last?.seq ?? 0 }
        var chat: ChatPagePrefetcher.Chat {
            .init(key: "acct|mac1|tab", version: ChatPagesVersion(sessionID: "s1", stamp: stamp, shape: "v1"))
        }

        func release() {
            let waiting = held ?? []
            held = nil
            for continuation in waiting { continuation.resume() }
        }

        /// The Mac's `_acpmux/events`: the newest records before `before` within `maxBytes` (one at least).
        func page(before: Int, maxBytes: Int) async throws -> JSONValue {
            asked.append((before, maxBytes, time))
            if held != nil {
                await withCheckedContinuation { waiting in
                    if held == nil { waiting.resume() } else { held?.append(waiting) }
                }
            }
            if failing { throw LinkError(code: "timeout", message: "no reply") }
            var page: [JSONValue] = []
            var bytes = 0
            var index = records.count - 1
            while index >= 0 {
                let record = records[index]
                if record.seq < before {
                    if !page.isEmpty, bytes + record.bytes > maxBytes { break }
                    page.insert(record.value, at: 0)
                    bytes += record.bytes
                }
                index -= 1
            }
            time += roundTrip + .milliseconds(Int(Double(bytes) / rate * 1000))
            var reply: [String: JSONValue] = ["events": .array(page), "hasMore": .bool(index >= 0), "createdAt": .number(1)]
            if saysStamp { reply["logStamp"] = .number(Double(stamp)) }
            return .object(reply)
        }

        /// The read-aheads this rig made: each ends with the rig, so a loop still resting or
        /// reading when its test returns asks nothing of a rig that is gone.
        private var made: [ChatPagePrefetcher] = []

        isolated deinit {
            for ahead in made { ahead.forget() }
        }

        func prefetcher() -> ChatPagePrefetcher {
            let ahead = ChatPagePrefetcher(
                cache: cache, readerBytes: 256 * 1024,
                request: { [weak self] before, maxBytes in
                    guard let self else { throw CancellationError() }
                    return try await self.page(before: before, maxBytes: maxBytes)
                },
                conditions: { [weak self] in self?.conditions ?? ChatPrefetchConditions() },
                rest: { [weak self] duration in
                    if let self {
                        self.time += duration
                        self.rests += 1
                        self.onRest?(self)
                    }
                    await Task.yield()
                },
                now: { [weak self] in self?.time ?? .zero })
            made.append(ahead)
            return ahead
        }

        /// The wire size of each page asked for, in order (the records each ask returned).
        func pageSizes(below anchor: Int) async -> [Int] {
            asked.map { ask in
                var bytes = 0, count = 0
                for record in records.reversed() where record.seq < ask.before {
                    if count > 0, bytes + record.bytes > ask.maxBytes { break }
                    bytes += record.bytes
                    count += 1
                }
                return bytes
            }
        }

        /// Every seq on disk below `anchor`, as a reader walking down reads it.
        func seqsOnDisk(below anchor: Int) async -> [Int] {
            var seqs: [Int] = []
            var cursor = anchor
            while cursor > 0, let page = await cache.read(chat.key, version: chat.version, before: cursor) {
                let these = page.records.compactMap { $0["seq"]?.numberValue.map { Int($0) } }
                seqs.insert(contentsOf: these, at: 0)
                guard page.hasMore, let first = these.first else { break }
                cursor = first
            }
            return seqs
        }
    }

    static func waitUntil(_ done: () -> Bool) async {
        while !done(), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(2)) // test: polls the condition; the suite's time limit bounds it
        }
    }

    // MARK: Every page, bottom to top, once

    @Test func everyOlderPageIsReadNewestFirstDownToTheStart() async {
        let rig = Rig(turns: 400)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        let ahead = rig.prefetcher()
        let anchor = rig.lastSeq - 5
        ahead.readerCame()
        ahead.attached(rig.chat, anchor: anchor, reset: true)
        await Self.waitUntil { ahead.state == .whole }

        let befores = rig.asked.map { $0.before }
        #expect(befores.first == anchor)
        #expect(befores == befores.sorted(by: >), "bottom to top: each page is the one before the last")
        #expect(Set(befores).count == befores.count, "no page is asked for twice")
        #expect(await rig.seqsOnDisk(below: anchor) == Array(1 ..< anchor))
        #expect(ahead.pagesAhead == befores.count)
        // Each page is bounded: it starts small, and none passes the older page's own cap.
        #expect(rig.asked.first?.maxBytes == ChatPrefetchPace.startBytes)
        #expect(rig.asked.allSatisfy { $0.maxBytes <= ChatPrefetchPace.maxBytes })
    }

    /// A link drop mid-way, then a relaunch: the reading goes on from the place it stopped.
    @Test func itGoesOnWhereItStoppedAfterALinkDropAndARelaunch() async {
        // More history than the first three pages hold (64, 128 and 256 KiB), so the link drops mid-way.
        let rig = Rig(turns: 400, answerBytes: 3000)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        let anchor = rig.lastSeq - 5
        let first = rig.prefetcher()
        rig.onRest = { rig in if rig.asked.count >= 3 { rig.failing = true } }
        first.readerCame()
        first.attached(rig.chat, anchor: anchor, reset: true)
        await Self.waitUntil { first.state == .stopped }
        let landed = first.pagesAhead
        #expect(landed >= 3)
        let stoppedAt = rig.asked.last?.before
        #expect(rig.asked.suffix(ChatPagePrefetcher.triesAtOnePlace).allSatisfy { $0.before == stoppedAt })
        // A failed page is asked for again small.
        #expect(rig.asked.last?.maxBytes == ChatPrefetchPace.minBytes)

        // Relaunch: another reader of the same folder, the link back.
        rig.failing = false
        rig.onRest = nil
        let before = rig.asked.count
        let second = ChatPagePrefetcherTests.Rig.relaunched(rig)
        second.readerCame()
        second.attached(rig.chat, anchor: anchor, reset: true)
        await Self.waitUntil { second.state == .whole }
        let again = rig.asked.dropFirst(before).map { $0.before }
        #expect(again.first == stoppedAt, "the first page asked for is the one that failed")
        #expect(again.allSatisfy { $0 <= (stoppedAt ?? 0) }, "nothing on disk is read again")
        #expect(await rig.seqsOnDisk(below: anchor) == Array(1 ..< anchor))
    }

    /// The Mac says its log changed (`logStamp` moved): the pages kept are dropped and read again.
    @Test func aChangedLogIsReadAgain() async {
        let rig = Rig(turns: 120)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        let anchor = rig.lastSeq - 5
        let ahead = rig.prefetcher()
        ahead.readerCame()
        ahead.attached(rig.chat, anchor: anchor, reset: true)
        await Self.waitUntil { ahead.state == .whole }
        let once = rig.asked.count
        let old = rig.chat

        rig.stamp = 7
        ahead.attached(rig.chat, anchor: anchor, reset: false)
        await Self.waitUntil { ahead.state == .whole && rig.asked.count > once }
        #expect(rig.asked[once].before == anchor, "the whole chat is read again from the top")
        #expect(await rig.seqsOnDisk(below: anchor) == Array(1 ..< anchor))
        #expect(await rig.cache.read(old.key, version: old.version, before: anchor) == nil, "pages of the old log are gone")
    }

    /// An attach that names a changed log in the very turn the last page was counted starts the
    /// read again: it used to find the ended loop still counting the disk, start nothing, and
    /// leave the chat `whole` on a log that no longer is (the simulator kit, 2026-12-13:
    /// `aChangedLogIsReadAgain` ran to its time limit twice).
    @Test func aChangedLogSaidAsTheLastPageLandsIsReadAgain() async {
        let rig = Rig(turns: 120)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        let anchor = rig.lastSeq - 5
        let ahead = rig.prefetcher()
        ahead.readerCame()
        ahead.attached(rig.chat, anchor: anchor, reset: true)
        // The first main-actor turn in which the chat is whole, not a poll some time after it.
        while ahead.state != .whole, !Task.isCancelled { await Task.yield() }
        let once = rig.asked.count

        rig.stamp = 7
        ahead.attached(rig.chat, anchor: anchor, reset: false)
        await Self.waitUntil { ahead.state == .whole && rig.asked.count > once }
        #expect(rig.asked.count > once, "the changed log is read")
        #expect(await rig.seqsOnDisk(below: anchor) == Array(1 ..< anchor))
    }

    // MARK: What goes first

    /// Nothing is asked for while the Workspaces list is read in full; it starts when the list is in.
    @Test(arguments: [ChatPrefetchHold.workspacesList, .chatList, .streaming, .lowPower, .lowData, .slowLink, .offline, .switchOff])
    func nothingIsReadWhileSomethingElseGoesFirst(hold: ChatPrefetchHold) async {
        let rig = Rig(turns: 60)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        switch hold {
        case .workspacesList: rig.conditions.workspacesListRead = true
        case .chatList: rig.conditions.chatListRead = true
        case .streaming: rig.conditions.streaming = true
        case .lowPower: rig.conditions.lowPower = true
        case .lowData: rig.conditions.lowData = true
        case .slowLink: rig.conditions.rttP50Millis = 2000
        case .offline: rig.conditions.ready = false
        case .switchOff: rig.conditions.switchOn = false
        case .userRead, .diskFull: break
        }
        let ahead = rig.prefetcher()
        ahead.readerCame()
        ahead.attached(rig.chat, anchor: rig.lastSeq - 5, reset: true)
        await Self.waitUntil { rig.rests >= 20 }
        #expect(rig.asked.isEmpty)
        #expect(ahead.state == .held(hold))

        rig.conditions = ChatPrefetchConditions()
        await Self.waitUntil { ahead.state == .whole }
        #expect(!rig.asked.isEmpty)
    }

    /// A turn that runs but is quiet (a long tool call): pages go, each the smallest, so the first
    /// word after the quiet waits behind 32 KB at most.
    @Test func aQuietRunningTurnGetsOnlyTheSmallestPages() async {
        let rig = Rig(turns: 300)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        rig.conditions.turnRunning = true
        let ahead = rig.prefetcher()
        ahead.readerCame()
        ahead.attached(rig.chat, anchor: rig.lastSeq - 5, reset: true)
        await Self.waitUntil { ahead.state == .whole }
        #expect(rig.asked.count > 4)
        #expect(rig.asked.allSatisfy { $0.maxBytes == ChatPrefetchPace.minBytes })
    }

    /// The reader scrolls to a page that is not on the phone: theirs is asked for at once, at the
    /// reader's size, and nothing is read ahead until it lands.
    @Test func theReadersOwnPageGoesFirst() async throws {
        let rig = Rig(turns: 200)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        let anchor = rig.lastSeq - 5
        let ahead = rig.prefetcher()
        // Held (a turn runs) while the reader asks, so no page is on its way for the reader to join.
        rig.conditions.streaming = true
        ahead.readerCame()
        ahead.attached(rig.chat, anchor: anchor, reset: true)
        await Self.waitUntil { rig.rests >= 2 }
        rig.held = []
        let reader = Task { try await ahead.page(before: anchor) }
        await Self.waitUntil { rig.asked.count == 1 }
        #expect(rig.asked[0].before == anchor)
        #expect(rig.asked[0].maxBytes == 256 * 1024)

        // The turn ends: the read-ahead may go, but the reader's page is still on the wire.
        rig.conditions.streaming = false
        let rested = rig.rests
        await Self.waitUntil { rig.rests >= rested + 20 }
        #expect(rig.asked.count == 1, "one page on the wire: the reader's")
        #expect(ahead.state == .held(.userRead))

        rig.release()
        let reply = try await reader.value
        #expect(reply["events"]?.arrayValue?.isEmpty == false)
        await Self.waitUntil { ahead.state == .whole }
        // The reader's page was kept: the read-ahead went on below it.
        #expect(rig.asked.dropFirst().allSatisfy { $0.before < anchor })
        #expect(ahead.readerFromMac == 1)

        // And the same place again comes off disk, with nothing asked.
        let asked = rig.asked.count
        let again = try await ahead.page(before: anchor)
        #expect(again["events"]?.arrayValue?.isEmpty == false)
        #expect(rig.asked.count == asked)
        #expect(ahead.readerFromDisk == 1)
    }

    /// The reader reaches the page that is on its way for the read-ahead: it is not asked for twice.
    @Test func aPageOnItsWayIsNotAskedForTwice() async throws {
        let rig = Rig(turns: 200)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        let anchor = rig.lastSeq - 5
        let ahead = rig.prefetcher()
        rig.held = []
        ahead.readerCame()
        ahead.attached(rig.chat, anchor: anchor, reset: true)
        await Self.waitUntil { rig.asked.count == 1 }
        let reader = Task { try await ahead.page(before: anchor) }
        await Self.waitUntil { ahead.readerJoinedFlight == 1 }
        #expect(rig.asked.count == 1)
        rig.release()
        let reply = try await reader.value
        #expect(reply["events"]?.arrayValue?.isEmpty == false)
        #expect(rig.asked.filter { $0.before == anchor }.count == 1)
        #expect(ahead.readerFromMac == 0)
    }

    /// Scrolling up through a chat that is whole on disk asks the Mac nothing.
    @Test func aWholeChatScrollsUpOffDisk() async throws {
        let rig = Rig(turns: 300)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        let anchor = rig.lastSeq - 5
        let ahead = rig.prefetcher()
        ahead.readerCame()
        ahead.attached(rig.chat, anchor: anchor, reset: true)
        await Self.waitUntil { ahead.state == .whole }
        let asked = rig.asked.count
        var cursor = anchor
        var seqs: [Int] = []
        while true {
            let reply = try await ahead.page(before: cursor)
            let these = (reply["events"]?.arrayValue ?? []).compactMap { $0["seq"]?.numberValue.map { Int($0) } }
            seqs.insert(contentsOf: these, at: 0)
            guard reply["hasMore"] == .bool(true), let first = these.first else { break }
            cursor = first
        }
        #expect(seqs == Array(1 ..< anchor))
        #expect(rig.asked.count == asked)
    }

    // MARK: Leaving the chat

    /// Leaving the chat finishes the page on its way and asks for no more; on a constrained link
    /// (Low Data Mode) the page on its way is given up.
    @Test(arguments: [false, true]) func leavingTheChatFinishesThePageOnItsWayUnlessTheLinkIsConstrained(constrained: Bool) async {
        let rig = Rig(turns: 200)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        let ahead = rig.prefetcher()
        rig.held = []
        ahead.readerCame()
        ahead.attached(rig.chat, anchor: rig.lastSeq - 5, reset: true)
        await Self.waitUntil { rig.asked.count == 1 }
        if constrained { rig.conditions.lowData = true }
        ahead.readersLeft()
        rig.release()
        await Self.waitUntil { ahead.state == .idle }
        #expect(rig.asked.count == 1, "no page is asked for after the chat closed")
        #expect(await rig.cache.pages(rig.chat.key) == (constrained ? 0 : 1))

        // Opened again: it goes on.
        rig.conditions = ChatPrefetchConditions()
        ahead.readerCame()
        await Self.waitUntil { ahead.state == .whole }
    }

    // MARK: An older Mac

    /// A Mac from before `logStamp`: the chat is never attached here, so the reader's pages come
    /// from the Mac as they always did and nothing is written.
    @Test func anOlderMacIsReadAsBefore() async throws {
        // More than one reader's page (256 KiB) of history, so the page says older records exist.
        let rig = Rig(turns: 100, answerBytes: 6000)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        rig.saysStamp = false
        let ahead = rig.prefetcher()
        ahead.readerCame()
        let anchor = rig.lastSeq - 5
        for _ in 0 ..< 2 {
            let reply = try await ahead.page(before: anchor)
            #expect(reply["hasMore"] == .bool(true))
        }
        #expect(rig.asked.map { $0.before } == [anchor, anchor])
        #expect(rig.asked.allSatisfy { $0.maxBytes == 256 * 1024 })
        #expect(ahead.state == .idle)
        #expect(await rig.cache.bytesOnDisk() == 0)
    }

    // MARK: A long chat on a slow link (a model of the link, not a measurement of one)

    /// 2,000 turns (about 3 KB each) over a link of 1.5 Mbit/s with a 300 ms round trip, on the
    /// rig's own clock. While it is read ahead a turn runs from 20 s to 50 s and the Workspaces
    /// list is read in full from 70 s to 82 s. Prints the bytes, the time and the link's share;
    /// asserts that no page is asked for inside either window, that the page on its way when a
    /// window opens is the only thing a first word or a list can wait behind, and how long that is.
    @Test func aLongChatOnASlowLink() async {
        let rig = Rig(turns: 2000, answerBytes: 2900)
        defer { try? FileManager.default.removeItem(at: rig.directory) }
        rig.rate = 187_500
        rig.roundTrip = .milliseconds(300)
        let turn: ClosedRange<Duration> = .seconds(20) ... .seconds(50)
        let list: ClosedRange<Duration> = .seconds(70) ... .seconds(82)
        rig.onRest = { rig in
            rig.conditions.streaming = turn.contains(rig.time)
            rig.conditions.workspacesListRead = list.contains(rig.time)
        }
        let ahead = rig.prefetcher()
        let anchor = rig.lastSeq - 5
        ahead.readerCame()
        ahead.attached(rig.chat, anchor: anchor, reset: true)
        await Self.waitUntil { ahead.state == .whole }

        #expect(await rig.seqsOnDisk(below: anchor) == Array(1 ..< anchor))
        let total = ChatPrefetchPace.seconds(rig.time)
        // Each page's time on the link: from its ask to the next thing the clock did.
        var onLink = 0.0, longest = 0.0, overlap = 0.0
        let rate = rig.rate, trip = ChatPrefetchPace.seconds(rig.roundTrip)
        let sizes = await rig.pageSizes(below: anchor)
        for (index, ask) in rig.asked.enumerated() {
            let took = trip + Double(sizes[index]) / rate
            onLink += took
            longest = max(longest, took)
            let start = ChatPrefetchPace.seconds(ask.at), end = start + took
            for window in [turn, list] {
                let from = ChatPrefetchPace.seconds(window.lowerBound), to = ChatPrefetchPace.seconds(window.upperBound)
                #expect(!(start > from && start < to), "a page was asked for at \(start) s, inside a window")
                if start <= from, end > from { overlap = max(overlap, end - from) }
            }
        }
        let bytes = ahead.bytesAhead
        print("PAGES_AHEAD_BENCH turns=2000 pages=\(ahead.pagesAhead) bytes=\(bytes) seconds=\(String(format: "%.1f", total)) "
            + "link_share=\(String(format: "%.2f", onLink / total)) longest_page_s=\(String(format: "%.2f", longest)) "
            + "first_word_or_list_waits_at_most_s=\(String(format: "%.2f", overlap)) alone_s=\(String(format: "%.1f", Double(bytes) / rate))")
        #expect(onLink / total <= 0.5, "the read-ahead takes at most half of the link")
        #expect(longest <= 1.5, "no page holds the chat's channel longer than this")
        #expect(overlap <= longest)
    }

    // MARK: The order and the pace

    @Test func theOrderOfWhatGoesFirst() {
        var now = ChatPrefetchConditions()
        #expect(now.hold == nil)
        now.rttMillis = 2000
        #expect(now.hold == .slowLink)
        now.rttP50Millis = 120
        #expect(now.hold == nil, "the median is the link's word, not one late probe")
        now.lowData = true
        #expect(now.hold == .lowData)
        now.lowPower = true
        #expect(now.hold == .lowPower)
        now.streaming = true
        #expect(now.hold == .streaming)
        now.userRead = true
        #expect(now.hold == .userRead)
        now.chatListRead = true
        #expect(now.hold == .chatList)
        now.workspacesListRead = true
        #expect(now.hold == .workspacesList)
        now.ready = false
        #expect(now.hold == .offline)
        now.switchOn = false
        #expect(now.hold == .switchOff)
    }

    @Test func aPageIsSizedToTheLinkAndTheLinkRestsAsLongAsThePageTook() {
        var pace = ChatPrefetchPace()
        #expect(pace.pageBytes == 64 * 1024)
        pace.landed(bytes: 64 * 1024, took: .milliseconds(100))
        #expect(pace.pageBytes == 128 * 1024)
        #expect(pace.rest == .milliseconds(100))
        pace.landed(bytes: 128 * 1024, took: .milliseconds(200))
        pace.landed(bytes: 256 * 1024, took: .milliseconds(250))
        #expect(pace.pageBytes == 256 * 1024, "never past the older page's cap")
        pace.landed(bytes: 256 * 1024, took: .milliseconds(1500))
        #expect(pace.pageBytes == 128 * 1024)
        #expect(pace.rest == .milliseconds(1500), "half the link at most")
        pace.landed(bytes: 128 * 1024, took: .milliseconds(700))
        #expect(pace.pageBytes == 128 * 1024)
        // A slow link: 32 KB in 6 s is under 8 KB/s.
        pace.landed(bytes: 32 * 1024, took: .seconds(6))
        #expect(pace.slowLink)
        #expect(pace.rest == ChatPrefetchPace.slowRest)
        pace.failed()
        #expect(pace.pageBytes == ChatPrefetchPace.minBytes)
        #expect(pace.rest == ChatPrefetchPace.maxRest)
    }
}

extension ChatPagePrefetcherTests.Rig {
    /// Another reader of the same folder and the same Mac, as after a relaunch: a new cache object.
    static func relaunched(_ rig: ChatPagePrefetcherTests.Rig) -> ChatPagePrefetcher {
        rig.cache = AgentChatPageCache(directory: rig.directory, freeBytes: { _ in nil })
        return rig.prefetcher()
    }
}
