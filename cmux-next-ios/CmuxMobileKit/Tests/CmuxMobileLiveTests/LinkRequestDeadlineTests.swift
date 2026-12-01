import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

@Suite(.timeLimit(.minutes(1))) struct LinkRequestDeadlineTests {
    static func pairing() -> LinkPairing {
        let keys = PhoneKeys(userID: "u1", service: "test.deadline.\(UUID())", store: MemorySecretStore(), enclave: false)
        return LinkPairing(keys: keys, phoneID: MacPinTests.phone, name: "iPhone", pins: MacPins(file: nil))
    }

    static func pairing<C: Clock<Duration>>(clock: C) -> LinkPairing {
        let keys = PhoneKeys(userID: "u1", service: "test.deadline.\(UUID())", store: MemorySecretStore(), enclave: false)
        return LinkPairing(keys: keys, phoneID: MacPinTests.phone, name: "iPhone", pins: MacPins(file: nil), push: nil, clock: clock)
    }

    @Test func aMissingPairingChallengeTimesOutAndClosesItsChannel() async throws {
        var pairing = Self.pairing()
        pairing.handshakeTimeout = .milliseconds(20)
        let channel = DeadlineChannel()
        let result = await pairing.finish(.success(opened(channel)), macID: "test-mac") {}
        guard case .refused(let error) = result else { Issue.record("Pairing unexpectedly succeeded"); return }
        #expect(error.code == "reply_timeout")
        var closes = channel.closes.makeAsyncIterator()
        _ = await closes.next()
        #expect(channel.closed)
    }

    @Test func approvalCanFinishAfterTheHandshakeDeadline() async throws {
        let clock = LinkTestClock()
        var pairing = Self.pairing(clock: clock)
        // Leave enough room for the first frame to be scheduled while still
        // proving that approval has its own budget after the handshake expires.
        pairing.handshakeTimeout = .seconds(1)
        pairing.approvalTimeout = .seconds(10)
        let channel = DeadlineChannel()
        channel.push(Data(#"{"pending":true}"#.utf8))
        let waiting = AsyncStream<Void>.makeStream()
        let task = Task {
            await pairing.finish(.success(opened(channel)), macID: "test-mac") {
                // Move past the handshake deadline before the next exchange starts.
                clock.advance(by: .milliseconds(1100))
                waiting.continuation.yield(())
            }
        }
        var notices = waiting.stream.makeAsyncIterator()
        _ = await notices.next()
        channel.push(Data(#"{"ok":true}"#.utf8))
        #expect(await task.value == .paired(macDevice: "test-mac"))
        waiting.continuation.finish()
    }

    @Test func aMissingApprovalHasAVisibleTimeout() async throws {
        var pairing = Self.pairing()
        pairing.approvalTimeout = .milliseconds(20)
        let channel = DeadlineChannel()
        channel.push(Data(#"{"pending":true}"#.utf8))
        let result = await pairing.finish(.success(opened(channel)), macID: "test-mac") {}
        guard case .refused(let error) = result else { Issue.record("Pairing unexpectedly succeeded"); return }
        #expect(error.code == "timeout")
    }

    @Test func cancellingPairingClosesItsWaitingReceive() async throws {
        let pairing = Self.pairing()
        let channel = DeadlineChannel()
        let task = Task { await pairing.finish(.success(opened(channel)), macID: "test-mac") {} }
        var reads = channel.reads.makeAsyncIterator()
        _ = await reads.next()
        task.cancel()
        guard case .refused = await task.value else { Issue.record("Cancelled pairing succeeded"); return }
        var closes = channel.closes.makeAsyncIterator()
        _ = await closes.next()
        #expect(channel.closed)
    }

    @Test func eagerWorkspaceSetupWaitsForAuthorizationWithoutAnotherWrite() async throws {
        let channel = DeadlineChannel()
        let prepared = await WorkspaceSync.prepare(channel, deviceID: "phone", deviceName: "iPhone",
                                                   authorizationTimeout: .seconds(1), replyTimeout: .milliseconds(10))
        var writes = channel.sent.makeAsyncIterator()
        let batch = try #require(await writes.next())
        // The normal response budget passes while the Mac's Allow prompt is open.
        try await Task.sleep(for: .milliseconds(30))
        var replies = Data()
        for line in batch.split(separator: 0x0A) {
            let request = try JSONDecoder().decode(JSONValue.self, from: Data(line))
            let id = try #require(request["id"])
            replies.append(try JSONEncoder().encode(JSONValue.object(["id": id, "ok": .bool(true)])))
            replies.append(0x0A)
        }
        channel.push(replies)
        let results = await prepared.replies.value
        #expect(results.count == 8, "six setup requests, the sidebar layout (#51114) and the sidebar document (#68879)")
        for result in results { _ = try result.get() }
        await prepared.client.close()
        #expect(await writes.next() == nil)
    }

    @Test func eagerWorkspaceSetupStillExpiresWhenAuthorizationNeverCompletes() async throws {
        let channel = DeadlineChannel()
        let prepared = await WorkspaceSync.prepare(channel, deviceID: "phone", deviceName: "iPhone",
                                                   authorizationTimeout: .milliseconds(10), replyTimeout: .milliseconds(10))
        let results = await prepared.replies.value
        #expect(results.count == 8, "six setup requests, the sidebar layout (#51114) and the sidebar document (#68879)")
        for result in results {
            guard case .failure(let error) = result else { Issue.record("Unanswered setup succeeded"); continue }
            #expect((error as? LinkError)?.code == "reply_timeout")
        }
        await prepared.client.close()
    }

    private func opened(_ channel: DeadlineChannel) -> LinkPairing.Opened {
        .init(channel: channel, identity: "04aa", approval: "04bb", macNonce: "test-nonce")
    }
}

/// Its receive deliberately ignores Task cancellation; only close releases it.
private final class DeadlineChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let lock = NSLock()
    private var queue: [Data] = []
    private var waiter: CheckedContinuation<Data?, Never>?
    private var ended = false
    private let sendEvents = AsyncStream<Data>.makeStream()
    private let readEvents = AsyncStream<Void>.makeStream()
    private let closeEvents = AsyncStream<Void>.makeStream()
    var sent: AsyncStream<Data> { sendEvents.stream }
    var reads: AsyncStream<Void> { readEvents.stream }
    var closes: AsyncStream<Void> { closeEvents.stream }
    var closed: Bool { lock.withLock { ended } }

    private let observed: LinkWrite?

    init(observed: LinkWrite? = nil) { self.observed = observed }

    func observedWrite(_ data: Data) -> LinkWrite {
        observed ?? LinkWrite(send: { try await self.send(data) })
    }

    func send(_ data: Data) async throws {
        sendEvents.continuation.yield(data)
        if let request = try? JSONDecoder().decode(JSONValue.self, from: data),
           request["method"] == .string("answer"), let id = request["id"] {
            push(try JSONEncoder().encode(JSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": .string("ok")])))
        }
    }

    func receive() async throws -> Data? {
        await withCheckedContinuation { continuation in
            let immediate: Data?? = lock.withLock {
                if !queue.isEmpty { return .some(queue.removeFirst()) }
                if ended { return .some(nil) }
                waiter = continuation
                return nil
            }
            if let immediate { continuation.resume(returning: immediate) }
            readEvents.continuation.yield(())
        }
    }

    func push(_ data: Data) {
        let continuation = lock.withLock { () -> CheckedContinuation<Data?, Never>? in
            guard !ended else { return nil }
            if let waiter { self.waiter = nil; return waiter }
            queue.append(data)
            return nil
        }
        continuation?.resume(returning: data)
    }

    func close(code: String, reason: String) async {
        let continuation = lock.withLock {
            ended = true
            defer { waiter = nil; queue = [] }
            return waiter
        }
        continuation?.resume(returning: nil)
        closeEvents.continuation.yield(())
        closeEvents.continuation.finish()
        sendEvents.continuation.finish()
        readEvents.continuation.finish()
    }
}
