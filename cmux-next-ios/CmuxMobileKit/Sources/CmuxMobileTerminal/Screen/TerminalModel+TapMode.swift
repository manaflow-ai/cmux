#if os(iOS)
import UIKit

/// Tap Mode: a terminal tab where the keyboard never comes up. A tap on the rows does what it
/// does with the keyboard up, minus raising it: it ends a selection, opens a link, or clicks a
/// full-screen app's button or row; a drag scrolls, a long press selects. The key row stays (Esc,
/// arrows, ^C drive a full-screen app without a keyboard); the composer steps aside, and the key
/// row's first key shows the mode (a hand) and is the way out.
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
