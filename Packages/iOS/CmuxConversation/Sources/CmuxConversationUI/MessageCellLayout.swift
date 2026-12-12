#if canImport(UIKit)
import CmuxConversationCore
import CmuxConversationGeometry
import os
import UIKit

/// A balloon of a message row.
enum MessageCellPiece: Equatable {
    case bubble, emoji, linkCard, image, file
}

/// Precomputed frames for one message row, in cell coordinates. Computing
/// them off the cell keeps layout, the send animation, and the long-press
/// overlay in agreement about where the bubble is.
struct MessageCellLayout {
    /// Room ChatKit's big-emoji balloon adds around the glyphs (logged from
    /// Messages; one 72 pt emoji is 105 x 85.9 on iOS 27, 77 x 112.8 on
    /// iOS 26): iOS 27 pads 14 pt on each side; iOS 26 sits the glyphs
    /// against the margin, 10 pt below the balloon's top and 16.84 pt above
    /// its bottom (measured against the timestamp above and the next bubble).
    /// At accessibility sizes iOS 26 grows the balloon with the text
    /// bubbles' padding (10 to 12 pt, so 26.84 to 32.2 pt of room) and keeps
    /// the glyphs 10 pt under its top: a 118.09 pt balloon at AX3 for the
    /// same 72 pt glyph.
    static var emojiGlyphInsets: UIEdgeInsets {
        if #available(iOS 27, *) { return UIEdgeInsets(top: 0, left: 14, bottom: 0, right: 14) }
        let room = (10 + 16.84) * ConversationTheme.bubbleVerticalPadding / 10
        return UIEdgeInsets(top: 10, left: 0, bottom: room - 10, right: 0)
    }

    static var emojiBalloonInsets: CGSize {
        let insets = emojiGlyphInsets
        return CGSize(width: insets.left + insets.right, height: insets.top + insets.bottom)
    }

    /// The glyphs' line inside the balloon, trailing-aligned when sent so
    /// they meet the margin on iOS 26.
    static func emojiGlyphFrame(in balloon: CGRect) -> CGRect {
        balloon.inset(by: emojiGlyphInsets)
    }

    var height: CGFloat
    var senderNameFrame: CGRect?
    var quoteFrame: CGRect?
    var quoteTextFrame: CGRect?
    /// "N Replies" under the quote (the quoted message's thread).
    var quoteRepliesFrame: CGRect? = nil
    /// The reply line (`ConversationReplyThread`). On a reply that joins
    /// the block above (`threadArrival`), the cell joins its top to that row.
    var thread: ConversationReplyThread? = nil
    var threadArrival: ConversationRunPlan.ReplyThread.Arrival? = nil
    /// The line runs on to the row's bottom, toward the next reply of its block.
    var threadRunsBelow = false
    var threadPath: CGPath? { thread?.path }
    var imageFrames: [CGRect]
    /// Bubble outline including the tail area.
    var bubbleFrame: CGRect?
    var textFrame: CGRect?
    var emojiFrame: CGRect?
    var avatarFrame: CGRect?
    var reactionAnchor: CGPoint?
    var footerFrame: CGRect?
    var editedFrame: CGRect?
    var repliesFrame: CGRect?
    var failedBadgeFrame: CGRect?
    /// Bottom of the row that only the tail occupies; the gap to the next
    /// row is measured from the body, so the tail hangs into it.
    var tailOverhang: CGFloat
    /// "Replay" under a message sent with an effect.
    var replayFrame: CGRect? = nil
    /// Union of everything that lifts in the long-press preview.
    var contentFrame: CGRect
    /// Audio messages: the play button, waveform and duration row inside the bubble.
    var audioFrame: CGRect? = nil
    /// Audio messages: "Expires in 2m · Keep" (or "Kept") under the bubble.
    var audioExpiryFrame: CGRect? = nil
    /// Rich link balloon (tail area included, like `bubbleFrame`) and its inner layout.
    var linkCardFrame: CGRect? = nil
    var linkCard: ConversationLinkCardLayout? = nil
    /// The card is the last balloon, so it (not the text bubble) carries the tail.
    var linkCardIsLast = false
    /// Poll card, its "Add Choice" stamp and its "Poll vote failed." line.
    var poll: PollCellLayout? = nil
    /// The translation caption ("Show Original") under a translated bubble.
    var translationFrame: CGRect? = nil
    /// Document balloons (tail area excluded, like `bubbleFrame`), one per file.
    var fileFrames: [CGRect] = []
<<<<<<< ours
    /// The lowest balloon, which carries the tail (``ConversationMessage/bubbleParts`` sets the order).
    var lastPiece: MessageCellPiece? = nil

    /// Every balloon of the row (text, emoji, link card, pictures, documents), without the tail's drop: what
    /// VoiceOver outlines and a reply swipe grabs, whichever part the person touches.
    var balloonsFrame: CGRect {
        let pieces = [bubbleFrame, emojiFrame, linkCardFrame].compactMap { $0 } + imageFrames + fileFrames
        return pieces.reduce(CGRect.null) { $0.union($1) }
    }

    /// Whether `balloon`, one of this row's balloons, is the one that carries the tail.
    func carriesTail(_ balloon: CGRect) -> Bool {
        switch lastPiece {
        case .bubble: balloon == bubbleFrame
        case .linkCard: balloon == linkCardFrame
        case .image: balloon == imageFrames.last
        case .file: balloon == fileFrames.last
        case .emoji, nil: false
        }
    }
=======
    /// An agent's cards: the browser or Secure Store balloon under the
    /// content, and next-step chips inside the text bubble.
    var cards: ConversationCardCellLayout? = nil
>>>>>>> theirs

    /// The row ends in a caption line ("Replay", "Edited", "Delivered", ...)
    /// rather than a bubble.
    var endsWithCaption: Bool {
        guard let last = [footerFrame, repliesFrame, editedFrame, translationFrame, replayFrame, audioExpiryFrame].compactMap({ $0 }).map(\.maxY).max() else { return false }
        return last >= height - 0.5
    }
}

@MainActor
final class MessageLayoutCache {
    private struct Key: Hashable {
        var model: MessageRowModel
        var width: CGFloat
        var margins: ConversationSideInsets
    }

    private var cache: [String: (Key, MessageCellLayout)] = [:]
    private var attributed: [String: (ConversationBubbleInputs, NSAttributedString)] = [:]

    /// How many rows hold a measured layout or a built text (memory the transcript keeps per row).
    var entryCount: Int { cache.count + attributed.count }

    func layout(for model: MessageRowModel, width: CGFloat, margins: ConversationSideInsets) -> MessageCellLayout {
        let key = Key(model: model, width: width, margins: margins)
        if let (cachedKey, layout) = cache[model.rowID], cachedKey == key {
            return layout
        }
        let layout = MessageCellLayout.compute(model: model, width: width, margins: margins, text: attributedText(for: model))
        cache[model.rowID] = (key, layout)
        return layout
    }

    func attributedText(for model: MessageRowModel) -> NSAttributedString {
        let cacheKey = model.rowID + (model.isOutgoing ? "o" : "i")
        let inputs = Self.attributedInputs(model)
        if let (cachedInputs, value) = attributed[cacheKey], cachedInputs == inputs {
            return value
        }
        let value = MessageCellLayout.attributedBody(inputs)
        attributed[cacheKey] = (inputs, value)
        return value
    }

    /// What a bubble's attributed text is built from. Audio bubbles show the
    /// transcript; a link card takes its URL out of the text bubble, so
    /// mentions, formatting and links (ranges over the whole `text`) are
    /// re-based onto what the bubble shows.
    nonisolated static func attributedInputs(_ model: MessageRowModel) -> ConversationBubbleInputs {
        if model.message.audioAttachment != nil {
            return ConversationBubbleInputs(text: model.message.bodyText, outgoing: model.isOutgoing, meID: model.meID)
        }
        return ConversationBubbleInputs(message: model.message, outgoing: model.isOutgoing, meID: model.meID, linkSplit: model.linkSplit)
    }

    // MARK: Measuring ahead

    /// A row measured away from the main thread.
    struct Measured: @unchecked Sendable {
        var model: MessageRowModel
        var layout: MessageCellLayout
        var text: NSAttributedString
    }

    /// Of `models`, those this cache has no layout for at `width` and
    /// `margins` and that can be measured off the main thread (plain text,
    /// emoji and photo rows; link cards, polls and audio measure here).
    func unmeasured(_ models: [MessageRowModel], width: CGFloat, margins: ConversationSideInsets) -> [MessageRowModel] {
        models.filter { model in
            guard Self.measuresOffMain(model) else { return false }
            if let (key, _) = cache[model.rowID], key == Key(model: model, width: width, margins: margins) { return false }
            return true
        }
    }

    nonisolated static func measuresOffMain(_ model: MessageRowModel) -> Bool {
        model.poll == nil && model.linkSplit == nil && model.message.linkPreview == nil && model.message.audioAttachment == nil
            && model.message.cards.isEmpty
    }

    /// Text and layout for `model`, exactly as `layout(for:)` builds them,
    /// for any thread. Run it inside the transcript's traits
    /// (`performAsCurrent`) so text styles resolve to the same fonts.
    nonisolated static func measure(_ model: MessageRowModel, width: CGFloat, margins: ConversationSideInsets) -> Measured {
        let text = MessageCellLayout.attributedBody(attributedInputs(model))
        let layout = MessageCellLayout.compute(model: model, width: width, margins: margins, text: text)
        return Measured(model: model, layout: layout, text: text)
    }

    /// Adopts rows measured ahead, unless the cache moved on meanwhile.
    func adopt(_ measured: [Measured], width: CGFloat, margins: ConversationSideInsets) {
        for item in measured {
            let model = item.model
            let key = Key(model: model, width: width, margins: margins)
            if let (cachedKey, _) = cache[model.rowID], cachedKey == key { continue }
            cache[model.rowID] = (key, item.layout)
            attributed[model.rowID + (model.isOutgoing ? "o" : "i")] = (Self.attributedInputs(model), item.text)
        }
    }

    /// Drops entries for rows that left the transcript (a trimmed or rebased
    /// window), so the cache tracks the loaded window instead of the session.
    func forget(rowIDs: some Sequence<String>) {
        for rowID in rowIDs {
            cache[rowID] = nil
            attributed[rowID + "o"] = nil
            attributed[rowID + "i"] = nil
        }
    }

    func invalidateAll() {
        cache.removeAll()
        attributed.removeAll()
    }
}

/// Bubble texts and their measured sizes, shared by every thread: text a
/// live message readied off the main thread (data detection, mentions,
/// formatting, line breaking) is the very text the transcript then shows.
final class BubbleTextCache: @unchecked Sendable {
    static let shared = BubbleTextCache()

    /// Everything `MessageCellLayout.attributedBody` builds from; the font
    /// carries the text size, `textColor` the host's Chat Colors (nil: Messages').
    struct Key: Hashable {
        var text: String
        var outgoing: Bool
        var mentions: [ConversationMention]
        var meID: String?
        var runs: [ConversationTextRun]
        var links: [ConversationTextLink] = []
        var tables: [ConversationTextTable] = []
        var font: UIFont
        var textColor: ConversationColor?
    }

    private struct SizeKey: Hashable {
        var text: ObjectIdentifier
        var width: CGFloat
    }

    /// Beyond this many texts the cache starts over.
    private let limit = 4000
    private let lock = NSLock()
    private var texts: [Key: NSAttributedString] = [:]
    /// The cached texts by identity: sizes are kept only for them, so an
    /// identity is never reused while its size is.
    private var held: [ObjectIdentifier: NSAttributedString] = [:]
    private var sizes: [SizeKey: CGSize] = [:]

    func text(for key: Key) -> NSAttributedString? {
        lock.withLock { texts[key] }
    }

    func store(_ text: NSAttributedString, for key: Key) {
        lock.withLock {
            if texts.count >= limit {
                texts.removeAll(keepingCapacity: true)
                held.removeAll(keepingCapacity: true)
                sizes.removeAll(keepingCapacity: true)
            }
            texts[key] = text
            held[ObjectIdentifier(text)] = text
        }
    }

    /// The bounding size of `text` wrapped at `width`, measured once per
    /// cached text.
    func size(of text: NSAttributedString, width: CGFloat) -> CGSize {
        let key = SizeKey(text: ObjectIdentifier(text), width: width)
        if let size = lock.withLock({ held[key.text] === text ? sizes[key] : nil }) { return size }
        let size = text.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        ).size
        lock.withLock {
            if held[key.text] === text { sizes[key] = size }
        }
        return size
    }
}

extension NSAttributedString.Key {
    /// Link target kept off `.link` so labels draw links in the bubble's text color, underlined.
    static let conversationLink = NSAttributedString.Key("cmuxConversationLink")
}

extension MessageCellLayout {
    /// A bubble's text from its inputs (cached in `BubbleTextCache`).
    static func attributedBody(_ inputs: ConversationBubbleInputs) -> NSAttributedString {
        attributedBody(inputs.text, outgoing: inputs.outgoing, mentions: inputs.mentions, meID: inputs.meID, runs: inputs.runs, links: inputs.links, tables: inputs.tables)
    }

    static func attributedBody(
        _ text: String,
        outgoing: Bool,
        mentions: [ConversationMention] = [],
        meID: String? = nil,
        runs: [ConversationTextRun] = [],
        links: [ConversationTextLink] = [],
        tables: [ConversationTextTable] = []
    ) -> NSAttributedString {
        // The text colour is read once, so the key and the text built under it agree.
        let colors = ConversationTheme.bubbleColors
        let chosen = outgoing ? colors?.resolvedSentText : colors?.resolvedReceivedText
        let key = BubbleTextCache.Key(text: text, outgoing: outgoing, mentions: mentions, meID: meID, runs: runs, links: links, tables: tables,
                                      font: ConversationTheme.bubbleFont, textColor: chosen)
        if let cached = BubbleTextCache.shared.text(for: key) { return cached }
        // A build on the main thread is a bubble the off-main pre-build or
        // measure-ahead missed (`main=1` in Instruments' os_signpost track).
        let signpost = bubbleTextSignposter.beginInterval(
            "BubbleTextBuild", id: bubbleTextSignposter.makeSignpostID(),
            "main=\(Thread.isMainThread ? 1 : 0) length=\(text.utf16.count) links=\(links.count)"
        )
        let result = buildAttributedBody(text, outgoing: outgoing, textColor: chosen, mentions: mentions, meID: meID, runs: runs, links: links, tables: tables)
        bubbleTextSignposter.endInterval("BubbleTextBuild", signpost)
        BubbleTextCache.shared.store(result, for: key)
        return result
    }

    /// Bubble text builds (cache misses), for Instruments and `log stream --signpost`.
    private static let bubbleTextSignposter = OSSignposter(subsystem: "com.cmux.conversation", category: "BubbleText")

    /// A detected item's underline: the text color, lightened as
    /// DataDetectorsUI does (see `ConversationDataDetection.underlineAlpha`).
    private static func detectedUnderlineColor(textColor: UIColor) -> UIColor {
        UIColor.resolving { traits in
            let color = textColor.resolvedColor(with: traits)
            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
            color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
            let lighten = ConversationDataDetection.underlineAlpha(saturation: Double(saturation), brightness: Double(brightness))
            return color.withAlphaComponent(CGFloat(lighten))
        }
    }

    private static func buildAttributedBody(
        _ text: String,
        outgoing: Bool,
        textColor chosen: ConversationColor?,
        mentions: [ConversationMention],
        meID: String?,
        runs: [ConversationTextRun],
        links: [ConversationTextLink],
        tables: [ConversationTextTable] = []
    ) -> NSAttributedString {
        let textColor = chosen.map(UIColor.init(conversation:)) ?? (outgoing ? ConversationTheme.outgoingText : ConversationTheme.incomingText)
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: ConversationTheme.bubbleFont,
            .foregroundColor: textColor,
            .paragraphStyle: ConversationTheme.bubbleParagraph,
        ])
        if !runs.isEmpty {
            ConversationRichText.apply(runs, to: result)
            // Bubbles use the Dynamic Type bubble font with natural leading.
            ConversationRichTextStyler.applyDisplayAttributes(to: result, baseFont: ConversationTheme.bubbleFont, lineHeight: ConversationTheme.bubbleFont.lineHeight)
        }
        let range = NSRange(text.startIndex..., in: text)
        for item in ConversationDataDetection.items(in: text) where NSMaxRange(item.range) <= NSMaxRange(range) {
            result.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: item.range)
            result.addAttribute(.underlineColor, value: detectedUnderlineColor(textColor: textColor), range: item.range)
            if let url = item.url { result.addAttribute(.conversationLink, value: url, range: item.range) }
        }
        // Markdown links (an agent's `[label](url)`): the label, underlined, opens the URL.
        for link in links where NSMaxRange(link.range) <= result.length {
            result.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: link.range)
            result.addAttribute(.underlineColor, value: detectedUnderlineColor(textColor: textColor), range: link.range)
            result.addAttribute(.conversationLink, value: link.url, range: link.range)
        }
        ConversationMentionStyle.apply(to: result, mentions: mentions, meID: meID, outgoing: outgoing, font: ConversationTheme.bubbleFont)
        // Markdown tables: cells under their headers (measured in the fonts set above).
        if !tables.isEmpty { ConversationTableLayout.apply(tables, to: result, font: ConversationTheme.bubbleFont) }
        return result
    }

    /// The width a text bubble's lines wrap at in a transcript `width`
    /// wide with `margins` (each side's own layout margin).
    static func bubbleTextWidth(width: CGFloat, margins: ConversationSideInsets) -> CGFloat {
        let columns = ConversationTranscriptColumns(width: width, margins: margins)
        return ConversationTheme.maxBubbleWidth(forAvailableWidth: columns.available) - 2 * ConversationTheme.bubbleHorizontalPadding
    }

    /// `value` rounded up to the screen's pixel grid, as ChatKit sizes balloons.
    static func pixelCeil(_ value: CGFloat) -> CGFloat {
        ConversationTranscriptMetrics.ceilToPixel(value, scale: ConversationTheme.displayScale)
    }

    /// `value` rounded to the nearest pixel, as ChatKit rounds a balloon's text height.
    static func pixelRound(_ value: CGFloat) -> CGFloat {
        let scale = max(1, ConversationTheme.displayScale)
        return (value * scale).rounded() / scale
    }

    /// How far the quote's tail drops below it: the quote draws the bubble
    /// outline with its corner radius capped to half its body.
    static func quoteTailDrop(quoteHeight: CGFloat, quoteBodyWidth: CGFloat) -> CGFloat {
        let radius = min(ConversationTheme.bubbleCornerRadius, quoteHeight / 2, quoteBodyWidth / 2)
        return ConversationBubbleGeometry.iOSTailDrop(radius: radius)
    }

    // Messages' reply preview (simulator Messages 27.0, iPhone 17 Pro and Pro
    // Max, Large text): one caption2 line, truncated, its text 10 pt in from
    // each side; the outline shows 27.33 pt tall (this frame plus its
    // hairline), and grows with the font under Dynamic Type. (A 2026-10-30
    // device screenshot read 29.33 pt.)
    static let quoteTextInset: CGFloat = 10
    static let quoteHeight: CGFloat = 26
    static let quoteMinimumWidth: CGFloat = 48
    /// "N Replies" under the quote: its label starts 32 pt under the quote's
    /// top (6 pt under this frame), and 12 pt in from the reply line's edge
    /// (a quote of theirs, where the line passes beside the label). Read from
    /// the label's own frame (simulator Messages, iOS 27.2, 2026-12-10); the
    /// earlier 5.67 pt was measured from its glyphs on 27.0.
    static let quoteRepliesGap: CGFloat = 6
    static let quoteRepliesInset: CGFloat = 12
    /// Under a quote of mine the label ends 10 pt inside the quote's edge
    /// (its frame's; simulator Messages, iOS 27.2).
    static let quoteRepliesTrailingInset: CGFloat = 10
    /// Under a quote of theirs with "N Replies", the line starts 9 pt under
    /// the quote (35 pt under its top; simulator Messages, iOS 27.2):
    /// `quoteGap` plus this.
    static let lineDropBesideReplies: CGFloat = 23.0 / 3
    /// To the reply's top: from the quote, 12 pt on one side (the line runs
    /// between them) and 10.33 pt across; from "N Replies", 11.33 pt and
    /// 3 pt from its glyphs (each measured to the outline Messages draws).
    static let quoteToSameSideReply: CGFloat = 12
    static let quoteToOtherSideReply: CGFloat = 31.0 / 3
    static let repliesToSameSideReply: CGFloat = 10
    /// Across, 11 pt from the label's glyphs either way (simulator Messages
    /// 27.0; the 2026-10-30 device screenshot read 3 pt for a quote of mine).
    static let repliesToOtherSideReply: CGFloat = 10

    static func measure(_ text: NSAttributedString, maxWidth: CGFloat) -> CGSize {
        let rect = text.boundingRect(
            with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        // Pixel-rounded like ChatKit's balloons: a 72 pt emoji line is 85.92
        // pt, its balloon 86.00 at @3x (whole points would make it 86.00 too,
        // but two 48 pt emoji are 57.28 -> 57.33, not 58).
        return CGSize(width: pixelCeil(rect.width), height: pixelCeil(rect.height))
    }

    /// Emoji in an emoji-only message (one, two, or three).
    static func emojiCount(_ text: String) -> Int {
        text.filter { !$0.isWhitespace }.count
    }

    /// `margins` are each side's own layout margin: the system margin (16 pt
    /// on 402-wide phones, 20 on 440) plus that side's safe-area inset (an
    /// iPhone Duo's vertical system bar sits on one side only).
    static func compute(model: MessageRowModel, width: CGFloat, margins: ConversationSideInsets, text: NSAttributedString) -> MessageCellLayout {
        if model.poll != nil { return computePoll(model: model, width: width, margins: margins) }
        let t = ConversationTheme.self
        let message = model.message
        let avatarColumn = model.reservesAvatarColumn ? t.avatarSize + t.avatarGap : 0
        // Body edges (tails extend tailWidth beyond these).
        let columns = ConversationTranscriptColumns(width: width, margins: margins)
        let incomingBodyLeading = columns.incomingBodyLeading(avatarColumn: avatarColumn)
        let isFailed = model.footer == .notDelivered
        let outgoingBodyTrailing = columns.outgoingBodyTrailing(reserve: isFailed ? 32 : 0)
        // Messages sizes every balloon against the transcript between its
        // margins (280.67 pt on a 402 pt phone); its slack already leaves room
        // for a group's avatar column, so incoming group rows share the width.
        let maxBubbleWidth = t.maxBubbleWidth(forAvailableWidth: columns.available)
        let hasReactions = !model.reactionKinds.isEmpty

        /// Frame (tail area included) for a bubble whose body is `w` wide.
        func bubbleRect(bodyWidth w: CGFloat, y: CGFloat, height h: CGFloat) -> CGRect {
            model.isOutgoing
                ? CGRect(x: outgoingBodyTrailing - w, y: y, width: w + t.tailWidth, height: h)
                : CGRect(x: incomingBodyLeading - t.tailWidth, y: y, width: w + t.tailWidth, height: h)
        }

        // The reply line runs in its own column at the transcript's leading
        // edge (a group's avatar column), whichever side the bubbles are on.
        let column = model.isGroup ? margins.left + t.avatarSize / 2 : margins.left + ConversationReplyThread.columnInset

        var y: CGFloat = 0
        var quoteFrame: CGRect?
        var quoteTextFrame: CGRect?
        var quoteRepliesFrame: CGRect?
        if let quote = model.replyQuote {
            // Messages' reply preview balloon (`textReplyPreviewBalloon…`):
            // caption2 text inset 10 pt, one line 29 pt tall (iPhone 17 Pro
            // Max, iOS 27), up to `replyBalloonMaximumNumberOfLines`, an
            // outline only, with the tail hanging below it on its sender's side.
            let quoteFont = t.quoteFont
            let quoteString = NSAttributedString(string: quote.line, attributes: [.font: quoteFont])
            let inset = Self.quoteTextInset
            // The balloon fits the one line it draws (``ReplyQuote/line``), as Messages' does:
            // the line's own width, up to the widest balloon, where the label ends it in "…".
            let size = measure(quoteString, maxWidth: .greatestFiniteMagnitude)
            let textWidth = min(size.width, maxBubbleWidth - 2 * inset)
            let textHeight = min(size.height, ceil(quoteFont.lineHeight))
            let bodyWidth = min(maxBubbleWidth, max(Self.quoteMinimumWidth, textWidth + 2 * inset))
            let h = pixelRound(Self.quoteHeight * quoteFont.pointSize / 11)
            // The quote sits on the original sender's side.
            let quoteLeading = margins.left + (model.isGroup ? t.avatarSize + t.avatarGap : 0)
            let frame = quote.isOutgoing
                ? CGRect(x: width - margins.right - bodyWidth, y: y, width: bodyWidth + t.tailWidth, height: h)
                : CGRect(x: quoteLeading - t.tailWidth, y: y, width: bodyWidth + t.tailWidth, height: h)
            quoteFrame = frame
            let bodyMinX = quote.isOutgoing ? frame.minX : frame.minX + t.tailWidth
            quoteTextFrame = CGRect(x: bodyMinX + inset, y: y + (h - textHeight) / 2, width: bodyWidth - 2 * inset, height: textHeight)
            y += h
            // "N Replies" belongs to the quoted message: Messages shows it under
            // the quote once that message has a reply ("1 Reply"; ChatKit's
            // reply count item, iOS 27.0 simulator; macOS Messages alike).
            let sameSide = quote.isOutgoing == model.isOutgoing
            if quote.replyCount >= 1 {
                let h = t.footerHeight
                quoteRepliesFrame = quote.isOutgoing
                    ? CGRect(x: frame.maxX - Self.quoteRepliesTrailingInset - maxBubbleWidth, y: y + Self.quoteRepliesGap, width: maxBubbleWidth, height: h)
                    : CGRect(x: max(bodyMinX, column + ConversationReplyThread.lineWidth / 2) + Self.quoteRepliesInset, y: y + Self.quoteRepliesGap, width: maxBubbleWidth, height: h)
                y += Self.quoteRepliesGap + h
                y += sameSide ? Self.repliesToSameSideReply : Self.repliesToOtherSideReply
            } else {
                y += sameSide ? Self.quoteToSameSideReply : Self.quoteToOtherSideReply
            }
        }

        var senderNameFrame: CGRect?
        if model.showsSenderName, model.senderName != nil {
            let name = t.senderNameLine
            senderNameFrame = CGRect(x: incomingBodyLeading + t.senderNameInset, y: y, width: maxBubbleWidth, height: name.height)
            y += name.bubbleOffset
        }

        if hasReactions { y += t.reactionRowGrowth }

        // The message's parts stack in ``ConversationMessage/bubbleParts`` order, 4 pt apart (Messages' grouped
        // spacing): its text first, then its pictures, then its documents.
        let pieceSpacing = t.groupedSpacing
        var imageFrames: [CGRect] = []
        var fileFrames: [CGRect] = []
        var linkCardFrame: CGRect?
        var linkCard: ConversationLinkCardLayout?
        var bubbleFrame: CGRect?
        var textFrame: CGRect?
        var emojiFrame: CGRect?
        var audioFrame: CGRect?
        let bodyText = model.bodyText

        /// Messages' rich link width: the preview balloon max for this transcript.
        func placeLinkCard() {
            guard let split = model.linkSplit, let preview = message.linkPreview else { return }
            let reserved = model.isGroup && !model.isOutgoing ? t.avatarSize + t.avatarGap : 0
            let cardMax = 0.85 * (columns.available - reserved) - 27.83
            let card = ConversationLinkPreviewView.layout(for: preview, maxWidth: cardMax)
            if split.cardFirst == false, !bodyText.isEmpty { y += t.groupedSpacing }
            linkCard = card
            linkCardFrame = bubbleRect(bodyWidth: card.size.width, y: y, height: card.size.height)
            y += card.size.height
            if split.cardFirst, !bodyText.isEmpty { y += t.groupedSpacing }
        }

<<<<<<< ours
        /// The words: a text, emoji or audio bubble, with the link card on the side the link split puts it.
        func placeText() {
            if model.linkSplit?.cardFirst == true { placeLinkCard() }
            if let audio = message.audioAttachment?.audio {
                let audioLayout = AudioBubbleLayout.compute(audio: audio, text: text, maxBubbleWidth: maxBubbleWidth)
                let frame = bubbleRect(bodyWidth: audioLayout.bodyWidth, y: y, height: audioLayout.height)
                bubbleFrame = frame
                let bodyMinX = model.isOutgoing ? frame.minX : frame.minX + t.tailWidth
                audioFrame = audioLayout.row.offsetBy(dx: bodyMinX, dy: y)
                textFrame = audioLayout.transcript?.offsetBy(dx: bodyMinX, dy: y)
                y += audioLayout.height
            } else if model.isEmojiOnly {
                let fontSize = t.emojiOnlyFontSize(count: emojiCount(message.text))
                let emoji = NSAttributedString(string: message.text, attributes: [.font: UIFont.systemFont(ofSize: fontSize)])
                // Like text rows: the balloon is pixel-rounded (86.00), the row
                // advances by the line's own height (85.92).
                let raw = emoji.boundingRect(
                    with: CGSize(width: maxBubbleWidth, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    context: nil
                ).size
                let rowHeight = raw.height + Self.emojiBalloonInsets.height
                let size = CGSize(width: pixelCeil(raw.width) + Self.emojiBalloonInsets.width, height: pixelCeil(rowHeight))
                emojiFrame = CGRect(
                    x: model.isOutgoing ? outgoingBodyTrailing - size.width : incomingBodyLeading,
                    y: y, width: size.width, height: size.height
                )
                y += rowHeight
            } else if !bodyText.isEmpty {
                let hPad = t.bubbleHorizontalPadding, vPad = t.bubbleVerticalPadding
                let size = BubbleTextCache.shared.size(of: text, width: bubbleTextWidth(width: width, margins: margins))
                let textHeight = max(size.height, t.bubbleFont.lineHeight)
                // ChatKit rounds the balloon up to the pixel grid ("Are we still on
                // for dinner tonight?" is 249.70 pt of text in a 278.00 x 40.33
                // balloon at @3x); the text keeps its 14 pt leading inset and the
                // rounding lands on the trailing side.
                let bodyWidth = max(pixelCeil(size.width + 2 * hPad), t.minBubbleWidth)
                // ChatKit rounds the text's height to the nearest pixel and adds
                // the insets: 42.67 pt for a 22.674 pt line at XL, 57.33 for
                // 33.41 at AX1 (40.33 at Large either way). Rows then land on the
                // pixel grid where Messages puts them (232.33, 276.67, 321.00).
                let h = pixelRound(textHeight) + 2 * vPad
                let frame = bubbleRect(bodyWidth: bodyWidth, y: y, height: h)
                bubbleFrame = frame
                let bodyMinX = model.isOutgoing ? frame.minX : frame.minX + t.tailWidth
                textFrame = CGRect(
                    x: bodyMinX + (bodyWidth > size.width + 2 * hPad + 1 ? (bodyWidth - size.width) / 2 : hPad),
=======
        var bubbleFrame: CGRect?
        var textFrame: CGRect?
        var emojiFrame: CGRect?
        var audioFrame: CGRect?
        // Next-step chips ride inside the reply's text bubble, under its text.
        let nextSteps = message.nextSteps
        var chipsFrame: CGRect?
        var chipsLayout: ConversationChipsLayout?
        if let audio = message.audioAttachment?.audio {
            let audioLayout = AudioBubbleLayout.compute(audio: audio, text: text, maxBubbleWidth: maxBubbleWidth)
            let frame = bubbleRect(bodyWidth: audioLayout.bodyWidth, y: y, height: audioLayout.height)
            bubbleFrame = frame
            let bodyMinX = model.isOutgoing ? frame.minX : frame.minX + t.tailWidth
            audioFrame = audioLayout.row.offsetBy(dx: bodyMinX, dy: y)
            textFrame = audioLayout.transcript?.offsetBy(dx: bodyMinX, dy: y)
            y += audioLayout.height
        } else if model.isEmojiOnly {
            let fontSize = t.emojiOnlyFontSize(count: emojiCount(message.text))
            let emoji = NSAttributedString(string: message.text, attributes: [.font: UIFont.systemFont(ofSize: fontSize)])
            // Like text rows: the balloon is pixel-rounded (86.00), the row
            // advances by the line's own height (85.92).
            let raw = emoji.boundingRect(
                with: CGSize(width: maxBubbleWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            ).size
            let rowHeight = raw.height + Self.emojiBalloonInsets.height
            let size = CGSize(width: pixelCeil(raw.width) + Self.emojiBalloonInsets.width, height: pixelCeil(rowHeight))
            emojiFrame = CGRect(
                x: model.isOutgoing ? outgoingBodyTrailing - size.width : incomingBodyLeading,
                y: y, width: size.width, height: size.height
            )
            y += rowHeight
        } else if !bodyText.isEmpty || nextSteps != nil {
            let hPad = t.bubbleHorizontalPadding, vPad = t.bubbleVerticalPadding
            let hasText = !bodyText.isEmpty
            let size = hasText ? BubbleTextCache.shared.size(of: text, width: bubbleTextWidth(width: width, margin: margin)) : .zero
            let textHeight = hasText ? max(size.height, t.bubbleFont.lineHeight) : 0
            // ChatKit rounds the balloon up to the pixel grid ("Are we still on
            // for dinner tonight?" is 249.70 pt of text in a 278.00 x 40.33
            // balloon at @3x); the text keeps its 14 pt leading inset and the
            // rounding lands on the trailing side.
            var bodyWidth = max(pixelCeil(size.width + 2 * hPad), t.minBubbleWidth)
            var chipsHeight: CGFloat = 0
            if let nextSteps {
                // Full-width rows: the bubble takes the widest a bubble may be.
                bodyWidth = maxBubbleWidth
                let chips = ConversationCardStyle.chipsLayout(nextSteps.choices, width: bodyWidth - 2 * hPad)
                chipsLayout = chips
                chipsHeight = chips.height + (hasText ? ConversationCardStyle.chipsTopGap : 0)
            }
            // ChatKit rounds the text's height to the nearest pixel and adds
            // the insets: 42.67 pt for a 22.674 pt line at XL, 57.33 for
            // 33.41 at AX1 (40.33 at Large either way). Rows then land on the
            // pixel grid where Messages puts them (232.33, 276.67, 321.00).
            let textBlock = hasText ? pixelRound(textHeight) : 0
            let h = textBlock + chipsHeight + 2 * vPad
            let rowHeight = h
            let frame = bubbleRect(bodyWidth: bodyWidth, y: y, height: h)
            bubbleFrame = frame
            let bodyMinX = model.isOutgoing ? frame.minX : frame.minX + t.tailWidth
            if hasText {
                // Short text centers in a minimum-width bubble; beside chips it stays leading.
                let centered = nextSteps == nil && bodyWidth > size.width + 2 * hPad + 1
                textFrame = CGRect(
                    x: bodyMinX + (centered ? (bodyWidth - size.width) / 2 : hPad),
>>>>>>> theirs
                    y: frame.minY + vPad,
                    width: size.width,
                    height: textHeight
                )
<<<<<<< ours
                y += h
            }
            if model.linkSplit?.cardFirst == false { placeLinkCard() }
        }

        /// Messages stacks each photo at the full image width, 4 pt apart; a
        /// tall photo is capped in height and aspect-fills (it never narrows).
        /// A video stacks with them, drawn by its poster.
        func placeMedia() {
            for attachment in message.mediaAttachments {
                if !imageFrames.isEmpty { y += pieceSpacing }
                let w = floor(width * t.maxImageWidthFraction)
                let h = min(w / CGFloat(attachment.aspectRatio), t.maxImageHeight)
                imageFrames.append(bubbleRect(bodyWidth: round(w), y: y, height: round(h)))
                y += round(h)
            }
        }

        /// Documents are fixed-size balloons (ChatKit's attachmentBalloonSize), 4 pt apart like photos.
        func placeFiles() {
            for _ in message.fileAttachments {
                if !fileFrames.isEmpty { y += pieceSpacing }
                let size = ConversationFileBubbleLayout.size
                fileFrames.append(bubbleRect(bodyWidth: size.width, y: y, height: size.height))
                y += size.height
            }
        }

        var placedAny = false
        for part in message.bubbleParts {
            let before = y
            if placedAny { y += pieceSpacing }
            let top = y
            switch part {
            case .text: placeText()
            case .media: placeMedia()
            case .files: placeFiles()
            }
            if y == top { y = before } else { placedAny = true }
        }

        // The tail goes on the lowest balloon; reactions hang off the top one.
        let placed: [(MessageCellPiece, CGRect)] = imageFrames.map { (.image, $0) } + fileFrames.map { (.file, $0) }
            + [(.bubble, bubbleFrame), (.emoji, emojiFrame), (.linkCard, linkCardFrame)].compactMap { piece, frame in frame.map { (piece, $0) } }
        let last = placed.max { $0.1.maxY < $1.1.maxY }
        let lastPiece = last?.0
        let linkCardIsLast = lastPiece == .linkCard
        let primary = last?.1 ?? CGRect(x: incomingBodyLeading, y: y, width: 40, height: 1)
        let firstContent = placed.min { $0.1.minY < $1.1.minY }?.1 ?? primary
=======
            }
            if let chipsLayout {
                chipsFrame = CGRect(
                    x: bodyMinX + hPad, y: frame.minY + vPad + textBlock + (hasText ? ConversationCardStyle.chipsTopGap : 0),
                    width: bodyWidth - 2 * hPad, height: chipsLayout.height
                )
            }
            y += rowHeight
        }
        if model.linkSplit?.cardFirst == false { placeLinkCard() }

        // The browser or Secure Store card: its own untailed balloon, last in the row.
        var cardFrame: CGRect?
        var cardLayout: ConversationCardLayout?
        if let card = message.browserCard.map(ConversationCard.browser) ?? message.signInCard.map(ConversationCard.signIn),
           let layout = ConversationCardStyle.cardLayout(card, maxWidth: maxBubbleWidth) {
            if bubbleFrame != nil || linkCardFrame != nil || emojiFrame != nil || !imageFrames.isEmpty || !fileFrames.isEmpty {
                y += t.groupedSpacing
            }
            let frame = CGRect(
                x: model.isOutgoing ? outgoingBodyTrailing - layout.size.width : incomingBodyLeading,
                y: y, width: layout.size.width, height: layout.size.height
            )
            cardFrame = frame
            cardLayout = layout
            y += layout.size.height
        }
        let cards: ConversationCardCellLayout? = cardFrame == nil && chipsFrame == nil
            ? nil
            : ConversationCardCellLayout(cardFrame: cardFrame, card: cardLayout, chipsFrame: chipsFrame, chips: chipsLayout)
        let linkCardIsLast = linkCardFrame != nil && cardFrame == nil && (model.linkSplit?.cardFirst == false || bubbleFrame == nil)

        let primary = cardFrame ?? (linkCardIsLast ? linkCardFrame : nil) ?? bubbleFrame ?? emojiFrame ?? fileFrames.last ?? imageFrames.last ?? CGRect(x: incomingBodyLeading, y: y, width: 40, height: 1)
        let firstContent = imageFrames.first ?? fileFrames.first ?? (model.linkSplit?.cardFirst == true ? linkCardFrame : nil) ?? bubbleFrame ?? linkCardFrame ?? emojiFrame ?? primary
>>>>>>> theirs
        // Body rect (no tail) of the first content block.
        let firstBody: CGRect = {
            // An emoji has no tail inset to trim.
            guard firstContent != emojiFrame, bubbleFrame != nil || linkCardFrame != nil || !imageFrames.isEmpty || !fileFrames.isEmpty else { return firstContent }
            var body = firstContent
            body.size.width -= t.tailWidth
            if !model.isOutgoing { body.origin.x += t.tailWidth }
            return body
        }()

        var reactionAnchor: CGPoint?
        if hasReactions {
            // The badge hangs off the top corner opposite the tail.
            reactionAnchor = model.isOutgoing
                ? CGPoint(x: firstBody.minX, y: firstBody.minY)
                : CGPoint(x: firstBody.maxX, y: firstBody.minY)
        }

<<<<<<< ours
        // Same rule as the row's tail reservation below: every balloon but an emoji's has a tail.
        let drawsTail = model.showsTail && lastPiece != nil && lastPiece != .emoji
=======
        // Same rule as the row's tail reservation below.
        let tailedImage = bubbleFrame == nil && emojiFrame == nil && linkCardFrame == nil && (!imageFrames.isEmpty || !fileFrames.isEmpty)
        let drawsTail = model.showsTail && cardFrame == nil && (bubbleFrame != nil || linkCardFrame != nil || tailedImage)
>>>>>>> theirs

        var avatarFrame: CGRect?
        if model.showsAvatar {
            let top = ConversationTranscriptMetrics.avatarMinY(bodyBottom: primary.maxY, tailDrop: drawsTail ? t.tailDrop : nil, avatarSize: t.avatarSize)
            avatarFrame = CGRect(x: margins.left, y: top, width: t.avatarSize, height: t.avatarSize)
        }

        var failedBadgeFrame: CGRect?
        if isFailed {
            failedBadgeFrame = CGRect(x: columns.failedBadgeX(size: 24), y: primary.midY - 12, width: 24, height: 24)
        }

        // Footers sit 20 pt inside the body edge on the sender's side.
        let bodyTrailing = model.isOutgoing ? outgoingBodyTrailing : primary.maxX
        let bodyLeading = model.isOutgoing ? primary.minX : incomingBodyLeading
        let footerHeight = t.footerHeight
        let footerInset = t.footerInset
        var editedFrame: CGRect?
        var repliesFrame: CGRect?
        var footerFrame: CGRect?
        func footerRect(_ y: CGFloat, inset: CGFloat = footerInset) -> CGRect {
            model.isOutgoing
                ? CGRect(x: margins.left, y: y, width: bodyTrailing - inset - margins.left, height: footerHeight)
                : CGRect(x: bodyLeading + inset, y: y, width: width - bodyLeading - inset - margins.right, height: footerHeight)
        }
        var audioExpiryFrame: CGRect?
        if let audio = message.audioAttachment?.audio, audio.expiresAt != nil || audio.isKept {
            audioExpiryFrame = footerRect(y + 4)
            y += 4 + footerHeight
        }
        var replayFrame: CGRect?
        if message.effect?.isReplayable == true, bubbleFrame != nil || emojiFrame != nil {
            // A status line like "Delivered": `smallTranscriptSpace` under the body.
            replayFrame = footerRect(y + t.footerGap)
            y += t.footerGap + footerHeight
        }
        var translationFrame: CGRect?
        if model.translation != nil {
            translationFrame = footerRect(y + 4)
            y += 4 + footerHeight
        }
        if message.editedAt != nil {
            editedFrame = footerRect(y + 4)
            y += 4 + footerHeight
        }
        if message.replyCount > 0 {
            repliesFrame = footerRect(y + 4)
            y += 4 + footerHeight
        }
        if model.footer != .none {
            // Messages ends "Delivered"/"Read" 20 pt inside the bubble edge,
            // 6 pt under the body; "Not Delivered" keeps the 9 pt inset that
            // lines it up beside the failed badge.
            footerFrame = model.footer == .notDelivered
                ? footerRect(y + t.footerGap, inset: 9)
                : footerRect(y + t.footerGap)
            y += t.footerGap + footerHeight
        }

        var thread: ConversationReplyThread?
        let pieces = imageFrames + fileFrames + [bubbleFrame, emojiFrame, audioFrame, linkCardFrame, cardFrame].compactMap { $0 }
        let replyTop = pieces.min { $0.minY < $1.minY } ?? primary
        let replyAvatarTop = !model.isOutgoing && model.reservesAvatarColumn ? (avatarFrame?.minY ?? primary.maxY) : nil
        if let quoteFrame, let quote = model.replyQuote {
            var quoteBody = quoteFrame
            quoteBody.size.width -= t.tailWidth
            if !quote.isOutgoing { quoteBody.origin.x += t.tailWidth }
            // Under a quote of theirs the line drops from the leading edge and
            // passes beside its "N Replies", a little lower than under a bare quote.
            if !quote.isOutgoing, quoteRepliesFrame != nil { quoteBody.size.height += Self.lineDropBesideReplies }
            thread = ConversationReplyThread.row(
                quote: quoteBody,
                quoteSide: quote.isOutgoing ? .trailing : .leading,
                reply: replyTop,
                replySide: model.isOutgoing ? .trailing : .leading,
                columnX: column,
                replyAvatarTop: replyAvatarTop
            )
        } else if model.replyThread?.arrival != nil {
            // A reply joining the block above: no quote; the line comes from
            // that row (the cell joins it) and ends at this reply as usual.
            var joined = ConversationReplyThread.row(
                quote: .zero,
                quoteSide: .leading,
                reply: replyTop,
                replySide: model.isOutgoing ? .trailing : .leading,
                columnX: column,
                replyAvatarTop: replyAvatarTop
            )
            joined.top = .cap(y: 0)
            thread = joined
        }

        var content = imageFrames.reduce(bubbleFrame ?? emojiFrame ?? .null) { $0.union($1) }
        if let linkCardFrame { content = content.union(linkCardFrame) }
        if let cardFrame { content = content.union(cardFrame) }
        content = fileFrames.reduce(content) { $0.union($1) }
        if content.isNull { content = primary }
        // The tail hangs below the lowest balloon; reserve it in the row and the lifted preview.
        // A photo or video that ends the row tails below its full height (Messages), so reserve it.
        var tailOverhang: CGFloat = 0
        if drawsTail {
            let tailBottom = primary.maxY + t.tailDrop
            tailOverhang = max(0, tailBottom - y)
            y = max(y, tailBottom)
            content.size.height += t.tailDrop
        }
        // A reply on the trailing side with more of its block below: the line
        // passes beside it to the next reply instead of turning in (Messages).
        var threadRunsBelow = false
        if model.replyThread?.continuesBelow == true, model.isOutgoing, thread != nil {
            thread?.bottom = .cap(y: y)
            threadRunsBelow = true
            // And where the next reply is theirs, it loops once beside this one first.
            if model.replyThread?.loopsBelow == true { thread?.loop = .init(beside: primary) }
        }

        return MessageCellLayout(
            height: y,
            senderNameFrame: senderNameFrame,
            quoteFrame: quoteFrame,
            quoteTextFrame: quoteTextFrame,
            quoteRepliesFrame: quoteRepliesFrame,
            thread: thread,
            threadArrival: thread == nil ? nil : model.replyThread?.arrival,
            threadRunsBelow: threadRunsBelow,
            imageFrames: imageFrames,
            bubbleFrame: bubbleFrame,
            textFrame: textFrame,
            emojiFrame: emojiFrame,
            avatarFrame: avatarFrame,
            reactionAnchor: reactionAnchor,
            footerFrame: footerFrame,
            editedFrame: editedFrame,
            repliesFrame: repliesFrame,
            failedBadgeFrame: failedBadgeFrame,
            tailOverhang: tailOverhang,
            replayFrame: replayFrame,
            contentFrame: content,
            audioFrame: audioFrame,
            audioExpiryFrame: audioExpiryFrame,
            linkCardFrame: linkCardFrame,
            linkCard: linkCard,
            linkCardIsLast: linkCardIsLast,
            translationFrame: translationFrame,
            fileFrames: fileFrames,
<<<<<<< ours
            lastPiece: lastPiece
=======
            cards: cards
>>>>>>> theirs
        )
    }
}
#endif
