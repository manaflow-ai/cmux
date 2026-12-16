import Foundation

/// The Workspaces list's own words (its subtitle, section titles and a row's agent line), from the
/// Workspaces catalog. They were literals handed to `Text` as Strings, so a phone in any language
/// showed them in English beside a translated tab bar and title.
enum ListText {
    static var needsYouTitle: String { String(localized: "mobile.workspaces.section.needsYou", defaultValue: "Needs You", bundle: .module) }
    static var pinnedTitle: String { String(localized: "mobile.workspaces.section.pinned", defaultValue: "Pinned", bundle: .module) }
    static var recentTitle: String { String(localized: "mobile.workspaces.section.recent", defaultValue: "Recent", bundle: .module) }
    static var needsYou: String { String(localized: "mobile.workspaces.status.needsYou", defaultValue: "Needs you", bundle: .module) }
    static var working: String { String(localized: "mobile.workspaces.status.working", defaultValue: "Working", bundle: .module) }
    static func agentWorking(_ agent: String) -> String { String(localized: "mobile.workspaces.status.agentWorking \(agent)", bundle: .module) }
    static var creating: String { String(localized: "mobile.workspaces.status.creating", defaultValue: "Creating", bundle: .module) }
    static func needYou(_ count: Int) -> String { String(localized: "mobile.workspaces.subtitle.needYou \(count)", bundle: .module) }
    static func macsOnline(_ online: Int, of total: Int) -> String {
        String(localized: "mobile.workspaces.subtitle.macsOnline \(online) \(total)", bundle: .module)
    }
    static var offlineLastKnown: String { String(localized: "mobile.workspaces.subtitle.offlineLastKnown", defaultValue: "Offline · last known", bundle: .module) }
    static var refreshFailedLastKnown: String {
        String(localized: "mobile.workspaces.subtitle.refreshFailedLastKnown", defaultValue: "Couldn't refresh · last known", bundle: .module)
    }
}
