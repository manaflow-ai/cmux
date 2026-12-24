#if canImport(UIKit)
import CmuxConversationCore
import CmuxConversationGeometry
import CmuxSpinner
import UIKit

/// One message: optional sender name, reply quote, images, text bubble or
/// large emoji, tapback badge, avatar, and footers. Frames come from
/// `MessageCellLayout`; the cell only places views.
final class MessageCell: UICollectionViewCell {
    /// One reuse queue per ConversationReuseClass.
    static func reuseID(class reuseClass: Int) -> String { "message.\(reuseClass)" }

    /// The sender's name over a row of a group conversation.
    private(set) var senderLabelIfLoaded: UILabel?
    /// A reply's quote: its outline, its one line and the "N Replies" under
    /// it, made for the first reply this cell shows.
    private(set) var quoteIfLoaded: (bubble: BubbleBackgroundView, label: UILabel, replies: UILabel)?
    var quoteBubble: BubbleBackgroundView { quote.bubble }
    var quoteLabel: UILabel { quote.label }
    /// "N Replies" under the quote: the quoted message's own thread.
    var quoteRepliesLabel: UILabel { quote.replies }
    let threadLine = CAShapeLayer()
    let bubble = BubbleBackgroundView()
    let textLabel = ConversationEffectLabel()
    /// A message of only emoji, drawn large with no bubble.
    private(set) var emojiLabelIfLoaded: UILabel?
    /// Rich link card, created for the first link row this cell shows: most
    /// rows have none, and every view in a cell costs on each reuse.
    private(set) lazy var linkCard: ConversationLinkPreviewView = {
        let card = ConversationLinkPreviewView()
        insertBehindBadge(card)
        return card
    }()
    private var hasLinkCard = false
    /// The sender's avatar beside a row of a group conversation, made for
    /// the first such row this cell shows.
    private(set) var avatarIfLoaded: ConversationAvatarView?
    /// The tapbacks on the bubble's corner, made for the first row with one.
    private(set) var reactionBadgeIfLoaded: ReactionBadgeView?
    let footerLabel = UILabel()
    /// "Edited", "N Replies" and a translation's caption under the bubble.
    private(set) var editedLabelIfLoaded: UILabel?
    private(set) var repliesLabelIfLoaded: UILabel?
    private(set) var translationLabelIfLoaded: UILabel?
    /// The red badge beside a message that was not delivered, made when
    /// this cell first shows one.
    private(set) var failedBadgeIfLoaded: UIImageView?
    /// The time a swipe to the left uncovers, made when one first does.
    private(set) var timeLabelIfLoaded: UILabel?
    /// Swipe-to-reply indicator, parked behind the bubble (ChatKit's
    /// CKSwipeActionIndicator), made when a swipe first reaches this cell.
    private(set) var replyIndicatorIfLoaded: ReplySwipeIndicator?
    private(set) var imageViews: [UIImageView] = []
    /// Document balloons, one per file attachment.
    private(set) var fileViews: [ConversationFileBubbleView] = []
    /// Send-effect state (see MessageCell+Effects).
    /// "Replay" under an effect message (see MessageCell+Effects), created on first use.
    var replayButtonIfLoaded: UIButton?
    /// The app's button under the message (see MessageCell+Action), created on first use.
    var actionButtonIfLoaded: UIButton?
    var effectStage: MessageBubbleStage?
    var inkView: InvisibleInkView?
    /// Poll card pieces, made and added for the first poll this cell shows
    /// (ConversationPolls.swift); `hasPollViews` says they exist.
    private(set) lazy var pollCard = PollCardView()
    private(set) lazy var addChoiceButton = UIButton(type: .system)
    private(set) lazy var pollFailedLabel = UILabel()
    var hasPollViews = false
    /// Everything that moves with the bubble during swipes.
    let shiftable = UIView()
    /// The parts of `shiftable` a reply swipe leaves in place (avatar,
    /// sender name, quote and thread line): they still follow the time
    /// drawer and select mode, but not the bubble's trip to the right,
    /// which would slide them over the reply arrow.
    let replyPinned = UIView()
    /// Audio messages (created on first use; see ConversationAudioViews).
    weak var audioDelegate: (any AudioMessageCellDelegate)?
    var audioViews: AudioMessageCellViews?
    private(set) lazy var accessibility = MessageCellAccessibility(cell: self)

    private(set) var model: MessageRowModel?
    private var previousRowID: String?
    /// The row's send flight is in the air (see `setFlightHidden`).
    var isFlightHidden = false
    /// A status reached the row while its flight was in the air; it grows
    /// in when the flight lands (`ConversationStatusMotion.growOnLanding`).
    var statusGrowsOnLanding = false
    private var imageRowID: String?
    private(set) var cellLayout: MessageCellLayout?
    private var imageTasks: [Task<Void, Never>] = []
    private var timeLabelSizedFor: (text: String?, font: UIFont?)?

    /// Swipe-left timestamp reveal, 0...1 of the reveal distance (applied by the controller).
    var timestampReveal: CGFloat = 0 {
        didSet {
            if oldValue <= 0, timestampReveal > 0 { placeTimeLabel() }
            applyShifts()
        }
    }
    /// Drawer travel at a full reveal (set per swipe); see `TimestampDrawerRows`.
    var timestampRevealDistance: CGFloat = 58 { didSet { applyShifts() } }
    /// Swipe-right reply drag offset in points (the bubble's travel).
    var replyDrag: CGFloat = 0 { didSet { applyShifts() } }
    /// Select mode leading shift for incoming rows.
    var selectionShift: CGFloat = 0 { didSet { applyShifts() } }
    /// The transcript's horizontal safe-area insets (set before `configure`):
    /// the swipe-left time ends inside the right one and select mode's check
    /// circle starts inside the left one. Zero on an iPhone in portrait.
    var safeSides: ConversationSideInsets = .zero { didSet { if safeSides != oldValue { setNeedsLayout() } } }
    /// Where the reply line starts above the row (negative: in the gap over
    /// it), for a reply that joins the thread block above; the transcript
    /// sets it from the row spacing before `configure`.
    var threadLeadIn: CGFloat = 0
    /// How far above the row's bottom the line ends, with a round end, when
    /// the next row draws none of it; the transcript sets it before
    /// `configure`.
    var threadStopsShort: CGFloat = 0
    /// Clips the line at a row edge it runs on across, so it does not
    /// overlap the neighbor's (the color is translucent).
    private let threadClip = CALayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(shiftable)
        shiftable.addSubview(replyPinned)
        replyPinned.layer.addSublayer(threadLine)
        threadLine.fillColor = nil
        threadLine.lineWidth = ConversationReplyThread.lineWidth
        threadLine.lineCap = .round
        textLabel.numberOfLines = 0
        // A row scrolled on before its effect glyphs were rendered ahead
        // shows them when ready instead of typesetting them in the frame.
        textLabel.rendersEffectsOffMainThread = true
        // A bubble's text is drawn on a background thread at commit, as the
        // Feed's and the agent chat's rows do. Drawing its glyphs was the
        // largest single cost of a frame that shows a screen of new rows
        // (stack samples of a status-bar tap, 2026-12-10: 8 to 22 ms of a
        // 28 to 48 ms frame in CoreGraphics' glyph drawing on the main thread).
        textLabel.layer.drawsAsynchronously = true
        footerLabel.font = ConversationTheme.footerFont
        footerLabel.textColor = ConversationTheme.timestampText
        footerLabel.textAlignment = .right
        // A row of plain text is the bubble and its text. The sender's name,
        // the quote and the avatar join `replyPinned`, and the large emoji,
        // the lines under the bubble and the tapback badge join `shiftable`,
        // when a row first shows them (below).
        for view in [bubble, textLabel] as [UIView] {
            shiftable.addSubview(view)
        }
        // The not-delivered badge and the swipe's time go in front of the
        // status (`failedBadge`, `timeLabel`), the reply arrow behind
        // everything (`replyIndicator`).
        contentView.addSubview(footerLabel)
    }

    // MARK: Parts made on first use

    // A cell is built in the frame its row scrolls in when no spare cell
    // of its reuse class is queued. Most rows are a bubble and its text:
    // the views below were three fifths of a cell's construction (stack
    // samples of the bench, 2026-12-12: the reply arrow 88 ms, the badge's
    // symbol 76 ms, the poll's button 56 ms of 430 ms in `init`), paid by
    // every cell and shown by few. And a cell's cost on every reuse grows
    // with its views: UIKit walks them all when the cell joins the
    // transcript and when it is prepared for reuse (150 ms and 142 ms of
    // 14 s sampled). Each is made hidden, in front of and behind the same
    // siblings as when `init` added them all.

    var senderLabel: UILabel {
        if let senderLabelIfLoaded { return senderLabelIfLoaded }
        let made = UILabel()
        made.font = ConversationTheme.senderNameFont
        made.textColor = ConversationTheme.secondaryText
        made.isHidden = true
        // Behind the quote and the avatar.
        replyPinned.insertSubview(made, at: 0)
        senderLabelIfLoaded = made
        return made
    }

    /// The views of `shiftable` that go in front of the tapback badge (added
    /// after it): "Replay", and a poll's "Add Choice" and its failure line.
    private var lowestViewOverBadge: UIView? {
        let over: [UIView?] = [replayButtonIfLoaded, hasPollViews ? addChoiceButton : nil, hasPollViews ? pollFailedLabel : nil]
        let subviews = shiftable.subviews
        return over.compactMap { $0 }.compactMap { view in subviews.firstIndex(of: view).map { (view, $0) } }.min { $0.1 < $1.1 }?.0
    }

    /// Adds `view` just behind the tapback badge, or where that would be
    /// while this cell has no badge yet: in front of everything but the
    /// views that go over the badge.
    func insertBehindBadge(_ view: UIView) {
        if let badge = reactionBadgeIfLoaded {
            shiftable.insertSubview(view, belowSubview: badge)
        } else if let over = lowestViewOverBadge {
            shiftable.insertSubview(view, belowSubview: over)
        } else {
            shiftable.addSubview(view)
        }
    }

    var reactionBadge: ReactionBadgeView {
        if let reactionBadgeIfLoaded { return reactionBadgeIfLoaded }
        let made = ReactionBadgeView()
        made.isHidden = true
        insertBehindBadge(made)
        reactionBadgeIfLoaded = made
        return made
    }

    /// A label of `shiftable` that `init` used to add after the text: the
    /// large emoji, then "Edited", "N Replies" and the translation, in that
    /// order from back to front, in front of the text (and the ink and the
    /// effect stage over it) and behind everything added since. `earlier`
    /// is the labels behind this one, back to front.
    private func makeLabelOverText(font: UIFont? = nil, color: UIColor? = nil, after earlier: [UILabel?]) -> UILabel {
        let label = UILabel()
        if let font { label.font = font }
        if let color { label.textColor = color }
        label.isHidden = true
        let overText = ([textLabel, inkView, effectStage] as [UIView?]).compactMap { $0 }.last { $0.superview === shiftable } ?? textLabel
        shiftable.insertSubview(label, aboveSubview: earlier.compactMap { $0 }.last ?? overText)
        return label
    }

    var emojiLabel: UILabel {
        if let emojiLabelIfLoaded { return emojiLabelIfLoaded }
        let made = makeLabelOverText(font: .systemFont(ofSize: ConversationTheme.emojiOnlyFontSize), after: [])
        made.numberOfLines = 0
        made.layer.drawsAsynchronously = true
        emojiLabelIfLoaded = made
        return made
    }

    var editedLabel: UILabel {
        if let editedLabelIfLoaded { return editedLabelIfLoaded }
        let made = makeLabelOverText(font: ConversationTheme.editedFont, color: .systemBlue, after: [emojiLabelIfLoaded])
        editedLabelIfLoaded = made
        return made
    }

    var repliesLabel: UILabel {
        if let repliesLabelIfLoaded { return repliesLabelIfLoaded }
        let made = makeLabelOverText(font: ConversationTheme.footerFont, color: .systemBlue, after: [emojiLabelIfLoaded, editedLabelIfLoaded])
        repliesLabelIfLoaded = made
        return made
    }

    var translationLabel: UILabel {
        if let translationLabelIfLoaded { return translationLabelIfLoaded }
        let made = makeLabelOverText(after: [emojiLabelIfLoaded, editedLabelIfLoaded, repliesLabelIfLoaded])
        made.accessibilityIdentifier = "conversation.message.translation"
        translationLabelIfLoaded = made
        return made
    }

    private var timeLabel: UILabel {
        if let timeLabelIfLoaded { return timeLabelIfLoaded }
        let made = UILabel()
        made.font = ConversationTheme.timestampDrawerFont
        made.textColor = ConversationTheme.timestampText
        made.alpha = 0
        if let model { made.text = ConversationShortTime.text(for: model.message.sentAt) }
        contentView.insertSubview(made, aboveSubview: failedBadgeIfLoaded ?? footerLabel)
        timeLabelIfLoaded = made
        return made
    }

    private var quote: (bubble: BubbleBackgroundView, label: UILabel, replies: UILabel) {
        if let quoteIfLoaded { return quoteIfLoaded }
        let made = (bubble: BubbleBackgroundView(), label: UILabel(), replies: UILabel())
        // Messages' quote is one line, truncated (`replyBalloon…`).
        made.label.numberOfLines = 1
        made.label.lineBreakMode = .byTruncatingTail
        made.label.layer.drawsAsynchronously = true
        made.label.font = ConversationTheme.quoteFont
        made.replies.font = ConversationTheme.quoteRepliesFont
        made.replies.textColor = .systemBlue
        // Back to front: the outline, its line, "N Replies"; all in front
        // of the sender's name and behind the avatar.
        let index = senderLabelIfLoaded == nil ? 0 : 1
        for view in [made.replies, made.label, made.bubble] as [UIView] {
            view.isHidden = true
            replyPinned.insertSubview(view, at: index)
        }
        quoteIfLoaded = made
        return made
    }

    var avatar: ConversationAvatarView {
        if let avatarIfLoaded { return avatarIfLoaded }
        let made = ConversationAvatarView()
        made.isHidden = true
        replyPinned.addSubview(made)
        avatarIfLoaded = made
        return made
    }

    var failedBadge: UIImageView {
        if let failedBadgeIfLoaded { return failedBadgeIfLoaded }
        let made = UIImageView(image: UIImage(systemName: "exclamationmark.circle.fill"))
        made.tintColor = ConversationTheme.notDelivered
        made.contentMode = .scaleAspectFit
        made.isHidden = true
        made.transform = shiftable.transform
        contentView.insertSubview(made, aboveSubview: footerLabel)
        failedBadgeIfLoaded = made
        return made
    }

    var replyIndicator: ReplySwipeIndicator {
        if let replyIndicatorIfLoaded { return replyIndicatorIfLoaded }
        let made = ReplySwipeIndicator()
        // Behind the bubble: the bubble slides off it.
        contentView.insertSubview(made, at: 0)
        if cellLayout != nil { made.place(at: replyIndicatorCenter) }
        replyIndicatorIfLoaded = made
        return made
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// The collection view hides a row it scrolled away (and keeps it for reuse): its loading
    /// bands stop sweeping until it shows again.
    override var isHidden: Bool {
        didSet {
            guard isHidden != oldValue else { return }
            for view in imageViews { (view as? ConversationPhotoView)?.isOnScreen = !isHidden }
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        imageTasks.forEach { $0.cancel() }
        imageTasks = []
        for view in imageViews { (view as? ConversationPhotoView)?.isLoadingMedia = false }
        previousRowID = nil
        isFlightHidden = false
        statusGrowsOnLanding = false
        imageRowID = nil
        timestampReveal = 0
        replyDrag = 0
        replyIndicatorIfLoaded?.reset()
        contentView.alpha = 1
        shiftable.alpha = 1
        shiftable.subviews.forEach { $0.alpha = 1 }
        replyPinned.subviews.forEach { $0.alpha = 1 }
        shiftable.layer.removeAllAnimations()
        shiftable.transform = .identity
        contentView.transform = .identity
        contentView.mask = nil
        resetEffects()
    }

    func configure(model: MessageRowModel, layout: MessageCellLayout, text: NSAttributedString) {
        // A cell showing a different row than before (fresh, reused, or
        // rebound during a page insert) must not animate from the previous
        // row's geometry: inside an animated batch update that drew a stale
        // bubble hundreds of points tall morphing into place.
        guard previousRowID == model.rowID else {
            UIView.performWithoutAnimation {
                configureContents(model: model, layout: layout, text: text)
                layoutIfNeeded()
            }
            for view in [bubble, quoteIfLoaded?.bubble, textLabel, emojiLabelIfLoaded, avatarIfLoaded, reactionBadgeIfLoaded] as [UIView?] {
                view?.layer.removeAllAnimations()
            }
            return
        }
        configureContents(model: model, layout: layout, text: text)
    }

    private func configureContents(model: MessageRowModel, layout: MessageCellLayout, text: NSAttributedString) {
        let wasScheduled = self.model?.rowID == model.rowID && self.model?.message.isScheduled == true
        self.model = model
        self.cellLayout = layout
        let message = model.message
        placeShiftable()
        applyScaledFonts()

        if let frame = layout.senderNameFrame {
            senderLabel.isHidden = false
            senderLabel.font = ConversationTheme.senderNameFont
            senderLabel.text = model.senderName
            senderLabel.frame = frame
        } else {
            senderLabelIfLoaded?.isHidden = true
        }

        if let quote = model.replyQuote, let quoteFrame = layout.quoteFrame, let quoteTextFrame = layout.quoteTextFrame {
            quoteBubble.isHidden = false
            quoteLabel.isHidden = false
            quoteBubble.side = quote.isOutgoing ? .trailing : .leading
            quoteBubble.hasTail = true
            // Quotes are outline-only (ChatKit's unfilled reply balloon), the
            // outline and text in the original bubble's reply colors.
            quoteBubble.fillColor = .clear
            quoteBubble.strokeColor = quote.isOutgoing ? ConversationTheme.quoteOutgoingStroke : ConversationTheme.quoteStroke
            quoteBubble.frame = quoteFrame
            quoteLabel.font = ConversationTheme.quoteFont
            quoteLabel.text = quote.line
            quoteLabel.textColor = quote.isOutgoing ? ConversationTheme.quoteOutgoingText : ConversationTheme.quoteText
            quoteLabel.frame = quoteTextFrame
        } else if let quoteIfLoaded {
            quoteIfLoaded.bubble.isHidden = true
            quoteIfLoaded.label.isHidden = true
        }
        if layout.quoteRepliesFrame != nil || quoteIfLoaded != nil {
            quoteRepliesLabel.isHidden = layout.quoteRepliesFrame == nil
        }
        if let frame = layout.quoteRepliesFrame, let count = model.replyQuote?.replyCount {
            quoteRepliesLabel.text = Self.repliesText(count)
            quoteRepliesLabel.frame = frame
            quoteRepliesLabel.textAlignment = model.replyQuote?.isOutgoing == true ? .right : .left
        }
        applyThreadLine(layout)
        threadLine.strokeColor = ConversationTheme.replyThread.resolvedColor(with: traitCollection).cgColor

        configureImages(model: model, layout: layout)
        configureFiles(model: model, layout: layout)
        configurePoll(model: model, layout: layout)

        if let bubbleFrame = layout.bubbleFrame {
            bubble.isHidden = false
            textLabel.isHidden = layout.textFrame == nil
            bubble.side = model.isOutgoing ? .trailing : .leading
            bubble.hasTail = model.showsTail && layout.lastPiece == .bubble
            bubble.fillColor = model.isOutgoing
                ? (message.delivery?.isFailed == true && ConversationTheme.bubbleColors?.sent == nil ? ConversationTheme.failedBubble : ConversationTheme.sentFill)
                : ConversationTheme.receivedFill
            bubble.screenGradient = model.isOutgoing ? ConversationTheme.sentFillGradient : nil
            bubble.adaptsToBackdrop = !model.isOutgoing && ConversationTheme.receivedFillAdaptsToBackdrop
            bubble.frame = bubbleFrame
            textLabel.effectSeed = ConversationTextEffectMotion.seed(model.rowID)
            textLabel.attributedText = text
            if let textFrame = layout.textFrame { textLabel.frame = textFrame }
            applySendLaterStyle(scheduled: message.isScheduled, wasScheduled: wasScheduled, text: text)
        } else {
            bubble.isHidden = true
            textLabel.isHidden = true
        }

        if let frame = layout.linkCardFrame, let card = layout.linkCard, let preview = message.linkPreview {
            hasLinkCard = true
            linkCard.isHidden = false
            linkCard.frame = model.showsTail && layout.linkCardIsLast
                ? CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.height + ConversationTheme.tailDrop)
                : frame
            linkCard.configure(preview: preview, layout: card, side: model.isOutgoing ? .trailing : .leading, tail: model.showsTail && layout.linkCardIsLast)
        } else if hasLinkCard {
            linkCard.isHidden = true
        }

        if let frame = layout.emojiFrame {
            emojiLabel.isHidden = false
            emojiLabel.font = .systemFont(ofSize: ConversationTheme.emojiOnlyFontSize(count: MessageCellLayout.emojiCount(message.text)))
            emojiLabel.text = message.text
            emojiLabel.textAlignment = model.isOutgoing ? .right : .left
            emojiLabel.frame = MessageCellLayout.emojiGlyphFrame(in: frame)
        } else {
            emojiLabelIfLoaded?.isHidden = true
        }

        if let frame = layout.avatarFrame {
            avatar.isHidden = false
            avatar.frame = frame
            avatar.configure(initials: model.senderInitials, colorHex: nil)
        } else {
            avatarIfLoaded?.isHidden = true
        }

        if let anchor = layout.reactionAnchor {
            reactionBadge.isHidden = false
            let kinds = model.reactionKinds
            // ChatKit's platter on the body's top corner opposite the tail,
            // its dots trailing outward (ConversationTapbackGeometry).
            reactionBadge.pointsLeft = model.isOutgoing
            reactionBadge.configure(reactions: kinds, mine: model.hasMyReaction && kinds.count == 1)
            let corner = CGRect(x: anchor.x - (model.isOutgoing ? 0 : 1), y: anchor.y, width: 1, height: 1)
            let platter = ConversationTapbackGeometry.platterFrame(forBody: corner, onTrailingCorner: !model.isOutgoing)
            reactionBadge.frame = ReactionBadgeView.frame(count: kinds.count, platter: platter, pointsLeft: model.isOutgoing)
        } else {
            reactionBadgeIfLoaded?.isHidden = true
        }

        // Status transitions measured on iOS 26 Messages.
        let sameRow = previousRowID == model.rowID
        let footerWasHidden = footerLabel.isHidden
        let previousFooterText = footerLabel.attributedText
        let wasNotDelivered = !footerWasHidden && footerLabel.textColor == ConversationTheme.notDelivered
        defer {
            let motion = ConversationStatusMotion.of(
                sameRow: sameRow, wasShown: !footerWasHidden, isShown: !footerLabel.isHidden,
                wasNotDelivered: wasNotDelivered, isFlying: isFlightHidden
            )
            if !sameRow || footerLabel.isHidden { statusGrowsOnLanding = false }
            // Explicit layer animations: these run the same inside a batch
            // update, a spring, or performWithoutAnimation.
            switch motion {
            case .grow:
                // A status landing on this row grows out of its own center.
                footerLabel.alpha = 1
                footerLabel.layer.add(Self.statusAnimation(appearing: true), forKey: "statusFade")
            case .growOnLanding:
                // Hidden under the send flight, it grows when the flight
                // lands (`setFlightHidden`), not unseen now.
                footerLabel.alpha = 1
                statusGrowsOnLanding = true
            case .leave:
                // (Not Delivered leaves at once on Try Again; the row is moving.)
                // A status leaving this row shrinks slightly and fades in ~0.1 s.
                footerLabel.isHidden = false
                footerLabel.attributedText = previousFooterText
                footerLabel.alpha = 0
                CATransaction.begin()
                CATransaction.setCompletionBlock { [weak self] in
                    guard let self, self.model?.footer == MessageFooter.none else { return }
                    self.footerLabel.isHidden = true
                }
                footerLabel.layer.add(Self.statusAnimation(appearing: false), forKey: "statusFade")
                CATransaction.commit()
            case .none:
                if !footerLabel.isHidden { footerLabel.alpha = 1 }
            }
            previousRowID = model.rowID
        }
        switch model.footer {
        case .none:
            footerLabel.isHidden = true
        case let .status(title, detail):
            footerLabel.isHidden = false
            footerLabel.attributedText = Self.statusText(title: title, detail: detail)
        case .notDelivered:
            footerLabel.isHidden = false
            footerLabel.font = ConversationTheme.footerFont
            footerLabel.text = message.isScheduled
                ? String(localized: "conversation.sendLater.failed", defaultValue: "Your scheduled message will not send.", bundle: .module)
                : message.delivery?.lostAttachment == true
                ? String(localized: "conversation.status.attachmentLost", defaultValue: "Not Delivered. Add the attachment again.", bundle: .module)
                : String(localized: "conversation.status.notDelivered", defaultValue: "Not Delivered", bundle: .module)
            footerLabel.textColor = ConversationTheme.notDelivered
        }
        if var frame = layout.footerFrame {
            // Hug the text so the status scales about its own center.
            let textWidth = min(frame.width, ceil(footerLabel.intrinsicContentSize.width))
            if model.isOutgoing { frame.origin.x = frame.maxX - textWidth }
            frame.size.width = textWidth
            // Never animate the status label's frame (that reads as a wipe).
            UIView.performWithoutAnimation { footerLabel.setUntransformedFrame(frame) }
            footerLabel.textAlignment = model.isOutgoing ? .right : .left
        }
        let badgeWasHidden = failedBadgeIfLoaded?.isHidden ?? true
        if let frame = layout.failedBadgeFrame {
            failedBadge.isHidden = false
            // The badge is born at its place; only the bubble glides over to it.
            UIView.performWithoutAnimation { failedBadge.setUntransformedFrame(frame) }
        } else {
            failedBadgeIfLoaded?.isHidden = true
        }
        if sameRow, badgeWasHidden, layout.failedBadgeFrame != nil {
            // A send failing on this row: the red badge pops in (under
            // Reduce Motion it only fades in, at its full size).
            let pop = CABasicAnimation(keyPath: "transform.scale")
            pop.fromValue = 0.3
            pop.toValue = 1
            // motion: allow crossfade, the Reduce Motion form
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            let group = CAAnimationGroup()
            group.animations = UIView.reducesMotion ? [fade] : [pop, fade]
            group.duration = 0.25
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            failedBadge.layer.add(group, forKey: "failedPop")
        }

        if let frame = layout.editedFrame {
            editedLabel.isHidden = false
            editedLabel.text = String(localized: "conversation.message.edited", defaultValue: "Edited", bundle: .module)
            editedLabel.frame = frame
            editedLabel.textAlignment = model.isOutgoing ? .right : .left
        } else {
            editedLabelIfLoaded?.isHidden = true
        }
        if let frame = layout.repliesFrame {
            repliesLabel.isHidden = false
            repliesLabel.text = Self.repliesText(message.replyCount)
            repliesLabel.frame = frame
            repliesLabel.textAlignment = model.isOutgoing ? .right : .left
        } else {
            repliesLabelIfLoaded?.isHidden = true
        }
        if let frame = layout.translationFrame, let caption = model.translation {
            translationLabel.isHidden = false
            translationLabel.attributedText = ConversationTranslationText.caption(caption, alignment: model.isOutgoing ? .right : .left)
            translationLabel.frame = frame
        } else {
            translationLabelIfLoaded?.isHidden = true
        }

        configureAudio(model: model, layout: layout)
        // The swipe's time is formatted when a swipe shows it (`timeLabel`).
        timeLabelIfLoaded?.text = ConversationShortTime.text(for: message.sentAt)
        configureAction(model: model, layout: layout)
        setNeedsLayout()
        applyShifts()
        accessibility.update(model: model, layout: layout)
        configureEffects(model: model, layout: layout)
    }

    /// Keeps outgoing bubbles' screen-anchored gradient in step with scrolling.
    func updateScreenGradients() {
        bubble.updateScreenGradient()
        if let badge = reactionBadgeIfLoaded, !badge.isHidden { badge.updateScreenGradient() }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        placeShiftable()
        guard cellLayout != nil else { return }
        placeTimeLabel()
        replyIndicatorIfLoaded?.place(at: replyIndicatorCenter)
        applyShifts()
    }

    /// The time waits just past the trailing edge, clear, until a swipe reveals it. It is
    /// measured and placed while a swipe shows it, not for every row a scroll brings in: in
    /// a long history each row's time is new text to measure (8 ms of a page of rows, stack
    /// samples, 2026-12-10). Its size is kept until its text or font changes.
    private func placeTimeLabel() {
        guard let cellLayout, timestampReveal > 0 else { return }
        if timeLabelSizedFor?.text != timeLabel.text || timeLabelSizedFor?.font != timeLabel.font {
            timeLabel.bounds.size = Self.timeLabelSize(timeLabel)
            timeLabelSizedFor = (timeLabel.text, timeLabel.font)
        }
        let anchor = cellLayout.contentFrame
        timeLabel.setUntransformedFrame(CGRect(x: TimestampDrawerLabelGeometry.minX(width: contentView.bounds.width, labelWidth: timeLabel.bounds.width, fraction: 0, safeRight: safeSides.right), y: anchor.midY - timeLabel.bounds.height / 2, width: timeLabel.bounds.width, height: timeLabel.bounds.height))
    }

    private func configureFiles(model: MessageRowModel, layout: MessageCellLayout) {
        while fileViews.count < layout.fileFrames.count {
            let view = ConversationFileBubbleView()
            insertBehindBadge(view)
            fileViews.append(view)
        }
        let files = model.message.fileAttachments
        for (index, view) in fileViews.enumerated() {
            guard index < layout.fileFrames.count, index < files.count else {
                view.isHidden = true
                continue
            }
            view.isHidden = false
            view.frame = layout.fileFrames[index]
            let tailed = model.showsTail && index == layout.fileFrames.count - 1 && layout.lastPiece == .file
            view.configure(files[index], side: model.isOutgoing ? .trailing : .leading, tailed: tailed)
        }
    }

    private func configureImages(model: MessageRowModel, layout: MessageCellLayout) {
        let sameImageRow = imageRowID == model.rowID
        imageRowID = model.rowID
        imageTasks.forEach { $0.cancel() }
        imageTasks = []
        while imageViews.count < layout.imageFrames.count {
            let view = ConversationPhotoView(frame: .zero)
            view.contentMode = .scaleAspectFill
            view.clipsToBounds = true
            view.layer.cornerRadius = ConversationTheme.bubbleCornerRadius
            view.layer.cornerCurve = .continuous
            view.backgroundColor = UIColor.secondarySystemFill
            insertBehindBadge(view)
            imageViews.append(view)
        }
        for (index, view) in imageViews.enumerated() {
            let media = model.message.mediaAttachments
            guard index < layout.imageFrames.count, index < media.count else {
                view.isHidden = true
                continue
            }
            view.isHidden = false
            // Images take the bubble outline; the last one in a run gets the
            // tail, which hangs below the full-height photo as in Messages.
            let tailed = model.showsTail && index == layout.imageFrames.count - 1 && layout.lastPiece == .image
            var frame = layout.imageFrames[index]
            if tailed { frame.size.height += ConversationTheme.tailDrop }
            view.frame = frame
            let mask = (view.layer.mask as? CAShapeLayer) ?? CAShapeLayer()
            var maskRect = view.bounds
            if tailed { maskRect.size.height -= ConversationTheme.tailDrop }
            mask.path = BubbleShape.path(in: maskRect, side: model.isOutgoing ? .trailing : .leading, tail: tailed).cgPath
            view.layer.mask = mask
            view.layer.cornerRadius = 0
            let attachment = media[index]
            // A video: its poster under the play disc and its length (Messages).
            let photo = view as? ConversationPhotoView
            photo?.setVideo(attachment.kind == .video, bottomInset: tailed ? ConversationTheme.tailDrop : 0)
            let pixelWidth = view.frame.width * (window?.screen.scale ?? 3)
            if let cached = ConversationImageLoader.shared.cachedImage(for: attachment, pixelWidth: pixelWidth) {
                view.image = cached
                photo?.isLoadingMedia = false
                continue
            }
            // Keep what this row already shows (the local copy) while the
            // server copy decodes, so an ack never flashes the placeholder.
            if !sameImageRow { view.image = nil }
            // Until the picture is there the tile, already at its final size,
            // shows the loading band; nothing moves when it arrives.
            photo?.isLoadingMedia = true
            let rowID = model.rowID
            imageTasks.append(Task { @MainActor [weak self, weak view] in
                let image = await ConversationImageLoader.shared.image(for: attachment, pixelWidth: pixelWidth)
                guard let self, let view, self.model?.rowID == rowID, !Task.isCancelled else { return }
                // motion: allow crossfade, the Reduce Motion form
                UIView.transition(with: view, duration: 0.18, options: .transitionCrossDissolve) {
                    view.image = image
                    (view as? ConversationPhotoView)?.isLoadingMedia = false
                }
            })
        }
    }

    /// Frame of the lifted content in this cell's coordinates.
    /// Hides only what the lifted preview shows (bubble, badge, quote); the
    /// sender name and avatar stay put, so nothing pops in when it lands.
    func setLiftedContentHidden(_ hidden: Bool) {
        let lifted = liftedContentFrame
        for view in shiftable.subviews + replyPinned.subviews where view !== avatarIfLoaded && view !== senderLabelIfLoaded && view !== replyPinned {
            if hidden {
                if view.frame.intersects(lifted) { view.alpha = 0 }
            } else {
                view.alpha = 1
            }
        }
    }

    /// The lifted preview includes the tapback badge, which overhangs the
    /// bubble; cutting it at the bubble bounds left a stray fragment.
    var liftedContentFrame: CGRect {
        guard let content = cellLayout?.contentFrame else { return contentView.bounds }
        guard let badge = reactionBadgeIfLoaded, !badge.isHidden, badge.frame.width > 0 else { return content }
        return content.union(badge.frame).intersection(contentView.bounds.insetBy(dx: 0, dy: -20))
    }

    /// Sizes the shiftable container without touching its transform: setting
    /// `frame` on a view whose transform holds the select/reply/timestamp
    /// translation moves its center by that offset, which cancelled the
    /// select shift for reconfigured rows and left them offset after exit.
    private func placeShiftable() {
        shiftable.setUntransformedFrame(contentView.bounds)
        replyPinned.setUntransformedFrame(shiftable.bounds)
    }

    private func applyShifts() {
        guard let model else { return }
        let reveal = TimestampDrawerRows.travel(
            isOutgoing: model.isOutgoing,
            inAvatarTranscript: model.reservesAvatarColumn,
            reveal: timestampReveal * timestampRevealDistance
        )
        shiftable.transform = CGAffineTransform(translationX: replyDrag + selectionShift - reveal, y: 0)
        replyPinned.transform = ConversationReplyMotion.followsSwipe(.avatar)
            ? .identity
            : CGAffineTransform(translationX: -replyDrag, y: 0)
        let drawer = CGAffineTransform(translationX: -reveal, y: 0)
        footerLabel.transform = drawer
        audioViews?.expiry.transform = drawer
        failedBadgeIfLoaded?.transform = shiftable.transform
        // The time slides in from just past the edge, a little faster than
        // the bubbles, to 17 pt inside it; iOS 27 also fades it in.
        guard let timeLabel = timeLabelIfLoaded else { return }
        timeLabel.alpha = TimestampDrawerLabelGeometry.alpha(fraction: timestampReveal, fadesIn: Self.timestampFadesIn)
        let width = contentView.bounds.width
        let labelWidth = timeLabel.bounds.width
        timeLabel.transform = CGAffineTransform(
            translationX: TimestampDrawerLabelGeometry.minX(width: width, labelWidth: labelWidth, fraction: timestampReveal, safeRight: safeSides.right)
                - TimestampDrawerLabelGeometry.minX(width: width, labelWidth: labelWidth, fraction: 0, safeRight: safeSides.right),
            y: 0
        )
    }

    /// Messages parks the indicator at the balloon's resting leading edge,
    /// centered on the balloon view, whose height includes the tail drop.
    private var replyIndicatorCenter: CGPoint {
        guard let model, let cellLayout else { return .zero }
        let balloon = cellLayout.bubbleFrame ?? cellLayout.linkCardFrame ?? cellLayout.imageFrames.first ?? cellLayout.contentFrame
        let height = balloon.height + (model.showsTail && cellLayout.carriesTail(balloon) ? ConversationTheme.tailDrop : 0)
        let minX = ConversationReplyMotion.indicatorMinX(balloon: balloon, isOutgoing: model.isOutgoing)
        return CGPoint(x: minX + ReplySwipeIndicator.size / 2, y: balloon.minY + height / 2)
    }

    /// Appearing: grows from its center on a critically damped spring
    /// (response 0.52 s) while fading in over 0.25 s; leaving: fades and
    /// shrinks to 0.9 in 0.1 s. Under Reduce Motion only the fades run, at
    /// full size.
    static func statusAnimation(appearing: Bool) -> CAAnimation {
        let group = CAAnimationGroup()
        let reducesMotion = UIView.reducesMotion
        if appearing {
            let scale = CASpringAnimation(keyPath: "transform")
            scale.isAdditive = true
            scale.mass = 1
            scale.stiffness = 144
            scale.damping = 24
            scale.fromValue = CATransform3DMakeScale(0.01, 0.01, 1)
            scale.toValue = CATransform3DIdentity
            scale.duration = scale.settlingDuration
            // motion: allow crossfade, the Reduce Motion form
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.25
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            group.animations = reducesMotion ? [fade] : [scale, fade]
            group.duration = reducesMotion ? fade.duration : scale.duration
        } else {
            let scale = CABasicAnimation(keyPath: "transform")
            scale.isAdditive = true
            scale.fromValue = CATransform3DIdentity
            scale.toValue = CATransform3DMakeScale(0.9, 0.9, 1)
            // motion: allow crossfade, the Reduce Motion form
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            group.animations = reducesMotion ? [fade] : [scale, fade]
            group.duration = 0.1
        }
        return group
    }

    /// Messages sets "Read" semibold and its time regular, both in the status gray.
    static func statusText(title: String, detail: String?) -> NSAttributedString {
        let text = NSMutableAttributedString(string: title, attributes: [
            .font: ConversationTheme.footerFont,
            .foregroundColor: ConversationTheme.timestampText,
        ])
        if let detail {
            text.append(NSAttributedString(string: " " + detail, attributes: [
                .font: ConversationTheme.footerDetailFont,
                .foregroundColor: ConversationTheme.timestampText,
            ]))
        }
        return text
    }

    /// Swipe-time label sizes by text and font: a transcript shows the same
    /// few times over and over.
    private static var timeLabelSizes: [String: CGSize] = [:]

    private static func timeLabelSize(_ label: UILabel) -> CGSize {
        let key = "\(label.font.fontName)|\(label.font.pointSize)|\(label.text ?? "")"
        if let size = timeLabelSizes[key] { return size }
        if timeLabelSizes.count > 512 { timeLabelSizes.removeAll() }
        let size = label.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        timeLabelSizes[key] = size
        return size
    }

    /// iOS 27 Messages fades swipe times in as the square of the reveal.
    static var timestampFadesIn: Bool {
        if #available(iOS 27, *) { return true }
        return false
    }

    /// Bubble travel at a full reveal: ChatKit's drawer width, a fixed margin
    /// plus the wider of 11:00 AM and 11:00 PM in the drawer font, whatever
    /// times are on screen.
    static func timestampRevealDistance(font: UIFont = ConversationTheme.timestampDrawerFont) -> CGFloat {
        var components = DateComponents()
        components.hour = 11
        let morning = Calendar.current.date(from: components) ?? Date()
        components.hour = 23
        let evening = Calendar.current.date(from: components) ?? Date()
        let widest = [morning, evening].map {
            ($0.formatted(date: .omitted, time: .shortened) as NSString).size(withAttributes: [.font: font]).width
        }.max() ?? 0
        return TimestampDrawerPhysics.drawerWidth(widestReferenceTime: widest, margin: timestampDrawerMargin)
    }

    /// "1 Reply", "3 Replies": one plural entry in the catalog, so each locale
    /// picks its own form for the count. VoiceOver reads the same words.
    static func repliesText(_ count: Int) -> String {
        String(localized: "conversation.message.replyCount", defaultValue: "\(count) Replies", bundle: .module)
    }

    /// 58 pt with "11:00 AM" at 50.07 pt, as Messages on an iPhone 17 Pro.
    static let timestampDrawerMargin: CGFloat = 7

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        threadLine.strokeColor = ConversationTheme.replyThread.resolvedColor(with: traitCollection).cgColor
    }

    /// The reply line of one row of a thread block: a reply joining the
    /// block above starts at `threadLeadIn`, one with the block running on
    /// below ends at its bottom edge, and each such edge clips the round cap
    /// so the rows' lines meet without overlapping.
    private func applyThreadLine(_ layout: MessageCellLayout) {
        guard var thread = layout.thread else {
            threadLine.path = nil
            threadLine.isHidden = true
            threadLine.mask = nil
            return
        }
        if layout.threadArrival != nil {
            // Between two grouped replies of theirs there is no room: no line.
            guard threadLeadIn < thread.bottom.y else {
                threadLine.path = nil
                threadLine.isHidden = true
                threadLine.mask = nil
                return
            }
            thread.top = .cap(y: threadLeadIn)
        }
        var runsBelow = layout.threadRunsBelow
        if threadStopsShort > 0, case let .cap(y) = thread.bottom {
            thread.bottom = .cap(y: y - threadStopsShort)
            runsBelow = false
        }
        threadLine.path = thread.path
        threadLine.isHidden = false
        let clipsTop = layout.threadArrival == .line
        guard clipsTop || runsBelow else {
            threadLine.mask = nil
            return
        }
        // Generous sideways: only the clipped edges matter.
        let top = clipsTop ? thread.top.y : -10_000
        let bottom = runsBelow ? layout.height : layout.height + 10_000
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        threadClip.backgroundColor = UIColor.black.cgColor
        threadClip.frame = CGRect(x: -10_000, y: top, width: 20_000, height: bottom - top)
        threadLine.mask = threadClip
        CATransaction.commit()
    }
}

extension MessageCell {
    /// A scheduled message is an outlined bubble (dashed, tint stroke, no
    /// fill, label-colored text). When it is sent the same cell fills in.
    fileprivate func applySendLaterStyle(scheduled: Bool, wasScheduled: Bool, text: NSAttributedString) {
        bubble.isDashed = scheduled
        guard scheduled else {
            bubble.strokeColor = nil
            if wasScheduled {
                bubble.animateFill(from: .clear, duration: 0.3)
                // motion: allow crossfade, the Reduce Motion form
                UIView.transition(with: textLabel, duration: 0.3, options: [.transitionCrossDissolve, .allowUserInteraction], animations: nil)
            }
            return
        }
        bubble.fillColor = .clear
        bubble.strokeColor = SendLaterStyle.outline
        let recolored = NSMutableAttributedString(attributedString: text)
        recolored.addAttribute(.foregroundColor, value: ConversationTheme.incomingText, range: NSRange(location: 0, length: recolored.length))
        textLabel.attributedText = recolored
    }
}

/// Centered "Today 9:41 PM" separator: day bold, time regular.
final class TimestampCell: UICollectionViewCell {
    static let reuseID = "timestamp"
    private let label = UILabel()
    /// The transcript's horizontal safe-area insets: the label centres on
    /// the safe band (zero on an iPhone in portrait).
    var safeSides: ConversationSideInsets = .zero { didSet { if safeSides != oldValue { setNeedsLayout() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.textAlignment = .center
        contentView.addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(date: Date) {
        label.attributedText = Self.text(for: date)
        setNeedsLayout()
    }

    /// A system line in the transcript ("**You** unsent a message"): the
    /// timestamp's weights and color; a failure ("(!) Not Unsent") is red.
    func configure(notice: ConversationNotice) {
        let text = NSMutableAttributedString()
        let regular: [NSAttributedString.Key: Any] = [.font: ConversationTheme.timestampFont, .foregroundColor: ConversationTheme.secondaryText]
        text.append(NSAttributedString(string: notice.leading, attributes: regular))
        text.append(NSAttributedString(string: notice.emphasis, attributes: [
            .font: ConversationTheme.timestampBoldFont, .foregroundColor: ConversationTheme.secondaryText,
        ]))
        let parts = notice.trailingParts
        text.append(NSAttributedString(string: parts.before, attributes: regular))
        if let failure = notice.failure {
            let red: [NSAttributedString.Key: Any] = [.font: ConversationTheme.timestampFont, .foregroundColor: ConversationTheme.notDelivered]
            if let range = failure.range(of: "(!)"),
               let symbol = UIImage(systemName: "exclamationmark.circle.fill", withConfiguration: UIImage.SymbolConfiguration(font: ConversationTheme.timestampFont)) {
                text.append(NSAttributedString(string: String(failure[..<range.lowerBound]), attributes: red))
                let attachment = NSTextAttachment(image: symbol.withTintColor(ConversationTheme.notDelivered, renderingMode: .alwaysOriginal))
                text.append(NSAttributedString(attachment: attachment))
                text.append(NSAttributedString(string: String(failure[range.upperBound...]), attributes: red))
            } else {
                text.append(NSAttributedString(string: failure, attributes: red))
            }
        }
        text.append(NSAttributedString(string: parts.after, attributes: regular))
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        text.addAttribute(.paragraphStyle, value: centered, range: NSRange(location: 0, length: text.length))
        label.attributedText = text
        accessibilityLabel = notice.text
        accessibilityTraits = notice.failure == nil ? .staticText : [.staticText, .button]
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = ConversationTranscriptColumns.centeredLabelFrame(
            width: contentView.bounds.width, safe: safeSides, sideInset: 16, y: 10, height: max(18, ceil(ConversationTheme.timestampFont.lineHeight))
        )
    }

    /// Where a label sized to one caption line (13.33 pt at Large, as
    /// ChatKit's `CKTranscriptLabelCell`) would start in this row: ours is
    /// taller and centers the same line.
    static var lineTop: CGFloat {
        let font = ConversationTheme.timestampFont
        return 10 + (max(18, ceil(font.lineHeight)) - ceil(font.lineHeight * 3) / 3) / 2
    }

    /// Messages starts the separator's line 13.67 pt under the bubble body
    /// above it at Large (19 at XL; iOS 26.5 and 27.0, a message two hours
    /// after the one before).
    static var gapAfterBody: CGFloat {
        let font = ConversationTheme.captionFont
        return ConversationTranscriptMetrics.timestampLineGap(
            captionLineSpacing: ConversationTheme.captionLineSpacing, captionPointSize: font.pointSize, scale: ConversationTheme.displayScale
        )
    }

    /// The gap the transcript leaves under any row that is not a message
    /// (the next bubble's spacing); `height` accounts for it.
    static let nextRowGap: CGFloat = 4

    /// The separator's baseline below the row's top (UILabel centers the
    /// line in the label).
    static var baselineOffset: CGFloat {
        let font = ConversationTheme.timestampFont
        return 10 + (max(18, ceil(font.lineHeight)) - font.lineHeight) / 2 + font.ascender
    }

    /// Messages sets the next bubble 7 pt under the separator's line box at
    /// Large (11 at XL, 14.33 at AX1); the row ends `nextRowGap` above it.
    static var height: CGFloat {
        let font = ConversationTheme.captionFont
        let below = ConversationTranscriptMetrics.timestampFollowingGap(
            captionLineSpacing: ConversationTheme.captionLineSpacing, captionPointSize: font.pointSize, scale: ConversationTheme.displayScale
        )
        return lineTop + MessageCellLayout.pixelCeil(ConversationTheme.timestampFont.lineHeight) + below - nextRowGap
    }

    static func text(for date: Date, now: Date = Date()) -> NSAttributedString {
        let calendar = Calendar.current
        let time = ConversationShortTime.text(for: date)
        let day: String
        // Older than a week, Messages joins the date and time with "at"
        // ("Thu, Sep 24 at 7:18 PM"; device recording, iOS 26).
        var joinsWithAt = false
        if calendar.isDateInToday(date) {
            day = String(localized: "conversation.timestamp.today", defaultValue: "Today", bundle: .module)
        } else if calendar.isDateInYesterday(date) {
            day = String(localized: "conversation.timestamp.yesterday", defaultValue: "Yesterday", bundle: .module)
        } else if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day, days < 7 {
            day = date.formatted(.dateTime.weekday(.wide))
        } else {
            day = date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
            joinsWithAt = true
        }
        let regular: [NSAttributedString.Key: Any] = [.font: ConversationTheme.timestampFont, .foregroundColor: ConversationTheme.timestampText]
        let format = joinsWithAt
            ? String(localized: "conversation.timestamp.dateAtTime", defaultValue: "%1$@ at %2$@", bundle: .module)
            : "%1$@ %2$@"
        let marker = "\u{1}"
        let result = NSMutableAttributedString(string: String(format: format, marker, time), attributes: regular)
        let range = (result.string as NSString).range(of: marker)
        if range.location != NSNotFound {
            result.replaceCharacters(in: range, with: NSAttributedString(string: day, attributes: [
                .font: ConversationTheme.timestampBoldFont,
                .foregroundColor: ConversationTheme.timestampText,
            ]))
        }
        return result
    }
}

/// Spinner shown while an older page is in flight.
final class LoadingCell: UICollectionViewCell {
    static let reuseID = "loading"
    /// ChatKit's load-more row (CKTranscriptHeaderCell.defaultCellHeight).
    static let height: CGFloat = 20
    let spinner = CmuxSpinnerView(side: 20)
    /// The transcript's horizontal safe-area insets: the spinner centres on the safe band.
    var safeSides: ConversationSideInsets = .zero { didSet { if safeSides != oldValue { setNeedsLayout() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(spinner)
        spinner.hidesWhenStopped = false
        spinner.color = .secondaryLabel
        accessibilityIdentifier = "conversation.loadingOlder"
        isAccessibilityElement = true
        accessibilityLabel = String(localized: "conversation.loadingOlder", defaultValue: "Loading earlier messages", bundle: .module)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(active: Bool) {
        spinner.alpha = active ? 1 : 0
        active ? spinner.startAnimating() : spinner.stopAnimating()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        spinner.center = CGPoint(x: contentView.bounds.midX + (safeSides.left - safeSides.right) / 2, y: contentView.bounds.midY)
    }
}

/// The top of history: service name and subtitle, as Messages shows above
/// the first message. ChatKit draws it as one two-line caption 2 label
/// (`CKTranscriptMultilineLabelCell`): the service in its transcript bold
/// (medium) weight, the lock and "Encrypted" regular, both in the separator
/// gray, one font line apart (26.33 pt tall at Large, iOS 26.5 and 27.0).
final class ConversationStartCell: UICollectionViewCell {
    static let reuseID = "start"
    /// Room above the label (ChatKit's header sits 13.67 pt under the
    /// transcript's top inset).
    static let topInset: CGFloat = 41.0 / 3.0
    // Messages starts the first separator's line box
    // `headerToTimestampGap` under the header's (14.67 pt at Large, 21.67 at
    // XL); `TimestampCell` starts its line `lineTop` into its row.
    static var height: CGFloat {
        let font = ConversationTheme.captionFont
        let gap = ConversationTranscriptMetrics.headerToTimestampGap(
            captionLineSpacing: ConversationTheme.captionLineSpacing, captionPointSize: font.pointSize, scale: ConversationTheme.displayScale
        )
        return topInset + textHeight + gap - TimestampCell.lineTop
    }

    /// Both lines, lock included (the glyph can make its line a hair taller
    /// than a caption line).
    static var textHeight: CGFloat {
        let size = text(title: "iMessage", subtitle: "Encrypted", color: .gray)
            .boundingRect(with: CGSize(width: 1000, height: 1000), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        return ceil(size.height * 3) / 3
    }

    static func text(title: String, subtitle: String, color: UIColor) -> NSAttributedString {
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        let text = NSMutableAttributedString(string: subtitle.isEmpty ? title : title + "\n", attributes: [
            .font: ConversationTheme.timestampBoldFont, .foregroundColor: color, .paragraphStyle: centered,
        ])
        // A service line without a subtitle (no encryption claim): no lock.
        guard !subtitle.isEmpty else { return text }
        let lock = UIImage(systemName: "lock.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 8, weight: .bold))!
        let lockAttachment = NSTextAttachment(image: lock.withTintColor(color, renderingMode: .alwaysOriginal))
        // A 9.33 pt tall lock on the baseline at the symbol's own proportions
        // (Messages 26.5: the glyph is 6 x 8.3 pt; a 7 x 9 pt box squeezed
        // it to 4.7 x 8 pt).
        let lockHeight: CGFloat = 28.0 / 3.0
        lockAttachment.bounds = CGRect(x: 0, y: -0.5, width: lockHeight * lock.size.width / lock.size.height, height: lockHeight)
        let attachment = NSMutableAttributedString(attachment: lockAttachment)
        attachment.addAttributes([.font: ConversationTheme.timestampFont, .paragraphStyle: centered], range: NSRange(location: 0, length: attachment.length))
        text.append(attachment)
        text.append(NSAttributedString(string: " " + subtitle, attributes: [
            .font: ConversationTheme.timestampFont, .foregroundColor: color, .paragraphStyle: centered,
        ]))
        return text
    }

    private let label = UILabel()
    private var content: (title: String, subtitle: String)?
    /// The transcript's horizontal safe-area insets: the label centres on the safe band.
    var safeSides: ConversationSideInsets = .zero { didSet { if safeSides != oldValue { setNeedsLayout() } } }

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.numberOfLines = 2
        label.textAlignment = .center
        contentView.addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, subtitle: String) {
        content = (title, subtitle)
        label.attributedText = Self.text(title: title, subtitle: subtitle, color: ConversationTheme.timestampText.resolvedColor(with: traitCollection))
        setNeedsLayout()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        // The lock is baked in a color; recolor it with the label.
        if previousTraitCollection?.userInterfaceStyle != traitCollection.userInterfaceStyle, let content {
            configure(title: content.title, subtitle: content.subtitle)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = ConversationTranscriptColumns.centeredLabelFrame(width: contentView.bounds.width, safe: safeSides, sideInset: 16, y: Self.topInset, height: Self.textHeight)
    }
}

final class TypingCell: UICollectionViewCell {
    static let reuseID = "typing"
    let indicator = TypingIndicatorView()
    let avatar = ConversationAvatarView()
    var margin: CGFloat = 20 { didSet { setNeedsLayout() } }
    /// Swipe-left send-time drawer travel in points, before
    /// `TimestampDrawerRows`: a group's typing bubble slides with the rest of
    /// the transcript. Shifting the bounds origin leaves the content view's
    /// transform to arrival animations.
    var timestampDrawerOffset: CGFloat = 0 { didSet { applyTimestampDrawerOffset() } }

    private func applyTimestampDrawerOffset() {
        contentView.bounds.origin.x = TimestampDrawerRows.travel(isOutgoing: false, inAvatarTranscript: !avatar.isHidden, reveal: timestampDrawerOffset)
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(indicator)
        contentView.addSubview(avatar)
        isAccessibilityElement = true
        accessibilityIdentifier = "conversation.typing"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        contentView.transform = .identity
        contentView.mask = nil
        indicator.transform = .identity
        indicator.alpha = 1
        timestampDrawerOffset = 0
    }

    static func height(isGroup: Bool) -> CGFloat {
        TypingIndicatorView.bubbleSize.height + 12
    }

    func configure(initials: String?, showsAvatar: Bool, accessibilityName: String) {
        avatar.isHidden = !showsAvatar
        applyTimestampDrawerOffset()
        avatar.configure(initials: initials ?? "", colorHex: nil)
        accessibilityLabel = String(format: String(localized: "conversation.typing.label", defaultValue: "%@ is typing", bundle: .module), accessibilityName)
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let column: CGFloat = avatar.isHidden ? 0 : ConversationTheme.avatarSize + ConversationTheme.avatarGap
        let size = TypingIndicatorView.bubbleSize
        avatar.frame = CGRect(x: margin, y: 2 + size.height - ConversationTheme.avatarSize, width: ConversationTheme.avatarSize, height: ConversationTheme.avatarSize)
        indicator.frame = CGRect(x: margin + column - ConversationTheme.tailWidth, y: 2, width: size.width + ConversationTheme.tailWidth, height: size.height + 10)
    }
}
extension UIView {
    /// Places the view's untransformed box at `frame`, leaving `transform`
    /// applied on top (`frame =` is undefined while a transform is set).
    func setUntransformedFrame(_ frame: CGRect) {
        bounds = CGRect(origin: bounds.origin, size: frame.size)
        center = CGPoint(x: frame.midX, y: frame.midY)
    }
}
/// A photo balloon. Until (or unless) its bytes decode it shows a photo glyph on the
/// placeholder fill, never a blank balloon (I27: a photo whose bytes never came drew as
/// a tall empty gray bubble).
final class ConversationPhotoView: UIImageView {
    private let glyph = UIImageView(image: UIImage(systemName: "photo"))
    /// The loading state: a band sweeping over the fill until the picture or poster is there.
    private let shimmer = ConversationMediaShimmerView()
    /// A video's play button over its poster (nil for a photo).
    private var videoOverlay: ConversationVideoOverlay?
    /// The tail's drop under a tailed video: the play button centers on the bubble above it.
    private var overlayBottomInset: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        glyph.contentMode = .scaleAspectFit
        glyph.tintColor = ConversationTheme.secondaryText
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 28, weight: .regular)
        addSubview(shimmer)
        addSubview(glyph)
        updateGlyph()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var image: UIImage? {
        didSet {
            if image != nil { shimmer.isLoading = false }
            videoOverlay?.poster = image
            updateGlyph()
        }
    }

    /// The picture is on its way (true) or the wait is over (false: it is shown, or it could not
    /// be loaded and the glyph stands in). The tile keeps its size either way.
    var isLoadingMedia: Bool {
        get { shimmer.isLoading }
        set {
            shimmer.isLoading = newValue && image == nil
            updateGlyph()
        }
    }

    /// The tile's row is in view: the loading band sweeps only then.
    var isOnScreen: Bool {
        get { shimmer.isOnScreen }
        set { shimmer.isOnScreen = newValue }
    }

    /// What the loading state does now (tests and the lab read it).
    var loadingState: ConversationMediaShimmer.State { shimmer.state }

    /// Whether this tile shows a video's play button.
    var isVideo: Bool { videoOverlay != nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        shimmer.frame = bounds
        glyph.frame = CGRect(x: bounds.midX - 20, y: bounds.midY - 20, width: 40, height: 40)
        videoOverlay?.frame = CGRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - overlayBottomInset))
    }

    /// Shows this tile as a video (its play button) or as a photo again. (VoiceOver reads the
    /// bubble: "Video, 0:12", with a Play Video action.)
    func setVideo(_ video: Bool, bottomInset: CGFloat) {
        overlayBottomInset = bottomInset
        if video {
            if videoOverlay == nil {
                let overlay = ConversationVideoOverlay()
                overlay.poster = image
                addSubview(overlay)
                videoOverlay = overlay
            }
        } else {
            videoOverlay?.removeFromSuperview()
            videoOverlay = nil
        }
        glyph.image = UIImage(systemName: video ? "video" : "photo")
        updateGlyph()
        setNeedsLayout()
    }

    /// A received video being read before it plays: a spinner in the play disc.
    func setVideoLoading(_ loading: Bool) {
        videoOverlay?.isLoading = loading
    }

    private func updateGlyph() {
        // The glyph stands in for a picture that could not be loaded: not while it loads, and
        // not under a video's play button.
        glyph.isHidden = image != nil || shimmer.isLoading || videoOverlay != nil
    }
}
#endif
