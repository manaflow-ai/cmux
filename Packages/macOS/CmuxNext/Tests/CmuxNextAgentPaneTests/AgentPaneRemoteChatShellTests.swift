@testable import CmuxNextAgentPane
import Foundation
import Testing

/// A Cloud or SSH chat's `!` command runs on the chat's machine, in its folder there (Leo,
/// cmuxterm-hq#7856: "whatever works on a local chat should work on a Cloud chat"). The pane
/// forwards run, read and stop to the machine's link; nothing runs on this Mac (cx-k21v), and a
/// run still needs the person's gesture.
@MainActor @Suite(.serialized)
struct AgentPaneRemoteChatShellTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    @MainActor private final class Machine: AgentPaneMachineShell {
        var runs: [(command: String, cwd: String?, scope: String)] = []
        var reads: [(id: String, after: Int)] = []
        var stops: [String] = []
        var refusal: AgentPaneShell.Failure?

        func runShell(_ command: String, cwd: String?, scope: String) async throws -> String {
            if let refusal { throw refusal }
            runs.append((command, cwd, scope))
            return "run_\(runs.count)"
        }

        func readShell(_ id: String, after: Int) async throws -> AgentPaneShell.Chunk {
            reads.append((id, after))
            return AgentPaneShell.Chunk(output: "on the machine\n", next: after + 15, truncated: false, exit: .init(code: 0))
        }

        func stopShell(_ id: String) async { stops.append(id) }
    }

    private static let cwd = "/home/cmux/chats/project"

    private static func model(_ machine: Machine?, remote: Bool = true) -> AgentPaneModel {
        let model = AgentPaneModel(host: NoHost())
        model.remoteChat = remote
        model.handshakeCwd = cwd
        model.shell.machine = { machine }
        return model
    }

    private static func code(_ reply: [String: Any]) -> String? {
        (reply["error"] as? [String: Any])?["code"] as? String
    }

    private static func settle(_ machine: Machine, stops count: Int) async {
        for _ in 0..<200 where machine.stops.count < count { await Task.yield() }
    }

    @Test func aRunningCommandKeepsItsMachinePastSixteenFinishedOnes() async {
        let machine = Machine()
        let shell = Self.model(machine).shell
        shell.noteMachineRun("long", on: machine)
        for index in 0..<AgentPaneShell.maximumKept {
            shell.noteMachineRun("short_\(index)", on: machine)
            shell.noteMachineExit("short_\(index)")
        }
        #expect(shell.machineShell(of: "long") != nil, "reads and Stop still reach the running command")
        shell.terminateAll()
        await Self.settle(machine, stops: 1)
        #expect(machine.stops == ["long"], "closing the pane stops what still runs, and only that")
    }

    @Test func aStartThatAnswersAfterThePaneClosedIsStopped() async {
        let machine = Machine()
        let shell = Self.model(machine).shell
        shell.terminateAll()
        shell.noteMachineRun("late", on: machine)
        await Self.settle(machine, stops: 1)
        #expect(machine.stops == ["late"])
        #expect(shell.machineShell(of: "late") == nil)
    }
}
