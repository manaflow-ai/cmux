import AppKit
import CmuxNextActions
import Foundation
import Testing
@testable import CmuxNextAgentPane

@MainActor
struct ZZSwiftredDiagTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    static func dump(_ items: [NSMenuItem], _ depth: Int = 0) -> String {
        items.map { item in
            let pad = String(repeating: "  ", count: depth)
            let id = ActionRegistry.menuRun(of: item)?.id.rawValue ?? "-"
            return pad + (item.isSeparatorItem ? "---" : "\(item.title) [\(id)] hidden=\(item.isHidden)") + "\n" + dump(item.submenu?.items ?? [], depth + 1)
        }.joined()
    }

    @Test func diagAgentChatMenu() {
        let entries = ContextMenuCatalog.shared.entries(for: .agentChat, removing: [])
        Issue.record("DIAG entries: \(entries)")
        let registry = ActionRegistry.standard()
        for id: ActionID in ["cloudMove", "cloudBringBack"] { registry.bind(id, invoke: { _ in }) }
        registry.context = ActionContext(rawValue: .max)
        let menu = registry.makeContextMenu(for: .agentChat, target: ActionTargetRef(kind: .tab, id: "tab_chat"), entries: entries, implied: [])
        Issue.record("DIAG menu:\n\(Self.dump(menu.items))")
    }

    @Test func diagRenderDenied() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("diag-\(UUID().uuidString)", isDirectory: true)
        let home = folder.appendingPathComponent("home", isDirectory: true)
        let project = home.appendingPathComponent("project", isDirectory: true)
        for d in [home, project, home.appendingPathComponent(".ssh", isDirectory: true)] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let model = AgentPaneModel(host: NoHost())
        model.workspaceRoots = { [project.path] }
        model.replyLinks.home = home.path
        let secret = home.appendingPathComponent(".ssh/leak.html")
        try "<html>secret</html>".write(to: secret, atomically: true, encoding: .utf8)
        let reply = await model.respond(to: AgentPaneRequest(body: ["method": "render.load", "params": ["path": secret.path]]))
        Issue.record("DIAG render secret: \(reply)")
    }
}
