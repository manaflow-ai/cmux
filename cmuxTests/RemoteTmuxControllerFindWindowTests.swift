import CmuxRemoteSession
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// The controller side of find-window: which mirrored panes it lists, and which
/// tmux server a pane's text is read from.
@MainActor
@Suite struct RemoteTmuxControllerFindWindowTests {
    @Test(.timeLimit(.minutes(1))) func twoTmuxServersOnOneHostKeepTheirPanesApart() async throws {
        // `tmux -L alpha` and `tmux -L beta` on one host are separate servers, and both
        // number their first pane %7.
        let controller = RemoteTmuxController()
        let manager = TabManager(autoWelcomeIfNeeded: false)
        let alpha = try attach(
            RemoteTmuxHost(destination: "find-window.test", socketName: "alpha"),
            sessionName: "work",
            controller: controller,
            manager: manager
        )
        defer { alpha.close(controller) }
        let beta = try attach(
            RemoteTmuxHost(destination: "find-window.test", socketName: "beta"),
            sessionName: "play",
            controller: controller,
            manager: manager
        )
        defer { beta.close(controller) }

        let candidates = controller.findWindowCandidates(
            workspaceOrder: manager.tabs.map(\.id),
            focusedWorkspaceId: nil
        )
        #expect(candidates.map(\.paneId) == [7, 7])
        #expect(Set(candidates.map(\.id)).count == 2)

        // Reading beta's pane asks beta's server, never alpha's.
        let betaPane = try #require(candidates.first { $0.sessionName == "play" })
        let read = Task {
            await controller.readFindWindowText(
                for: betaPane,
                budget: RemoteTmuxFindWindowTextBudget(bytes: .max)
            )
        }
        try await waitUntil { beta.connection.pendingCommandKindsForTesting.contains(where: Self.isRawQuery) }
        #expect(!alpha.connection.pendingCommandKindsForTesting.contains(where: Self.isRawQuery))
        // The writer sends on its own queue, so read what reaches the pipe until the query is there.
        _ = try await bytesWritten(to: beta.pipe, until: "display-message -p -t %7")

        // Replies go to commands in the order they were sent; an error for the query ends the read.
        for (offset, kind) in beta.connection.pendingCommandKindsForTesting.enumerated() {
            beta.connection.handleMessageForTesting(
                .commandResult(commandNumber: 90 + offset, lines: [], isError: Self.isRawQuery(kind))
            )
        }
        #expect(await read.value == nil)
    }

    private static func isRawQuery(_ kind: RemoteTmuxControlCommandKind) -> Bool {
        if case .rawQuery = kind { return true } else { return false }
    }

    @Test(.timeLimit(.minutes(1))) func waitingOnAPipeWhoseWriterClosedFailsAtOnce() async throws {
        // With no writer left, poll reports the pipe ready on every pass and read returns 0.
        let pipe = Pipe()
        try pipe.fileHandleForWriting.close()
        defer { try? pipe.fileHandleForReading.close() }

        // The deadline has already passed, so a wait that ignored the closed pipe would
        // end as timed out instead.
        await #expect(throws: PipeWaitFailure.closed(sent: "")) {
            try await Self.readPipe(pipe.fileHandleForReading.fileDescriptor, until: "query", deadline: .now)
        }
    }

    @Test(.timeLimit(.minutes(1))) func waitingOnAQuietPipeEndsAtTheDeadline() async throws {
        let pipe = Pipe()
        pipe.fileHandleForWriting.write(Data("other".utf8))
        defer {
            try? pipe.fileHandleForWriting.close()
            try? pipe.fileHandleForReading.close()
        }

        await #expect(throws: PipeWaitFailure.timedOut(sent: "other")) {
            try await Self.readPipe(pipe.fileHandleForReading.fileDescriptor, until: "query", deadline: .now)
        }
    }

    /// A connection to `host` with window 3 holding pane 7, mirrored into `manager`, with
    /// every command its attach sent answered.
    private func attach(
        _ host: RemoteTmuxHost,
        sessionName: String,
        controller: RemoteTmuxController,
        manager: TabManager
    ) throws -> Fixture {
        let connection = RemoteTmuxControlConnection(host: host, sessionName: sessionName)
        let pipe = Pipe()
        let writer = RemoteTmuxControlPipeWriter(
            handle: pipe.fileHandleForWriting,
            label: "remote-tmux-find-window-controller-test",
            maxPendingBytes: 1 << 16,
            onFailure: {}
        )
        connection.installStdinWriterForTesting(writer)
        connection.handleMessageForTesting(.enter)
        connection.handleMessageForTesting(.commandResult(commandNumber: 0, lines: [], isError: false))
        connection.pendingAttachRedrawKick = false
        connection.windowsByID = [
            3: RemoteTmuxWindow(
                id: 3,
                width: 80,
                height: 24,
                layout: RemoteTmuxLayoutNode(width: 80, height: 24, x: 0, y: 0, content: .pane(7))
            ),
        ]
        connection.windowOrder = [3]
        connection.publishedWindowIdByPane = [7: 3]
        controller.cacheConnection(connection)
        #expect(try controller.mirrorSession(host: host, sessionName: sessionName, into: manager))
        var number = 1
        while !connection.pendingCommandKindsForTesting.isEmpty {
            connection.handleMessageForTesting(.commandResult(commandNumber: number, lines: [], isError: false))
            number += 1
        }
        _ = pipe.fileHandleForReading.availableData
        return Fixture(host: host, sessionName: sessionName, connection: connection, writer: writer, pipe: pipe)
    }

    /// Reads what the connection wrote to `pipe` until it contains `expected`, failing
    /// the test if that never arrives.
    private func bytesWritten(to pipe: Pipe, until expected: String) async throws -> String {
        do {
            return try await Self.readPipe(
                pipe.fileHandleForReading.fileDescriptor,
                until: expected,
                deadline: ContinuousClock.now.advanced(by: .seconds(10))
            )
        } catch {
            Issue.record("never wrote \(expected): \(error)")
            throw error
        }
    }

    enum PipeWaitFailure: Error, Equatable {
        case closed(sent: String)
        case readFailed(errno: Int32)
        case timedOut(sent: String)
    }

    /// Reads `descriptor` until what arrived contains `expected`. It polls without blocking,
    /// since a blocking read here would hold the main actor the writer needs, and yields
    /// between passes so other main-actor work runs. The deadline, a closed pipe or a
    /// failed read ends the wait.
    static func readPipe(
        _ descriptor: Int32,
        until expected: String,
        deadline: ContinuousClock.Instant
    ) async throws -> String {
        var sent = ""
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            if poll(&ready, 1, 0) > 0 {
                let count = read(descriptor, &buffer, buffer.count)
                if count == 0 { throw PipeWaitFailure.closed(sent: sent) }
                if count < 0 { throw PipeWaitFailure.readFailed(errno: errno) }
                sent += String(decoding: buffer[..<count], as: UTF8.self)
                if sent.contains(expected) { return sent }
            }
            guard ContinuousClock.now < deadline else { throw PipeWaitFailure.timedOut(sent: sent) }
            await Task.yield()
        }
    }

    /// ``waitUntil(_:)`` gave up: the condition did not hold within its deadline.
    private struct ConditionTimedOut: Error {}

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("condition never held")
                throw ConditionTimedOut()
            }
            await Task.yield()
        }
    }

    private struct Fixture {
        let host: RemoteTmuxHost
        let sessionName: String
        let connection: RemoteTmuxControlConnection
        let writer: RemoteTmuxControlPipeWriter
        let pipe: Pipe

        @MainActor func close(_ controller: RemoteTmuxController) {
            controller.detach(host: host, sessionName: sessionName)
            connection.stop()
            writer.close()
            try? pipe.fileHandleForReading.close()
        }
    }
}
