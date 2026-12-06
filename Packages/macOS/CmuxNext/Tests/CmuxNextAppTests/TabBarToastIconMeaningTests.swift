import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// The tab bar's + and a toast's buttons say what they do (affordance audit 2026-10-21): the +
/// names New Tab and its shortcut, one line (a1315's cut 1: a tooltip is the name and the shortcut); an Undo toast's button shows the
/// Cmd-Z that also runs it (the web toast stack draws the buttons and their identifiers).
@MainActor @Suite(.serialized, .closesItsWindows) struct TabBarToastIconMeaningTests {
    @Test func theNewTabPlusSaysNewTabAndShowsItsShortcut() {
        let strip = TabStripView(model: TabStripModel(tabs: [TabItem(id: TabID("t0"), title: "zsh")], selectedID: TabID("t0")))
        #expect(strip.newTabButton.themedToolTip == Strings.axNewTab)
        #expect(strip.newTabButton.accessibilityLabel() == Strings.axNewTab)

        // The key is New Tab's binding as it is now (`themedToolTipAction`), read as the tooltip shows: a rebind shows at once.
        var shortcut: String? = "⌘T"
        let saved = DesignSettings.shared.actionShortcuts.display
        defer { DesignSettings.shared.actionShortcuts.display = saved }
        DesignSettings.shared.actionShortcuts.display = { $0 == "newTab.default" ? shortcut : nil }
        strip.newTabAction = "newTab.default"
        #expect(strip.newTabButton.themedToolTipShortcut == "⌘T")
        shortcut = "⌃⌘T"
        #expect(strip.newTabButton.themedToolTipShortcut == "⌃⌘T")
        shortcut = nil
        #expect(strip.newTabButton.themedToolTipShortcut == nil, "a cleared key shows none")
        #expect(strip.newTabButton.themedToolTip == Strings.axNewTab)
    }

    /// The screen bar's + makes a screen: it keeps no New Tab tooltip.
    @Test func aStripCanDropThePlusTooltip() {
        let strip = TabStripView(model: TabStripModel())
        strip.newTabToolTip = nil
        #expect(strip.newTabButton.themedToolTip == nil)
    }

    /// An Undo toast is shown with its key (the host draws ⌘Z on its button); a Reopen (not an
    /// Undo) has no key.
    @Test func anUndoToastShowsCmdZAndAReopenNone() throws {
        let host = ShownToastHost()
        let center = CmuxToastCenter(host: host)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 120), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        defer { window.closeAfterTest() }
        let undo = center.show(CmuxToast(id: "tab-closed", message: "Closed “zsh”", action: .undo()), in: window)
        let shownUndo = try #require(host.shown.last)
        #expect(shownUndo.toast.action?.title == CmuxToastStrings.undo)
        #expect(shownUndo.showsUndoKey)
        undo.dismiss()

        let reopen = center.show(CmuxToast(id: "window-closed", message: "Closed a window", action: .reopen()), in: window)
        let shownReopen = try #require(host.shown.last)
        #expect(shownReopen.toast.action?.title == CmuxToastStrings.reopen)
        #expect(!shownReopen.showsUndoKey)
        reopen.dismiss()
    }
}

/// Keeps the window's toasts as the center last showed them.
@MainActor
private final class ShownToastHost: CmuxToastHosting {
    private(set) var shown: [CmuxToastShown] = []
    func show(_ toasts: [CmuxToastShown], in window: NSWindow, center: CmuxToastCenter) { shown = toasts }
}
