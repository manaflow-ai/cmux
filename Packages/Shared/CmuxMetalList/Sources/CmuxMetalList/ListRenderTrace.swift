import Foundation
import os

/// One drawn frame's times on the host clock (`CACurrentMediaTime` seconds), for a probe of what held the screen: when
/// its work started and was encoded, when the GPU work was scheduled, when the present was handed over (the
/// in-transaction present after `waitUntilScheduled`, else the command buffer's), when the GPU ran and completed, its
/// waits for a free frame in flight and for a drawable, whether it
/// was presented inside the main thread's Core Animation transaction, and the glyphs and symbols the atlas rasterized
/// for it (with the atlas's generation: a reset rasterizes every glyph again).
public struct ListRenderTrace: Sendable {
    public var serial: Int
    public var started: Double
    public var encoded: Double
    public var scheduled: Double
    public var presentCalled: Double
    public var gpuStart: Double
    public var gpuEnd: Double
    public var completed: Double
    public var inFlightWaitMs: Double
    public var drawableWaitMs: Double
    public var inTransaction: Bool
    public var rasterized: Int
    public var atlasGeneration: Int
}

/// Where a probe takes `ListRenderTrace`s: called on the GPU's completion thread for each frame drawn while set. Nil
/// unless a DEBUG probe sets it.
public enum ListRenderTracing {
    private struct Hook: Sendable {
        var onFrame: (@Sendable (ListRenderTrace) -> Void)?
        var onEvent: (@Sendable (String) -> Void)?
    }
    private static let hook = OSAllocatedUnfairLock(initialState: Hook())

    public static var onFrame: (@Sendable (ListRenderTrace) -> Void)? {
        get { hook.withLock { $0 }.onFrame }
        set { hook.withLock { $0.onFrame = newValue } }
    }

    /// The list's own lifecycle steps (its display link made, paused or ended, its drawable size changed, a drawable
    /// it had not drawn into before, an atlas texture made), named; nil unless a DEBUG probe sets it.
    public static var onEvent: (@Sendable (String) -> Void)? {
        get { hook.withLock { $0 }.onEvent }
        set { hook.withLock { $0.onEvent = newValue } }
    }

    static func event(_ name: @autoclosure () -> String) {
        guard let onEvent else { return }
        onEvent(name())
    }
}

/// The scheduled and present times a frame's handlers share (set by its scheduled handler and its present, read by its
/// completed handler; 0 when not yet set).
final class ListRenderTraceTimes: Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (scheduled: 0.0, presentCalled: 0.0))
    var scheduled: Double {
        get { lock.withLock { $0.scheduled } }
        set { lock.withLock { $0.scheduled = newValue } }
    }
    var presentCalled: Double {
        get { lock.withLock { $0.presentCalled } }
        set { lock.withLock { $0.presentCalled = newValue } }
    }
}
