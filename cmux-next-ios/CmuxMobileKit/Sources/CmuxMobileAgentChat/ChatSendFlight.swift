#if os(iOS)
import CmuxMobileDesign
import CmuxMobileSupport
import QuartzCore
import UIKit

/// A message the composer just sent, as the transcript needs it to show it leaving the field
/// (`ChatSendMotion`).
struct ChatSentPrompt {
    /// The message's prompt id (`AgentChatStore.send`): its turn carries it, shown at once and again
    /// in the Mac's record of it.
    var promptID: String
    var text: String
    var hasAttachments: Bool
    /// Where the draft's text was drawn in the field, in its window's coordinates (the first line
    /// shown, its top leading corner); nil when the field was not on screen.
    var textOrigin: CGPoint?
    /// The message starts a turn (no turn runs): it rests at the top of the view. Otherwise it
    /// steers the running turn or waits in the queue, and is drawn there at once.
    var opensTurn: Bool
    /// When it was sent (`CACurrentMediaTime`).
    var at: CFTimeInterval
}

/// Reads where the composer's draft is drawn (`ChatSentPrompt.textOrigin`). The field registers its
/// text view; the composer asks as it sends, before the field empties.
@MainActor
final class ChatComposerFieldProbe {
    weak var textView: UITextView?

    /// The top leading corner of the first line of text the field shows, in window coordinates.
    func textOrigin() -> CGPoint? {
        guard let textView, let window = textView.window, textView.hasText else { return nil }
        let inset = textView.textContainerInset
        let x = inset.left + textView.textContainer.lineFragmentPadding
        // A long draft scrolls inside the field: the flight starts from the top of what it shows.
        // `convert` takes the field's scroll (its bounds' origin) into account.
        let y = max(inset.top, textView.contentOffset.y)
        return textView.convert(CGPoint(x: x, y: y), to: window)
    }
}

/// The copy of a sent message that flies from the composer's field to where the message rests in
/// the transcript (`ChatSendMotion`): the message's text as the row draws it, and the bubble that
/// fades in around it. It is drawn in the window, over the composer and the transcript; the real
/// row stays hidden until it lands, then takes its place.
@MainActor
final class ChatSendFlightView: UIView {
    /// The bubble's padding around its text (`UserBubble`: 16 pt across, 11 pt up and down).
    static let padding = CGSize(width: 16, height: 11)
    /// Prompts longer than this many lines fold (`PromptFold`) or fill the view: they are drawn
    /// where they rest, with no flight.
    static let maxLines = 12

    private let bubble = UIView()
    private let label = UILabel()
    let textSize: CGSize

    /// - Parameter columnWidth: the transcript row's width (the bubble is at most 80% of it).
    /// - Returns: nil when the message does not fly (it folds, or is too tall to).
    init?(text: String, columnWidth: CGFloat, compatibleWith traits: UITraitCollection) {
        let font = UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 4
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: UIColor.cmuxMobileChatBubbleText, .paragraphStyle: paragraph,
        ])
        let maxText = UserBubble.maxWidth(in: columnWidth) - Self.padding.width * 2
        guard maxText > 0, PromptFold.cut(attributed, width: maxText) == nil else { return nil }
        let measured = ChatNativeLayout.measureDrawn(attributed, width: maxText)
        guard measured.height <= CGFloat(Self.maxLines) * (font.lineHeight + 4) else { return nil }
        textSize = CGSize(width: min(measured.width, maxText), height: measured.height)
        super.init(frame: CGRect(origin: .zero, size: CGSize(width: textSize.width + Self.padding.width * 2,
                                                             height: textSize.height + Self.padding.height * 2)))
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        bubble.frame = bounds
        bubble.backgroundColor = .cmuxMobileChatBubble
        bubble.layer.cornerRadius = 20
        bubble.layer.cornerCurve = .continuous
        bubble.alpha = 0
        addSubview(bubble)
        label.numberOfLines = 0
        label.attributedText = attributed
        label.frame = CGRect(origin: CGPoint(x: Self.padding.width, y: Self.padding.height), size: textSize)
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Draws the flight `time` seconds after the tap. `start` and `end` are the text's top leading
    /// corner in the superview's coordinates.
    func place(at time: Double, from start: CGPoint, to end: CGPoint, scale: CGFloat) {
        let text = ChatSendMotion.position(at: time, from: start, to: end)
        // On the pixel grid, as the row's own label is: the copy and the row draw the same glyphs.
        let x = ((text.x - Self.padding.width) * scale).rounded() / scale
        let y = ((text.y - Self.padding.height) * scale).rounded() / scale
        frame.origin = CGPoint(x: x, y: y)
        bubble.alpha = CGFloat(ChatSendMotion.bubbleFade.progress(at: time))
    }
}
#endif
