import Foundation
import Testing
@testable import CmuxMobileTransport

/// A slow link (a TURN relay on cellular, 2026-12-02): the Mac answered a 1.3 MB
/// `list-workspaces` in 30 ms, but the reply took longer than the fixed 15 s deadline to arrive,
/// every retry queued another 1.3 MB behind it, and the list never went live. A reply still
/// arriving is progress (`requestReceiving`), and a setup's first answers do not wait behind its
/// large last ones (`requestsOrdered(head:)`).
@Suite struct DaemonClientSlowReplyTests {
    @Test(.timeLimit(.minutes(1))) func aLargeReplyStillArrivingOutlivesTheStall() async throws {
        let channel = ManualDaemonChannel()
        let client = DaemonClient(channel: channel, orderedEvents: true)
        let request = Task {
            try await client.requestReceiving("list-workspaces", params: [:], stall: .milliseconds(300), ceiling: .seconds(20))
        }
        let id = try await channel.waitForRequest("list-workspaces")
        let line = Data(#"{"id":"\#(id)","ok":true,"data":{"workspaces":[\#(String(repeating: "{},", count: 200)){}]}}"#.utf8)
            + Data([0x0A])
        // Ten chunks 100 ms apart: one second in all, more than three times the stall.
        let chunk = line.count / 10 + 1
        for start in stride(from: 0, to: line.count, by: chunk) {
            channel.push(line.subdata(in: start..<min(start + chunk, line.count)))
            try await Task.sleep(for: .milliseconds(100))
        }
        let reply = try await request.value
        #expect(reply.data == line.dropLast())
        await client.close()
    }

    @Test(.timeLimit(.minutes(1))) func aReplyThatNeverComesStillFailsAtTheStall() async throws {
        let channel = ManualDaemonChannel()
        let client = DaemonClient(channel: channel, orderedEvents: true)
        let started = ContinuousClock.now
        do {
            _ = try await client.requestReceiving("list-workspaces", params: [:], stall: .milliseconds(200), ceiling: .seconds(20))
            Issue.record("a reply that never came succeeded")
        } catch let error as LinkError {
            #expect(error.code == DaemonClient.replyTimeout)
        }
        #expect(ContinuousClock.now - started < .seconds(10))
        await client.close()
    }

    @Test(.timeLimit(.minutes(1))) func aSplitBatchReturnsItsHeadBeforeTheRest() async throws {
        let channel = ManualDaemonChannel()
        let client = DaemonClient(channel: channel, orderedEvents: true)
        let split = Task {
            await client.requestsOrdered([("identify", [:]), ("list-workspaces", [:]), ("list-personal", [:])],
                                         resources: [], deadline: .seconds(20), head: 2)
        }
        let identify = try await channel.waitForRequest("identify")
        let list = try await channel.waitForRequest("list-workspaces")
        let personal = try await channel.waitForRequest("list-personal")
        channel.push(Data(#"{"id":"\#(identify)","ok":true}"#.utf8 + "\n".utf8))
        channel.push(Data(#"{"id":"\#(list)","ok":true}"#.utf8 + "\n".utf8))
        // `list-personal` is not answered: the head comes back anyway.
        let (head, rest) = await split.value
        #expect(head.count == 2)
        #expect(head.allSatisfy { (try? $0.get()) != nil })
        channel.push(Data(#"{"id":"\#(personal)","ok":true}"#.utf8 + "\n".utf8))
        let tail = await rest.value
        #expect(tail.count == 1)
        #expect((try? tail[0].get()) != nil)
        await client.close()
    }
}

/// A daemon channel the test answers by hand: it records each request's id by command.
final class ManualDaemonChannel: LinkChannel, @unchecked Sendable {
    let id: UInt32 = 1
    private let lock = NSLock()
    private var inbox: [Data] = []
    private var waiter: CheckedContinuation<Data?, Never>?
    private var closed = false
    private var requests: [(cmd: String, id: String)] = []

    func send(_ data: Data) async throws {
        for line in data.split(separator: 0x0A) {
            guard let object = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let id = object["id"] as? String else { continue }
            let cmd = object["cmd"] as? String ?? object["operation"] as? String ?? ""
            lock.withLock { requests.append((cmd, id)) }
        }
    }

    /// The id of the first `cmd` request sent, waiting up to 10 s for it.
    func waitForRequest(_ cmd: String) async throws -> String {
        for _ in 0..<1_000 {
            if let id = lock.withLock({ requests.first { $0.cmd == cmd }?.id }) { return id }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw LinkError(code: "test", message: "\(cmd) was never sent")
    }

    func push(_ data: Data) {
        lock.withLock {
            guard !closed else { return }
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: data)
            } else {
                inbox.append(data)
            }
        }
    }

    func receive() async throws -> Data? {
        await withCheckedContinuation { continuation in
            lock.withLock {
                if !inbox.isEmpty { continuation.resume(returning: inbox.removeFirst()) }
                else if closed { continuation.resume(returning: nil) }
                else { waiter = continuation }
            }
        }
    }

    func close(code: String, reason: String) async {
        lock.withLock {
            closed = true
            waiter?.resume(returning: nil)
            waiter = nil
        }
    }
}
