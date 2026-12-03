import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Auto's wake notice (``AcpmuxEnvironment/autoSessionWake(deadline:)``,
/// plans/cmux-next/auto-mode/DESIGN.md "Laptop wake"): when macOS wakes, the app tells the acpmux
/// that is running, and only that one.
@Suite(.serialized)
struct AcpmuxAutoWakeTests {
    /// A home and socket of its own per test.
    private static func environment() throws -> (AcpmuxEnvironment, URL) {
        let home = URL(fileURLWithPath: "/tmp/aw-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let environment = AcpmuxEnvironment(executable: URL(fileURLWithPath: "/usr/bin/false"), home: home,
                                            socketPath: home.appendingPathComponent("s.sock").path,
                                            daemonArguments: [], childEnvironment: [:])
        return (environment, home)
    }

    /// The notice is one request on the daemon's socket, after the handshake.
    @Test func theWakeNoticeReachesARunningDaemon() async throws {
        let (environment, home) = try Self.environment()
        defer { try? FileManager.default.removeItem(at: home) }
        let daemon = try FakeDaemon(socketPath: environment.socketPath)
        defer { daemon.stop() }
        #expect(await environment.autoSessionWake(deadline: .seconds(5)))
        #expect(daemon.calls.contains { $0.last == "_acpmux/auto_session/wake" }, "\(daemon.calls)")
    }

    /// With no daemon there is no chat to check: the notice starts none and reports nothing.
    @Test func theWakeNoticeStartsNoDaemon() async throws {
        let (environment, home) = try Self.environment()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(await environment.autoSessionWake(deadline: .seconds(2)) == false)
        #expect(!FileManager.default.fileExists(atPath: environment.socketPath))
    }

    /// Move to Cloud of an Auto chat (``AcpmuxEnvironment/autoSessionMove(session:toCloud:deadline:)``):
    /// the Cloud store moves it, since acpmux refuses an Auto chat's session move `transfer.auto` (a
    /// NIGHTLY, 2026-12-03, AutoCloud on: the app's Move to Cloud failed every Auto chat). A chat with
    /// Auto off, an acpmux without Auto, or no daemon is `notAuto`, so the session move runs as before;
    /// any other refusal is said in acpmux's words.
    @Test func anAutoChatMovesThroughTheCloudStore() async throws {
        let (environment, home) = try Self.environment()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(await environment.autoSessionMove(session: "s", toCloud: true, deadline: .seconds(2)) == .notAuto)
        let daemon = try FakeDaemon(socketPath: environment.socketPath)
        #expect(await environment.autoSessionMove(session: "s", toCloud: true, deadline: .seconds(5)) == .moved(machine: nil))
        #expect(daemon.calls.contains { $0.last == "_acpmux/auto_session/move" }, "\(daemon.calls)")
        daemon.stop()

        let refusals: [(String, AcpmuxEnvironment.AutoSessionMove)] = [
            (#"{"code":-32000,"message":"This chat runs on this computer only.","data":{"reason":"auto.off"}}"#, .notAuto),
            (#"{"code":-32601,"message":"method not found"}"#, .notAuto),
            (#"{"code":-32000,"message":"the Cloud does not have a copy of it yet; try again in a moment","data":{"reason":"auto.not_copied"}}"#,
             .refused("the Cloud does not have a copy of it yet; try again in a moment")),
        ]
        for (refusal, want) in refusals {
            let refusing = try FakeDaemon(socketPath: environment.socketPath, refusals: ["_acpmux/auto_session/move": refusal])
            defer { refusing.stop() }
            #expect(await environment.autoSessionMove(session: "s", toCloud: true, deadline: .seconds(5)) == want, "\(refusal)")
        }
    }
}
