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

    /// A known agent's plain name ("Claude Code", "Codex"), as its row is titled; nil for another.
    static func title(family: String) -> String? {
        AgentBrandCatalog.agents.first { $0.id == family.lowercased() }?.name
    }

    /// No agent but the chat's own: the picker lists the chat's models with no provider rows.
    var isEmpty: Bool { main.isEmpty && more.isEmpty }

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
    /// `checked`: the provider whose model is in force, its mark with a check badge in its corner
    /// (iOS draws no checkmark on a submenu row). Nil for an agent with no mark.
    @MainActor static func mark(_ agent: String, dark: Bool, checked: Bool = false) -> Image? {
        let key = "\(agent.lowercased())|\(dark)|\(checked)"
        if let cached = markCache[key] { return cached }
        guard let spec = AgentBrandCatalog.spec(forAgent: agent, pointSize: 20),
              let image = AgentBrandRenderer.image(spec, pixelSize: 60, style: .brand, dark: dark) else { return nil }
        var ui = UIImage(cgImage: image, scale: 3, orientation: .up)
        if checked { ui = badged(ui, dark: dark) }
        let mark = Image(uiImage: ui.withRenderingMode(.alwaysOriginal))
        markCache[key] = mark
        return mark
    }

    /// `logo` with a filled check badge on its lower trailing corner, ringed in the menu's own
    /// background so it reads apart from the logo.
    @MainActor static func badged(_ logo: UIImage, dark: Bool) -> UIImage {
        let size = logo.size
        let format = UIGraphicsImageRendererFormat()
        format.scale = logo.scale
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            logo.draw(in: CGRect(origin: .zero, size: size))
            let badge = size.width * 0.55
            let rect = CGRect(x: size.width - badge - 1.5, y: size.height - badge - 1.5, width: badge, height: badge)
            (dark ? UIColor(white: 0.17, alpha: 1) : UIColor(white: 0.97, alpha: 1)).setFill()
            UIBezierPath(ovalIn: rect.insetBy(dx: -1.5, dy: -1.5)).fill()
            UIColor.systemBlue.setFill()
            UIBezierPath(ovalIn: rect).fill()
            let config = UIImage.SymbolConfiguration(pointSize: badge * 0.55, weight: .bold)
            if let check = UIImage(systemName: "checkmark", withConfiguration: config)?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                let c = check.size
                check.draw(in: CGRect(x: rect.midX - c.width / 2, y: rect.midY - c.height / 2, width: c.width, height: c.height))
            }
        }
    }

    @MainActor private static var markCache: [String: Image] = [:]
}
