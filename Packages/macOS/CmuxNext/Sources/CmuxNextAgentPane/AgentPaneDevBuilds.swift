public import CmuxNextSettings
public import Foundation

/// The dev build cards of every agent page (webviews `conversation/devBuilds.ts`). Stub.
@MainActor
public final class AgentPaneDevBuilds {
    public init() {}

    static let maximumTags = 16
    static let maximumWatched = 8

    public var onWatch: (([String]) -> Void)?
    public var builds: [String: Build] = [:]

    public nonisolated struct Build: Hashable, Sendable {
        public enum Dot: String, Sendable { case ready, failed }
        public var status: String
        public var button: String
        public var progress: Double?
        public var busy: Bool
        public var dot: Dot?

        public init(status: String, button: String, progress: Double? = nil, busy: Bool, dot: Dot? = nil) {
            (self.status, self.button, self.progress, self.busy, self.dot) = (status, button, progress, busy, dot)
        }

        var json: JSONValue { .null }
    }

    func watch(_ tags: [String], page: ObjectIdentifier) -> [String: Any] { [:] }
    func pages(changedFrom old: [String: Build]) -> Set<ObjectIdentifier> { [] }
    func value(for page: ObjectIdentifier, changedFrom old: [String: Build]? = nil) -> JSONValue { .null }
}

extension AgentPageEvent {
    static func devBuilds(_ value: JSONValue) -> AgentPageEvent {
        AgentPageEvent(kind: "devBuilds", value: value)
    }
}
