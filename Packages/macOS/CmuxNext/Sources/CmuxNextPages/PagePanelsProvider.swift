/// Constants shared by app-panel providers and pages (e.g. `CmuxNextAgentPane` and `CmuxNextApps`).
public enum PagePanelsConstants {
    public nonisolated static let namespace = "cmux.apps.panels."
    public nonisolated static let bundlePrefix = "__appbundle/"
}

/// Page-level seam for app-panel providers (`AppsPanelsPageProvider` in `CmuxNextApps`), so
/// `CmuxNextAgentPane` does not depend on `CmuxNextApps`.
@MainActor
public protocol PagePanelsProvider: PageProvider, PageDynamicResourceSource {
    var routes: [PageRoute] { get }
    var servesBundleImages: Bool { get set }
}
