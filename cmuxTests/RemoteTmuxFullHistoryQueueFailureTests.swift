import CmuxRemoteSession
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// A command in a full-history load's queue that fails. tmux runs the queue's line
/// up to its first failing command and skips the rest, the closing `continue` too.
@MainActor
@Suite struct RemoteTmuxFullHistoryQueueFailureTests: RemoteTmuxFullHistorySeedTesting {
    // MARK: - A command in the queue that fails

    @Test(.timeLimit(.minutes(1))) func everyCommandInTheLoadsQueueTargetsThePausedPane() async throws {
        // tmux runs a line up to its first failing command and skips the rest, the closing
        // `continue` too (measured on tmux 3.7b). A command here fails only when its target
        // is gone, so while every command targets the paused pane, a skipped `continue`
        // has no pane left to resume. A command aimed at another pane could fail while
        // this one lives and leave its output paused for this client.
        let fixture = attachedConnection()
        defer { fixture.close() }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        let sent = try await answerQueriesUntilTheSeedQueue(fixture, shape: "4000 80 0", sampleRow: "sample")
        let commands = sent.queue.trimmingCharacters(in: .newlines).components(separatedBy: " ; ")
        #expect(commands.count == fixture.connection.pendingCommandKindsForTesting.count)
        for command in commands {
            #expect(
                command.hasSuffix(" -t %7") || command.contains(" -t %7 ") || command.contains("\"%7:"),
                "\(command) does not target pane 7"
            )
        }

        fixture.connection.beginReconnecting()
        #expect(await reseed.value == .failed)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        "alternate screen", "oldest history chunk", "newest history chunk", "screen", "state",
    ])
    func aPaneKilledDuringTheLoadFailsItAndKeepsTheConnection(failingCommand: String) async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let token = paintingEverySeed(fixture)
        defer { fixture.connection.removeObserver(token) }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "4000 80 0", sampleRow: "sample")
        let kinds = fixture.connection.pendingCommandKindsForTesting
        let failing = try #require(Self.position(of: failingCommand, in: kinds))
        // The pane closed before tmux reached this command. tmux answers it with an error
        // and skips the rest of the line, `continue` included.
        replyToSeedQueue(fixture, history: [["row"], ["row"], ["row"]], failing: (failing, "can't find pane: %7"))

        #expect(await reseed.value == .failed)
        // The pane is gone, so nothing is left paused and the other panes keep their client.
        #expect(fixture.connection.connectionState == .connected)
        #expect(fixture.connection.pendingPaneSeeds[7] == nil)
        // No slot waits on a reply tmux will not send, so the next reply reaches its command.
        let waiting = fixture.connection.pendingCommandKindsForTesting
        #expect(!waiting.contains { Self.isPane7SeedCommand($0) }, "still waiting on \(waiting)")
    }

    @Test(.timeLimit(.minutes(1))) func aCaptureThatFailsWhileThePaneLivesReplacesTheClient() async throws {
        let fixture = attachedConnection()
        defer { fixture.close() }
        let token = paintingEverySeed(fixture)
        defer { fixture.connection.removeObserver(token) }

        let reseed = Task { await fixture.connection.reseedPaneWithFullHistory(paneId: 7) }
        _ = try await answerQueriesUntilTheSeedQueue(fixture, shape: "4000 80 0", sampleRow: "sample")
        let failing = try #require(
            Self.position(of: "newest history chunk", in: fixture.connection.pendingCommandKindsForTesting)
        )
        // tmux skips the `continue` after this error, so this client's output for the live
        // pane stays paused. Only a new client starts with it running.
        replyToSeedQueue(fixture, history: [["row"], ["row"]], failing: (failing, "capture failed"))

        #expect(await reseed.value == .failed)
        #expect(fixture.connection.connectionState == .reconnecting)
    }

    private static func position(of command: String, in kinds: [RemoteTmuxControlCommandKind]) -> Int? {
        let chunks = kinds.indices.filter {
            if case .capturePaneHistory = kinds[$0] { return true } else { return false }
        }
        switch command {
        case "oldest history chunk": return chunks.first
        case "newest history chunk": return chunks.count > 1 ? chunks.last : nil
        default: break
        }
        return kinds.firstIndex { kind in
            switch (command, kind) {
            case ("alternate screen", .paneAltScreen(7, _)), ("screen", .capturePane(7, _)),
                 ("state", .paneState(7, _)):
                return true
            default:
                return false
            }
        }
    }

    private static func isPane7SeedCommand(_ kind: RemoteTmuxControlCommandKind) -> Bool {
        switch kind {
        case .paneOutputReset(7, _), .paneAltScreen(7, _), .capturePaneHistory(7, _),
             .capturePane(7, _), .paneState(7, _), .paneOutputContinue(7, _):
            return true
        default:
            return false
        }
    }
}
