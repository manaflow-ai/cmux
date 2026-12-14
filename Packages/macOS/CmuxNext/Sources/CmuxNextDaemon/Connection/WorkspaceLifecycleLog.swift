import Foundation
import os

/// One log line per workspace create or close the app sends a daemon, naming who asked (Leo 2026-12-10: "im seeing
/// some workspaces come in or out of existence"): `control` when a control-socket action (the CLI, MCP, an agent)
/// runs it (``DaemonCommandScope/current`` is bound), else `app` (a page's request, a repair, the person's own UI),
/// and the app frames that sent it. Every create and close passes ``DaemonConnection``'s one request funnel, the empty
/// workspace repair's too; both are rare, so the stack walk costs nothing at scale.
nonisolated enum WorkspaceLifecycleLog {
    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "workspace-lifecycle")

    /// Whether `command` creates or closes a workspace.
    static func logs(_ command: String) -> Bool {
        command.hasPrefix("create-workspace") || command.hasPrefix("close-workspace")
    }

    /// The line for `command`: `control` or `app`, then up to `depth` app frames (the funnel's own skipped).
    static func line(_ command: String, control: Bool, stack: [String], depth: Int = 8) -> String {
        let frames = stack.dropFirst(2).filter { $0.contains("cmux") || $0.contains("Cmux") }.prefix(depth)
            .map { $0.split(separator: " ", omittingEmptySubsequences: true).dropFirst(3).joined(separator: " ") }
        return "workspace \(command) by=\(control ? "control" : "app") from=\(frames.joined(separator: " < "))"
    }

    static func note(_ command: String) {
        guard logs(command) else { return }
        let text = line(command, control: DaemonCommandScope.current != nil, stack: Thread.callStackSymbols)
        logger.notice("\(text, privacy: .public)")
    }
}
