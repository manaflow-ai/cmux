public import CmuxNextSettings
/// Constants shared by app-panel providers and pages (e.g. `CmuxNextAgentPane` and `CmuxNextApps`).
public struct PagePanelsConstants {
    public init() {}
    public nonisolated static let namespace = "cmux.apps.panels."
    public nonisolated static let bundlePrefix = "__appbundle"
    public nonisolated static let customizeNamespace = "cmux.customize."
}

/// Page-level seam for app-panel providers (`AppsPanelsPageProvider` in `CmuxNextApps`), so
/// `CmuxNextAgentPane` does not depend on `CmuxNextApps`.
@MainActor
public protocol PagePanelsProvider: PageProvider {
    var routes: [PageRoute] { get }
    var servesBundleImages: Bool { get set }
}
