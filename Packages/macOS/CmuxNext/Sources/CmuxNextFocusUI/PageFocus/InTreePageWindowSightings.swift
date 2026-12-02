public import AppKit
import CmuxNextDesign

/// Which page child windows a window's overlay placement serves, and, with in-tree pages on (``InTreePages``), each
/// Chromium page window that still shows over the window: counted once per appearance
/// (``InTreeRetiredGuards/dividerCatchers``) and described (``sightings``, `debug.layers` `retired_page_windows`), so a
/// check names the window instead of only seeing a count. One per window (its `WindowOverlayLayer`).
@MainActor
public struct InTreePageWindowSightings {
    /// The page child windows seen on screen now (by window number), each counted once.
    private var seen: Set<Int> = []
    /// The last page child windows that showed, newest last (at most 16); must stay empty with in-tree pages on.
    public private(set) var sightings: [String] = []

    public init() {}

    /// The child windows the placement serves out of `content` (the window's page child windows). With in-tree pages
    /// on, only a page window the person can see: a Chromium page window (`CefNSWindow`) or a content panel, drawn
    /// (alpha above 0), with a size, over the window. AppKit's helpers (`TUINSWindow`, the text input and cursor
    /// accessory; `NSCampoLightweightUIHostWindow`) and Chromium's headless (alpha 0) or parked (far off screen) page
    /// windows are no page on screen: counted, they put the window on the overlay panel for good (user, 34f21f2f).
    /// With the mode off every page is a window and the rule is as before.
    public static func shownPageWindows(_ content: [NSWindow], over window: NSWindow) -> [NSWindow] {
        guard InTreePages.shared.isActive else { return content }
        return content.filter { isShownPageWindow($0, over: window) }
    }

    public static func isShownPageWindow(_ child: NSWindow, over window: NSWindow) -> Bool {
        guard child.isChromiumPageWindow || child is ContentChildPanel, child.isVisible, child.alphaValue > 0 else { return false }
        let frame = child.frame
        return frame.width >= 1 && frame.height >= 1 && frame.intersects(window.frame)
    }

    /// Notes the page windows the placement serves now (``shownPageWindows(_:over:)``); nothing with the mode off.
    public mutating func note(_ pageWindows: [NSWindow]) {
        guard InTreePages.shared.isActive else {
            seen.removeAll()
            return
        }
        let chromiumPages = pageWindows.filter(\.isChromiumPageWindow) // a content panel is the app's own, no retired page
        for child in chromiumPages where !seen.contains(child.windowNumber) {
            InTreeRetiredGuards.shared.fired(.dividerCatchers)
            sightings.append(Self.describe(child))
            if sightings.count > 16 { sightings.removeFirst() }
        }
        seen = Set(chromiumPages.map(\.windowNumber))
    }

    static func describe(_ child: NSWindow) -> String {
        let f = child.frame
        let content = child.contentView.map { String(describing: type(of: $0)) } ?? "nil"
        let delegate = child.delegate.map { String(describing: type(of: $0)) } ?? "nil"
        return "\(NSStringFromClass(type(of: child))) #\(child.windowNumber) frame=(\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),"
            + "\(Int(f.height))) alpha=\(child.alphaValue) level=\(child.level.rawValue) content=\(content) delegate=\(delegate) "
            + "ignoresMouse=\(child.ignoresMouseEvents) uptime=\(Int(ProcessInfo.processInfo.systemUptime * 1000))"
    }
}
