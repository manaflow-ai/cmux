import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextTabs

/// The words of the picture rows' failure messages and logs (``NewTabPageAtItsFrameTests``): what the pane, its hold and
/// its picture lookup show at one moment of a row.
extension NewTabPageAtItsFrameTests {
    /// What a cold page's picture lookup sees now, for a failure message: the shown page's row and whether it stands in at
    /// once, the look of a lookup for it in the pane, the look the picture was stored with, and the pane's shown and
    /// selected tabs.
    static func pictureState(_ pane: PaneController, stored: AgentPaneNewTabFrame.Look) -> String {
        let host = pane.view.contentHost, size = host.bounds.size, page = pane.view.content as? AgentPaneView
        let lookup = page.flatMap { AgentPaneNewTabFrame.shared.look(in: host, size: size, row: $0.newTabRow(in: size)) }
        return "page row \(page.map { $0.newTabRow(in: size) } ?? -1), stands in \(page?.standsInAtOnce ?? false), lookup \(String(describing: lookup)), "
            + "stored \(stored), window scale \(host.window?.backingScaleFactor ?? 0), shown \(pane.currentTabKey ?? "none"), selected \(pane.stripModel.selectedID?.rawValue ?? "none")"
    }

    /// The two-limit row's state at one moment: the tab the pane shows, the tab its strip selects, whether the hold
    /// still owns the selection, and whether it still keeps `kept` (the view kept before the second key).
    static func selectionState(_ pane: PaneController, kept: NSView) -> String {
        let hold = pane.view.paintHold
        return "shown \(pane.currentTabKey ?? "none"), selected \(pane.stripModel.selectedID?.rawValue ?? "none"), "
            + "owns selection \(hold.ownsSelection), keeps the same view \(hold.kept === kept)"
    }

    /// Which hold keeps a view at the second Cmd-T of a picture row (rows that took a hold although a picture of an
    /// equal look was held): the setup page's own hold, still live because that page never paints here (the view kept
    /// before the key is kept after it), or a new hold begun at the key (it keeps the setup page).
    static func keptState(_ pane: PaneController, before: NSView?, setupPage: NSView) -> String {
        let now = pane.view.paintHold.kept
        let name = { (view: NSView?) in view.map { "\(type(of: $0))@\(UInt(bitPattern: ObjectIdentifier($0).hashValue))" } ?? "none" }
        return "kept before the key \(name(before)), kept now \(name(now)), the same view \(before != nil && before === now), "
            + "now the setup page \(now === setupPage)"
    }

    /// The content host's sizes around a picture row's Cmd-T, for a failure message: just before the key (what the picture
    /// lookup at the show's decision reads), the pane size the picture was stored for, after the frame, and the strip; and
    /// whether the kept view is a New Tab page (the pane's tab before the key) and has painted.
    static func sizeState(_ pane: PaneController, atKey: CGSize, stored: CGSize) -> String {
        let kept = pane.view.paintHold.kept as? AgentPaneView
        return "host size before the key \(atKey), stored picture size \(stored), host size after the frame \(pane.view.contentHost.bounds.size), "
            + "strip height \(pane.view.stripHeight), kept is a New Tab page \(kept.map { $0.model.newTab != nil } ?? false), kept painted \(kept?.model.hasPainted ?? false)"
    }

    /// The omnibar rows a cold page's picture lookup can read, for a picture row's log after its frame: the main screen's
    /// backing scale (or none), the pane window's, the shown page's row on the main screen's pixels (what a page out of a
    /// window measured before the lookup passed the host's scale: its fallback scale, 2 with no main screen), on the
    /// window's pixels (the lookup's row now), its row in the window after install, and the stored look's row.
    static func rowLine(_ pane: PaneController, stored: AgentPaneNewTabFrame.Look) -> String {
        let host = pane.view.contentHost, size = host.bounds.size, page = pane.view.content as? AgentPaneView
        let main = NSScreen.main?.backingScaleFactor, window = host.window?.backingScaleFactor
        return "main screen scale \(main.map { "\($0)" } ?? "no main screen"), window scale \(window.map { "\($0)" } ?? "no window"), "
            + "row on the main screen's pixels \(page.map { $0.newTabRow(in: size, scale: main ?? 2) } ?? -1), "
            + "row on the window's pixels \(page.map { $0.newTabRow(in: size, scale: window) } ?? -1), "
            + "row after install \(page.map { $0.newTabRow(in: size) } ?? -1), stored look row \(stored.row), page shown \(page != nil)"
    }

    /// What the pane shows just before a picture row's Cmd-T, for a failure message: its content view, whether that is a
    /// New Tab page and has painted, and whether a picture (`launchImageView`) shows.
    static func contentState(_ pane: PaneController) -> (view: NSView?, words: String) {
        let view = pane.view.content, page = view as? AgentPaneView
        return (view, "content \(view.map { "\(type(of: $0))@\(UInt(bitPattern: ObjectIdentifier($0).hashValue))" } ?? "none"), a New Tab page \(page?.model.newTab != nil), "
            + "painted \(page?.model.hasPainted ?? false), picture shows \(pane.view.launchImageView != nil)")
    }

    /// After a picture row's frame: whether the kept view is the content from before the key, and the picture's state.
    static func keptAfter(_ pane: PaneController, before: NSView?) -> String {
        "kept is the content before the key \(before != nil && pane.view.paintHold.kept === before), picture shows \(pane.view.launchImageView != nil), "
            + "picture frame \(pane.view.launchImageView.map { "\($0.frame)" } ?? "none")"
    }
}
