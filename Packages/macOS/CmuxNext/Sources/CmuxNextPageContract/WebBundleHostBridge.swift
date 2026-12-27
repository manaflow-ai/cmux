public import Foundation
public import WebKit

/// What a served web view reads from: the active update tree (nil: bundled), plus any per-piece
/// switches from the signed web-pieces switch file.
public nonisolated struct WebBundleServingState: Equatable, Sendable {
    public var tree: URL?
    public var switches: [String: URL?]

    public init(tree: URL?, switches: [String: URL?] = [:]) {
        self.tree = tree
        self.switches = switches
    }
}

/// Overlay registration seam so `CmuxNextWebUpdates` can register bundled web roots without
/// depending on `CmuxNextPages`.
public protocol WebBundleOverlayRegistering: AnyObject, Sendable {
    func register(bundled: URL, output: String)
}

/// Seam between `CmuxNextWebUpdates` (service layer) and `CmuxNextPages` (UI layer) for web OTA
/// overlay activation, served-view tracking, in-place reloads, and live web-dev override toggling.
@MainActor
public protocol WebBundleHostBridge: AnyObject {
    var overlayRegistrar: any WebBundleOverlayRegistering { get }
    var bundledPagesURL: URL? { get }
    var activeTree: URL? { get }
    var switchedTrees: [URL] { get }
    var pinnedTrees: [URL] { get }
    var hasServedViews: Bool { get }

    func activate(_ tree: URL?)
    func load(_ loader: @escaping @Sendable () async -> URL?)
    func serving(tree: URL?) -> WebBundleServingState
    func currentTree() async -> URL?
    func setSwitches(_ switches: [String: URL?]) -> Bool
    func setDevOverrideAllowed(_ allowed: Bool)
    func behind(_ serving: WebBundleServingState) -> [WKWebView]
    @discardableResult func reload(_ views: [WKWebView], to serving: WebBundleServingState) -> Int
}
