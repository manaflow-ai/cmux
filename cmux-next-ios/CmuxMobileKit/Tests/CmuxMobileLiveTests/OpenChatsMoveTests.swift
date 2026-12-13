@testable import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The chats' channel that gives the open chats a connection of their own
/// (``OnScreenChats``, cmux-mobile-link `chat_split`) names the chats it left on the wrong
/// connection after each `_cmux/open_chats`. The hub attaches each of those again from its
/// last record, which is what moves it; a chat that is not named is not attached again, and
/// no row of a moved chat is lost or shown twice.
@MainActor
@Suite struct OpenChatsMoveTests {
    /// The fake Mac: every attach it got (chat, `afterSeq`), in order.
    final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var _attaches: [(chat: String, after: Int?)] = []
        private var _told: [[String]] = []
        private var emptyFirstAttach = Set<String>()
        var attaches: [(chat: String, after: Int?)] { lock.withLock { _attaches } }
        var told: [[String]] { lock.withLock { _told } }
        func attached(_ chat: String, _ after: Int?) { lock.withLock { _attaches.append((chat, after)) } }
        func tell(_ chats: [String]) { lock.withLock { _told.append(chats) } }
        func attaches(of chat: String) -> [Int?] { attaches.filter { $0.chat == chat }.map(\.after) }

        func makeFirstAttachEmpty(for chats: String...) {
            lock.withLock { emptyFirstAttach.formUnion(chats) }
        }

        func attachResult(for chat: String, after: Int?) -> String {
            let first = attaches(of: chat).count == 1
            let empty = lock.withLock { first && emptyFirstAttach.contains(chat) }
            guard !empty else {
                return #"{"session":{"sessionId":"\#(chat)","status":"idle","pending":[]},"hasMore":false,"lastSeq":0,"events":[]}"#
            }
            if let after, after >= 1 {
                return #"{"session":{"sessionId":"\#(chat)","status":"idle","pending":[]},"hasMore":false,"lastSeq":1,"events":[]}"#
            }
            return #"{"session":{"sessionId":"\#(chat)","status":"idle","pending":[]},"hasMore":false,"lastSeq":1,"events":[{"sessionId":"\#(chat)","seq":1,"at":1,"dir":"mux","kind":"user_message","msg":{"text":"first \#(chat)","promptId":"prompt-\#(chat)","turnId":"turn-\#(chat)"}}]}"#
        }
    }

    /// The split channel as the hub sees it: the mock link's channel, and the chats to move
    /// that the test sets (each handed out once, as the Rust channel does).
    final class SplitChannel: LinkChannel, OnScreenChats, @unchecked Sendable {
        private let inner: any LinkChannel
        private let lock = NSLock()
        private var stranded: [String] = []
        private var _asked = 0
        private var movesOpen = true
        private var moveWaiters: [CheckedContinuation<Void, Never>] = []
        var asked: Int { lock.withLock { _asked } }
        init(_ inner: any LinkChannel) { self.inner = inner }
        var id: UInt32 { inner.id }
        func send(_ data: Data) async throws { try await inner.send(data) }
        func receive() async throws -> Data? { try await inner.receive() }
        func close(code: String, reason: String) async { await inner.close(code: code, reason: reason) }
        func strand(_ chats: [String]) { lock.withLock { stranded = chats } }
        func holdMoves() { lock.withLock { movesOpen = false } }
        func releaseMoves() {
            let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                movesOpen = true
                defer { moveWaiters.removeAll() }
                return moveWaiters
            }
            for waiter in waiters { waiter.resume() }
        }
        func chatsToMove() async -> [String] {
            await withCheckedContinuation { continuation in
                let resume = lock.withLock { () -> Bool in
                    _asked += 1
                    guard !movesOpen else { return true }
                    moveWaiters.append(continuation)
                    return false
                }
                if resume { continuation.resume() }
            }
            return lock.withLock {
                defer { stranded = [] }
                return stranded
            }
        }
    }

    nonisolated static func link(_ mac: Mac) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any]
            let session = params?["sessionId"] as? String ?? "s1"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize": return [reply(#"{"protocolVersion":1}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"s1","name":"One","harness":"fake","cwd":"/tmp/w","status":"idle"},{"sessionId":"s2","name":"Two","harness":"fake","cwd":"/tmp/w","status":"idle"}]}"#)]
            case "_acpmux/attach":
                let after = (params?["afterSeq"] as? NSNumber)?.intValue
                mac.attached(session, after)
                // The first attach may be intentionally empty to prove the first row arrives only after handoff.
                return [reply(mac.attachResult(for: session, after: after))]
            case "_cmux/open_chats":
                mac.tell((params?["sessionIds"] as? [String]) ?? ["?"])
                return [reply("{}")]
            default:
                return [reply("{}")]
            }
        }
    }

    func settle(_ until: () -> Bool) async {
        for _ in 0..<4000 where !until() { await Task.yield() }
    }

    func open(_ hub: AcpmuxHub, _ id: String) async -> AgentChatStore {
        let store = AgentChatStore(source: hub.source(sessionID: id, summary: OpenChatsToldTests.summary(id)))
        await settle { hub.isOpen(id) && !store.turns.isEmpty }
        return store
    }

    @Test func aChatTheChannelNamesIsAttachedAgainFromItsLastRowAndNoOtherIs() async throws {
        let mac = Mac()
        let channel = SplitChannel(try await Self.link(mac).openChannel(service: "acpmux", args: [:]))
        let hub = AcpmuxHub()
        await hub.bind(channel)
        let one = await open(hub, "s1")
        let two = await open(hub, "s2")
        await settle { mac.told.last == ["s1", "s2"] && channel.asked >= 2 }
        let before = (one: mac.attaches(of: "s1").count, two: mac.attaches(of: "s2").count)
        let rows = (one: one.turns.count, two: two.turns.count)
        #expect(before.one >= 1 && before.two >= 1)

        // The channel leaves s1 on the wrong connection; the next hint is what the hub asks after.
        channel.strand(["s1"])
        let asked = channel.asked
        hub.openChatsChanged(again: true)
        await settle { channel.asked > asked && mac.attaches(of: "s1").count > before.one }

        // s1 attached once more, from the row it has (never from the start); s2 not at all.
        let again = mac.attaches(of: "s1").dropFirst(before.one)
        #expect(Array(again) == [1], "\(mac.attaches)")
        #expect(mac.attaches(of: "s2").count == before.two, "\(mac.attaches)")
        // The move shows nothing twice and loses nothing.
        await settle { hub.isOpen("s1") }
        for _ in 0..<300 { await Task.yield() }
        #expect(one.turns.count == rows.one)
        #expect(two.turns.count == rows.two)
        withExtendedLifetime((hub, one, two)) {}
    }

    /// The split negotiation may settle after an open chat's first attach. The first transcript
    /// row must still arrive after the move, and opening another chat must not duplicate or lose
    /// either chat's row while the open-chat set changes.
    @Test func firstTranscriptAfterSplitHandoffSurvivesSwitchingChats() async throws {
        let mac = Mac()
        mac.makeFirstAttachEmpty(for: "s1", "s2")
        let channel = SplitChannel(try await Self.link(mac).openChannel(service: "acpmux", args: [:]))
        channel.holdMoves()
        let hub = AcpmuxHub()
        await hub.bind(channel)

        let one = AgentChatStore(source: hub.source(sessionID: "s1", summary: OpenChatsToldTests.summary("s1")))
        await settle { mac.attaches(of: "s1").count == 1 && channel.asked >= 1 }
        #expect(mac.attaches(of: "s1") == [nil])
        #expect(one.turns.isEmpty)

        // The first attach completed before split negotiation settled. Release the handoff only
        // after proving that no transcript row was made visible on the old connection.
        channel.strand(["s1"])
        channel.releaseMoves()
        await settle { mac.attaches(of: "s1").count == 2 && one.turns.count == 1 }
        #expect(one.turns.map(\.id) == ["turn-s1"])
        #expect(one.turns.map(\.prompt) == ["first s1"])

        // Opening the second chat changes the announced set while its own first row is still
        // pending. It follows the same move and leaves the first chat unchanged.
        channel.strand(["s2"])
        let two = AgentChatStore(source: hub.source(sessionID: "s2", summary: OpenChatsToldTests.summary("s2")))
        await settle { mac.attaches(of: "s2").count == 2 && two.turns.count == 1 }
        #expect(two.turns.map(\.id) == ["turn-s2"])
        #expect(two.turns.map(\.prompt) == ["first s2"])
        #expect(one.turns.map(\.id) == ["turn-s1"])
        #expect(one.turns.count == 1)
        #expect(two.turns.count == 1)
        withExtendedLifetime((hub, one, two)) {}
    }

    /// A channel that names no chat (both on the right connection, or a link without the
    /// lanes): each hint asks once and no chat attaches again.
    @Test func aChannelThatNamesNoChatMovesNone() async throws {
        let mac = Mac()
        let channel = SplitChannel(try await Self.link(mac).openChannel(service: "acpmux", args: [:]))
        let hub = AcpmuxHub()
        await hub.bind(channel)
        let one = await open(hub, "s1")
        await settle { mac.told.last == ["s1"] && channel.asked >= 1 }
        let before = mac.attaches.count
        let asked = channel.asked
        hub.openChatsChanged(again: true)
        await settle { channel.asked > asked }
        for _ in 0..<300 { await Task.yield() }
        #expect(channel.asked > asked)
        #expect(mac.attaches.count == before, "\(mac.attaches)")
        withExtendedLifetime((hub, one)) {}
    }

    /// An ordinary channel (a link or a Mac without the lanes) is never asked and nothing moves.
    @Test func anOrdinaryChannelMovesNone() async throws {
        let mac = Mac()
        let hub = AcpmuxHub()
        await hub.bind(try await Self.link(mac).openChannel(service: "acpmux", args: [:]))
        let one = await open(hub, "s1")
        await settle { mac.told.last == ["s1"] }
        let before = mac.attaches.count
        hub.openChatsChanged(again: true)
        await settle { mac.told.count >= 2 }
        for _ in 0..<300 { await Task.yield() }
        #expect(mac.attaches.count == before, "\(mac.attaches)")
        withExtendedLifetime((hub, one)) {}
    }
}
