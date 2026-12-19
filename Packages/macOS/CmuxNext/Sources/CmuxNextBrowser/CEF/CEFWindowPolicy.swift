import Foundation

/// What the runtime does with a request.
nonisolated enum CEFWindowDecision: Equatable, Sendable {
    /// Chromium adds the tab to the window of `anchor`; the runtime adopts
    /// it as a cmux tab when it arrives there.
    case insert(anchor: Int32, disposition: BrowserNewTabDisposition)
    /// No Chromium window of that profile exists: Chromium opens nothing
    /// and cmux opens `url` in a new tab of its own.
    case openInNewTab(url: String, disposition: BrowserNewTabDisposition)
    /// A modified click mapped to the current tab: Chromium opens nothing
    /// and the requesting tab loads `url`.
    case loadInSource(url: String)
    /// A modified click mapped to a download: Chromium opens nothing and
    /// the requesting tab downloads `url` (`CEFDownloads`).
    case downloadInSource(url: String)
    /// An incognito request ("Open Link in Incognito Window", New
    /// Incognito Window): Chromium opens nothing, and cmux opens `url` (or
    /// nothing, when empty) in a cmux incognito window, or in the source
    /// tab's incognito window when the source is incognito.
    case openOffTheRecord(url: String)
    /// Chromium opens nothing, and cmux tells the user why.
    case refuse(CEFWindowRefusal)
}

nonisolated enum CEFWindowRefusal: Equatable, Sendable {
    /// The request's store has no Chromium window, and cmux cannot open a
    /// tab of it by itself: an off-the-record store (an incognito window's
    /// pages) must never spill into a normal tab.
    case noWindow
}

nonisolated enum CEFWindowPolicy {
    /// The one decision for every window Chromium wants to open, from Rust (cmux-browser-rules `links.rs`, op
    /// `browser_rules_window_decide`: popups keep `.popup`, a page's link request goes through the link mapping,
    /// the window is the source's, else the last shown, else a visible one of the same store). Refused when the
    /// library gives no answer.
    static func decide(_ request: CEFWindowRequest, candidates: [CEFWindowCandidate],
                       links: CEFLinkContext = CEFLinkContext()) -> CEFWindowDecision {
        var context: [String: Any] = ["mapping": links.mapping.wire, "now": links.now]
        if request.sourceBrowser != 0, let click = links.clicks[request.sourceBrowser] {
            context["click"] = ["gesture": click.gesture.rawValue, "timestamp": click.timestamp]
        }
        let reply = BrowserLinkRulesFFI.rules("window_decide", [
            "request": ["kind": request.kind.rawValue, "disposition": request.disposition.rawValue,
                        "sourceBrowser": request.sourceBrowser, "url": request.url, "userGesture": request.userGesture,
                        "profilePath": request.profilePath, "persistentProfile": request.persistentProfile] as [String: Any],
            "candidates": candidates.map { ["anchor": $0.anchor, "profilePath": $0.profilePath, "holdsSource": $0.holdsSource,
                                            "lastShown": $0.lastShown, "visible": $0.visible] as [String: Any] },
            "links": context,
        ]) as? [String: Any]
        guard let (key, value) = reply?.first, let fields = value as? [String: Any] else { return .refuse(.noWindow) }
        let url = fields["url"] as? String ?? ""
        let disposition = (fields["disposition"] as? String).flatMap(BrowserNewTabDisposition.init(rawValue:)) ?? .foregroundTab
        switch key {
        case "insert": return .insert(anchor: Int32(fields["anchor"] as? Int ?? 0), disposition: disposition)
        case "openInNewTab": return .openInNewTab(url: url, disposition: disposition)
        case "loadInSource": return .loadInSource(url: url)
        case "downloadInSource": return .downloadInSource(url: url)
        case "openOffTheRecord": return .openOffTheRecord(url: url)
        default: return .refuse(.noWindow)
        }
    }
}
