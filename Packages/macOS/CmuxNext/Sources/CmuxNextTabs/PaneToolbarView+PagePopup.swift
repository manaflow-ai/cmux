public import AppKit
public import CmuxNextDesign

/// A native tool whose click menu the page draws (RFD 0207; Leo 2026-12-09: "can you have the swift buttons then the
/// display is in react? the popover/react?"): the button asks the page to open it at its frame, lights while it is
/// open and takes the keyboard back after Escape.
extension PaneToolbarView {
    /// Opens, or closes when it is open, the page's popup for `item` at `button`.
    /// - Returns: false when the page could not take it.
    func togglePagePopup(_ item: PaneTabRowTool, from button: TitlebarBandButton) -> Bool {
        if pagePopup?.id == item.id {
            onNativeToolPopupClose?(item.id)
            endPagePopup()
            return true
        }
        guard let open = onNativeToolPopup, button.window != nil else { return false }
        closeOpenPagePopup()
        guard open(item.id, button.convert(button.bounds, to: nil)) else { return false }
        pagePopup = (item.id, reveal.hold())
        applyTint()
        return true
    }

    /// Closes the page's open popup, if any, as a press outside a web menu does: a press of another native button is
    /// one, though it never reaches the page (Session Info pressed under an open "..." left both open, 2026-12-09).
    func closeOpenPagePopup() {
        guard let open = pagePopup else { return }
        onNativeToolPopupClose?(open.id)
        endPagePopup()
    }

    func endPagePopup() {
        pagePopup?.hold?.release()
        pagePopup = nil
        applyTint()
    }

    /// The page closed the popup of `toolID` (`pane.tabRowTools.popupClosed`): the button unlights and, after Escape,
    /// takes the keyboard back, as a web menu returns focus to its trigger.
    public func pagePopupClosed(toolID: String, reason: String) {
        guard pagePopup?.id == toolID else { return }
        endPagePopup()
        guard reason == "escape", let index = nativeItems.firstIndex(where: { $0.id == toolID }),
              nativeButtons.indices.contains(index), let window else { return }
        let button = nativeButtons[index]
        button.takesKeyFocus = true
        FocusRoute(.person, "Escape closed the page popup: back to its button").moveKeyboard(in: window, to: button)
    }

    /// A press of a tool with a click menu: the page's popup when the page draws it (RFD 0207), else its rows as a menu.
    func pressMenu(_ item: PaneTabRowTool, _ button: TitlebarBandButton?) -> NSMenu? {
        if item.popup, let button, togglePagePopup(item, from: button) { return nil }
        return menu(for: item)
    }
}
