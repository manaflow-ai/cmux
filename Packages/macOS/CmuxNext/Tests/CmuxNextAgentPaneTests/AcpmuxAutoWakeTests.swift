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

    /// Move to Cloud of an Auto chat (``AcpmuxEnvironment/moveAutoChatToCloud(session:deadline:)``): the Cloud store
    /// moves it, since acpmux refuses an Auto chat's session move `transfer.auto` (a NIGHTLY, 2026-12-03, AutoCloud on:
    /// the app's Move to Cloud failed every Auto chat). acpmux decides (`ifAuto`); the app only reads its answer: no
    /// row and no refusal (not Auto), no daemon, or an error is nil, so the session move runs as before.
    @Test func anAutoChatMovesThroughTheCloudStore() async throws {
        let (environment, home) = try Self.environment()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(await environment.moveAutoChatToCloud(session: "s", deadline: .seconds(2)) == nil)
        let cases: [(String, String??, String?)] = [
            (#"{"result":{"autoSession":{"machine":"vm_1","moving":"cloud"}}}"#, .some("vm_1"), nil),
            (#"{"result":{"autoSession":{"moving":"cloud"}}}"#, .some(nil), nil),
            (#"{"result":{"autoSession":null}}"#, nil, nil),
            (#"{"result":{"autoSession":null,"refused":"There is no Cloud machine."}}"#, .some(nil), "There is no Cloud machine."),
            (#"{"error":{"code":-32601,"message":"method not found"}}"#, nil, nil),
        ]
        for (reply, machine, refused) in cases {
            let daemon = try FakeDaemon(socketPath: environment.socketPath, replies: ["_acpmux/auto_session/move": reply])
            defer { daemon.stop() }
            let answer = await environment.moveAutoChatToCloud(session: "s", deadline: .seconds(5))
            #expect(daemon.calls.contains { $0.last == "_acpmux/auto_session/move" }, "\(daemon.calls)")
            if let machine { #expect(answer?.machine == machine && answer?.refused == refused, "\(reply)") } else { #expect(answer == nil, "\(reply)") }
        }
    }
}
