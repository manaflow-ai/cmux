public import CmuxNextPageContract
public import Foundation
public import WebKit

extension WebBundleOverlay: WebBundleOverlayRegistering {}

/// Bridges ``WebBundleOverlay``, ``WebBundleServedViews``, and ``WebDevOverride`` to
/// ``WebBundleHostBridge`` for `CmuxNextWebUpdates`.
@MainActor
public final class PagesWebBundleBridge: WebBundleHostBridge {
    private let overlay: WebBundleOverlay
    private let served: WebBundleServedViews

    public init(overlay: WebBundleOverlay = .shared, served: WebBundleServedViews = .shared) {
        self.overlay = overlay
        self.served = served
    }

    public var overlayRegistrar: any WebBundleOverlayRegistering { overlay }
    public var bundledPagesURL: URL? { WebBundleOverlay.bundledPages }
    public var activeTree: URL? { overlay.activeTree }
    public var switchedTrees: [URL] { overlay.switchedTrees }
    public var pinnedTrees: [URL] { served.pinnedTrees }
    public var hasServedViews: Bool { !served.isEmpty }

    public func activate(_ tree: URL?) { overlay.activate(tree) }
    public func load(_ loader: @escaping @Sendable () async -> URL?) { overlay.load(loader) }

    public func serving(tree: URL?) -> WebBundleServingState {
        let s = overlay.serving(tree: tree)
        return WebBundleServingState(tree: s.tree, switches: s.switched)
    }

    public func currentTree() async -> URL? { await overlay.current() }
    public func setSwitches(_ switches: [String: URL?]) -> Bool { overlay.setSwitches(switches) }
    public func setDevOverrideAllowed(_ allowed: Bool) { WebDevOverride.setAllowed(allowed) }

    public func behind(_ serving: WebBundleServingState) -> [WKWebView] {
        served.behind(WebBundleOverlay.Serving(tree: serving.tree, switched: serving.switches))
    }

    @discardableResult
    public func reload(_ views: [WKWebView], to serving: WebBundleServingState) -> Int {
        served.reload(views, to: WebBundleOverlay.Serving(tree: serving.tree, switched: serving.switches))
    }
}
