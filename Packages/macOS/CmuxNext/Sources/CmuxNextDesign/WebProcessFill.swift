public import WebKit

/// Which WebKit web content process a new page joins: the fullest live group with room, at most
/// ``pagesPerProcess`` pages per process (``WebProcessGroups`` for agent pages, `PageOverlayProcess`
/// for overlay pages).
///
/// WebKit starts a web content process per web view unless the view is made with a live page of the
/// same pool and data store as its related web view (`_relatedWebView`); then it runs in that page's
/// process. The groups used to remember only their first page, weakly, and count every page ever
/// made: once that page went (a hidden chat released, a tab closed) or the count reached the cap,
/// the next page started a new process while the old one kept its other pages, partly filled. Pages
/// opened and released over a day drifted toward one process per page (about 230-330 MB each).
/// Here every group keeps its live pages, weakly; a page that went or whose page closed
/// (``WebViewRetirement``) frees its place, and a new page joins any live page of the fullest group
/// that still has room, so the processes stay full and the count stays near pages / 8.
///
/// ```swift
/// let placement = fill.prepare(configuration)
/// let view = WKWebView(frame: .zero, configuration: configuration)
/// fill.joined(view, placement)
/// ```
@MainActor
public final class WebProcessFill {
    /// The most pages one web content process serves: what one crash of it takes down.
    public let pagesPerProcess: Int
    /// The live groups, oldest first; each holds its pages weakly.
    private var groups: [Group] = []

    /// Where a prepared page goes: the group it joins, or nil for a new one.
    public struct Placement: Sendable {
        fileprivate let group: ObjectIdentifier?
    }

    /// - Parameter pagesPerProcess: The most pages one process serves (at least 1).
    public init(pagesPerProcess: Int = 8) {
        self.pagesPerProcess = max(pagesPerProcess, 1)
    }

    /// Relates `configuration` to a live page of the fullest group that has room and shares its process
    /// pool and data store (WebKit shares a process only then); nil placement: the view starts a new group.
    /// Make the view from `configuration` next, then call ``joined(_:_:)``.
    public func prepare(_ configuration: WKWebViewConfiguration) -> Placement {
        prune()
        // The fullest group with room; between equals the oldest (the order of `groups`).
        var host: (group: Group, page: WKWebView)?
        for group in groups where group.pages.count < pagesPerProcess {
            guard let page = group.pages.first?.view,
                  page.configuration.processPool === configuration.processPool,
                  page.configuration.websiteDataStore === configuration.websiteDataStore else { continue }
            if let best = host, best.group.pages.count >= group.pages.count { continue }
            host = (group, page)
        }
        guard let host, Self.relate(configuration, to: host.page) else { return Placement(group: nil) }
        return Placement(group: ObjectIdentifier(host.group))
    }

    /// Records `view`, made from the configuration ``prepare(_:)`` placed: it joins that group, or starts one.
    public func joined(_ view: WKWebView, _ placement: Placement) {
        if let id = placement.group, let group = groups.first(where: { ObjectIdentifier($0) == id }),
           group.pages.count < pagesPerProcess {
            group.pages.append(WeakPage(view))
        } else {
            let group = Group()
            group.pages.append(WeakPage(view))
            groups.append(group)
        }
    }

    /// The live pages of each group, oldest group first (tests and debug readers).
    public var livePagesPerGroup: [Int] {
        prune()
        return groups.map(\.pages.count)
    }

    /// Drops pages that went or whose page closed, then empty groups.
    private func prune() {
        for group in groups {
            group.pages.removeAll { page in
                guard let view = page.view else { return true }
                return WebViewRetirement.isPageClosed(view) == true
            }
        }
        groups.removeAll { $0.pages.isEmpty }
    }

    /// Sets `_relatedWebView`; false when this WebKit has no such SPI (the page gets its own process).
    private static func relate(_ configuration: WKWebViewConfiguration, to view: WKWebView) -> Bool {
        // crash-allow: WebKit private selector, used only after responds(to:) confirms it exists (no unknown-selector exception).
        let selector = NSSelectorFromString("_setRelatedWebView:")
        guard configuration.responds(to: selector) else { return false }
        // crash-allow: WebKit private selector, used only after responds(to:) confirms it exists (no unknown-selector exception).
        configuration.perform(selector, with: view)
        return true
    }

    /// One web content process's pages.
    private final class Group {
        var pages: [WeakPage] = []
    }

    private struct WeakPage {
        weak var view: WKWebView?
        init(_ view: WKWebView) { self.view = view }
    }
}
