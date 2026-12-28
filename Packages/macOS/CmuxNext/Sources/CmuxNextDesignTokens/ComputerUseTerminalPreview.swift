public import CoreGraphics
public import Foundation

/// Data model for a Computer Use live preview card displayed inside a terminal pane,
/// decoupled from `CmuxNextTerminal` so preview routing does not depend on the terminal UI target.
public nonisolated struct ComputerUseTerminalCard: Equatable, Sendable {
    public enum Size: String, Equatable, Sendable {
        case small
        case large
        case full
    }

    public struct Place: Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var size: Size

        public init(x: Double = 1, y: Double = 0, size: Size = .small) {
            self.x = min(1, max(0, x))
            self.y = min(1, max(0, y))
            self.size = size
        }
    }

    public struct Move: Equatable, Sendable {
        public var x: Double?
        public var y: Double?
        public var size: Size?

        public init(x: Double? = nil, y: Double? = nil, size: Size? = nil) {
            self.x = x
            self.y = y
            self.size = size
        }
    }

    public var session: String
    public var app: String
    public var done: Bool
    public var frame: String
    public var pointer: CGPoint?
    public var clicks: Int
    public var place: Place?
    public var hidden: Bool

    public init(session: String, app: String, done: Bool, frame: String, pointer: CGPoint?, clicks: Int,
                place: Place? = nil, hidden: Bool = false) {
        self.session = session
        self.app = app
        self.done = done
        self.frame = frame
        self.pointer = pointer
        self.clicks = clicks
        self.place = place
        self.hidden = hidden
    }
}

/// Host contract for a terminal view (`TerminalHostView`) that renders a Computer Use preview card.
@MainActor
public protocol ComputerUsePreviewTerminalHost: AnyObject {
    func showComputerUsePreview(
        _ card: ComputerUseTerminalCard?,
        movable: Bool,
        onClose: @escaping @MainActor (String) -> Void,
        onMove: @escaping @MainActor (String, ComputerUseTerminalCard.Move) -> Void
    )
}
