#if os(iOS)
import CmuxMobileDesign
import UIKit

/// How a terminal tab enters Tap Mode: a prototype of five ways in one build (Settings →
/// Developer → Switches → Tap Mode Entry). The page menu's row works in all of them.
public enum TapModeEntry: String, CaseIterable, Sendable {
    /// A hand key pinned after the compose key: a tap turns the mode on or off; filled while on.
    case handKey
    /// A two-finger tap anywhere on the terminal turns it on or off.
    case twoFingers
    /// Hiding the keyboard with the keyboard key enters it: a tap on the rows no longer brings
    /// the keyboard back; the keyboard key does.
    case hideKey
    /// A long press on the keyboard key (the first prototype).
    case longPress
    /// Only the page menu's row.
    case menuOnly

    public static var current: TapModeEntry {
        UserDefaults.standard.string(forKey: CmuxMobilePreferences.Key.tapModeEntry).flatMap(TapModeEntry.init(rawValue:)) ?? .handKey
    }
}

/// Tap Mode: a terminal tab where the keyboard never comes up. A tap on the rows does what it
/// does with the keyboard up, minus raising it: it ends a selection, opens a link, or clicks a
/// full-screen app's button or row; a drag scrolls, a long press selects. The key row stays (Esc,
/// arrows, ^C drive a full-screen app without a keyboard); the composer dims in place (a tap on
/// it ends the mode and focuses it), so nothing moves; the hand key shows the mode and is the way
/// out.
///
/// On: the page menu's Turn On Tap Mode, or a long press on the keyboard key. Off: the same row,
/// the keyboard key or the compose key (both then raise the keyboard they always raise), or a
/// long press on the key again.
extension TerminalModel {
    /// The page menu's row title for this tab.
    public var tapModeMenuTitle: String {
        tapMode ? String(localized: "Turn Off Tap Mode") : String(localized: "Turn On Tap Mode")
    }

    public func toggleTapMode() {
        setTapMode(!tapMode)
    }

    /// Turns Tap Mode on or off for this tab. On: the keyboard this page holds goes down, and a
    /// toolbar Hide Toolbar took away comes back so the mode's key shows.
    public func setTapMode(_ on: Bool) {
        guard tapMode != on else { return }
        tapMode = on
        if on {
            tapModeAnnouncements += 1
            controller?.hideKeyboard()
            chromeHidden = false
        }
        UISelectionFeedbackGenerator().selectionChanged()
        controller?.dockChanged()
    }
}
#endif
