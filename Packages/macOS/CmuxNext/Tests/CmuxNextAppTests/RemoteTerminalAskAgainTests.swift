@testable import CmuxNextApp
import CmuxNextDaemon
@testable import CmuxNextDaemonService
import CmuxNextTestSupport
import Testing

/// `RemoteTerminalAsksTests` through the app, against a same-tree cmux-tui whose own events say that its
/// terminals changed.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"), .closesItsWindows)
struct RemoteTerminalAskAgainTests {
    @Test func theAppLearnsANameTheMachineDidNotHaveAtFirst() async throws {
        try await AppHarnessWindows.withApp { services, connection in
            let remote = services.remoteTerminals
            let session = try #require(services.daemon.identity?.sessionID)
            let terminal = try await connection.createDetachedTerminal().terminalID
            let ref = RemoteTerminalRef(sessionID: session, terminalID: terminal, sessionName: "studio")
            var asked = 0
            remote.names.keep = { connection, terminal in
                asked += 1
                return asked == 1 ? nil : try await connection.keepTerminal(terminal)
            }
            remote.names.ask(ref, on: services.daemon)
            try await PinnedPageTests.until({ asked == 1 }, report: { "the machine was not asked" })
            #expect(remote.resource(for: ref, on: services.daemon) == nil)

            _ = try await connection.createDetachedTerminal()
            try await PinnedPageTests.until({
                remote.names.ask(ref, on: services.daemon)
                return remote.resource(for: ref, on: services.daemon) != nil
            }, report: { "the app did not ask again (\(asked) asks)" })
        }
    }
}
