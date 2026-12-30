#if canImport(CoreGraphics)
import CoreGraphics
#endif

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
///
/// The two do not look alike: the drawn surface has an even rim on every
/// side, and the system's glass lights its rim toward the top left and the
/// bottom right and leaves the other two corners dim. With the drawn
/// surface at every height, a reader who went a few points up saw the rim
/// change (a phone on iOS 26, 2026-12-12: "why does the stroke of the
/// composer bar change from solid all the way to the typical glass stroke
/// after scrolling a tad bit up"). The system's glass has one look up to
/// ``steadyGlassHeight``, so up to there the field is that glass wherever
/// the reader is, and only a taller draft over the plain background draws
/// its surface (``fieldDrawsItsSurface(fieldHeight:messagesBehind:overBackdrop:)``).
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

    /// The tallest field iOS 26's glass draws with its one-line look. Over
    /// black Chief's field reads fill 19, sides 47, top 41 and bottom 47 at
    /// one line (40 pt) and at two (60 pt), its corners lit to 51-54 at the
    /// top left and bottom right and dim at 20-34 at the other two; at
    /// three lines (80 pt) the fill is 27 and the rim 49-67 (iOS 26.5, read
    /// by `ChiefComposerRimUITests`). The terminal's field reads one look
    /// from 40 to 64 pt and another at 84 (`ComposerFieldLook` in
    /// CmuxMobileSupport).
    public static let steadyGlassHeight: CGFloat = 64

    /// Whether the system's glass keeps its one-line look on a field
    /// `fieldHeight` tall.
    public static func glassKeepsOneLook(fieldHeight: CGFloat) -> Bool {
        fieldHeight <= steadyGlassHeight + slack
    }

    /// Whether the field draws its own surface in place of the system's
    /// glass, on a system whose glass changes with the field's height
    /// (iOS 26 over a dark background): only a field taller than the glass
    /// keeps one look, with the plain background behind it. With messages
    /// behind it (`messagesBehind`) or over a conversation background
    /// (`overBackdrop`: a photo, a gradient) it is the system's glass at any
    /// height, which shows what is behind it.
    public static func fieldDrawsItsSurface(fieldHeight: CGFloat, messagesBehind: Bool, overBackdrop: Bool) -> Bool {
        !messagesBehind && !overBackdrop && !glassKeepsOneLook(fieldHeight: fieldHeight)
    }
}
