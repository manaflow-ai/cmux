import Foundation

nonisolated extension PageInfoStrings {
    // "Agents on this site" (RFD 0125 D9): the browser grants on the bubble's site.
    static var agentsHeader: String { String(localized: "pageInfo.agents.header", defaultValue: "Agents on this site", table: "PageInfo", bundle: .localizedModule) }
    static var revoke: String { String(localized: "pageInfo.agents.revoke", defaultValue: "Revoke", table: "PageInfo", bundle: .localizedModule) }
    static var otherAgents: String { String(localized: "pageInfo.agents.otherAgents", defaultValue: "Other agents", table: "PageInfo", bundle: .localizedModule) }

    static func agentsHeader(default value: String) -> String {
        String(localized: "pageInfo.agents.headerWithDefault", defaultValue: "Agents on this site · Default: \(value)", table: "PageInfo", bundle: .localizedModule)
    }

    static func agentTimeLeft(_ duration: String) -> String {
        String(localized: "pageInfo.agents.timeLeft", defaultValue: "\(duration) left", table: "PageInfo", bundle: .localizedModule)
    }

    /// A lease's tier: `read` sees the page signed in, `act` also clicks and types.
    static func agentTier(_ tier: String) -> String {
        switch tier {
        case "act": String(localized: "pageInfo.agents.tier.act", defaultValue: "Act", table: "PageInfo", bundle: .localizedModule)
        case "read": String(localized: "pageInfo.agents.tier.read", defaultValue: "Read", table: "PageInfo", bundle: .localizedModule)
        default: tier
        }
    }

    /// The site's default for an agent with no lease (Never, Ask, Read).
    static func agentDefault(_ value: PageInfoAgents.SiteDefault) -> String {
        switch value {
        case .never: String(localized: "pageInfo.agents.default.never", defaultValue: "Never", table: "PageInfo", bundle: .localizedModule)
        case .ask: String(localized: "pageInfo.agents.default.ask", defaultValue: "Ask", table: "PageInfo", bundle: .localizedModule)
        case .read: String(localized: "pageInfo.agents.default.read", defaultValue: "Read", table: "PageInfo", bundle: .localizedModule)
        }
    }
}
