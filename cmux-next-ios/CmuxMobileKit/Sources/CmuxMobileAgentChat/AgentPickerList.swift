import CmuxAgentBrands
import CmuxMobileModel
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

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

    /// The agent's mark as a menu row's icon, in its own colors (a menu tints a template image),
    /// after a checkmark column: `checked` draws the check there, left of the logo, as iOS checks a
    /// row (a submenu row has no checkmark of its own on iOS); unchecked rows keep the column empty
    /// so every logo lines up (Aziz, 2026-12-21: the check "to the left of the icon, not on the
    /// icon"). Nil for an agent with no mark.
    @MainActor static func mark(_ agent: String, dark: Bool, checked: Bool = false) -> Image? {
        #if canImport(UIKit)
        let key = "\(agent.lowercased())|\(dark)|\(checked)"
        if let cached = markCache[key] { return cached }
        guard let spec = AgentBrandCatalog.spec(forAgent: agent, pointSize: 20),
              let image = AgentBrandRenderer.image(spec, pixelSize: 60, style: .brand, dark: dark) else { return nil }
        let logo = UIImage(cgImage: image, scale: 3, orientation: .up)
        let mark = Image(uiImage: withCheckColumn(logo, checked: checked, dark: dark).withRenderingMode(.alwaysOriginal))
        markCache[key] = mark
        return mark
        #else
        // The macOS kit tests build this file without UIKit; no menu shows there.
        return nil
        #endif
    }

    #if canImport(UIKit)
    /// `logo` after a column as wide as it, the check (in the menu's text color) drawn in the
    /// column when `checked`.
    @MainActor static func withCheckColumn(_ logo: UIImage, checked: Bool, dark: Bool) -> UIImage {
        let side = logo.size.height
        let size = CGSize(width: logo.size.width + side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = logo.scale
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            if checked {
                let config = UIImage.SymbolConfiguration(pointSize: side * 0.6, weight: .semibold)
                if let check = UIImage(systemName: "checkmark", withConfiguration: config)?
                    .withTintColor(dark ? .white : .black, renderingMode: .alwaysOriginal) {
                    let c = check.size
                    check.draw(in: CGRect(x: (side - c.width) / 2, y: (side - c.height) / 2, width: c.width, height: c.height))
                }
            }
            logo.draw(in: CGRect(x: side, y: 0, width: logo.size.width, height: side))
        }
    }

    @MainActor private static var markCache: [String: Image] = [:]
    #endif
}
