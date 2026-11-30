import AppKit
import Foundation

extension PageInfoPages {
    /// "Agents on this site" (RFD 0125 D9), at the top of the main page, only when a lease is live:
    /// each lease's agent, tier, time left and Revoke, and the site's default for other agents.
    func agentSection() -> [NSView] {
        guard let agents = model.agents, !agents.rows.isEmpty else { return [] }
        let style = model.agentStyle
        var views: [NSView] = []
        switch style {
        case .rows: views.append(padded(caption(PageInfoStrings.agentsHeader)))
        case .captionDefault:
            views.append(padded(caption(PageInfoStrings.agentsHeader(default: PageInfoStrings.agentDefault(agents.siteDefault)))))
        case .compact: break
        }
        views += agents.rows.map { agentRow($0, style: style) }
        if style != .captionDefault {
            views.append(PageInfoRowView(symbol: "hand.raised", title: PageInfoStrings.otherAgents,
                                         subtitle: PageInfoStrings.agentDefault(agents.siteDefault), interactive: false,
                                         identifier: "pageInfo.agents.default"))
        }
        views.append(separator())
        return views
    }

    private func agentRow(_ row: PageInfoAgents.Row, style: PageInfoAgentStyle) -> PageInfoRowView {
        let tier = PageInfoStrings.agentTier(row.tier)
        let left = PageInfoStrings.agentTimeLeft(Self.duration(ms: row.expiresInMs))
        let (title, subtitle) = style == .compact ? ("\(row.holder) · \(tier)", left) : (row.holder, "\(tier) · \(left)")
        let view = PageInfoRowView(symbol: row.tier == "act" ? "cursorarrow.click.2" : "eye", title: title, subtitle: subtitle,
                                   accessory: .text(PageInfoStrings.revoke), identifier: "pageInfo.agent.\(row.id)")
        view.onActivate = { send(.revokeGrant(id: row.id)) }
        return view
    }

    private func caption(_ text: String) -> NSView {
        PageInfoStyle.label(text, font: PageInfoStyle.captionFont, color: PageInfoStyle.secondaryText)
    }

    /// Time left in the system's short units ("2 hr, 5 min"; under a minute, "1 min").
    static func duration(ms: Int64) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .short
        formatter.allowedUnits = ms >= 86_400_000 ? [.day, .hour] : [.hour, .minute]
        formatter.maximumUnitCount = 2
        return formatter.string(from: max(60, Double(ms) / 1000)) ?? ""
    }
}
