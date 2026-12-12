import CmuxNextCompat
import Foundation
import Testing
@testable import CmuxNextDaemon

/// App health reads a timed-out request as a daemon that does not answer, and its repair then drops the connection
/// (`restartConnection`). Only the connection's control deadline (the heartbeat's window) says that: a caller's
/// shorter deadline is the caller's budget, not the daemon's health.
///
/// https://github.com/manaflow-ai/cmux/issues/74175 (2026-12-03, host load 60 to 160): the resource sampler's
/// `terminal-resources` (1 s deadline) took 1.9 s; app health marked the connection disconnected and 2 s later
/// dropped the socket of a daemon that was answering. Every request in flight failed: a sidebar move showed "cmux
/// didn't answer, so the sidebar shows what it last saved.", the CLI read "not connected to cmux-tui" and
/// "action.run did not finish within 5999 ms".
struct RequestDeadlineHealthTests {
    /// The script below never answers it.
    private struct Silent: DaemonRequest {
        typealias Response = JSONValue
        static let command = "test-silent"
    }

    private struct Echo: DaemonRequest {
        typealias Response = JSONValue
        static let command = "test-echo"
    }

    @Test func onlyTheControlDeadlineSaysTheDaemonDoesNotAnswer() {
        let control = DaemonConnection.defaultRequestTimeout
        #expect(!DaemonHealthSink.judgesDaemon(timeout: .seconds(1), control: control))
        #expect(!DaemonHealthSink.judgesDaemon(timeout: .milliseconds(500), control: nil))
        #expect(DaemonHealthSink.judgesDaemon(timeout: control, control: control))
        #expect(DaemonHealthSink.judgesDaemon(timeout: .seconds(50), control: control)) // a long wait past it
        #expect(DaemonHealthSink.judgesDaemon(timeout: .seconds(2), control: .seconds(2)))
        #expect(!DaemonHealthSink.judgesDaemon(timeout: nil, control: control)) // no deadline never times out
    }

    @Test func aCallersShortDeadlineLeavesAppHealthAlone() async throws {
        let script = #"""
        import json, sys
        print('{"ok":true}', file=sys.stderr, flush=True)
        for line in sys.stdin:
            frame = json.loads(line)
            if frame.get('cmd') == 'test-silent':
                continue
            result = {}
            if frame.get('cmd') == 'identify':
                result = {'app':'cmux-tui','protocol':12,'generation':'deadline-boot','capabilities':[]}
            print(json.dumps({'id':frame.get('id'),'ok':True,'data':result}), flush=True)
        """#
        let bridge = DaemonBridge(executable: "/usr/bin/python3", arguments: ["-u", "-c", script])
        let endpoint = DaemonEndpoint(socketPath: "/tmp/cmux-deadline-test-\(UUID().uuidString).sock", bridge: bridge)
        // Each silent request comes after more than ``DaemonHealthSink/answerSilence`` without an answer, so only
        // the deadline rule decides (an answer within it would hide the timeout either way).
        let clock = Mutex<Double>(0)
        let sink = DaemonHealthSink(now: { clock.withLock { $0 } })
        let seen = Mutex<[DaemonHealthSink.Signal]>([])
        sink.bind { signal in seen.withLock { $0.append(signal) } }
        var configuration = DaemonConnectionConfiguration(requiredCapabilities: [], requestTimeout: .seconds(3), terminalEnvironment: nil)
        configuration.health = sink
        let connection = DaemonConnection(endpoint: endpoint, configuration: configuration)
        do {
            try await connection.start()
            clock.withLock { $0 += DaemonHealthSink.answerSilence * 2 }
            // The caller's own deadline passes: its request fails, and the daemon is not judged.
            await #expect(throws: DaemonError.self) { try await connection.request(Silent(), timeout: .milliseconds(200)) }
            _ = try await connection.request(Echo())
            #expect(seen.withLock { $0 } == [])
            #expect(await connection.isReady)

            clock.withLock { $0 += DaemonHealthSink.answerSilence * 2 }
            // The control deadline passes: that is a daemon that does not answer, and the next answer ends it.
            await #expect(throws: DaemonError.self) { try await connection.request(Silent()) }
            #expect(seen.withLock { $0 } == [.requestTimedOut])
            _ = try await connection.request(Echo())
            #expect(seen.withLock { $0 } == [.requestTimedOut, .requestAnswered])
            await connection.close()
        } catch {
            await connection.close()
            throw error
        }
    }
}
