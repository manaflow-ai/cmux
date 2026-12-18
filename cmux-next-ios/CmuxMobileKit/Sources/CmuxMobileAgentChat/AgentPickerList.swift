import CmuxAgentBrands
import CmuxMobileModel
import SwiftUI
import UIKit

/// The Mac's agents as the composer's picker lists them: one row per agent a person knows (Claude
/// Code, Codex, Cursor), by its plain name with its mark, and every other launcher the Mac has (a
/// second setup of one agent, a team pool, a test stand-in) under More Agents, by the Mac's name.
///
/// Aziz, 2026-12-17: the list showed "Claude Code (claude-sr)", "Codex (codex-acp)", "Codex
/// (codex-app-server)", "cloud-v2", "unii" side by side, "a ton of things I've never heard of";
/// "all I want to see is every single harness with its logo in its simple title format".
struct AgentPickerList: Equatable {
    struct Row: Identifiable, Equatable {
        let agent: AgentHarnessChoice
        let title: String
        var id: String { agent.id }
    }

    /// One row per known agent, in the Mac's order.
    let main: [Row]
    /// The Mac's other launchers, in its order.
    let more: [Row]

    /// `own` is the chat's harness: its agent is the chat's, so it is not offered again (its
    /// other launchers stay reachable under More Agents).
    init(agents: [AgentHarnessChoice], own: String?) {
        let names = Dictionary(AgentBrandCatalog.agents.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let ownFamily = own.map { own in (agents.first { $0.id == own }?.family ?? own).lowercased() }
        let groups = Dictionary(grouping: agents) { $0.family.lowercased() }
        var main: [Row] = []
        var more: [Row] = []
        for agent in agents where agent.id != own {
            let family = agent.family.lowercased()
            if let name = names[family], family != ownFamily,
               agent.id == Self.representative(of: groups[family] ?? [], family: family)?.id {
                main.append(Row(agent: agent, title: name))
            } else {
                more.append(Row(agent: agent, title: agent.name))
            }
        }
        self.main = main
        self.more = more
    }

    /// The launcher a known agent's row starts: the one named as the agent itself ("codex"),
    /// else the Mac's default, else the first that can start, else the first.
    static func representative(of group: [AgentHarnessChoice], family: String) -> AgentHarnessChoice? {
        group.first { $0.id.lowercased() == family }
            ?? group.first { $0.isDefault }
            ?? group.first { $0.unavailableReason == nil }
            ?? group.first
    }

    /// The agent's mark as a menu row's icon, in its own colors (a menu tints a template image).
    /// Nil for an agent with no mark: the row is its name alone.
    @MainActor static func mark(_ agent: String, dark: Bool) -> Image? {
        let key = "\(agent.lowercased())|\(dark)"
        if let cached = markCache[key] { return cached }
        guard let spec = AgentBrandCatalog.spec(forAgent: agent, pointSize: 20),
              let image = AgentBrandRenderer.image(spec, pixelSize: 60, style: .brand, dark: dark) else { return nil }
        let mark = Image(uiImage: UIImage(cgImage: image, scale: 3, orientation: .up).withRenderingMode(.alwaysOriginal))
        markCache[key] = mark
        return mark
    }

    @MainActor private static var markCache: [String: Image] = [:]
}
