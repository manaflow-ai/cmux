public import Foundation
public import CmuxNextSignposts

/// A ``ScrollFrameTiming`` that records nothing: the default of a dispatch context a test or a tool makes.
public nonisolated struct NoScrollFrameTiming: ScrollFrameTiming {
    /// A timing that records nothing.
    public init() {}

    /// Records nothing.
    public func begin(phase: ScrollFramePhase, eventTimestamp: TimeInterval) {}

    /// Records nothing.
    public func end(target: ScrollFrameTarget) {}
}
