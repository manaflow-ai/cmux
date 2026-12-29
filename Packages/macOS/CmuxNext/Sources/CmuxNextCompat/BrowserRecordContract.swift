/// One optional field in a daemon mutation: omit, send JSON null to clear, or set a new value.
public nonisolated enum FieldUpdate<Value: Encodable & Sendable & Hashable>: Sendable, Hashable {
    case unchanged
    case clear
    case set(Value)
}

/// Narrow tab record fields read by `BrowserRecord.init(tab:)` without importing `CmuxNextDaemon`.
@MainActor
public protocol BrowserRecordTabSource: AnyObject, Sendable {
    var url: String? { get }
    var titleText: String { get }
    var faviconURL: String? { get }
    var zoom: Double? { get }
    var backURLs: [String] { get }
    var forwardURLs: [String] { get }
}

/// Narrow closed item surface read by `ClosedBrowserHistories.expect(_:)` without importing `CmuxNextDaemon`.
public nonisolated protocol ClosedBrowserHistoryItem: Sendable {
    var closedBrowserURLs: [String] { get }
    var closedTabURLs: [String] { get }
}
