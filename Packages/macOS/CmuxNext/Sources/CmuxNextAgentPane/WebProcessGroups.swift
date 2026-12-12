import CmuxNextDesign
import WebKit

/// Puts new agent pages (the New Tab page, agent chats) into shared web content processes, at
/// most ``pagesPerProcess`` pages per process (plans/cmux-next/sequoia-lag.md).
///
/// WebKit starts a web content process for every web view, also when the views share one
/// `WKProcessPool`. Every Cmd-T, Cmd-D and Cmd-N opens a New Tab page, so spamming them started a
/// process per tab: in the Tart stress 55 tabs ran 54 WebContent processes (3.8 to 4.5 GB, about
/// one core of CPU) on macOS 14, 15 and 26, each also compiling the 4 MB pane bundle again. A web
/// view made with an earlier page as its related web view (`_relatedWebView`, the WebKit SPI
/// Safari uses for `window.open`) runs in that page's process. The group size bounds what one
/// crash takes down (each page reloads itself, `AgentPaneNavigation`) and how many pages share one
/// process's main thread.
///
/// ```swift
/// let webView = groups.webView(for: configuration) { AgentPaneWKWebView(frame: .zero, configuration: $0) }
/// ```
@MainActor
final class WebProcessGroups {
    /// The most pages one web content process serves.
    var pagesPerProcess: Int { fill.pagesPerProcess }
    /// The groups' live pages: a new page joins the fullest live group with room (``WebProcessFill``).
    private let fill: WebProcessFill
    /// The ends of these pages' processes, grouped by termination: one Reload reloads every chat
    /// that ended with it (``AgentPageTerminations``).
    let terminations = AgentPageTerminations()

    /// - Parameter pagesPerProcess: The most pages one process serves (at least 1).
    init(pagesPerProcess: Int = 8) {
        fill = WebProcessFill(pagesPerProcess: pagesPerProcess)
    }

    /// Makes the page's web view with `make` from `configuration`, related to a live page of the
    /// fullest group that has room and uses the same process pool and data store (WebKit shares a
    /// process only then). Otherwise the view starts a new group. A released or closed page frees
    /// its place, whichever page of the group it was.
    func webView(for configuration: WKWebViewConfiguration, make: (WKWebViewConfiguration) -> WKWebView) -> WKWebView {
        let placement = fill.prepare(configuration)
        let view = make(configuration)
        fill.joined(view, placement)
        return view
    }

    /// Live pages per group, oldest group first (tests).
    var livePagesPerGroup: [Int] { fill.livePagesPerGroup }
}
