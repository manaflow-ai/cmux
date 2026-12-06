import Foundation

/// The dev build cards' state for the agent chat's card. Stub.
@MainActor
public final class HomeDevBuildFeed {
    public init() {}

    /// What a card shows for one build: the words come from Home's card.
    public struct Face: Equatable, Sendable {
        public enum Dot: String, Sendable { case ready, failed }
        public var status: String
        public var button: String
        public var progress: Double?
        public var busy: Bool
        public var dot: Dot?
    }

    static func face(tag: String, state: HomeActionCardState?) -> Face? { nil }
}
