import CmuxRemoteSession
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// A reconnect republishes every mirrored session's identity on the fresh stream. On a host
/// with many sessions that republish is larger than the stdin budget. If the writer counts it
/// as a dead pipe, the stream reconnects, republishes the same bytes, and reconnects again: a
/// 974-window host restarted 169 times in 8 minutes that way.
///
/// These tests go through the real connection, its real stdin writer and real session
/// channels, and drive the reconnect's own republish path: the post-attach reseed that runs
/// when the reconnected stream's window list arrives.
@MainActor
@Suite struct RemoteTmuxReconnectRepublishBurstTests {
    private static let sessionCount = 16

    private struct Wire {
        let connection: RemoteTmuxControlConnection
        let writer: RemoteTmuxControlPipeWriter
        let pipe: Pipe
        let channels: [RemoteTmuxSessionChannel]
    }

    /// A connection attached with every attach command answered, writing into a pipe nobody
    /// reads until the test does.
    private func attachedWire() -> Wire {
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "user@republish-burst.test"), sessionName: "view"
        )
        let channels = (1...Self.sessionCount).map { index in
            RemoteTmuxSessionChannel(
                underlying: connection, sessionName: "s\(index)", sessionId: index, windowIds: [100 + index]
            )
        }
        let pipe = Pipe()
        let writer = RemoteTmuxControlPipeWriter(
            handle: pipe.fileHandleForWriting,
            label: "remote-tmux-reconnect-republish-burst",
            // The connection's own stdin budget.
            maxPendingBytes: 256 * 1024,
            onFailure: {}
        )
        // Each mirror's identity is set before control mode, so nothing is sent for it until a
        // republish: the first attach stays small and only the reconnect's burst is measured.
        for (index, channel) in channels.enumerated() {
            channel.setMirrorEnvironment(["CMUX_WORKSPACE_ID": "workspace-\(index + 1)"])
        }
        connection.installStdinWriterForTesting(writer)
        connection.handleMessageForTesting(.enter)
        connection.handleMessageForTesting(.commandResult(commandNumber: 0, lines: [], isError: false))
        connection.pendingAttachRedrawKick = false
        answerEverything(connection)
        return Wire(connection: connection, writer: writer, pipe: pipe, channels: channels)
    }

    private func answerEverything(_ connection: RemoteTmuxControlConnection) {
        var number = 1
        var answered = 0
        while let kind = connection.pendingCommandKindsForTesting.first, answered < 10_000 {
            let lines: [String]
            switch kind {
            case .listWindows: lines = ["@1 f92f,80x24,0,0,0 f92f,80x24,0,0,0 [] main"]
            case .paneRects: lines = ["%0 0 0 80 24 1 off :0 \"host\""]
            default: lines = []
            }
            connection.handleMessageForTesting(.commandResult(commandNumber: number, lines: lines, isError: false))
            number += 1
            answered += 1
        }
    }

    private func collect(_ wire: Wire) throws -> [String] {
        wire.writer.close()
        let data = try wire.pipe.fileHandleForReading.readToEnd() ?? Data()
        try? wire.pipe.fileHandleForReading.close()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }

    @Test func aReconnectWhoseRepublishOutgrowsTheStdinBudgetDoesNotReconnectAgain() throws {
        let wire = attachedWire()
        defer {
            wire.channels.forEach { $0.detach() }
            wire.connection.stop()
        }
        try #require(wire.connection.connectionState == .connected)
        let eventsBefore = wire.connection.snapshot().recentEvents.count

        // The reconnected stream's window list arrives; its reseed fans the reconnect out to
        // every session, and each republishes its identity in the same turn.
        wire.connection.pendingPostAttachAction = .reseed
        wire.connection.requestWindows()
        answerEverything(wire.connection)

        let events = wire.connection.snapshot().recentEvents.dropFirst(eventsBefore)
        #expect(!events.contains("stdin-write-backpressure"),
                "a republish on a pipe that is taking bytes must not read as a dead pipe")
        #expect(!events.contains { $0.hasPrefix("reconnecting") },
                "the reconnect's own republish must not start another reconnect, got \(Array(events))")
        #expect(wire.connection.connectionState == .connected)

        // The republish happened, so the test cannot pass by sending nothing.
        let sent = try collect(wire)
        for index in 1...Self.sessionCount {
            let marker = "set-environment -t $\(index) CMUX_REMOTE_TMUX_MIRROR '1'"
            #expect(sent.contains(marker), "session $\(index) republished its identity after the reconnect")
        }
    }
}
