import Foundation

/// How Settings > Appearance draws its Light / Dark / System cards (I39). Aziz, 2026-12-03: "The
/// appearance cards in Settings look really nice but they copy Claude verbatim. Come up with several
/// options equally creative and beautiful but unique to us." ``current`` is the shipped look (a page
/// with two text lines and a dot, a diagonal split for System: Claude's); the others are cmux's own
/// directions, built side by side until one is picked.
///
/// DEBUG and Demo builds pick one with the DEV switch `settings.appearanceCards` (``switchName``);
/// release builds ignore the switch and always draw ``current``.
public enum AppearanceCardStyle: String, CaseIterable, Sendable {
    /// Today's cards: two text lines and a dot on a page, System split on the diagonal.
    case current
    /// A miniature terminal: a `cmux` prompt line, output and the cursor. The chosen card's cursor is
    /// solid, a focused terminal's; the others are hollow. System is two split panes.
    case prompt
    /// A miniature cmux window on the Mac: tab strip, a sidebar of agents with their status dots and a
    /// pane. The chosen card's window is the active one (colored traffic lights). System is a light
    /// and a dark window, one over the other.
    case workspace
    /// The cmux chevron alone. The chosen card's chevron lights in the brand gradient; System's light
    /// and dark meet along a chevron.
    case chevron
    /// Type-led: the mode's name set in monospace as a command line, the chosen one behind the prompt
    /// chevron with a cursor. System's name inverts across its light and dark halves.
    case type
    /// Liquid Glass: a glass pane with a prompt line over a cmux-colored wallpaper. System's wallpaper
    /// runs from day to night under the glass.
    case glass

    /// The DEV switch's name; its key is `devswitch.settings.appearanceCards`.
    public static let switchName = "settings.appearanceCards"
    /// The `UserDefaults` key Settings reads.
    public static var switchKey: String { DevSwitches.key(switchName) }

    /// Whether this build reads the switch: DEBUG and Demo builds do, release builds never.
    #if DEBUG
    public static let readsDevSwitch = true
    #else
    public static let readsDevSwitch = false
    #endif

    /// The style for a stored switch value: the named style when this build reads the switch and the
    /// value names one, else ``current``.
    public static func resolve(stored: String?, readsDevSwitch: Bool = AppearanceCardStyle.readsDevSwitch) -> AppearanceCardStyle {
        guard readsDevSwitch, let stored, let style = AppearanceCardStyle(rawValue: stored) else { return .current }
        return style
    }
}
