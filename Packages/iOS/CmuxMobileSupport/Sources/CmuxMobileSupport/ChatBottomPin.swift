public import CoreGraphics

/// The rule every iOS chat transcript keeps with its composer (I36, Aziz 2026-12-03): "no matter
/// where the viewport is, the bottom of the live viewport must stay pinned to the composer bar and
/// keyboard".
///
/// What sits right above the composer stays right above it, whether the reader is on the newest
/// message or somewhere in the history, while the composer's top edge moves: the keyboard showing,
/// hiding or following a finger that dismisses it, the composer growing or shrinking a line, an
/// accessory bar (attachments, suggestions, a reply strip) appearing over it. The transcript's
/// bottom inset is the composer's top, so its change is exactly how far that edge moved, and the
/// content offset moves by the same amount in the same layout pass (inside the keyboard's or the
/// composer's own animation), so the two are drawn together frame for frame.
///
/// The one exception is a finger on the transcript: it owns the offset (during an interactive
/// dismissal the finger moves the content and the keyboard together already).
public struct ChatBottomPin {
    public init() {}
    /// The content offset that keeps the content's point at the composer's top edge where it was,
    /// after the bottom inset changed by `insetDelta` (positive when the composer rose).
    ///
    /// Clamped to the scroll range, so a transcript too short to fill the space, or a reader at
    /// its very top while the composer drops, stays in range rather than showing empty space.
    /// - Parameters:
    ///   - offset: the content offset before the change.
    ///   - insetDelta: the new bottom inset less the old one.
    ///   - minOffset: the lowest offset (`-contentInset.top`).
    ///   - maxOffset: the highest offset with the new inset (the newest content on the composer).
    public static func offset(_ offset: CGFloat, insetDelta: CGFloat, minOffset: CGFloat, maxOffset: CGFloat) -> CGFloat {
        min(max(minOffset, offset + insetDelta), max(minOffset, maxOffset))
    }

    /// The content's y (its own coordinates) at the composer's top edge, the point the rule keeps
    /// still while the composer moves.
    /// - Parameters:
    ///   - composerTop: the composer's top edge on screen.
    ///   - scrollTop: the scroll view's top edge on screen.
    ///   - offset: the scroll view's content offset (its bounds' origin) as drawn.
    public static func contentY(composerTop: CGFloat, scrollTop: CGFloat, offset: CGFloat) -> CGFloat {
        composerTop - scrollTop + offset
    }
}

/// Measures the rule frame by frame (DEBUG traces, UI tests): a frame in which the composer's top
/// edge moved but the content at that edge moved by a different amount is a break.
public struct ChatBottomPinMeter: Sendable {
    /// How far the content may part from the composer in one frame before it counts (0.5 pt).
    public static let tolerance: CGFloat = 0.5
    /// How far the composer must move in a frame for the frame to be judged.
    public static let composerStep: CGFloat = 0.25

    public private(set) var frames = 0
    public private(set) var breaks = 0
    /// The largest frame's parting, in points.
    public private(set) var largest: CGFloat = 0
    /// The content's total drift from the composer over the judged frames, in points: the gap's
    /// change since the meter started (or was reset).
    public private(set) var drift: CGFloat = 0
    private var last: (composerTop: CGFloat, contentY: CGFloat)?

    public init() {}

    /// One drawn frame. A frame in which the composer stayed is not judged: the content moving
    /// then is the reader's own scroll. During an interactive dismissal the finger moves the
    /// content and the keyboard (so the composer) together, so those frames are judged too, with
    /// one allowance: under a finger (`fingerDriving`) the content may move further than the
    /// composer in the composer's own direction, the finger's scroll on top of the pin (the frame
    /// the keyboard catches the finger, and the frame the composer lands at rest while the finger
    /// goes on). Moving less than the composer, or against it, still breaks.
    public mutating func add(composerTop: CGFloat, contentY: CGFloat, fingerDriving: Bool = false) {
        defer { self.last = (composerTop, contentY) }
        guard let last = self.last else { return }
        let step = composerTop - last.composerTop
        guard abs(step) > Self.composerStep else { return }
        frames += 1
        let parting = contentY - last.contentY
        // The content's y at the composer's edge falls when the content moves further than a
        // composer moving down (and rises for one moving up): the finger's own scroll.
        if fingerDriving, parting * step < 0 { return }
        drift += parting
        if abs(parting) > Self.tolerance {
            breaks += 1
            largest = max(largest, abs(parting))
        }
    }

    public mutating func reset() { self = ChatBottomPinMeter() }
}

#if canImport(UIKit)
public import UIKit

/// A chat surface whose transcript keeps ``ChatBottomPin``: what the DEBUG keyboard pin trace
/// measures it by.
@MainActor
public protocol ChatBottomPinSource: AnyObject {
    /// The transcript the composer sits under (a reply thread's while one is open).
    var chatPinTranscript: UIScrollView? { get }
    /// The composer's top edge as drawn this frame (presentation layers), in `window`'s
    /// coordinates, including any accessory bar drawn over it; nil when no composer shows.
    func chatPinComposerTop(in window: UIWindow) -> CGFloat?
    /// A composer another screen draws (a workspace tab's row): its top edge as that screen drew it last,
    /// beside where the messages keep it (``chatPinComposerTop(in:)``). Nil where they are one.
    func chatPinRowTop(in window: UIWindow) -> CGFloat?
    /// The transcript's own follow motion this frame (`ChatFollowChase`): a frame it moves is the
    /// follow's or the jump's, not a shake.
    var chatPinMotion: ChatFollowMotion { get }
}

public extension ChatBottomPinSource {
    var chatPinMotion: ChatFollowMotion { .none }
    func chatPinRowTop(in window: UIWindow) -> CGFloat? { nil }
}
#endif
