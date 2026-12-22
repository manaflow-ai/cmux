#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation

/// One place in Settings a person can be taken to: a page, or a row on one.
public struct SettingsPlace: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    /// The page a row sits on; nil for a page.
    public let page: String?
    public let keywords: [String]
    /// The pages pushed to show it.
    public let path: [SettingsRoute]
}

/// Every place in Settings this launch shows: what Settings search lists (``SettingsSearchIndex``), the
/// pages search leaves out (each Mac's own pages, the Developer pages) and the notification rows.
public enum SettingsPlaces {
    @MainActor
    public static func all(store: AppStore, screenSharing: Bool, cloud: Bool, push: Bool = BuildCapabilities.current.push) -> [SettingsPlace] {
        var places = SettingsSearchIndex.entries(.current(store: store, screenSharing: screenSharing, cloud: cloud)).map {
            SettingsPlace(id: $0.id, title: $0.title, page: $0.trail, keywords: $0.keywords, path: $0.path)
        }
        func add(_ id: String, _ title: String, _ page: String, _ path: [SettingsRoute], _ keywords: [String] = []) {
            places.append(SettingsPlace(id: id, title: title, page: page, keywords: keywords, path: path))
        }
        let macs = MacRoster.acrossTeams(store.teams, activeTeamID: store.activeTeamID)
        let names = MacNameDisambiguation(macs)
        for mac in macs {
            let name = names.displayName(mac)
            add("terminal.sizing.\(mac.id)", "\(name) terminal size", name, [.terminal, .terminalSizing, .terminalSizingMac(mac.id)])
            add("browser.signIns.\(mac.id)", "\(name) sign-ins", name, [.browser, .browserSignInsMac(mac.id)])
            add("privacy.folders.\(mac.id)", "\(name) folders", name, [.privacy, .folderAccess, .folderAccessMac(mac.id)])
        }
        if push {
            add("notifications.level", String(localized: "Notify me"), String(localized: "Notifications"), [.notifications], ["level", "what notifies"])
            for mac in store.notificationMacs {
                add("notifications.mac.\(mac.id)", "\(mac.name) notifications", mac.name, [.notifications])
            }
        }
        #if DEBUG
        let developer = String(localized: "Developer")
        add("developer.switches", "Switches", developer, [.developer, .devSwitches], ["developer switches", "dev switches"])
        for entry in DevSwitches.all {
            add("switch.\(entry.name)", entry.title, "Switches", [.developer, .devSwitches], ["\(entry.title) switch"])
        }
        #endif
        if DeveloperPage.isAvailable {
            for (id, title) in [("performance", "Performance"), ("sessionTimeline", "Session Timeline")]
            where SettingsFeatureRows.page(id) != nil {
                #if !DEBUG
                if id == "performance" { continue }
                #endif
                add("developer.\(id)", title, String(localized: "Developer"), [.developer, .feature(id)])
            }
        }
        return places
    }
}

extension SettingsSearchAvailability {
    /// What this launch shows, from the shell's facts and the gates (``SettingsScreen`` reads the same gates).
    @MainActor
    static func current(store: AppStore, screenSharing: Bool, cloud: Bool) -> SettingsSearchAvailability {
        SettingsSearchAvailability(
            team: store.activeTeam?.name, screenSharing: screenSharing,
            chiefCalls: UnfinishedFeature.chiefCalls.isEnabled() || UnfinishedFeature.voice.isEnabled(),
            longPressMenus: UnfinishedFeature.longPressMenus.isEnabled(), matchMacTheme: UnfinishedFeature.matchMacTheme.isEnabled(),
            cloud: cloud && CloudGate.enabled, internalSettings: InternalSettings.isAvailable, developer: DeveloperPage.isAvailable)
    }
}
#endif
