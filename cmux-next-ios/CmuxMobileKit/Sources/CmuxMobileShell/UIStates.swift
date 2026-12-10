#if os(iOS)
import Foundation

/// Named UI states for screenshots (CMUX-2258): `-CmuxState NAME` (or several, `-CmuxState a,b`) opens the
/// app on one screen in a known state, so a UI change shows the states it touches before and after at
/// the cost of one launch each. This is the one catalog: each feature adds its states here, one line
/// each, as the DEBUG flags that reach that state and the source paths (under `cmux-next-ios/`) whose
/// change can alter it. `scripts/ui-states.py` reads these lines: which states a change touches, and
/// the launch line of each. DEBUG builds only (the flags it expands to are read only in DEBUG).
public enum UIStates {
    public struct Entry: Sendable, Equatable {
        public let name: String
        public let arguments: [String]
        public let touches: [String]

        init(_ name: String, _ arguments: [String], touches: [String]) {
            (self.name, self.arguments, self.touches) = (name, arguments, touches)
        }
    }

    public static let flag = "-CmuxState"

    // One state per line: `.init("name", [flags], touches: [paths]),` (ui-states.py parses this form).
    public static let catalog: [Entry] = [
        // Setup (CmuxMobileOnboarding)
        .init("setup.welcome", ["-cmux-mobile-setup"], touches: ["CmuxMobileKit/Sources/CmuxMobileOnboarding/"]),
        .init("setup.welcome-error", ["-cmux-mobile-setup", "-cmux-mobile-welcome-error"], touches: ["CmuxMobileKit/Sources/CmuxMobileOnboarding/"]),
        .init("setup.team", ["-cmux-mobile-setup-step", "team"], touches: ["CmuxMobileKit/Sources/CmuxMobileOnboarding/"]),
        .init("setup.connect-mac", ["-cmux-mobile-setup-step", "pairMac"], touches: ["CmuxMobileKit/Sources/CmuxMobileOnboarding/"]),
        .init("setup.connect-mac-asking", ["-cmux-mobile-setup-step", "pairMac", "-cmux-mobile-setup-approval", "asking"], touches: ["CmuxMobileKit/Sources/CmuxMobileOnboarding/"]),
        .init("setup.connect-mac-refused", ["-cmux-mobile-setup-step", "pairMac", "-cmux-mobile-setup-approval", "refused"], touches: ["CmuxMobileKit/Sources/CmuxMobileOnboarding/"]),
        .init("setup.no-mac", ["-cmux-mobile-setup-no-mac"], touches: ["CmuxMobileKit/Sources/CmuxMobileOnboarding/"]),
        .init("setup.never-paired", ["-cmux-mobile-setup-never-paired"], touches: ["CmuxMobileKit/Sources/CmuxMobileOnboarding/"]),
        .init("setup.notifications", ["-cmux-mobile-setup-step", "notifications"], touches: ["CmuxMobileKit/Sources/CmuxMobileOnboarding/", "CmuxMobileKit/Sources/CmuxMobileNotifications/"]),
        .init("setup.permissions", ["-cmux-mobile-setup-step", "permissions"], touches: ["CmuxMobileKit/Sources/CmuxMobileOnboarding/"]),
        // The tabs (CmuxMobileShell and each tab's module)
        .init("tab.home", ["-cmux-mobile-tab", "home"], touches: ["CmuxMobileKit/Sources/CmuxMobileShell/", "CmuxMobileKit/Sources/CmuxMobileChief/"]),
        .init("tab.workspaces", ["-cmux-mobile-tab", "workspaces"], touches: ["CmuxMobileKit/Sources/CmuxMobileShell/", "CmuxMobileKit/Sources/CmuxMobileWorkspaces/"]),
        .init("tab.feed", ["-cmux-mobile-tab", "feed"], touches: ["CmuxMobileKit/Sources/CmuxMobileShell/", "CmuxMobileKit/Sources/CmuxMobileFeed/"]),
        .init("tab.settings", ["-cmux-mobile-tab", "settings"], touches: ["CmuxMobileKit/Sources/CmuxMobileShell/", "CmuxMobileKit/Sources/CmuxMobileSettings/"]),
        .init("sidebar.open", ["-cmux-mobile-sidebar-open"], touches: ["CmuxMobileKit/Sources/CmuxMobileShell/", "CmuxMobileKit/Sources/CmuxMobileWorkspaces/"]),
        // Settings pages (CmuxMobileSettings; `SettingsRoute` case names)
        .init("settings.account", ["-cmux-mobile-settings-page", "account"], touches: ["CmuxMobileKit/Sources/CmuxMobileSettings/", "CmuxMobileKit/Sources/CmuxMobileAuth/"]),
        .init("settings.team", ["-cmux-mobile-settings-page", "team"], touches: ["CmuxMobileKit/Sources/CmuxMobileSettings/"]),
        .init("settings.devices", ["-cmux-mobile-settings-page", "devices"], touches: ["CmuxMobileKit/Sources/CmuxMobileSettings/"]),
        .init("settings.terminal", ["-cmux-mobile-settings-page", "terminal"], touches: ["CmuxMobileKit/Sources/CmuxMobileSettings/", "CmuxMobileKit/Sources/CmuxMobileTerminal/"]),
        .init("settings.terminal-sizing", ["-cmux-mobile-settings-page", "terminalSizing"], touches: ["CmuxMobileKit/Sources/CmuxMobileSettings/", "CmuxMobileKit/Sources/CmuxMobileTerminal/"]),
        .init("settings.composer", ["-cmux-mobile-settings-page", "composer"], touches: ["CmuxMobileKit/Sources/CmuxMobileSettings/"]),
        .init("settings.browser", ["-cmux-mobile-settings-page", "browser"], touches: ["CmuxMobileKit/Sources/CmuxMobileSettings/", "CmuxMobileKit/Sources/CmuxMobileBrowserStream/"]),
        .init("settings.notifications", ["-cmux-mobile-settings-page", "notifications"], touches: ["CmuxMobileKit/Sources/CmuxMobileSettings/", "CmuxMobileKit/Sources/CmuxMobileNotifications/"]),
        .init("settings.folder-access", ["-cmux-mobile-settings-page", "folderAccess"], touches: ["CmuxMobileKit/Sources/CmuxMobileSettings/"]),
        .init("settings.accent-color", ["-cmux-mobile-settings-page", "accentColor"], touches: ["CmuxMobileKit/Sources/CmuxMobileSettings/", "CmuxMobileKit/Sources/CmuxMobileDesign/"]),
        .init("settings.acknowledgements", ["-cmux-mobile-settings-page", "acknowledgements"], touches: ["CmuxMobileKit/Sources/CmuxMobileSettings/"]),
        // Recorded fixtures (DemoDriver: no person's names, no live Mac)
        .init("home.offline", ["-cmux-mobile-demo", "retry-home-offline"], touches: ["CmuxMobileKit/Sources/CmuxMobileShell/", "CmuxMobileKit/Sources/CmuxMobileChief/"]),
        .init("home.failed", ["-cmux-mobile-demo", "retry-home-failed"], touches: ["CmuxMobileKit/Sources/CmuxMobileShell/", "CmuxMobileKit/Sources/CmuxMobileChief/"]),
        .init("workspaces.list", ["-cmux-mobile-demo", "workspaces"], touches: ["CmuxMobileKit/Sources/CmuxMobileWorkspaces/"]),
        .init("workspaces.empty-groups", ["-cmux-mobile-demo", "workspaces-empty-groups"], touches: ["CmuxMobileKit/Sources/CmuxMobileWorkspaces/"]),
        .init("feed.empty", ["-cmux-mobile-demo", "retry-feed-empty"], touches: ["CmuxMobileKit/Sources/CmuxMobileFeed/"]),
        .init("feed.offline", ["-cmux-mobile-demo", "retry-feed-offline"], touches: ["CmuxMobileKit/Sources/CmuxMobileFeed/"]),
        .init("terminal.idle", ["-cmux-mobile-demo", "ws-terminal-idle"], touches: ["CmuxMobileKit/Sources/CmuxMobileTerminal/"]),
        .init("terminal.composer", ["-cmux-mobile-demo", "ws-terminal-composer"], touches: ["CmuxMobileKit/Sources/CmuxMobileTerminal/"]),
        .init("chat.approve", ["-cmux-mobile-demo", "approve"], touches: ["CmuxMobileKit/Sources/CmuxMobileAgentChat/", "CmuxMobileKit/Sources/CmuxMobileNotifications/"]),
        .init("new-message", ["-cmux-mobile-demo", "new-message"], touches: ["CmuxMobileKit/Sources/CmuxMobileWorkspaces/", "CmuxMobileKit/Sources/CmuxMobileShell/"]),
    ]

    /// The state named `name`, nil when the catalog has none.
    public static func entry(_ name: String) -> Entry? { catalog.first { $0.name == name } }

    /// `arguments` with each `-CmuxState NAME[,NAME…]` replaced by those states' flags, in order, plus
    /// `-cmux-mobile-no-restore` (a state never opens on the last place). An unknown name expands to nothing.
    public static func expand(_ arguments: [String]) -> [String] {
        guard arguments.contains(flag) else { return arguments }
        var out: [String] = [], index = arguments.startIndex
        while index < arguments.endIndex {
            if arguments[index] == flag, index + 1 < arguments.endIndex {
                out += arguments[index + 1].split(separator: ",").flatMap { entry(String($0))?.arguments ?? [] }
                index += 2
            } else {
                out.append(arguments[index])
                index += 1
            }
        }
        return out + ["-cmux-mobile-no-restore"]
    }
}
#endif
