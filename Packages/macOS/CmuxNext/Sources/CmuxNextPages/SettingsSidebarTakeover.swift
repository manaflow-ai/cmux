public import AppKit
public import CmuxNextDesign
public import CmuxNextSettings

/// Settings in the app sidebar (`window.settingsPresentation` "sidebar", cmux#74454 prototype, as Capy
/// draws its settings). While Settings is a window's shown top page, the window's sidebar and chrome
/// step aside as for a fullscreen page (the App's `WindowRootView.presentsPage`), the page fills the
/// window under the traffic lights' row, which stays a grab strip (``PageTopRowView``), and the page
/// draws its sections in the sidebar's column with Back to App on top (`data-settings-sidebar="taken"`
/// on its `<html>`, ``SettingsLeavePage``). Any other content gives the sidebar back. The App's
/// `WindowController.applySettingsSidebar` runs this on every content swap and settings change.
@MainActor
public struct SettingsSidebarTakeover {
    public init() {}
    /// Whether Settings takes the sidebar: it is the shown top page (`showsSettings`), no fullscreen
    /// browser page has the window (`browserPresents`), and `root` says `sidebar`.
    public static func wanted(showsSettings: Bool, browserPresents: Bool, root: JSONValue?) -> Bool {
        showsSettings && !browserPresents && root.map { SettingsPresentationSetting().takesSidebar(in: $0) } == true
    }

    /// Marks the Settings page inside `view` (its top page view), so the page draws Back to App.
    public static func mark(_ on: Bool, in view: NSView?) {
        var queue = view.map { [$0] } ?? []
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if let page = next as? PageWebView { return page.setDocumentAttribute("settings-sidebar", on ? "taken" : "off") }
            queue += next.subviews
        }
    }

    /// Shows the traffic lights' row at `root`'s top (or removes it), and moves `topPin`, the page's top
    /// pin while it has the whole window, under the row (back to the window's edge when off).
    public static func placeTopRow(_ on: Bool, in root: NSView, topPin: NSLayoutConstraint?) {
        let height = on ? max(Metrics.tabStripHeight, Metrics.titlebarHeight) : 0
        topPin?.constant = height
        let row = root.subviews.first { $0 is PageTopRowView }
        guard on else { row?.removeFromSuperview(); return }
        let view = row ?? PageTopRowView(frame: .zero)
        let top = root.isFlipped ? 0 : root.bounds.maxY - height
        view.frame = CGRect(x: 0, y: top, width: root.bounds.width, height: height)
        view.autoresizingMask = root.isFlipped ? [.width, .maxYMargin] : [.width, .minYMargin]
        if view.superview !== root { root.addSubview(view) }
    }
}

/// The traffic lights' row over Settings while it has the app sidebar: a press moves the window (a
/// double-click runs the titlebar action, `TitlebarDragPolicy`). It draws nothing: the window's surface
/// shows through.
public final class PageTopRowView: NSView, TitlebarPressDeciding {
    public override var mouseDownCanMoveWindow: Bool { true }
    public func titlebarPress(atWindowPoint windowPoint: CGPoint) -> TitlebarPress { .movesWindow }
}

/// `cmux.settings.leave`, Back to App while Settings has the app sidebar: `leave` makes the window that
/// shows Settings on top leave it for what it showed before, true when one did.
@MainActor
public final class SettingsLeavePage: PageProvider {
    public static let op = "cmux.settings.leave"
    private let leave: @MainActor () -> Bool

    public init(leave: @escaping @MainActor () -> Bool) {
        self.leave = leave
    }

    public func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue {
        ["left": .bool(leave())]
    }
}
