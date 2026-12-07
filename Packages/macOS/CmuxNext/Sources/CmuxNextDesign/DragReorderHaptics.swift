public import AppKit

/// The trackpad tick a drag-to-reorder gives as the rows shift under the pointer (Arc's sidebar
/// does the same): one `NSHapticFeedbackManager` tap each time the live drop position moves to a
/// new slot, none while it stays, none when the drag starts and none on the drop itself.
///
/// One per drag source. Feed it the live slot on every drag update with `update(_:)`; call
/// `reset()` when the drag ends or is cancelled so the next drag starts quiet. The slot is any
/// `Hashable` (an insertion index, a row id, an enum of "before X / into group Y"), so every
/// reorderable list (sidebar workspaces, pinned rows, tabs, spaces, the model picker in the
/// webview) shares this one rule.
///
/// System settings: the tap goes through `NSHapticFeedbackManager.defaultPerformer`, which plays
/// nothing when the person turned off "Force Click and haptic feedback" in System Settings >
/// Trackpad, or when the pointer device has no Force Touch actuator. Nothing here overrides that.
public struct DragReorderHaptics<Slot: Hashable> {
    /// Which tap a slot change plays: `.alignment` for a plain move past a row (the default),
    /// `.levelChange` when the target changes depth (into or out of a group or section).
    public typealias PatternFor = @MainActor (_ previous: Slot, _ next: Slot) -> NSHapticFeedbackManager.FeedbackPattern

    private var current: Slot?
    private let pattern: PatternFor
    private let perform: @MainActor (NSHapticFeedbackManager.FeedbackPattern) -> Void

    public init(
        pattern: @escaping PatternFor = { _, _ in .alignment },
        perform: @escaping @MainActor (NSHapticFeedbackManager.FeedbackPattern) -> Void = { $0.playForDragReorder() }
    ) {
        self.pattern = pattern
        self.perform = perform
    }

    /// The live drop slot changed (or was re-reported). Taps once when it moved from a slot this
    /// drag already showed to a different one; the first slot of a drag is where the row came
    /// from, so it stays quiet. `nil` (pointer outside every target) taps nothing and keeps the
    /// last slot, so leaving and coming back to the same place does not tap either.
    /// Returns the pattern it played, for tests and callers that log.
    @discardableResult
    public mutating func update(_ slot: Slot?) -> NSHapticFeedbackManager.FeedbackPattern? {
        guard let slot else { return nil }
        defer { current = slot }
        guard let previous = current, previous != slot else { return nil }
        let played = pattern(previous, slot)
        perform(played)
        return played
    }

    /// True before the first slot of a drag has been recorded (or after `reset()`).
    public var isIdle: Bool { current == nil }

    /// The drag ended or was cancelled: the next `update` starts a new drag.
    public mutating func reset() {
        current = nil
    }
}

/// The one place cmux plays a drag-reorder tap, so native lists and the webview bridge share it.
extension NSHapticFeedbackManager.FeedbackPattern {
    /// Plays this tap now, through the system performer (which honours the trackpad setting),
    /// when `ui.haptics.dragReorder` (`DesignSettings.shared.dragReorderHaptics`) is on.
    public func playForDragReorder() {
        guard DesignSettings.shared.dragReorderHaptics else { return }
        // `.now` so the tap lands with the frame that shows the rows moving.
        NSHapticFeedbackManager.defaultPerformer.perform(self, performanceTime: .now)
    }

    /// The webview bridge's names for the taps (`haptic.dragReorder` messages); nil for an unknown name.
    public init?(dragReorderBridgeName name: String) {
        switch name {
        case "alignment": self = .alignment
        case "levelChange": self = .levelChange
        default: return nil
        }
    }
}
