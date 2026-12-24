public import Foundation

/// Value payload for a Computer Use live preview card shown in an agent chat, decoupled from `CmuxNextAgentPane`.
public nonisolated struct ComputerUseChatPreview: Hashable, Sendable {
    public struct Pointer: Hashable, Sendable {
        public var x: Double
        public var y: Double
        public var click: UInt64
        public var windowWidth: Double?

        public init(x: Double, y: Double, click: UInt64, windowWidth: Double? = nil) {
            self.x = x; self.y = y; self.click = click; self.windowWidth = windowWidth
        }
    }

    public enum Size: String, Hashable, Sendable { case small, large, full }

    public struct Place: Hashable, Sendable {
        public var x: Double
        public var y: Double
        public var size: Size

        public init(x: Double = 1, y: Double = 0, size: Size = .small) {
            self.x = min(1, max(0, x)); self.y = min(1, max(0, y)); self.size = size
        }
    }

    public struct Move: Hashable, Sendable {
        public var x: Double?
        public var y: Double?
        public var size: Size?

        public init(x: Double? = nil, y: Double? = nil, size: Size? = nil) {
            self.x = x; self.y = y; self.size = size
        }
    }

    public enum Action: Hashable, Sendable {
        case open, close, show, place(Move)
    }

    public var session: String
    public var app: String
    public var done: Bool
    public var frame: String?
    public var pointer: Pointer?
    public var place: Place?
    public var hidden: Bool

    public init(session: String, app: String, done: Bool, frame: String? = nil,
                pointer: Pointer? = nil, place: Place? = nil, hidden: Bool = false) {
        self.session = session; self.app = app; self.done = done; self.frame = frame
        self.pointer = pointer; self.place = place; self.hidden = hidden
    }
}
