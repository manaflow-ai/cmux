import CoreGraphics
import Foundation

/// Where a tab Chromium wants to open goes.
nonisolated enum CEFLinkPlacement: Equatable, Sendable {
    /// A cmux tab (or window) with this disposition.
    case tab(BrowserNewTabDisposition)
    /// No new tab: the opener loads the URL (a modified click mapped to
    /// the current tab).
    case opener
    /// No new tab: the opener downloads the URL into the Downloads folder
    /// (`CEFDownloads`).
    case download
    /// Chromium handles it alone (the current tab, an ignored action,
    /// picture in picture): no cmux tab.
    case chromium

    /// The Rust answer (`{"tab": {"_0": "popup"}}`, `{"opener": {}}`, ...); a selected tab when it is missing.
    init(wire: Any?) {
        guard let reply = wire as? [String: Any], let (key, value) = reply.first else { self = .tab(.foregroundTab); return }
        switch key {
        case "opener": self = .opener
        case "download": self = .download
        case "chromium": self = .chromium
        default: self = .tab(((value as? [String: Any])?["_0"] as? String).flatMap(BrowserNewTabDisposition.init(rawValue:)) ?? .foregroundTab)
        }
    }
}

/// The one decision for Chromium link dispositions, through the same
/// `BrowserLinkClickMapping` WebKit uses.
nonisolated enum CEFLinkClicks {
    /// Where a tab Chromium wants to open goes, from Rust (cmux-browser-rules `links.rs`, op
    /// `browser_rules_cef_link_placement`; its doc has the disposition rules). `click` is the last mouse-up on the
    /// requesting page. A selected tab when the library gives no answer.
    static func placement(for disposition: CEFDisposition, userGesture: Bool, click: CEFLinkClickRecord?,
                          now: TimeInterval, mapping: BrowserLinkClickMapping) -> CEFLinkPlacement {
        var request: [String: Any] = ["disposition": disposition.rawValue, "userGesture": userGesture, "now": now, "mapping": mapping.wire]
        if let click { request["click"] = ["gesture": click.gesture.rawValue, "timestamp": click.timestamp] }
        return CEFLinkPlacement(wire: BrowserLinkRulesFFI.rules("cef_link_placement", request))
    }

    /// Pure: the page a mouse event landed on. For a child-window page (`!target.inTree`), only a click
    /// in a child window of the cmux window holding the page's host view counts; a click in the cmux
    /// window itself (`parent` nil) never does. For an in-tree page (`target.inTree`), the page's view
    /// is inside the cmux window itself, so a click in `target.hostWindow` (`parent` nil) counts when
    /// AppKit hit-tested the in-tree page container (`inTreePageHit`), outside native UI over it.
    static func browser(clickedIn window: ObjectIdentifier, parent: ObjectIdentifier?, at point: CGPoint,
                        targets: [CEFClickTarget], inTreePageHit: Bool = false) -> Int32? {
        targets.first { target in
            let matchesWindow = target.inTree
                ? parent == nil && inTreePageHit && target.hostWindow == window
                : parent != nil && parent != window && target.hostWindow == parent
            return matchesWindow && target.frame.contains(point) && !target.occlusions.contains { $0.contains(point) }
        }?.browser
    }
}

/// What the runtime knows when it places a tab Chromium wants to open: the
/// user's mapping, the last click on each Chromium page and the current time.
nonisolated struct CEFLinkContext: Equatable, Sendable {
    var mapping: BrowserLinkClickMapping = .chrome
    /// By browser id; a request only reads its source page's click.
    var clicks: [Int32: CEFLinkClickRecord] = [:]
    /// Seconds since boot, as `NSEvent.timestamp`.
    var now: TimeInterval = 0
}
