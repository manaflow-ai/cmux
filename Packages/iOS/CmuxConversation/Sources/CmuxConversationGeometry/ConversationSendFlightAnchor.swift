import CoreGraphics

/// Keeps a send-flight overlay on the row it is replacing while the transcript's inset changes.
/// Both values are screen-space row tops captured before and after the collection view update.
public struct ConversationSendFlightAnchor {
    public init() {}
    public static func screenDelta(previousRowTop: CGFloat, currentRowTop: CGFloat) -> CGFloat {
        currentRowTop - previousRowTop
    }
}
