import Foundation

/// Settings > Internal: the choices only the team's own TestFlight build offers, cmux INTERNAL
/// (`dev.cmux.app.internal`). No other shipping build shows the section or reads what it stores:
/// the App Store build and the public beta run every choice at its default.
///
/// It is not the Developer page (DEBUG and Demo builds, `DeveloperOptions`, `DevSwitches`): that
/// one is compiled out of every shipping build, and a shipping build removes what it stored. This
/// is for a choice the team wants to live with on real phones before it is made for everyone.
public enum InternalSettings {
    /// cmux INTERNAL's bundle id (the TestFlight and TestFlightStaging configurations).
    public static let bundleIdentifier = "dev.cmux.app.internal"
    /// DEBUG and Demo builds only: `CMUX_MOBILE_INTERNAL_SETTINGS=1` in the launch environment
    /// shows the section in a build that is not cmux INTERNAL (a simulator has no TestFlight build).
    public static let environmentKey = "CMUX_MOBILE_INTERNAL_SETTINGS"

    /// Whether a build with this bundle id, launched with this environment, has the section.
    public static func isOffered(bundleIdentifier: String?, environment: [String: String]) -> Bool {
        if bundleIdentifier == Self.bundleIdentifier { return true }
        #if DEBUG
        return environment[environmentKey] == "1"
        #else
        return false
        #endif
    }

    /// Whether this build has the section.
    public static let isAvailable = isOffered(bundleIdentifier: Bundle.main.bundleIdentifier,
                                              environment: ProcessInfo.processInfo.environment)

    // MARK: The Workspaces list's scroll indicator

    /// `UserDefaults` key: how the Workspaces list shows where it is among all its workspaces.
    public static let workspacesIndicatorKey = "cmuxMobile.internal.workspacesIndicator"
    /// The choice when nothing is stored: every build's (`WorkspacesIndicatorMode.standard`).
    public static let workspacesIndicatorDefault = "app"
    /// What the section offers, in picker order. `app`: the app draws the indicator, at the place
    /// in the whole list. `length`: the system's own indicator, on a list as long as all its rows.
    public static let workspacesIndicators: [(value: String, title: String)] = [
        ("app", "Drawn by cmux"),
        ("length", "System, on the Full-Length List"),
    ]

    /// The stored choice, where the section is offered and the value is one it offers.
    public static func workspacesIndicator(in defaults: UserDefaults = .standard, available: Bool = isAvailable) -> String? {
        guard available, let value = defaults.string(forKey: workspacesIndicatorKey),
              workspacesIndicators.contains(where: { $0.value == value }) else { return nil }
        return value
    }

    /// The choice this launch runs with, read once: the list is built for one of them, and a
    /// change in Settings takes effect at the next launch.
    public static let launchWorkspacesIndicator: String? = workspacesIndicator()

    // MARK: The chat's scroll indicator

    /// `UserDefaults` key: what the chat transcript's scroll indicator shows its place in.
    public static let chatIndicatorKey = "cmuxMobile.internal.chatIndicator"
    /// The choice when nothing is stored: every build's (`DevSwitch.chatIndicator`'s default).
    public static let chatIndicatorDefault = "pages"
    /// What the section offers, in picker order. `pages`: the place in the turns the list holds.
    /// `length`: the list is as long as the whole chat (`ChatListLength`), on the steady list
    /// (`ChatListEngine`), which cmux INTERNAL runs only with this choice.
    public static let chatIndicators: [(value: String, title: String)] = [
        ("pages", "Place in the Loaded Turns"),
        ("length", "Place in the Whole Chat"),
    ]

    /// The stored choice, where the section is offered and the value is one it offers. Read as
    /// each chat opens: a change takes effect in the next chat opened.
    public static func chatIndicator(in defaults: UserDefaults = .standard, available: Bool = isAvailable) -> String? {
        guard available, let value = defaults.string(forKey: chatIndicatorKey),
              chatIndicators.contains(where: { $0.value == value }) else { return nil }
        return value
    }
}
