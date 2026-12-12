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

    /// The Workspaces list over cellular (2026-12-09): a page's reply waited behind a chat's stream
    /// on a relayed link for more than the stall window, the phone gave the bind up and asked again
    /// behind the same queue, and the list never arrived. A link that still answers is carrying
    /// something else first: the reply is waited for.
    @Test(.timeLimit(.minutes(1))) func aStalledReplyOnALinkThatStillAnswersIsWaitedFor() async throws {
        let channel = ManualDaemonChannel()
        let client = DaemonClient(channel: channel, orderedEvents: true)
        await client.setLiveness { true }
        let request = Task {
            try await client.requestReceiving("list-workspaces", params: [:], stall: .milliseconds(200), ceiling: .seconds(20))
        }
        let id = try await channel.waitForRequest("list-workspaces")
        // Nothing for two and a half stall windows, then the reply.
        try await Task.sleep(for: .milliseconds(500))
        let line = Data(#"{"id":"\#(id)","ok":true,"data":{"workspaces":[]}}"#.utf8)
        channel.push(line + Data([0x0A]))
        let reply = try await request.value
        #expect(reply.data == line)
        #expect(await client.stallsOutlived >= 1)
        await client.close()
    }

    /// A link that is silent too fails the request at the stall, as before.
    @Test(.timeLimit(.minutes(1))) func aStalledReplyOnASilentLinkFailsAtTheStall() async throws {
        let channel = ManualDaemonChannel()
        let client = DaemonClient(channel: channel, orderedEvents: true)
        await client.setLiveness { false }
        let started = ContinuousClock.now
        do {
            _ = try await client.requestReceiving("list-workspaces", params: [:], stall: .milliseconds(200), ceiling: .seconds(20))
            Issue.record("a reply that never came succeeded")
        } catch let error as LinkError {
            #expect(error.code == DaemonClient.replyTimeout)
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(await client.stallsOutlived == 0)
        await client.close()
    }

    /// A reply that never comes on a link that answers (a daemon that is stuck) still fails: after
    /// four stall windows without a byte, well before the ceiling.
    @Test(.timeLimit(.minutes(1))) func aReplyThatNeverComesOnALiveLinkFailsAfterFourWindows() async throws {
        let channel = ManualDaemonChannel()
        let client = DaemonClient(channel: channel, orderedEvents: true)
        await client.setLiveness { true }
        let started = ContinuousClock.now
        do {
            _ = try await client.requestReceiving("list-workspaces", params: [:], stall: .milliseconds(200), ceiling: .seconds(30))
            Issue.record("a reply that never came succeeded")
        } catch let error as LinkError {
            #expect(error.code == DaemonClient.replyTimeout)
        }
        let took = ContinuousClock.now - started
        #expect(took >= .milliseconds(700))
        #expect(took < .seconds(10))
        #expect(await client.stallsOutlived >= 2)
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

/// A daemon channel the test answers by hand: it records each request's id by command.
/// The timeline names the conversation requests, so a row says which one was large or timed out
/// (2026-12-11: a 2.7 MB `conversation-attachment-read` showed as `other`); the `rpc` catalog
/// every account reports is as it was.
@Suite struct DaemonClientTimelineOpTests {
    @Test func theTimelineNamesConversationRequests() {
        #expect(DaemonClient.timelineOp("other", cmd: "conversation-attachment-read") == "daemon_attachment_read")
        #expect(DaemonClient.timelineOp("other", cmd: "conversation-snapshot") == "daemon_conversation_snapshot")
        #expect(DaemonClient.timelineOp("daemon_conversation_list", cmd: "conversation-list") == "daemon_conversation_list")
        #expect(DaemonClient.timelineOp("other", cmd: "a-future-command") == "other")
        #expect(DaemonClient.timelineOp(nil, cmd: "conversation-snapshot") == nil)
    }
}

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
