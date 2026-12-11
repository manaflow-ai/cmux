import CmuxMobileAgentChat
import CmuxMobileTransport
import CmuxSurfaceLatency
import Foundation
import Testing
@testable import CmuxMobileLive

/// The `rpc` latency surface on the acpmux channel (cmux-next-ios/docs/OBSERVABILITY.md).
@Suite(.timeLimit(.minutes(1))) struct SurfaceLatencyAcpmuxTests {
    /// Answers `_acpmux/info` with a result, `_acpmux/sessions` with an error, `session/prompt`
    /// with a result, and never answers anything else.
    final class ScriptedChannel: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 1
        private let lock = NSLock()
        private var queue: [Data] = []
        private var waiter: CheckedContinuation<Data?, Never>?
        private var ended = false
        private var sent: [String] = []

        /// Whether the connection has written a request for `method`: the event a test waits on before it
        /// cancels, closes or ends under that request.
        func hasSent(_ method: String) -> Bool { lock.withLock { sent.contains(method) } }

        func send(_ data: Data) async throws {
            guard let request = try? JSONDecoder().decode(JSONValue.self, from: data), let id = request["id"],
                  let method = request["method"]?.stringValue else { return }
            lock.withLock { sent.append(method) }
            switch method {
            case "_acpmux/info", "session/prompt":
                push(.object(["jsonrpc": .string("2.0"), "id": id, "result": .string("ok")]))
            case "_acpmux/sessions":
                push(.object(["jsonrpc": .string("2.0"), "id": id, "error": .object(["code": .number(-32000), "message": .string("no")])]))
            default:
                break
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
            }
        }

        private func push(_ value: JSONValue) {
            guard let data = try? JSONEncoder().encode(value) else { return }
            let continuation = lock.withLock { () -> CheckedContinuation<Data?, Never>? in
                if let waiter { self.waiter = nil; return waiter }
                queue.append(data)
                return nil
            }
            continuation?.resume(returning: data)
        }

        func end() {
            let continuation = lock.withLock { () -> CheckedContinuation<Data?, Never>? in
                ended = true
                defer { waiter = nil }
                return waiter
            }
            continuation?.resume(returning: nil)
        }

        func close(code: String, reason: String) async { end() }
    }

    @Test func anAnswerIsOneOkSampleNamedByItsMethod() async throws {
        let sink = LatencyTestSink()
        let connection = AcpmuxConnection(channel: ScriptedChannel(), latency: sink.reporter)
        _ = try await connection.request("_acpmux/info", .object([:]), timeout: .seconds(2))
        #expect(sink.samples.map(\.surface) == [.rpc])
        #expect(sink.samples.map(\.op) == ["acpmux_info"])
        #expect(sink.samples.map(\.outcome) == [.ok])
        await connection.close()
    }

    @Test func anErrorAnswerIsAFailure() async throws {
        let sink = LatencyTestSink()
        let connection = AcpmuxConnection(channel: ScriptedChannel(), latency: sink.reporter)
        await #expect(throws: AcpmuxConnection.RPCError.self) {
            try await connection.request("_acpmux/sessions", .object([:]), timeout: .seconds(2))
        }
        #expect(sink.samples.map(\.outcome) == [.fail])
        await connection.close()
    }

    @Test func noAnswerBeforeTheDeadlineIsATimeoutAndUnknownMethodsAreOther() async throws {
        let sink = LatencyTestSink()
        let connection = AcpmuxConnection(channel: ScriptedChannel(), latency: sink.reporter)
        await #expect(throws: LinkError.self) {
            try await connection.request("a/method/from/the/future", .null, timeout: .milliseconds(30))
        }
        #expect(sink.samples.map(\.op) == ["other"])
        #expect(sink.samples.map(\.outcome) == [.timeout])
        await connection.close()
    }

    @Test func aPromptIsATurnNotARequestAndIsNotTimed() async throws {
        let sink = LatencyTestSink()
        let connection = AcpmuxConnection(channel: ScriptedChannel(), latency: sink.reporter)
        _ = try await connection.request("session/prompt", .object([:]), timeout: .seconds(2))
        let id = try await connection.submit("session/prompt", .object([:]))
        _ = try await connection.reply(to: id)
        #expect(sink.samples.isEmpty)
        await connection.close()
    }

    @Test func aSubmittedRequestIsTimedFromItsWriteToItsAnswer() async throws {
        let sink = LatencyTestSink()
        let connection = AcpmuxConnection(channel: ScriptedChannel(), latency: sink.reporter)
        let id = try await connection.submit("_acpmux/info", .object([:]))
        _ = try await connection.reply(to: id)
        #expect(sink.samples.map(\.op) == ["acpmux_info"])
        await connection.close()
    }

    @Test func aCancelledRequestAndALocalCloseRecordNothing() async throws {
        let sink = LatencyTestSink()
        let channel = ScriptedChannel()
        let connection = AcpmuxConnection(channel: channel, latency: sink.reporter)
        let cancelled = Task { try await connection.request("_acpmux/watch", .null, timeout: .seconds(30)) }
        try await waitUntil("the watch request on the wire") { channel.hasSent("_acpmux/watch") }
        cancelled.cancel()
        _ = try? await cancelled.value
        let waiting = Task { try await connection.request("_acpmux/events", .null, timeout: .seconds(30)) }
        try await waitUntil("the events request on the wire") { channel.hasSent("_acpmux/events") }
        await connection.close()
        _ = try? await waiting.value
        #expect(sink.samples.isEmpty)
    }

    @Test func aChannelThatEndsUnderARequestFailsIt() async throws {
        let sink = LatencyTestSink()
        let channel = ScriptedChannel()
        let connection = AcpmuxConnection(channel: channel, latency: sink.reporter)
        let waiting = Task { try await connection.request("_acpmux/harnesses", .null, timeout: .seconds(30)) }
        try await waitUntil("the harnesses request on the wire") { channel.hasSent("_acpmux/harnesses") }
        channel.end()
        _ = try? await waiting.value
        #expect(sink.samples.map(\.op) == ["acpmux_harnesses"])
        #expect(sink.samples.map(\.outcome) == [.fail])
    }
}
