import Foundation

/// A launch that is a guest on the person's Mac, beside their own cmux: an agent's no-activate launch
/// (`CMUX_NEXT_NO_ACTIVATE=1`) or a side instance (a `cmux app try` copy, known by its `.side-` bundle id).
///
/// A guest never comes back by itself and never adds a second menu bar icon (Leo 2026-12-03, a try copy
/// that loginwindow reopened at his next login, a day after its lane: "why are there 3 opened things?").
public struct GuestLaunch {
    public init() {}
    /// The environment variable that gives a side instance its menu bar item back, to try a menu bar change.
    public static let menuBarOverrideKey = "CMUX_SIDE_MENU_BAR"

    /// Whether this launch is a guest.
    public static func isGuest(noActivate: Bool, bundleID: String?) -> Bool {
        noActivate || OtherAppContainers.isSideInstance(bundleID: bundleID)
    }

    /// Whether loginwindow may reopen this app at the next login: never for a guest, which would come back
    /// without the environment its launcher gave it and with no owner to end it.
    public static func relaunchesAtLogin(noActivate: Bool, bundleID: String?) -> Bool {
        !isGuest(noActivate: noActivate, bundleID: bundleID)
    }

    /// Whether this launch puts a cmux item in the menu bar: the person's own cmux does; an agent launch never;
    /// a side instance only with `CMUX_SIDE_MENU_BAR=1` in its environment.
    public static func showsMenuBarExtra(noActivate: Bool, bundleID: String?, environment: [String: String]) -> Bool {
        if noActivate { return false }
        if OtherAppContainers.isSideInstance(bundleID: bundleID) { return environment[menuBarOverrideKey] == "1" }
        return true
    }
}
