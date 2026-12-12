import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// `agentPane.git.commit` and `agentPane.git.push` (`AgentPaneView.runGitAction`) must go through
/// `deliver([.command(...)], ...)` so the shared page host routes them to the view's own bridge
/// rather than bypassing `pageEvents` via `evaluateScript`.
@Suite(.serialized, .inTreePagesOff)
@MainActor
struct AgentPaneGitActionPageHostTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private final class Received {
        var commands: [String] = []
        private var waiter: (count: Int, continuation: CheckedContinuation<Void, Never>)?

        func append(_ event: JSONValue) {
            guard case .string("command")? = event["kind"],
                  case .string(let name)? = event["value"] else { return }
            commands.append(name)
            if let waiter, commands.count >= waiter.count {
                self.waiter = nil
                waiter.continuation.resume()
            }
        }

        func waitFor(_ count: Int) async {
            guard commands.count < count else { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                waiter = (count, continuation)
            }
        }
    }

    @Test func runGitActionPublishesCommandEventsOnPageHost() async throws {
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file),
                                              pageHost: true, testRoot: true, chromium: nil))
        let provider = try #require(view.pageEvents)
        let received = Received()
        let context = PageCallContext(page: PageDescriptor.agent.id)
        let subscription = try await provider.subscribe(AgentPageProvider.hostEvents, filter: .null,
                                                        context: context) { event in
            received.append(event)
        }
        defer { subscription.cancel() }

        view.runGitAction(.commit)
        view.runGitAction(.push)
        await received.waitFor(2)

        #expect(received.commands == ["gitCommit", "gitPush"])
    }
}
