import Foundation

/// Workspaces copy with a name or a count in it, from the Workspaces catalog. These were String
/// literals (alerts, empty states, toasts, menu titles, VoiceOver labels), so a phone in any language
/// read them in English beside a translated screen. Each has a stable key and its English as the
/// default; `locale` picks a language for tests, and nil reads the phone's.
enum PlainCopy {
    nonisolated static func text(_ key: StaticString, _ english: String.LocalizationValue, _ locale: Locale? = nil) -> String {
        guard let locale else { return String(localized: key, defaultValue: english, bundle: .module) }
        return String(localized: LocalizedStringResource(key, defaultValue: english, locale: locale,
                                                         bundle: .atURL(Bundle.module.bundleURL)))
    }

    // MARK: The list's empty states and alerts

    nonisolated static func macOffline(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.macOffline", "\(mac) is offline", locale)
    }
    nonisolated static func opensWhenAwake(_ seen: String, workspace: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.opensWhenAwake", "\(seen). \u{201C}\(workspace)\u{201D} opens when the Mac is awake with cmux running.", locale)
    }
    nonisolated static func groupStaysOpen(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.groupStaysOpen", "Its workspaces stay open on \(mac).", locale)
    }
    nonisolated static func newWorkspacesOpenOn(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.newWorkspacesOpenOn", "New workspaces open right away on \(mac).", locale)
    }
    nonisolated static func deviceOfflineLoad(_ device: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.deviceOfflineLoad", "This \(device) is offline. Workspaces load when it's back online.", locale)
    }
    nonisolated static func cantConnectTo(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.cantConnectTo", "Can't connect to \(mac)", locale)
    }
    nonisolated static func onlineButUnreachable(_ mac: String, device: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.onlineButUnreachable", "\(mac) is online, but this \(device) can't reach it.", locale)
    }
    nonisolated static func notConnected(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.notConnected", "\(mac) isn't connected", locale)
    }
    nonisolated static func teammatesMac(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.teammatesMac", "\(mac) belongs to a teammate", locale)
    }
    nonisolated static func onlyOwnerOpens(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.onlyOwnerOpens", "Only the account that added \(mac) can open its workspaces.", locale)
    }
    nonisolated static func noWorkspacesOn(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.noWorkspacesOn", "No workspaces on \(mac)", locale)
    }
    nonisolated static func cantTakeNewYet(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.cantTakeNewYet", "\(mac) can't take new workspaces yet. Update cmux on the Mac.", locale)
    }
    nonisolated static func startingCmux(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.startingCmux", "Starting cmux on \(mac)…", locale)
    }
    nonisolated static func restoringWorkspaces(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.restoringWorkspaces", "Restoring workspaces on \(mac)…", locale)
    }

    // MARK: Closing a busy tab

    nonisolated static func closeTabTitle(_ title: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.closeTab", "Close \u{201C}\(title)\u{201D}?", locale)
    }
    nonisolated static func closeTabsTitle(_ count: Int, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.closeTabs", "Close \(count) tabs?", locale)
    }
    nonisolated static func stillWorking(_ agent: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.stillWorking", "\(agent) is still working.", locale)
    }
    nonisolated static func stillRunning(_ programs: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.stillRunning", "Still running: \(programs).", locale)
    }

    // MARK: Notices

    nonisolated static func connectFirst(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.connectFirst", "Connect to \(mac) first.", locale)
    }
    nonisolated static func workspaceGone(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.workspaceGone", "This workspace is no longer on \(mac).", locale)
    }
    nonisolated static func chatNotificationsOn(_ device: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.chatNotificationsOn", "Notifications from this chat are on again on this \(device).", locale)
    }
    nonisolated static func chatNotificationsQuiet(_ device: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.chatNotificationsQuiet", "This chat's notifications arrive quietly on this \(device).", locale)
    }

    // MARK: Panes, tabs, browser and the New Workspace button

    nonisolated static func closesPanes(_ count: Int, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.closesPanes", "This closes \(count) panes on the Mac.", locale)
    }
    nonisolated static func leftSide(_ percent: Int, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.leftSide", "Left side \(percent)%", locale)
    }
    nonisolated static func topSide(_ percent: Int, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.topSide", "Top side \(percent)%", locale)
    }
    nonisolated static func paneLayout(_ count: Int, panes: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.paneLayout", "Layout of \(count) panes: \(panes)", locale)
    }
    nonisolated static func inTabGroup(_ group: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.inTabGroup", "In tab group \(group)", locale)
    }
    nonisolated static func tabGroupMenu(_ group: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.tabGroupMenu", "Tab Group: \(group)…", locale)
    }
    nonisolated static func simulatorOn(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.simulatorOn", "Simulator on \(mac)", locale)
    }
    nonisolated static func mirrorFrom(_ mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.mirrorFrom", "Mirror from \(mac)", locale)
    }
    nonisolated static func openOn(_ device: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.openOn", "Open on \(device)", locale)
    }
    nonisolated static func addressLabel(_ address: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.addressLabel", "Address, \(address)", locale)
    }
    nonisolated static func createsAgentChat(in folder: String, on mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.createsAgentChat", "Creates a workspace with an agent chat in \(folder) on \(mac)", locale)
    }
    nonisolated static func createsTerminal(on mac: String, locale: Locale? = nil) -> String {
        text("mobile.workspaces.plain.createsTerminal", "Creates a workspace with a terminal on \(mac)", locale)
    }
}
