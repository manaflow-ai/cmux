@testable import CmuxNextControl
import CmuxNextSettings
import Darwin
import Foundation
import Testing

/// architecture.md 5a: a slow or stuck client only affects itself.
@Suite(.serialized, .timeLimit(.minutes(1))) struct ControlSocketIsolationTests {
    func makeServer(outboxBytes: Int = 8 << 20) throws -> ControlSocketServer {
        let router = ControlRouter(identity: testIdentity(), executor: CountingExecutor(), configuration: .loadTolerant)
        router.snapshots.publish { $0 = .sample() }
        let server = ControlSocketServer(
            configuration: .init(path: temporarySocketPath(), accessMode: .automation, maxOutboxBytesPerConnection: outboxBytes),
            router: router
        )
        try server.start()
        return server
    }

    @Test func pipelinedRequestsBeyondTheInboundCapAreAllAnsweredInOrder() throws {
        let server = try makeServer()
        defer { server.stop() }
        let client = try LineClient(path: server.configuration.path)
        let count = 500
        var batch = ""
        for index in 0..<count {
            batch += JSONValue.object(["id": JSONValue(index), "method": "system.ping"]).compactText + "\n"
        }
        let bytes = Array(batch.utf8)
        var sent = 0
        while sent < bytes.count {
            let written = bytes[sent...].withUnsafeBytes { write(client.descriptor, $0.baseAddress, $0.count) }
            guard written > 0 else { break }
            sent += written
        }
        for index in 0..<count {
            let response = try JSONValue.parse(Data(client.readLine().utf8))
            #expect(response["id"] == JSONValue(index))
        }
    }

    /// One reply longer than the outbox cap could never be sent: the connection closed, and the client read only EOF
    /// (`debug.journal` with `last: 4096` in a busy app, a fleet focus run, 2026-11-30). It is answered with an error
    /// for that request naming the cap, and the connection keeps serving.
    @Test func aReplyLongerThanTheOutboxCapIsAnsweredWithAnErrorNamingTheCap() throws {
        let cap = 64 << 10
        let router = ControlRouter(identity: testIdentity(), executor: CountingExecutor(), configuration: .loadTolerant)
        router.snapshots.publish { $0 = .sample() }
        router.register([.snapshot("test.big") { call in .string(String(repeating: "x", count: call.request.params["bytes"]?.intValue ?? 0)) }])
        let server = ControlSocketServer(
            configuration: .init(path: temporarySocketPath(), accessMode: .automation, maxOutboxBytesPerConnection: cap),
            router: router
        )
        try server.start()
        defer { server.stop() }
        let client = try LineClient(path: server.configuration.path)

        let small = try client.call("test.big", ["bytes": JSONValue(1_000)])
        #expect(small["ok"] == true)
        let big = try client.call("test.big", ["bytes": JSONValue(cap * 2)])
        #expect(big["id"] == "t1")
        #expect(big["ok"] == false)
        #expect(big["error"]?["code"] == "response_too_large")
        #expect(big["error"]?["data"]?["limit"] == JSONValue(cap))
        #expect((big["error"]?["data"]?["bytes"]?.intValue ?? 0) > cap)
        #expect(big["error"]?["message"]?.stringValue?.contains(String(cap)) == true)
        // The same connection still answers.
        #expect(try client.call("system.ping")["ok"] == true)
        #expect(server.connectionCount == 1)
    }

    @Test func aClientThatStopsReadingIsDroppedWithoutSlowingOthers() throws {
        let server = try makeServer(outboxBytes: 256 << 10)
        defer { server.stop() }
        // The stuck client floods large responses and never reads them.
        let stuck = try LineClient(path: server.configuration.path)
        _ = fcntl(stuck.descriptor, F_SETFL, fcntl(stuck.descriptor, F_GETFL) | O_NONBLOCK)
        let request = Array((JSONValue.object(["id": 1, "method": "action.list"]).compactText + "\n").utf8)
        var flooded = 0
        let floodEnd = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < floodEnd {
            let written = request.withUnsafeBytes { write(stuck.descriptor, $0.baseAddress, $0.count) }
            if written <= 0 {
                if errno == EAGAIN { continue }
                break  // EPIPE/ECONNRESET: the server dropped us.
            }
            flooded += 1
        }
        #expect(flooded > 0)
        // Another client is still served promptly.
        let healthy = try LineClient(path: server.configuration.path)
        for _ in 0..<20 {
            let started = ContinuousClock.now
            let response = try healthy.call("system.identify")
            #expect(response["ok"] == true)
            #expect(ContinuousClock.now - started < .milliseconds(200))
        }
        // The stuck client was disconnected once its outbox passed the cap.
        var waited = 0
        while server.connectionCount > 1, waited < 200 {
            usleep(10_000)
            waited += 1
        }
        #expect(server.connectionCount == 1)
    }
}
