@testable import CmuxNextApp
import CmuxNextDaemon
@testable import CmuxNextDaemonService
import CmuxNextTestSupport
import Testing

/// `RemoteTerminalAsksTests` against a same-tree cmux-tui, whose own events say that its terminals changed.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"), .closesItsWindows)
struct RemoteTerminalAskAgainTests {
    @Test func theAppLearnsANameTheMachineDidNotHaveAtFirst() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            var told = 0
            var answers = 0
            let names = RemoteTerminalNames(refused: { told += 1 }, changed: { _, _ in answers += 1 })
            let session = try #require(services.daemon.identity?.sessionID)
            let terminal = try await connection.createDetachedTerminal().terminalID
            let ref = RemoteTerminalRef(sessionID: session, terminalID: terminal, sessionName: "studio")
            var asked = 0
            names.keep = { connection, terminal in
                asked += 1
                return asked == 1 ? nil : try await connection.keepTerminal(terminal)
            }
            names.ask(ref, on: services.daemon)
            try await PinnedPageTests.until({ answers == 1 }, report: { "the machine did not answer" })
            #expect(names.name(of: ref) == nil)

            _ = try await connection.createDetachedTerminal()
            try await PinnedPageTests.until({
                names.ask(ref, on: services.daemon)
                return names.name(of: ref) != nil
            }, report: { "the app did not ask again (\(asked) asks)" })
            #expect(told == 0, "the machine only needed longer")
        }
    }

    @Test func aTerminalTheMachineDoesNotHaveIsToldOnce() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            var told = 0
            var answers = 0
            let names = RemoteTerminalNames(refused: { told += 1 }, changed: { _, _ in answers += 1 })
            let session = try #require(services.daemon.identity?.sessionID)
            let ref = RemoteTerminalRef(sessionID: session, terminalID: TerminalID.generate(), sessionName: "studio")
            for ask in 1...2 {
                names.ask(ref, on: services.daemon)
                try await PinnedPageTests.until({ answers == ask }, report: { "the machine did not answer" })
                names.connectionChanged(session)
            }
            #expect(names.name(of: ref) == nil)
            #expect(told == 1)
        }
    }
}
