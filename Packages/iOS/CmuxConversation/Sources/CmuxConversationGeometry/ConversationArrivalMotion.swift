#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// How another person's live change moves the transcript.
///
/// One arriving message springs in under a reader at the bottom, and animates in place under a
/// reader a little above it. Neither motion can be followed for a burst: fifty messages in one
/// update are several screens tall, so the spring carried the transcript through rows nobody
/// reads, and UIKit built and animated a cell for every row on the way (30 to 70 ms of main
/// thread an update on an M4 simulator, 600 ms late in every second of a burst, the
/// transcript 800 messages behind when the burst ended). And for a reader far up in history
/// nothing on screen changes at all, yet the update still ran as an animated batch.
///
/// So the motion is kept for what the eye can follow, and anything else lands in place, in
/// the frame it arrives in:
/// - at the bottom, an arrival no taller than the viewport springs, and so does one message
///   of any height (a long reply: one row, which the spring carries as it always did); several
///   messages taller than the viewport together land with the newest already at rest;
/// - away from the bottom, a change that touches a row on screen (or the one just below it)
///   animates in place; one that touches nothing on screen applies with no motion.
///
/// My own sends always keep their motion: the caller does not ask for them.
// lint:allow namespace-type -- vendored CmuxConversation snapshot
public enum ConversationArrivalMotion: Sendable, Equatable {
    /// Insertions and the scroll to the new bottom share the transcript's spring.
    case spring
    /// The change animates where it is; the reader's anchor holds.
    case inPlace
    /// The change applies with no motion.
    case none

    /// - Parameters:
    ///   - followsBottom: the reader rests on the newest message, and follows it.
    ///   - arrivingHeight: the height of the rows the change inserts. The caller may stop
    ///     adding once it is past `viewportHeight`.
    ///   - arrivingMessages: how many messages the change inserts; nil when not counted (the
    ///     height alone decides).
    ///   - viewportHeight: the transcript's visible height, between its insets.
    ///   - firstChangedIndex: the lowest row position the change touches, among the old rows
    ///     for a row that goes or changes and among the new ones for a row that arrives; nil
    ///     when it touches none.
    ///   - lastVisibleIndex: the position of the lowest row on screen; nil with none on screen.
    public static func motion(
        followsBottom: Bool,
        arrivingHeight: CGFloat,
        arrivingMessages: Int? = nil,
        viewportHeight: CGFloat,
        firstChangedIndex: Int?,
        lastVisibleIndex: Int?
    ) -> ConversationArrivalMotion {
        if followsBottom {
            if arrivingMessages == 1, viewportHeight > 0 { return .spring }
            return arrivingHeight <= max(0, viewportHeight) ? .spring : .none
        }
        guard let firstChangedIndex else { return .none }
        guard let lastVisibleIndex else { return .inPlace }
        // The row just below the last one on screen counts: a row arriving there, or growing,
        // can reach into view.
        return firstChangedIndex <= lastVisibleIndex + 1 ? .inPlace : .none
    }
}
