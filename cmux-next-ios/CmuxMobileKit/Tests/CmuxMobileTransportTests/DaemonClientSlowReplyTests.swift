import Foundation
import Testing
@testable import CmuxMobileTransport

/// A slow link (a TURN relay on cellular, 2026-12-02): the Mac answered a 1.3 MB
/// `list-workspaces` in 30 ms, but the reply took longer than the fixed 15 s deadline to arrive,
/// every retry queued another 1.3 MB behind it, and the list never went live. A reply still
/// arriving is progress (`requestReceiving`).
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

    /// Review of cmux#76945: a busy Mac sends tree deltas (a spinner's title) several times a second
    /// on the list's channel. Those are events, not the reply: a `list-workspaces` reply that never
    /// comes still fails at the stall, and the channel's reply progress does not move.
    @Test(.timeLimit(.minutes(1))) func eventsDoNotKeepAReplyThatNeverComesAlive() async throws {
        let channel = ManualDaemonChannel()
        let client = DaemonClient(channel: channel, orderedEvents: true)
        let started = ContinuousClock.now
        let request = Task {
            try await client.requestReceiving("list-workspaces", params: [:], stall: .milliseconds(300), ceiling: .seconds(20))
        }
        _ = try await channel.waitForRequest("list-workspaces")
        let events = Task {
            while !Task.isCancelled {
                channel.push(Data(#"{"event":"tree","delta":{"surface":1,"title":"⠋ thinking"}}"#.utf8) + Data([0x0A]))
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { events.cancel() }
        do {
            _ = try await request.value
            Issue.record("a reply that never came succeeded")
        } catch let error as LinkError {
            #expect(error.code == DaemonClient.replyTimeout)
        }
        #expect(ContinuousClock.now - started < .seconds(5), "events kept a reply that never came waiting")
        #expect(await client.replyBytes == 0)
        await client.close()
    }

    /// A reply whose first bytes do not name its request (the daemon may put `data` first) still
    /// counts as progress once it is longer than any event, and outlives the stall.
    @Test(.timeLimit(.minutes(1))) func aLargeReplyWithItsIdLastOutlivesTheStall() async throws {
        let channel = ManualDaemonChannel()
        let client = DaemonClient(channel: channel, orderedEvents: true)
        let request = Task {
            try await client.requestReceiving("list-workspaces", params: [:], stall: .seconds(1), ceiling: .seconds(20))
        }
        let id = try await channel.waitForRequest("list-workspaces")
        let rows = String(repeating: #"{"name":"workspace"},"#, count: DaemonClient.eventSizeBound / 10)
        let line = Data(#"{"data":{"workspaces":[\#(rows){}]},"id":"\#(id)","ok":true}"#.utf8) + Data([0x0A])
        // The first chunk is past the event bound; then thirty more 50 ms apart: 1.5 s in all, past the
        // 1 s stall, while no gap comes near it (a loaded runner has 20x room).
        let first = DaemonClient.eventSizeBound + 1
        channel.push(line.prefix(first))
        let chunk = (line.count - first) / 30 + 1
        for start in stride(from: first, to: line.count, by: chunk) {
            try await Task.sleep(for: .milliseconds(50))
            channel.push(line.subdata(in: start..<min(start + chunk, line.count)))
        }
        let reply = try await request.value
        #expect(reply.data == line.dropLast())
        #expect(await client.replyBytes == UInt64(line.count))
        await client.close()
    }
}

extension DaemonClientSlowReplyTests {
    /// The 2026-12-08 rig (relay at 128 kbit/s): the daemon writes a reply's keys sorted, `data`
    /// before `id`, so a reply under the event bound named no request until its line ended. A 20 KB
    /// reply arriving for longer than the stall must count as it comes and outlive it.
    @Test(.timeLimit(.minutes(1))) func aSmallReplyWithItsIdLastCountsAsItArrives() async throws {
        let channel = ManualDaemonChannel()
        let client = DaemonClient(channel: channel, orderedEvents: true)
        let request = Task {
            try await client.requestReceiving("list-workspaces", params: [:], stall: .seconds(1), ceiling: .seconds(20))
        }
        let id = try await channel.waitForRequest("list-workspaces")
        let rows = String(repeating: #"{"name":"workspace"},"#, count: 1_000)
        let line = Data(#"{"data":{"workspaces":[\#(rows){}]},"id":"\#(id)","ok":true}"#.utf8) + Data([0x0A])
        #expect(line.count < DaemonClient.eventSizeBound)
        // Thirty chunks 50 ms apart: 1.5 s in all, past the 1 s stall, while no gap comes near it.
        let chunk = line.count / 30 + 1
        var mid: UInt64 = 0
        for (index, start) in stride(from: 0, to: line.count, by: chunk).enumerated() {
            channel.push(line.subdata(in: start..<min(start + chunk, line.count)))
            try await Task.sleep(for: .milliseconds(50))
            if index == 10 { mid = await client.replyBytes }
        }
        let reply = try await request.value
        #expect(reply.data == line.dropLast())
        #expect(mid > 0, "the reply counted nothing while it arrived")
        #expect(await client.replyBytes == UInt64(line.count))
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
