import CmuxSurfaceLatency
import Foundation
import Testing
@testable import CmuxMobileTransport

/// The `rpc` and `upload` latency surfaces (cmux-next-ios/docs/OBSERVABILITY.md): timed where a
/// request is registered and where its reply, failure or deadline lands, not at the call sites.
@Suite(.timeLimit(.minutes(1))) struct SurfaceLatencyDaemonTests {
    /// A daemon channel that answers each command line the way `script` says (nil: never answers).
    final class ScriptedChannel: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 1
        private let stream: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.Iterator
        private let script: @Sendable (String) -> String?

        init(_ script: @escaping @Sendable (String) -> String?) {
            self.script = script
            (stream, continuation) = AsyncStream.makeStream()
            iterator = stream.makeAsyncIterator()
        }

        func send(_ data: Data) async throws {
            for line in data.split(separator: 0x0A) {
                guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                      let id = object["id"] as? String else { continue }
                let cmd = (object["cmd"] as? String) ?? (object["operation"] as? String) ?? ""
                if let body = script(cmd) { continuation.yield(Data("{\"id\":\"\(id)\",\(body)}\n".utf8)) }
            }
        }

        func receive() async throws -> Data? { await iterator.next() }
        func end() { continuation.finish() }
        func close(code: String, reason: String) async { continuation.finish() }
    }

    private static func client(_ sink: LatencyTestSink, _ script: @escaping @Sendable (String) -> String?) -> (DaemonClient, ScriptedChannel) {
        let channel = ScriptedChannel(script)
        return (DaemonClient(channel: channel, latency: sink.reporter), channel)
    }

    @Test func aReplyIsOneOkRPCSampleWithTheMethodAsItsOp() async throws {
        let sink = LatencyTestSink()
        let (client, _) = Self.client(sink) { _ in "\"ok\":true" }
        _ = try await client.request("list-workspaces")
        #expect(sink.samples.map(\.surface) == [.rpc])
        #expect(sink.samples.map(\.op) == ["daemon_list_workspaces"])
        #expect(sink.samples.map(\.outcome) == [.ok])
        await client.close()
    }

    @Test func anErrorAnswerIsAFailedRequest() async throws {
        let sink = LatencyTestSink()
        let (client, _) = Self.client(sink) { _ in "\"ok\":false,\"error\":\"no such surface\"" }
        _ = try await client.request("read-screen")
        #expect(sink.samples.map(\.outcome) == [.fail])
        // The error text never reaches the sample.
        #expect(sink.samples.map(\.op) == ["daemon_read_screen"])
        await client.close()
    }

    @Test func aDeadlineIsATimeoutSample() async throws {
        let sink = LatencyTestSink()
        let (client, _) = Self.client(sink) { _ in nil }
        await #expect(throws: LinkError.self) { try await client.request("ping", deadline: .milliseconds(30)) }
        #expect(sink.samples.map(\.outcome) == [.timeout])
        #expect(sink.samples.map(\.op) == ["daemon_ping"])
        await client.close()
    }

    @Test func aMethodNotInTheTableIsOther() async throws {
        let sink = LatencyTestSink()
        let (client, _) = Self.client(sink) { _ in "\"ok\":true" }
        _ = try await client.request("a-future-command-with-/a/path")
        #expect(sink.samples.map(\.op) == ["other"])
        await client.close()
    }

    @Test func aBatchTimesEachOfItsRequests() async throws {
        let sink = LatencyTestSink()
        let (client, _) = Self.client(sink) { cmd in cmd == "identify" ? "\"ok\":true" : nil }
        _ = await client.requests([("identify", [:]), ("subscribe", [:])], deadline: .milliseconds(30))
        #expect(Set(sink.samples.map(\.op)) == ["daemon_identify", "daemon_subscribe"])
        #expect(sink.samples.first { $0.op == "daemon_identify" }?.outcome == .ok)
        #expect(sink.samples.first { $0.op == "daemon_subscribe" }?.outcome == .timeout)
        await client.close()
    }

    @Test func aCancelledRequestAndALocalCloseRecordNothing() async throws {
        let sink = LatencyTestSink()
        let (client, _) = Self.client(sink) { _ in nil }
        let waiting = Task { try await client.request("read-screen", deadline: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(30))
        waiting.cancel()
        _ = try? await waiting.value
        let second = Task { try await client.request("split", deadline: .seconds(30)) }
        try await Task.sleep(for: .milliseconds(30))
        await client.close()
        _ = try? await second.value
        #expect(sink.samples.isEmpty)
    }

    @Test func aPerKeystrokeRequestIsTimedOneInEight() async throws {
        let sink = LatencyTestSink()
        let (client, _) = Self.client(sink) { _ in "\"ok\":true" }
        for _ in 0..<16 {
            let id = try await client.submit("send")
            _ = try await client.reply(to: id)
        }
        #expect(sink.samples.filter { $0.op == "daemon_send" }.count == 2)
        await client.close()
    }

    @Test func noSinkInstalledTimesNothing() async throws {
        let client = DaemonClient(channel: ScriptedChannel { _ in "\"ok\":true" }, latency: SurfaceLatencyReporter())
        _ = try await client.request("identify")
        await client.close()
    }

    @Test func anUploadIsOneUploadSampleWithItsBytes() async throws {
        let sink = LatencyTestSink()
        let link = LinkUploadTests.UploadLink()
        _ = try await LinkUpload.upload(.data(Data(repeating: 1, count: 4_096)), name: "a.png", cwd: nil, over: link, latency: sink.reporter)
        #expect(sink.samples.map(\.surface) == [.upload])
        #expect(sink.samples.map(\.op) == ["attachment"])
        #expect(sink.samples.map(\.outcome) == [.ok])
        #expect(sink.summaryList.first?.latencyNumber("bytes") == 4_096)
    }

    @Test func aRefusedUploadIsAFailureWithNoBytes() async throws {
        let sink = LatencyTestSink()
        let link = LinkUploadTests.UploadLink(refusal: LinkError(code: "offline", message: "The Mac is offline."))
        await #expect(throws: LinkUpload.Failure.self) {
            try await LinkUpload.upload(.data(Data([1])), name: "a.png", cwd: nil, over: link, latency: sink.reporter)
        }
        #expect(sink.samples.map(\.outcome) == [.fail])
        #expect(sink.summaryList.isEmpty)
    }

    @Test func aCancelledUploadRecordsNothing() async throws {
        let sink = LatencyTestSink()
        let link = LinkUploadTests.StalledLink()
        let upload = Task { try await LinkUpload.upload(.data(Data([1, 2, 3])), name: "a.bin", cwd: nil, over: link, latency: sink.reporter) }
        for await _ in link.channel.waits { break }
        upload.cancel()
        _ = try? await upload.value
        #expect(sink.samples.isEmpty)
    }

    @Test func linkErrorsAndContextsMapToTheCatalogsCodes() {
        #expect(LatencyOutcome.of(LinkError(code: "reply_timeout", message: "")) == .timeout)
        #expect(LatencyOutcome.of(LinkError(code: "timeout", message: "")) == .timeout)
        #expect(LatencyOutcome.of(LinkError(code: "closed", message: "")) == .fail)
        #expect(LatencyOutcome.of(CancellationError()) == nil)
        let turn = LatencyContext(reading: LinkReading(transport: "webrtc", path: "turn-tls"))
        #expect(turn.transport == "webrtc" && turn.path == "turn_tls")
        let tailnet = LatencyContext(reading: LinkReading(transport: "tailnet", path: "direct-tailnet"), network: "wifi")
        #expect(tailnet.transport == "tailscale" && tailnet.path == "tailnet" && tailnet.network == "wifi")
        #expect(LatencyContext(reading: LinkReading(transport: "x 10.0.0.1", path: "somewhere")).path == "unknown")
        #expect(LatencyContext(reading: nil).transport == "unknown")
    }
}
