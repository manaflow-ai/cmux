import CmuxNextWakeups
import Foundation

extension PageBackground {
    /// Lowercased origin key (`scheme://host[:port]`) for a real HTTP/HTTPS web page; nil for blank,
    /// New Tab, or internal `cmux://` URLs. Used to keep a live tab's sampled header color optimistically
    /// across same-origin navigations while clearing it on cross-origin commits.
    static func originKey(for url: URL?) -> String? {
        guard let url, isRealPage(url),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }
}

/// Per-tab website header color sampling state, strictly scoped to one live tab instance so colors
/// never leak across tabs or workspaces before a newly opened page actually renders.
@MainActor
struct PageChromeSamplingState {
    /// Origin (`scheme://host[:port]`) that this tab's current live `pageChromeARGB` was sampled from.
    var origin: String?
    /// True once the current committed document has been sampled with a laid-out viewport (width >= 60).
    var sampledWhileVisible = false
    /// Prevents duplicate in-flight visibility re-samples before the first async evaluate answers.
    var samplingInFlight = false
    /// Single delayed post-load / post-route re-sample for late-hydrating SPAs; cancelled on navigation or close.
    private var delayedResample: DemandTimer?

    mutating func cancelDelayedResample() {
        delayedResample?.cancel()
    }

    mutating func clear() {
        cancelDelayedResample()
        origin = nil
        sampledWhileVisible = false
    }

    /// Resets per-document state on commit: keeps `current` optimistically across same-origin navigations
    /// within this tab, and clears it on cross-origin commits or blank/New Tab pages.
    mutating func reset(for url: URL?, clears: Bool, current: UInt32?) -> UInt32? {
        cancelDelayedResample()
        sampledWhileVisible = false
        let nextOrigin = clears ? nil : PageBackground.originKey(for: url)
        if nextOrigin == nil || nextOrigin != origin {
            origin = nil
            return nil
        }
        return current
    }

    /// Applies a live sampled header color from `appearanceScript` for this tab's rendered document.
    /// Never reads from cross-tab `SiteChromeColors` so fresh tabs never pre-color before paint.
    mutating func apply(_ chrome: UInt32?, hasViewport: Bool, url: URL?, current: UInt32?,
                        record: (UInt32, URL) -> Void) -> UInt32? {
        guard let url, let nextOrigin = PageBackground.originKey(for: url), let chrome else { return current }
        if hasViewport {
            origin = nextOrigin
            sampledWhileVisible = true
            record(chrome, url)
            return chrome
        }
        if current == nil {
            origin = nextOrigin
            return chrome
        }
        return current
    }

    /// Schedules one bounded re-sample after load end or SPA route change so late-hydrating headers settle cleanly.
    mutating func scheduleResample(delay: Duration = .milliseconds(350), run: @escaping @MainActor @Sendable () -> Void) {
        let timer = delayedResample ?? DemandTimer(owner: "browser.siteChromeResample")
        delayedResample = timer
        timer.schedule(after: delay) { @MainActor in run() }
    }

    static func schedule(for tab: CEFTab, delay: Duration = .milliseconds(350)) {
        guard tab.pastFirstRealPage, tab.browserID != nil, !tab.isClosed else { return }
        let doc = tab.pageBackdropDocument
        tab.pageChromeSampling.scheduleResample(delay: delay) { [weak tab] in
            guard let tab, !tab.isClosed, !tab.isContentHidden, doc == tab.pageBackdropDocument else { return }
            tab.samplePageBackdrop()
        }
    }
}
