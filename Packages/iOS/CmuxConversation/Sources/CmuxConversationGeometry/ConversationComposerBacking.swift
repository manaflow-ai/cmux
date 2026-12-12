import CoreGraphics

/// What lies behind the composer's field: the conversation's plain
/// background, or messages.
///
/// The transcript runs under the composer. At rest on the newest message
/// its content ends above the field, and behind the field is the plain
/// background; a reader up in history, or one pulling the transcript down,
/// has messages passing behind it. Messages' field is glass: what is behind
/// it shows through. On iOS 26 over a dark background the field draws its
/// surface itself (one look at every height, which that system's glass does
/// not keep), and a drawn surface shows nothing through: with messages
/// behind it the field read as an opaque box (a phone on iOS 26, 2026-12-09:
/// "the composer bar here doesn't seem glassy anymore"). So the drawn
/// surface is for the plain background only, and the field is the system's
/// glass whenever messages are behind it.
public struct ConversationComposerBacking {
    public init() {}
    /// How far the content may reach under the field's top edge and still
    /// count as above it: under a pixel, and a bubble's tail hangs that far.
    public static let slack: CGFloat = 0.5

    /// Whether messages are behind the field. `contentBottom` is the bottom
    /// edge of the transcript's content and `fieldTop` the field's top
    /// edge, in one coordinate space (y grows downward).
    public static func messagesAreBehindField(contentBottom: CGFloat, fieldTop: CGFloat) -> Bool {
        contentBottom > fieldTop + slack
    }
}
