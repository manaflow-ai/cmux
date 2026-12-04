public import Foundation

/// Grants set by hand, for the gallery and tests. Records which panes were opened.
@MainActor
public final class MockComputerUsePermissionSource: ComputerUsePermissionSource {
    public let helperAppURL: URL?
    public private(set) var opened: [ComputerUsePermissionPane] = []
    /// How many times Allow turned Computer Use on.
    public private(set) var enabledCount = 0
    /// How many times the step restarted the helper.
    public private(set) var restartCount = 0
    /// How many times the step asked for a fresh read.
    public private(set) var recheckCount = 0
    /// What ``personGestureNow`` answers (tests set false for a posted click or a call with no input).
    public var personGestureNow = true
    public var current: ComputerUsePermissions {
        didSet { continuations.values.forEach { $0.yield(current) } }
    }
    private var continuations: [UUID: AsyncStream<ComputerUsePermissions>.Continuation] = [:]

    public init(current: ComputerUsePermissions = .none,
                helperAppURL: URL? = URL(fileURLWithPath: "/Applications/cmux.app/Contents/Library/cmux Computer Use.app")) {
        self.current = current
        self.helperAppURL = helperAppURL
    }

    public func permissions() -> AsyncStream<ComputerUsePermissions> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<ComputerUsePermissions>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.yield(current)
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { @MainActor in self?.continuations[id] = nil } }
        return stream
    }

    public func restart() {
        restartCount += 1
        current = .none
    }

    public func openSettings(_ pane: ComputerUsePermissionPane) { opened.append(pane) }

    public func recheck() { recheckCount += 1 }

    /// How many times a drop asked for a read that may restart the helper.
    public private(set) var recheckAfterGrantCount = 0
    public func recheckAfterGrant() { recheckAfterGrantCount += 1 }

    /// Turns the mock on: the grants stop reporting off.
    public func enable() {
        enabledCount += 1
        if current.isOff { current.isOff = false }
    }
}
