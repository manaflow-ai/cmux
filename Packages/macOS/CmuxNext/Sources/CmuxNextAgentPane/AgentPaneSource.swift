public import Foundation
import WebKit
import CmuxNextPages

/// Where an agent pane's page comes from: the cmux engine's web client
/// (AgentPaneSource+Engine.swift). The engine host resolves it
/// (``EngineHost/pageSource``); a build without the engine has none.
public nonisolated enum AgentPaneSource: Equatable, Sendable {
    /// The engine's web client, by its folder (`Contents/Resources/engine/web`), under
    /// `cmux-agent://engine/` (AgentPaneSource+Engine.swift). It talks to the engine only through
    /// the `cmuxEngine` bridge.
    case engine(URL)

    /// The scheme the pane's pages load from (`AgentPaneSchemeHandler`): a real origin, never
    /// `file://`, which would send `Origin: null`.
    public static let bundledScheme = "cmux-agent"
    /// The host of the old bundled page (`cmux-agent://pane`): reply media and library URLs still
    /// name it (``AgentPaneMediaGrants``).
    public static let bundledHost = "pane"
    public static let bundledOrigin = "\(bundledScheme)://\(bundledHost)"

    /// The URL the web view loads.
    public var pageURL: URL {
        switch self {
        case .engine:
            Self.enginePageURL
        }
    }

    /// The source as the pane's log names it.
    var logDescription: String {
        switch self {
        case .engine(let root): "engine:\(root.path)"
        }
    }

    /// True when `url` is this source's page.
    func isTrusted(_ url: URL?) -> Bool {
        switch self {
        case .engine:
            return Self.isEnginePage(url)
        }
    }

    /// Serves the page's directory on `configuration` (before the web view is made from it).
    @MainActor func register(on configuration: WKWebViewConfiguration) {
        switch self {
        case .engine(let root):
            configuration.setURLSchemeHandler(AgentPaneSchemeHandler(root: root), forURLScheme: Self.bundledScheme)
        }
    }

    /// Navigates `webView` to the page, opening on `target` (``enginePageURL(for:)``).
    @MainActor func load(into webView: WKWebView, target: EnginePageTarget? = nil) {
        switch self {
        case .engine:
            webView.load(URLRequest(url: Self.enginePageURL(for: target)))
        }
    }
}
