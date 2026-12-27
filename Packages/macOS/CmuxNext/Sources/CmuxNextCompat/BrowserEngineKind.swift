import Foundation

/// The engine that renders a tab. Fixed at tab creation; "reopen in other
/// engine" creates a new tab with the same URL.
public nonisolated enum BrowserEngineKind: String, Hashable, Sendable, Codable, CaseIterable {
    case webkit
    case cef
}
