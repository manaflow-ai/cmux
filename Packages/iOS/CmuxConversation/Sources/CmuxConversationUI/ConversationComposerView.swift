#if canImport(UIKit)
import CmuxConversationCore
import CmuxConversationGeometry
import CmuxMobileSupport
import UIKit
import UniformTypeIdentifiers

/// A picked image (or, with `file`, a document or a video) waiting in the composer.
struct ComposerAttachment {
    let id: UUID
    var image: UIImage
    var data: Data
    var mimeType: String
    /// A document picked in Files: sent as a file. `image` is its rendered
    /// document chip, so the attachment card shows it like any preview. A
    /// video's carries its length and poster (`file.video`), and `image` is
    /// the poster: the card draws its play glyph and length over it.
    var file: ConversationPendingFile? = nil
    /// A video still being read from Photos or made smaller: the card shows
    /// its progress, and nothing sends until it is ready (or removed).
    var isPreparing = false

    init(id: UUID = UUID(), image: UIImage, data: Data, mimeType: String) {
        self.id = id
        self.image = image
        self.data = data
        self.mimeType = mimeType
    }

    init(id: UUID = UUID(), file: ConversationPendingFile, chip: UIImage) {
        self.id = id
        self.image = chip
        self.data = file.data
        self.mimeType = file.info.mimeType
        self.file = file
    }

    /// A ready video: its bytes, facts and poster.
    init(id: UUID = UUID(), video file: ConversationPendingFile, poster: UIImage) {
        self.init(id: id, file: file, chip: poster)
    }

    /// The card a video holds while it prepares: its thumbnail (or a gray tile) and no bytes yet.
    static func preparingVideo(id: UUID = UUID(), thumbnail: UIImage?, durationMs: Int) -> ComposerAttachment {
        var attachment = ComposerAttachment(id: id, image: thumbnail ?? ComposerAttachmentShelf.videoPlaceholder,
                                            data: Data(), mimeType: "video/quicktime")
        attachment.isPreparing = true
        attachment.file = ConversationPendingFile(data: Data(), info: ConversationFileInfo(name: "Video.mov", mimeType: "video/quicktime", byteCount: 0),
                                                  video: ConversationVideoInfo(durationMs: durationMs, width: 0, height: 0))
        return attachment
    }

    /// A video's length and poster (nil for a photo or a document).
    var video: ConversationVideoInfo? { file?.video }
}

/// A queued attachment's bytes as a local file Quick Look can open before
/// it is sent: a document keeps its name, a photo is "Photo.<ext>".
struct ComposerAttachmentFile: Sendable {
    let id: UUID
    let data: Data
    let name: String

    init(_ attachment: ComposerAttachment) {
        id = attachment.id
        data = attachment.data
        let ext = UTType(mimeType: attachment.mimeType)?.preferredFilenameExtension ?? "jpg"
        let safe = (attachment.file?.info.name ?? "Photo.\(ext)").replacingOccurrences(of: "/", with: "-")
        name = safe.isEmpty || safe == "." || safe == ".." ? "Attachment" : safe
    }

    func write() -> URL? {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConversationComposerAttachments", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
        let target = folder.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: target.path) { return target }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
            return target
        } catch {
            return nil
        }
    }
}

@MainActor
protocol ConversationComposerViewDelegate: AnyObject {
    func composerDidChangeText(_ composer: ConversationComposerView)
    func composerDidChangeHeight(_ composer: ConversationComposerView)
    func composerDidTapSend(_ composer: ConversationComposerView)
    func composerDidTapPlus(_ composer: ConversationComposerView)
    /// Long press on send: "Send with effect".
    func composerDidLongPressSend(_ composer: ConversationComposerView)
    /// An attachment was added to or removed from the box.
    func composerDidChangeAttachments(_ composer: ConversationComposerView)
    /// The field took or gave up the keyboard.
    func composerDidChangeFocus(_ composer: ConversationComposerView)
}

extension ConversationComposerViewDelegate {
    func composerDidChangeAttachments(_ composer: ConversationComposerView) {}
    func composerDidChangeFocus(_ composer: ConversationComposerView) {}
}

/// Messages composer: a glass "+" circle and a glass capsule field that grows
/// one 24 pt line at a time (no animation), up to `maximumFieldHeight`, then
/// scrolls. The send button lives inside the field and appears with content.
final class ConversationComposerView: UIView, UITextViewDelegate {
    weak var delegate: (any ConversationComposerViewDelegate)?

    let plusButton = ComposerPlusButton(type: .system)
    private let plusGlass = makeGlassView(cornerRadius: ConversationTheme.plusButtonSize / 2, interactive: true, clipsContent: false)
    /// Interactive, as the terminal composer's field: it lights and grows under a finger.
    let fieldGlass = makeGlassView(cornerRadius: ConversationTheme.composerFieldCornerRadius, interactive: true, clipsContent: false)
    /// iOS 26 over a dark background: the one-line glass field's fill and rim for a draft taller than
    /// two lines, behind `fieldGlass` over the same frame while its glass is off (`updateFieldSurface()`;
    /// up to two lines the field is the system's glass, which keeps that look by itself). Liquid Glass
    /// on iOS 26 draws a shape by its own height: this field read fill 19 and rim 46-47 at one line,
    /// 28 and 58-60 at three, 16 and 54-55 from about nine on (iOS 26.5, over black). A finger on the
    /// field lights it as the glass would (`fieldPressWatcher`, the terminal's drawn touch light).
    let fieldSurface = ComposerFieldSurfaceView()
    /// The field's touch watcher (`ComposerFieldPress.touchWatcher`): the drawn surface's light follows it.
    private(set) lazy var fieldPressWatcher = ComposerFieldPress.touchWatcher { [weak self] point in
        guard let self else { return }
        self.fieldSurface.touch(at: point)
        // Only the system glass grows (the drawn surface is behind the views over it, not under them).
        if self.fieldGlass.effect != nil { self.glassFollow.start(held: point != nil) }
    }
    /// The placeholder, microphone and send button lie over the field's glass, not in it (they blend
    /// as Messages' do, `applyInkCompositing()`), so the interactive glass's grow under a finger moves
    /// the text and caret in it but not them: this moves them with the glass's edges while it does.
    private(set) lazy var glassFollow = ComposerGlassFollow { [weak self] in self?.followGlassEdges() ?? false }
    /// The field's frame as layout sets and animates it (`layoutRow()`), and never as the glass grows: an
    /// empty view, so `followGlassEdges()` can tell the glass's own grow from a layout animation's motion.
    private let fieldLayoutFrame = UIView()
    /// Where the views over the glass rest (`layoutRow()`); `glassFollow` offsets them from here.
    private var overGlassRest = ComposerOverGlassRest()
    /// How far the glass's own grow moves each view over it now (zero at rest): set each frame while
    /// `glassFollow` runs, and applied again by a layout in between.
    private(set) var overGlassGrow = ComposerOverGlassGrow()
    /// TextKit 1, so the effect overlay can read glyph geometry.
    /// (Built on an explicit stack: the `usingTextLayoutManager:` factory
    /// bypasses Swift's stored-property initialization in subclasses.)
    let textView: ComposerTextView = {
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        manager.addTextContainer(container)
        let textView = ComposerTextView(frame: .zero, textContainer: container)
        manager.delegate = textView.linePitch
        return textView
    }()
    /// Shown in place of the keyboard by the edit menu's Text Effects item.
    private(set) lazy var textEffectsPalette = TextEffectsPaletteView(composer: self)
    let placeholder = UILabel()
    let sendButton = UIButton(type: .custom)
    let micButton = UIButton(type: .system)
    /// While set the draft takes no edits (Send with effect shows it).
    var holdsDraft = false
    /// Queued photos above the text row (Messages' photo shelf).
    let attachmentShelf = ComposerAttachmentShelf()
    private(set) var attachments: [ComposerAttachment] = []
    /// A preview's remove button was tapped (after the attachment is dropped).
    var onRemoveAttachment: ((UUID) -> Void)?
    /// A queued attachment was tapped: preview it (the view it zooms from).
    var onOpenAttachment: ((UUID, UIView) -> Void)?
    /// Mention ranges, the gray candidate and suggestions for the draft.
    private(set) lazy var mentionController = ComposerMentionController(textView: textView)
    /// Pending rich link card for a URL that opens or ends the draft.
    let linkPreview = ComposerLinkPreview()

    /// Set by the controller: the field may grow until it reaches the header.
    var maximumFieldHeight: CGFloat = 600 { didSet { if oldValue != maximumFieldHeight { updateHeight() } } }
    var placeholderText = String(localized: "conversation.composer.placeholder", defaultValue: "iMessage", bundle: .module) {
        didSet { updatePlaceholder() }
    }
    var replyPlaceholderText = String(localized: "conversation.composer.reply", defaultValue: "Reply", bundle: .module)
    var isReplyMode = false {
        didSet {
            updatePlaceholder()
            updateSendLabel()
        }
    }
    /// Editing one of my messages: the send button becomes a checkmark.
    var isEditMode = false {
        didSet {
            let symbol = isEditMode ? "checkmark" : "arrow.up"
            sendButton.setImage(UIImage(systemName: symbol, withConfiguration: Self.sendSymbolConfiguration), for: .normal)
            updateSendLabel()
        }
    }

    /// Messages names the button for what it sends: "Send Reply" in a reply thread.
    private func updateSendLabel() {
        sendButton.accessibilityLabel = isEditMode
            ? String(localized: "conversation.composer.saveEdit", defaultValue: "Save Edit", bundle: .module)
            : isReplyMode
            ? String(localized: "conversation.composer.sendReply", defaultValue: "Send Reply", bundle: .module)
            : String(localized: "conversation.composer.send", defaultValue: "Send", bundle: .module)
    }

    /// The audio message stage (`ConversationAudioComposer`), nil while typing.
    var audioStage: ComposerAudioLayout.Stage? {
        didSet { if oldValue != audioStage { setNeedsLayout() } }
    }
    /// The last audio layout applied, for tests and the recording field.
    private(set) var audioLayout: ComposerAudioLayout?
    /// The recording / review content inside the field while `audioStage` is set.
    weak var audioFieldView: AudioRecordingFieldView?

    /// Edge inset of the + button and field with no keyboard: Messages'
    /// 28 pt concentric padding, or the keyboard inset while the Photos
    /// drawer stands in for the keyboard.
    var sideInset: CGFloat = ComposerBarGeometry.restSideInset { didSet { setNeedsLayout() } }
    /// Edge inset with the keyboard up: the system layout margin (16 pt on
    /// a 402 pt iPhone, 20 pt on a 440 pt one), set by the controller.
    var keyboardSideInset: CGFloat = 16 { didSet { if oldValue != keyboardSideInset { setNeedsLayout() } } }
    /// Send Later: the time chip at the top of the field, and its time.
    let sendLaterChip = SendLaterChipView()
    private(set) var sendLaterDate: Date?
    var onSendLaterEdit: (() -> Void)?
    var onSendLaterClose: (() -> Void)?
    private var sendLaterHeight: CGFloat { sendLaterDate == nil ? 0 : SendLaterChipView.height + 10 }

    private(set) var fieldHeight: CGFloat = ConversationTheme.composerMinHeight
    /// The draft is taller than the tallest field: it scrolls inside it. (The text view scrolls at
    /// every height, `ComposerTextView`; this says whether there is anything to scroll to.)
    private(set) var textOverflows = false
    /// The text width the draft was last measured at.
    private var measurement = ComposerFieldMeasurement()
    /// Messages' photo shelf: 155 pt previews inset 6 pt, then a 1 pt divider.
    private var attachmentBand: CGFloat { ComposerAttachmentShelfGeometry.bandHeight }
    /// How far the keyboard has risen (0 hidden, 1 fully shown). Messages
    /// widens the composer as the keyboard rises: both side insets move from
    /// `sideInset` to `keyboardSideInset`, in step with the keyboard.
    var keyboardProgress: CGFloat = 0 {
        didSet { if oldValue != keyboardProgress { setNeedsLayout() } }
    }
    private let verticalPadding = ConversationTheme.composerTextPadding
    private let fieldTextInset = ComposerBarGeometry.textLeadingInset
    private let sendSize = ComposerBarGeometry.sendSize
    static var isIOS27: Bool {
        if #available(iOS 27, *) { return true }
        return false
    }

    /// Messages' send blue: system blue for the appearance and contrast
    /// alone (0,145,255 dark, 0,136,255 light). The composer's scroll edge
    /// element container adapts other traits for legibility, under which
    /// plain system blue drew 16,138,255 in dark mode.
    static let sendBlue = UIColor.resolving { traits in
        UIColor.systemBlue.resolvedColor(with: UITraitCollection(traitsFrom: [
            UITraitCollection(userInterfaceStyle: traits.userInterfaceStyle),
            UITraitCollection(accessibilityContrast: traits.accessibilityContrast),
        ]))
    }
    /// Messages' "+" glyph (see `ComposerBarGeometry.plusSymbolPointSize`).
    static let plusSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: ComposerBarGeometry.plusSymbolPointSize, weight: .regular, scale: .medium)
    /// Messages' send arrow: `arrow.up`, bold, 13 by 16 pt of ink.
    static let sendSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: ComposerBarGeometry.sendSymbolPointSize, weight: .bold, scale: .medium)

    var text: String {
        get { textView.text ?? "" }
        set {
            textView.text = newValue
            mentionController.reset()
            textDidChange()
        }
    }

    /// The "+" glass circle, for the apps menu to morph out of and back into.
    func plusGlassFrame(in view: UIView) -> CGRect {
        plusGlass.convert(plusGlass.bounds, to: view)
    }

    /// Hidden while the apps menu has taken the "+" circle's place.
    var isPlusGlassHidden: Bool {
        get { plusGlass.isHidden }
        set { plusGlass.isHidden = newValue }
    }

    /// `scrollView`'s bottom scroll edge container on iOS 26, behind the plus and field glass over the
    /// same rect (`addBottomEdge(for:host:)`); nil on iOS 27.
    private(set) var edgeShelf: UIView?

    /// Makes the composer `scrollView`'s bottom scroll edge element, so its soft edge follows the
    /// composer like a system toolbar's. iOS 26: through a shelf behind the glass (`BottomEdgeShelf`),
    /// never the composer or a view holding it: glass in a scroll edge container takes the edge's own
    /// glass style, which on iOS 26 drew a draft taller than about 70 pt lighter with a bright rim.
    /// iOS 27: `host`, the view holding the composer, is the container (`BottomEdgeShelf.isNeeded`).
    @available(iOS 26.0, *)
    func addBottomEdge(for scrollView: UIScrollView, host: UIView) {
        edgeShelf?.removeFromSuperview()
        edgeShelf = nil
        guard let shelf = BottomEdgeShelf.bottomEdge(following: host, of: scrollView) else { return }
        insertSubview(shelf, at: 0)
        edgeShelf = shelf
        setNeedsLayout()
    }

    var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    /// A queued video is still being read from Photos or made smaller.
    var isPreparingAttachments: Bool { attachments.contains(where: \.isPreparing) }

    /// Something to send and nothing still preparing: Send shows for a preparing video but stays
    /// gray until the video is ready (or removed), as Messages holds a video it is still loading.
    var canSend: Bool { hasContent && !isPreparingAttachments }

    /// Total height of the composer row (field + vertical margins).
    var preferredHeight: CGFloat { fieldHeight + 2 * 4 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        addSubview(plusGlass)
        plusGlass.contentView.addSubview(plusButton)
        plusButton.setImage(UIImage(systemName: "plus", withConfiguration: Self.plusSymbolConfiguration), for: .normal)
        plusButton.tintColor = .label
        // Disabled (New Message before a recipient) Messages draws the plus
        // lighter than UIKit's own dimming (137 on the light glass).
        let disabledInk: UIColor = switch ComposerBarGeometry.disabledPlusInk(iOS27: Self.isIOS27) {
        case .tertiaryHue(let lightAlpha, let darkAlpha): UIColor.resolving { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 235 / 255, green: 235 / 255, blue: 245 / 255, alpha: darkAlpha)
                : UIColor(red: 60 / 255, green: 60 / 255, blue: 67 / 255, alpha: lightAlpha)
        }
        }
        plusButton.setImage(UIImage(systemName: "plus", withConfiguration: Self.plusSymbolConfiguration)?.withTintColor(disabledInk, renderingMode: .alwaysOriginal), for: .disabled)
        plusButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.delegate?.composerDidTapPlus(self)
        }, for: .touchUpInside)
        plusButton.accessibilityLabel = String(localized: "conversation.ax.composerPlus", defaultValue: "Add", bundle: .module)
        plusButton.accessibilityHint = String(localized: "conversation.ax.composerPlus.hint", defaultValue: "Add photos or apps to this conversation", bundle: .module)
        plusButton.accessibilityIdentifier = "conversation.composer.plus"

        addSubview(fieldGlass)
        insertSubview(fieldSurface, belowSubview: fieldGlass)
        fieldLayoutFrame.isUserInteractionEnabled = false
        insertSubview(fieldLayoutFrame, belowSubview: fieldSurface)
        // Every touch on the field (its text, shelf, link card, chip), at its point in the field's
        // space: the drawn surface lights under it. It takes none of them.
        fieldGlass.addGestureRecognizer(fieldPressWatcher)
        updateFieldSurface()
        // The background behind the field follows the appearance, a sheet's level and a conversation
        // background; the look follows Increase Contrast and Reduce Transparency.
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitUserInterfaceLevel.self,
                                 UITraitAccessibilityContrast.self, ConversationBackdropTrait.self]) { (self: Self, _: UITraitCollection) in
            self.updateFieldSurface()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(reduceTransparencyChanged),
                                               name: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil)
        // Liquid Glass draws its own rim; Messages' field has no stroke
        // (ChatKit `entryFieldBorderWidth` 0). The blur fallback needs one.
        if #unavailable(iOS 26.0) {
            fieldGlass.layer.borderWidth = 0.5
            fieldGlass.layer.borderColor = UIColor.separator.cgColor
        }
        fieldGlass.contentView.addSubview(attachmentShelf)
        fieldGlass.contentView.addSubview(linkPreview.container)
        linkPreview.onChange = { [weak self] in
            self?.setNeedsLayout()
            self?.updateHeight()
        }
        attachmentShelf.isHidden = true
        attachmentShelf.onRemove = { [weak self] id in
            self?.removeAttachment(id: id)
            self?.onRemoveAttachment?(id)
        }
        attachmentShelf.onOpen = { [weak self] id, view in self?.onOpenAttachment?(id, view) }

        textView.font = ConversationTheme.bodyFont
        textView.baseTypingAttributes = [
            .font: ConversationTheme.bodyFont,
            .foregroundColor: UIColor.label,
            .paragraphStyle: ConversationTheme.composerParagraph,
        ]
        textView.typingAttributes = textView.baseTypingAttributes
        textView.installTextEffects()
        textView.onFormattingChanged = { [weak self] in self?.formattingDidChange() }
        textView.backgroundColor = .clear
        textView.textContainerInset = UIEdgeInsets(top: verticalPadding, left: 0, bottom: verticalPadding, right: 0)
        textView.textContainer.lineFragmentPadding = 0
        textView.delegate = self
        // The keyboard's Return starts a new line (as in Messages); a hardware
        // keyboard's Return sends and Shift- or Option-Return starts a new line.
        textView.returnKeyType = .default
        textView.onHardwareReturn = { [weak self] in
            guard let self, self.canSend, !self.holdsDraft else { return }
            self.delegate?.composerDidTapSend(self)
        }
        // A copied image or file pasted into the field (edit menu Paste or
        // Command-V) is attached as Photos or Files would attach it, while
        // "+" takes attachments (Chief turns it off until it takes sends).
        textView.acceptsAttachments = { [weak self] in self?.plusButton.isEnabled == true }
        textView.onPasteAttachments = { [weak self] in self?.pasteAttachments() }
        textView.accessibilityIdentifier = "conversation.composer.text"
        // Messages: a text field labeled "Message" whose value is the placeholder while empty.
        textView.accessibilityLabel = String(localized: "conversation.ax.composerField", defaultValue: "Message", bundle: .module)
        fieldGlass.contentView.addSubview(textView)
        _ = mentionController

        placeholder.font = ConversationTheme.bodyFont
        placeholder.textColor = .placeholderText
        placeholder.isUserInteractionEnabled = false
        placeholder.isAccessibilityElement = false
        // Over the field glass rather than in its content view, which is
        // its own blending group: there a compositing filter only meets the
        // clear content view (`ConversationTheme.composerInkCompositing`).
        insertSubview(placeholder, aboveSubview: fieldGlass)
        updatePlaceholder()

        sendButton.backgroundColor = Self.sendBlue
        sendButton.setImage(UIImage(systemName: "arrow.up", withConfiguration: Self.sendSymbolConfiguration), for: .normal)
        sendButton.tintColor = .white
        sendButton.layer.cornerRadius = sendSize.height / 2
        sendButton.layer.cornerCurve = .continuous
        sendButton.accessibilityLabel = String(localized: "conversation.composer.send", defaultValue: "Send", bundle: .module)
        sendButton.accessibilityIdentifier = "conversation.composer.send"
        sendButton.addAction(UIAction { [weak self] _ in
            guard let self, self.canSend else { return }
            self.delegate?.composerDidTapSend(self)
        }, for: .touchUpInside)
        let effectPress = UILongPressGestureRecognizer(target: self, action: #selector(sendLongPressed(_:)))
        effectPress.minimumPressDuration = 0.4
        sendButton.addGestureRecognizer(effectPress)
        ComposerSendMotion.current.apply(showing: false, send: sendButton, replaced: nil, animated: false)
        // Over the field rather than in the glass's content view, where the
        // capsule read 13,158,255 (iOS 26) and 19,164,255 (27) in dark mode
        // against Messages' 0,145,255.
        addSubview(sendButton)

        micButton.setImage(UIImage(systemName: "mic", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)), for: .normal)
        micButton.tintColor = ConversationTheme.composerMicTint
        // Pin the 17 pt symbol (Messages' microphone ink is 11.3 x 17.3 pt at
        // every text size); left alone the button drew it 1.3x larger. Only
        // the size: the record waveform keeps its own semibold weight.
        micButton.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(pointSize: 17), forImageIn: .normal)
        micButton.isUserInteractionEnabled = false
        micButton.isAccessibilityElement = false
        insertSubview(micButton, aboveSubview: placeholder)
        if ComposerBarGeometry.showsRecordGlyph(iOS27: Self.isIOS27, sentAudio: false) { showRecordGlyph() }
        applyInkCompositing()

        sendLaterChip.isHidden = true
        sendLaterChip.onEdit = { [weak self] in self?.onSendLaterEdit?() }
        sendLaterChip.onClose = { [weak self] in self?.onSendLaterClose?() }
        fieldGlass.contentView.addSubview(sendLaterChip)
    }

    /// Messages' record-audio waveform in place of the microphone
    /// (`ComposerBarGeometry.showsRecordGlyph`).
    func showRecordGlyph() {
        micButton.setImage(Self.recordGlyph, for: .normal)
    }

    /// `ComposerBarGeometry.recordGlyphBars` as a template image.
    private static let recordGlyph: UIImage = {
        let side = ComposerBarGeometry.recordGlyphSide
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            UIColor.black.setFill()
            for bar in ComposerBarGeometry.recordGlyphBars {
                UIBezierPath(roundedRect: bar, cornerRadius: bar.width / 2).fill()
            }
        }
        return image.withRenderingMode(.alwaysTemplate)
    }()

    /// Turns Send Later on (a date) or off (nil): the chip appears at the top
    /// of the field, which takes the Send Later fill and placeholder.
    func setSendLaterDate(_ date: Date?, animated: Bool) {
        let wasOn = sendLaterDate != nil
        sendLaterDate = date
        if let date {
            sendLaterChip.configure(date: date, animated: animated)
        }
        guard wasOn != (date != nil) else { setNeedsLayout(); return }
        sendLaterChip.isHidden = date == nil
        fieldGlass.contentView.backgroundColor = date == nil ? nil : SendLaterStyle.fieldFill
        updatePlaceholder()
        updateHeight()
        if animated, date != nil {
            sendLaterChip.alpha = 0
            sendLaterChip.transform = CGAffineTransform(scaleX: 0.85, y: 0.85)
            UIView.animateUnlessReduceMotion(withDuration: 0.35, delay: 0, usingSpringWithDamping: 0.8, initialSpringVelocity: 0) {
                self.sendLaterChip.alpha = 1
                self.sendLaterChip.transform = .identity
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let fieldWidth = layoutRow()
        // A draft measured at another width (keyboard insets, reply mode,
        // the Photos drawer, rotation, a first pass before layout) wraps
        // differently here: measure it again.
        guard fieldWidth > 0, measurement.needsRemeasure(textWidth: textWidth(forFieldWidth: fieldWidth)) else { return }
        let height = bounds.height
        updateHeight(fieldWidth: fieldWidth)
        // A new line count resizes this view from inside its own layout pass
        // (the host applies the height at once), and UIKit drops the layout
        // the new bounds ask for: the "+" and the field stayed where the old
        // height put them, a line lower than the composer, 6 pt under a
        // keyboard that had just widened a two-line draft to one (T58). Lay
        // the row out again in the bounds the host just gave, on whatever
        // animation moved the composer (the keyboard's), so the field stays
        // on its bottom edge throughout.
        if bounds.height != height { layoutRow() }
    }

    /// The sides along iPhone Duo's vertical bar: where the system puts that bar here (the trait is
    /// unspecified on every other iPhone) and the host's safe area is inset on that side (the bar
    /// is up). The composer sits inside the safe area, so its host's insets say where the bar is.
    private var barSides: ComposerBarGeometry.BarSides {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *), traitCollection.verticalBarEdge != .unspecified, let host = superview {
            var sides: ComposerBarGeometry.BarSides = []
            if host.safeAreaInsets.left > 0 { sides.insert(.left) }
            if host.safeAreaInsets.right > 0 { sides.insert(.right) }
            return sides
        }
        #endif
        return []
    }

    /// The "+", the field and everything in it, for the current bounds,
    /// field height and keyboard progress. Returns the resting row's field
    /// width (the audio stage may draw the field wider).
    @discardableResult
    private func layoutRow() -> CGFloat {
        let t = ConversationTheme.self
        let sideInset = ComposerBarGeometry.sideInset(keyboardProgress: keyboardProgress, restInset: self.sideInset, keyboardInset: keyboardSideInset)
        let row = ComposerBarGeometry.layout(
            width: bounds.width, fieldBottom: bounds.height - 4, fieldHeight: fieldHeight,
            oneLineHeight: t.composerMinHeight, sideInset: sideInset, barSides: barSides, scale: traitCollection.displayScale
        )
        // Bounds and center: the audio stage scales the "+" (a frame under a transform is undefined).
        plusGlass.bounds = CGRect(origin: .zero, size: row.plus.size)
        plusGlass.center = CGPoint(x: row.plus.midX, y: row.plus.midY)
        plusButton.frame = plusGlass.bounds
        fieldGlass.frame = row.field
        let field = fieldGlass.bounds
        var textTop: CGFloat = sendLaterHeight
        if sendLaterDate != nil {
            let chip = sendLaterChip.sizeThatFits(CGSize(width: field.width - 20, height: SendLaterChipView.height))
            UIView.performWithoutAnimation {
                sendLaterChip.bounds.size = chip
                sendLaterChip.center = CGPoint(x: 8 + chip.width / 2, y: 8 + chip.height / 2)
            }
        }
        attachmentShelf.frame = CGRect(x: 0, y: textTop, width: field.width, height: attachments.isEmpty ? 0 : attachmentBand)
        textTop += attachmentShelf.frame.height
        if linkPreview.preview != nil {
            linkPreview.layout(fieldWidth: field.width)
            linkPreview.container.frame.origin.y = textTop
            textTop += linkPreview.container.frame.height
        }
        let trailing = sendSize.width + 10
        // The full-width shelf and link card, the Send Later chip and
        // scrolled text reach the rounded corners; only then does the glass
        // clip (it costs an offscreen pass each frame behind it moves).
        let reachesCorners = !attachments.isEmpty || linkPreview.preview != nil || sendLaterDate != nil || textOverflows
        if #available(iOS 26.0, *) {
            let clips = ConversationGlassClipping.clipsToBounds(liquidGlass: true, contentReachesCorners: reachesCorners)
            if fieldGlass.clipsToBounds != clips { fieldGlass.clipsToBounds = clips }
        }
        // TextKit 1 checks that a line fits before `ComposerLinePitch` takes
        // the leading off it, so the text view reaches that much past the
        // field's bottom padding; otherwise it drops the last line.
        let lineSlack = max(0, -ConversationTheme.composerLineLeading)
        textView.frame = CGRect(x: fieldTextInset, y: textTop, width: field.width - fieldTextInset - trailing, height: field.height - textTop + lineSlack)
        overGlassRest.placeholder = CGRect(x: fieldTextInset, y: textTop + verticalPadding, width: textView.bounds.width, height: ConversationTheme.lineHeight)
            .offsetBy(dx: row.field.minX, dy: row.field.minY)
        placeholder.frame = overGlassRest.placeholder.offsetBy(dx: overGlassGrow.placeholder.dx, dy: overGlassGrow.placeholder.dy)
        sendButton.bounds = CGRect(origin: .zero, size: sendSize)
        overGlassRest.send = CGPoint(x: row.field.minX + row.send.midX, y: row.field.minY + row.send.midY)
        sendButton.center = CGPoint(x: overGlassRest.send.x + overGlassGrow.send.dx, y: overGlassRest.send.y + overGlassGrow.send.dy)
        // Messages centers the glyph 21 pt in from the field's end, on the
        // plus's row and the pixel grid.
        let glyph = ComposerBarGeometry.recordGlyphFrame(
            fieldBottom: row.field.minY + field.height, fieldTrailing: row.field.minX + field.width, scale: traitCollection.displayScale
        )
        overGlassRest.mic = glyph.insetBy(dx: -6, dy: -9)
        // A layout while the glass grows keeps them out by the grow last measured (`followGlassEdges()`
        // measures only between frames, where the presentation is current); at rest that is zero, and
        // they are exactly where this lays them.
        micButton.frame = overGlassRest.mic.offsetBy(dx: overGlassGrow.mic.dx, dy: overGlassGrow.mic.dy)
        // A fixed 20 pt continuous corner, not a capsule: the field keeps it
        // when larger text makes it 68 pt tall (Messages, iOS 26.5 at AX3).
        // (The audio stage sets its own capsule radius below; setting this first
        // would restart that spring's radius from 20.)
        if audioStage == nil {
            fieldGlass.layer.cornerRadius = min(fieldHeight / 2, ConversationTheme.composerFieldCornerRadius)
        }
        layoutAudioStage(resting: row, sideInset: ComposerBarGeometry.trailingInset(sideInset, barSides: barSides))
        // A draft that grew past the height the glass keeps one look at, or came back under it.
        fieldIsPastSteadyGlass = !ConversationComposerBacking.glassKeepsOneLook(fieldHeight: fieldGlass.frame.height)
        // The drawn surface follows the field in this same pass, so the keyboard's or the audio
        // stage's animation moves its rings with the field.
        fieldSurface.follow(fieldGlass.frame, cornerRadius: fieldGlass.layer.cornerRadius)
        fieldLayoutFrame.frame = fieldGlass.frame
        // The field moved or grew: what is behind it may have changed with it.
        if fieldGlass.frame != lastFieldFrame {
            lastFieldFrame = fieldGlass.frame
            fieldFrameDidChange?()
        }
        // The edge follows the glass: the plus and the field, the recording field's taller capsule too.
        // The plus from its center and bounds (the audio stage scales it; a frame under a transform is
        // undefined).
        let plus = CGRect(x: plusGlass.center.x - plusGlass.bounds.width / 2, y: plusGlass.center.y - plusGlass.bounds.height / 2,
                          width: plusGlass.bounds.width, height: plusGlass.bounds.height)
        edgeShelf?.frame = plus.union(fieldGlass.frame)
        return row.field.width
    }

    /// Recording or reviewing an audio message reshapes the row the way
    /// Messages does (`ComposerAudioLayout`): the field lifts and widens
    /// over the "+", then returns with an "x" in the "+"'s place. Called
    /// inside the audio composer's spring so the glass morphs.
    private func layoutAudioStage(resting: ComposerBarGeometry.Layout, sideInset: CGFloat) {
        guard let audioStage else {
            audioLayout = nil
            plusGlass.alpha = 1
            plusGlass.transform = .identity
            return
        }
        let audio = ComposerAudioLayout(stage: audioStage, resting: resting, width: bounds.width, sideInset: sideInset, scale: traitCollection.displayScale)
        audioLayout = audio
        fieldGlass.frame = audio.field
        fieldGlass.layer.cornerRadius = audio.field.height / 2
        plusGlass.bounds = CGRect(origin: .zero, size: audio.leadingButton.size)
        plusGlass.center = CGPoint(x: audio.leadingButton.midX, y: audio.leadingButton.midY)
        plusButton.frame = plusGlass.bounds
        // The "+" melts into the widening field rather than vanishing.
        plusGlass.alpha = audio.showsLeadingButton ? 1 : 0
        plusGlass.transform = audio.showsLeadingButton ? .identity : CGAffineTransform(scaleX: 0.6, y: 0.6)
        audioFieldView?.apply(audio, stage: audioStage)
    }

    /// Moves the placeholder, microphone and send button with the field glass's own grow under a finger:
    /// the placeholder with the glass content's leading and top edge (where the text it stands for goes),
    /// the microphone and send button with the field's trailing and bottom edge, the outermost of the
    /// content's and the glass's own (its layer's bounds may grow while the content keeps its size and
    /// moves with the glass's origin). A keyboard, line, shelf or audio-stage animation moves them and
    /// `fieldLayoutFrame` alike, so their in-flight edges less `fieldLayoutFrame`'s are the grow alone; each
    /// view's own layout animation plays on under it. At rest every view is exactly where `layoutRow()`
    /// lays it. Returns whether the glass still stands out.
    @discardableResult
    func followGlassEdges() -> Bool {
        let content = fieldGlass.contentView
        var grow = ComposerOverGlassGrow()
        // Only the system's glass grows (the drawn surface lights and grows behind the views, not under
        // them); and without the presentations (not on screen, nothing committed yet) there is no grow to
        // read: the views stay at rest.
        if fieldGlass.effect != nil, let root = layer.presentation(), let moving = content.layer.presentation(),
           let glass = fieldGlass.layer.presentation(), let laid = fieldLayoutFrame.layer.presentation() {
            let layout = ComposerGlassFollow.Edges(model: fieldLayoutFrame.frame, shown: laid.convert(laid.bounds, to: root))
            let text = ComposerGlassFollow.Edges(model: content.convert(content.bounds, to: self),
                                                 shown: moving.convert(moving.bounds, to: root))
            let field = ComposerGlassFollow.Edges(model: fieldGlass.frame, shown: glass.convert(glass.bounds, to: root))
            let leading = CGVector(dx: text.leading - layout.leading, dy: text.top - layout.top)
            let trailing = CGVector(dx: max(text.trailing, field.trailing) - layout.trailing,
                                    dy: max(text.bottom, field.bottom) - layout.bottom)
            grow = ComposerOverGlassGrow(placeholder: leading, mic: trailing, send: trailing).snapped
        }
        overGlassGrow = grow
        placeholder.frame = overGlassRest.placeholder.offsetBy(dx: grow.placeholder.dx, dy: grow.placeholder.dy)
        micButton.frame = overGlassRest.mic.offsetBy(dx: grow.mic.dx, dy: grow.mic.dy)
        sendButton.center = CGPoint(x: overGlassRest.send.x + grow.send.dx, y: overGlassRest.send.y + grow.send.dy)
        return !grow.isZero
    }

    /// Off screen the glass is at rest: the follower stops and the views over it go back to their places.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window == nil else { return }
        glassFollow.stop()
        overGlassGrow = ComposerOverGlassGrow()
        setNeedsLayout()
    }

    /// The recorded field's taller glass reaches above the row: its stop,
    /// play and send buttons still take touches there.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if audioStage != nil, fieldGlass.frame.contains(point) || plusGlass.frame.contains(point) { return true }
        return super.point(inside: point, with: event)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        fieldGlass.layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        applyInkCompositing()
        if traitCollection.changesTextMetrics(from: previousTraitCollection) {
            applyScaledFonts()
        }
    }

    /// Told when the field's frame changed in a layout pass (the owner reads what is behind it again).
    var fieldFrameDidChange: (() -> Void)?
    private var lastFieldFrame = CGRect.null

    /// Messages are behind the field (`ConversationComposerBacking`): the reader is up in history, or
    /// pulls the transcript down. The field is the system's glass then, so they show through it.
    var messagesAreBehindField = false {
        didSet {
            guard messagesAreBehindField != oldValue else { return }
            updateFieldSurface()
        }
    }

    /// The laid-out field is taller than the system's glass keeps its one-line look
    /// (`ConversationComposerBacking.glassKeepsOneLook(fieldHeight:)`), from `layoutRow()`.
    private var fieldIsPastSteadyGlass = false {
        didSet {
            guard fieldIsPastSteadyGlass != oldValue else { return }
            updateFieldSurface()
        }
    }

    /// The field's surface for the background behind it (the conversation's, or New Message's sheet's,
    /// `ConversationTheme.background` in this view's traits): on iOS 26 over a dark one a draft taller
    /// than the glass keeps its one-line look draws that look with the glass off, else the field is the
    /// system's glass (`ConversationComposerBacking.fieldDrawsItsSurface`, `ComposerFieldLook.current`).
    /// Up to that height the glass has the one look by itself, and drawing it there made the rim change
    /// as soon as a message came behind the field: the drawn rim is even, the glass's is lit at two
    /// corners. Over a conversation background (a photo, a gradient) the glass stays: it takes its look
    /// from the picture behind it, which no drawn color can follow. So it does with messages behind the
    /// field (``messagesAreBehindField``): the drawn look is the glass over the plain background, and
    /// over a bubble it was an opaque box. The text view and everything in the glass's content view stay
    /// as they are, so the keyboard stays up through an appearance change or a draft's new line.
    func updateFieldSurface() {
        let draws = ConversationComposerBacking.fieldDrawsItsSurface(
            fieldHeight: fieldGlass.frame.height, messagesBehind: messagesAreBehindField,
            overBackdrop: traitCollection.isOverConversationBackdrop)
        let look = draws ? ComposerFieldLook.current(
            over: ConversationTheme.background.resolvedColor(with: traitCollection),
            reduceTransparency: UIAccessibility.isReduceTransparencyEnabled,
            increasedContrast: traitCollection.accessibilityContrast == .high) : nil
        // At once, also from a layout inside an animation (the keyboard's): a glass effect set in an
        // animation block materializes over its duration, and the field would show neither surface whole.
        UIView.performWithoutAnimation {
            fieldSurface.look = look
            guard #available(iOS 26.0, *) else { return }
            if look != nil {
                if fieldGlass.effect != nil { fieldGlass.effect = nil }
            } else if fieldGlass.effect == nil {
                fieldGlass.effect = makeGlassEffect(interactive: true)
            }
        }
    }

    @objc private func reduceTransparencyChanged() {
        updateFieldSurface()
    }

    /// The placeholder and microphone blend into the field as Messages'
    /// do (`ConversationTheme.composerInkCompositing`).
    private func applyInkCompositing() {
        let filter = ConversationTheme.composerInkCompositing(traitCollection)
        placeholder.layer.compositingFilter = filter
        micButton.layer.compositingFilter = filter
    }

    /// The field's text and placeholder follow Dynamic Type; the field grows with them.
    func applyScaledFonts() {
        textView.font = ConversationTheme.bodyFont
        textView.typingAttributes = [
            .font: ConversationTheme.bodyFont,
            .foregroundColor: UIColor.label,
            .paragraphStyle: ConversationTheme.composerParagraph,
        ]
        if let text = textView.text, !text.isEmpty {
            let selection = textView.selectedRange
            textView.attributedText = NSAttributedString(string: text, attributes: textView.typingAttributes)
            textView.selectedRange = selection
        }
        placeholder.font = ConversationTheme.bodyFont
        fieldHeight = 0
        updateHeight()
        setNeedsLayout()
    }

    @objc private func sendLongPressed(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began, canSend, !isEditMode else { return }
        delegate?.composerDidLongPressSend(self)
    }

    // MARK: Text

    func textViewDidChange(_ textView: UITextView) {
        self.textView.restyle()
        textDidChange()
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        delegate?.composerDidChangeFocus(self)
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        // The next focus brings the keyboard, not the Text Effects palette.
        self.textView.inputView = nil
        delegate?.composerDidChangeFocus(self)
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        textEffectsPalette.refreshState()
        mentionController.selectionDidChange()
    }

    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        let effects = UIAction(
            title: String(localized: "conversation.textEffects.title", defaultValue: "Text Effects", bundle: .module),
            image: UIImage(systemName: "textformat")
        ) { [weak self] _ in self?.showTextEffects() }
        var children = suggestedActions
        // After the standard Cut/Copy/Paste group, as Messages places it.
        children.insert(effects, at: min(1, children.count))
        return UIMenu(children: children)
    }

    /// Formatting of the draft, in the trimmed-later text's UTF-16 offsets.
    var textRuns: [ConversationTextRun] { textView.textRuns }

    /// Loads a draft with formatting (editing a sent message).
    func setText(_ text: String, runs: [ConversationTextRun]) {
        textView.setText(text, runs: runs)
        textDidChange()
    }

    func showTextEffects() {
        if !textView.isFirstResponder { textView.becomeFirstResponder() }
        textEffectsPalette.refreshState()
        textView.inputView = textEffectsPalette
        textView.reloadInputViews()
    }

    func hideTextEffects() {
        guard textView.inputView != nil else { return }
        textView.inputView = nil
        textView.reloadInputViews()
    }

    private func formattingDidChange() {
        textEffectsPalette.refreshState()
        textDidChange()
    }

    private func textDidChange() {
        updateEmojiScale()
        mentionController.textDidChange()
        updatePlaceholder()
        updateSendButton(animated: true)
        updateHeight()
        linkPreview.textChanged(text)
        delegate?.composerDidChangeText(self)
    }

    private func updatePlaceholder() {
        placeholder.text = !attachments.isEmpty
            ? String(localized: "conversation.composer.addComment", defaultValue: "Add comment or Send", bundle: .module)
            : sendLaterDate != nil
                ? String(localized: "conversation.sendLater.placeholder", defaultValue: "Send Later", bundle: .module)
                : (isReplyMode ? replyPlaceholderText : placeholderText)
        placeholder.isHidden = !(textView.text ?? "").isEmpty
        textView.accessibilityPlaceholder = placeholder.text
    }

    /// Send grows in over the microphone as the draft starts and shrinks away as it empties, the
    /// microphone cross-fading in its place: every composer's send motion (`ComposerSendMotion`,
    /// T18: a 0.25 s spring from 70% with no bounce; a fade alone with Reduce Motion).
    private func updateSendButton(animated: Bool) {
        let show = hasContent
        ComposerSendMotion.current.apply(showing: show, send: sendButton, replaced: micButton,
                                         animated: animated && (sendButton.alpha == 1) != show)
        let preparing = isPreparingAttachments
        sendButton.backgroundColor = preparing ? .systemGray3 : Self.sendBlue
        sendButton.accessibilityTraits = preparing ? [.button, .notEnabled] : .button
    }

    /// Point size of an emoji-only draft, or nil for body text. Messages
    /// shows a lone emoji in the field at 72 pt and two or three at 48 pt
    /// (measured on iOS 26: glyph boxes 64 and 43 pt, a 105 pt field for one).
    private(set) var emojiPointSize: CGFloat?

    static func emojiPointSize(for text: String) -> CGFloat? {
        guard text == text.trimmingCharacters(in: .whitespacesAndNewlines),
              ConversationRowBuilder.isEmojiOnly(text) else { return nil }
        return ConversationTheme.emojiOnlyFontSize(count: text.count)
    }

    private func updateEmojiScale() {
        guard textView.markedTextRange == nil else { return }
        let size = attachments.isEmpty ? Self.emojiPointSize(for: textView.text ?? "") : nil
        guard size != emojiPointSize else { return }
        emojiPointSize = size
        let attributes: [NSAttributedString.Key: Any] = size.map {
            [.font: UIFont.systemFont(ofSize: $0), .foregroundColor: UIColor.label]
        } ?? [
            .font: ConversationTheme.bodyFont,
            .foregroundColor: UIColor.label,
            .paragraphStyle: ConversationTheme.composerParagraph,
        ]
        // Swap the draft's base; formatting keys and mentions stay and are
        // re-derived on the new base by the text view's restyle.
        textView.baseTypingAttributes = attributes
        let storage = textView.textStorage
        let full = NSRange(location: 0, length: storage.length)
        let selection = textView.selectedRange
        storage.beginEditing()
        storage.removeAttribute(.paragraphStyle, range: full)
        storage.addAttributes(attributes, range: full)
        storage.endEditing()
        textView.selectedRange = selection
        textView.restyle()
        textView.clearTypingDecorations()
    }

    /// Grows by whole lines in the same frame as the edit, with no animation;
    /// The text column inside a field `fieldWidth` wide (the send button's
    /// column is kept clear on the trailing side).
    private func textWidth(forFieldWidth fieldWidth: CGFloat) -> CGFloat {
        max(1, fieldWidth - fieldTextInset - sendSize.width - 10)
    }

    /// `animated` (the photo shelf opening or closing) moves on the shelf spring.
    /// `fieldWidth`: the resting row's field width when the caller has it
    /// (layout; the audio stage may have drawn the glass wider), else the glass's.
    func updateHeight(animated: Bool = false, fieldWidth: CGFloat? = nil) {
        let fieldWidth = fieldWidth ?? (fieldGlass.bounds.width > 0 ? fieldGlass.bounds.width : bounds.width - 120)
        let width = textWidth(forFieldWidth: fieldWidth)
        let textSize = textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        measurement.didMeasure(textWidth: width)
        let leading = ConversationTheme.composerLineLeading
        let lines = ComposerFieldMeasurement.lineCount(textHeight: textSize.height, verticalPadding: verticalPadding, lineHeight: ConversationTheme.lineHeight, leading: leading)
        var natural = ComposerFieldMeasurement.fieldHeight(lines: lines, oneLineHeight: ConversationTheme.composerMinHeight, lineHeight: ConversationTheme.lineHeight, leading: leading)
        if emojiPointSize != nil { natural = max(ConversationTheme.composerMinHeight, ceil(textSize.height)) }
        if !attachments.isEmpty { natural += attachmentBand }
        natural += linkPreview.height(forFieldWidth: fieldWidth)
        natural += sendLaterHeight
        let height = min(natural, maximumFieldHeight)
        textOverflows = natural > maximumFieldHeight
        guard height != fieldHeight else { return }
        fieldHeight = height
        guard !animated else {
            ComposerAttachmentShelf.animate {
                self.setNeedsLayout()
                self.layoutIfNeeded()
                self.delegate?.composerDidChangeHeight(self)
            }
            return
        }
        UIView.performWithoutAnimation {
            self.setNeedsLayout()
            self.layoutIfNeeded()
        }
        delegate?.composerDidChangeHeight(self)
        textView.followCaret(overflows: textOverflows)
    }

    // MARK: Attachments

    /// The pasteboard's images (each item's PNG or JPEG bytes as the copying
    /// app gave them, else re-encoded as PNG), or its copied files.
    private func pasteAttachments() {
        let board = UIPasteboard.general
        guard board.hasImages else {
            if let first = ComposerTextView.leadingType(board), ComposerTextView.isPastedFileType(first),
               !board.hasStrings || first.conforms(to: .image) {
                pasteFileData(board.itemProviders)
                return
            }
            for url in board.urls?.filter(\.isFileURL) ?? [] {
                Task { @MainActor [weak self] in
                    guard let traits = self?.traitCollection,
                          let attachment = await ConversationMediaDelegate.composerAttachment(for: url, traits: traits) else { return }
                    self?.addAttachment(attachment)
                }
            }
            return
        }
        let pasted: [ComposerAttachment] = (0..<board.numberOfItems).compactMap { index in
            let item = IndexSet(integer: index)
            let itemTypes = (board.types(forItemSet: item)?.first ?? []).compactMap { UTType($0) }
            guard let type = itemTypes.first(where: { $0.conforms(to: .image) }),
                  let data = board.data(forPasteboardType: type.identifier, inItemSet: item)?.first,
                  let image = UIImage(data: data) else { return nil }
            if type.conforms(to: .png) { return ComposerAttachment(image: image, data: data, mimeType: "image/png") }
            if type.conforms(to: .jpeg) { return ComposerAttachment(image: image, data: data, mimeType: "image/jpeg") }
            return image.pngData().map { ComposerAttachment(image: image, data: $0, mimeType: "image/png") }
        }
        guard pasted.isEmpty else {
            pasted.forEach(addAttachment)
            return
        }
        for image in board.images ?? [] {
            if let png = image.pngData() { addAttachment(ComposerAttachment(image: image, data: png, mimeType: "image/png")) }
        }
    }

    /// A file copied in Files is its bytes on the pasteboard, not a path:
    /// each is copied (off the main thread) under its own name, then attached
    /// as the Files picker attaches a file. The copy goes once it is attached.
    private func pasteFileData(_ providers: [NSItemProvider]) {
        for provider in providers {
            guard let type = provider.registeredTypeIdentifiers.lazy.compactMap({ UTType($0) })
                .first(where: { ComposerTextView.isPastedFileType($0) }) else { continue }
            var name = (provider.suggestedName ?? "").replacingOccurrences(of: "/", with: "-")
            if name.isEmpty || name == "." || name == ".." {
                name = String(localized: "conversation.composer.pastedFile", defaultValue: "Pasted file", bundle: .module)
            }
            if let ext = type.preferredFilenameExtension, (name as NSString).pathExtension.isEmpty { name += ".\(ext)" }
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("ConversationComposerPaste", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let target = folder.appendingPathComponent(name)
            _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                // The provider's file exists only during this call, on its own queue.
                guard let url, (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
                      (try? FileManager.default.copyItem(at: url, to: target)) != nil else { return }
                Task { @MainActor [weak self] in
                    defer { try? FileManager.default.removeItem(at: folder) }
                    guard let traits = self?.traitCollection,
                          let attachment = await ConversationMediaDelegate.composerAttachment(for: target, traits: traits) else { return }
                    self?.addAttachment(attachment)
                }
            }
        }
    }

    func addAttachment(_ attachment: ComposerAttachment) {
        attachments.append(attachment)
        let opening = attachments.count == 1
        if opening {
            // The shelf opens at the field's current top and is revealed as
            // the field grows (Messages pins the previews to the shelf top).
            UIView.performWithoutAnimation {
                attachmentShelf.frame = CGRect(x: 0, y: attachmentShelf.frame.minY, width: fieldGlass.bounds.width, height: 0)
                attachmentShelf.isHidden = false
                attachmentShelf.layoutIfNeeded()
            }
        }
        attachmentShelf.append(id: attachment.id, image: attachment.image, animated: window != nil)
        attachmentShelf.setVideo(id: attachment.id, clock: Self.badgeClock(attachment), preparing: attachment.isPreparing)
        attachmentsChanged(shelfToggled: opening)
    }

    /// A queued attachment changed in place (a video finished preparing): its card takes the new
    /// image and badge where it is. False when it is no longer queued (removed meanwhile).
    @discardableResult
    func replaceAttachment(_ attachment: ComposerAttachment) -> Bool {
        guard let index = attachments.firstIndex(where: { $0.id == attachment.id }) else { return false }
        attachments[index] = attachment
        attachmentShelf.replace(id: attachment.id, image: attachment.image)
        attachmentShelf.setVideo(id: attachment.id, clock: Self.badgeClock(attachment), preparing: attachment.isPreparing)
        attachmentsChanged(shelfToggled: false)
        return true
    }

    /// A video card's length badge: nil for a photo, a document, or a video whose length is not
    /// known yet (a file still being read).
    private static func badgeClock(_ attachment: ComposerAttachment) -> String? {
        guard let video = attachment.video, video.durationMs > 0 else { return nil }
        return video.clock
    }

    /// How far a preparing video is (0...1), drawn on its card.
    func setAttachmentProgress(id: UUID, fraction: Double) {
        attachmentShelf.setProgress(id: id, fraction: fraction)
    }

    // MARK: Videos

    /// Picked videos being read from Photos or made smaller, by card.
    private var videoPreparations: [UUID: Task<Void, Never>] = [:]

    /// Queues a picked video: its card at once (`thumbnail`, or a gray tile, under a progress ring,
    /// with its length when known), then `prepare`'s movie in its place, its first frame on the card.
    /// A refused video leaves with an alert that says why. Removing the card stops the work.
    @discardableResult
    func queueVideo(thumbnail: UIImage?, durationMs: Int,
                    prepare: @escaping @Sendable (_ progress: @escaping @Sendable (Double) -> Void) async throws -> ConversationPendingFile) -> UUID {
        let card = ComposerAttachment.preparingVideo(thumbnail: thumbnail, durationMs: durationMs)
        let id = card.id
        addAttachment(card)
        let progress: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.setAttachmentProgress(id: id, fraction: fraction) }
        }
        videoPreparations[id] = Task { @MainActor [weak self] in
            let result: Result<ConversationPendingFile, any Error>
            do {
                result = .success(try await prepare(progress))
            } catch {
                result = .failure(error)
            }
            self?.videoPrepared(id, result)
        }
        return id
    }

    /// A preparing video's card takes Photos' thumbnail once it is read.
    func setPreparingImage(_ image: UIImage, id: UUID) {
        guard var card = attachments.first(where: { $0.id == id }), card.isPreparing else { return }
        card.image = image
        replaceAttachment(card)
    }

    private func videoPrepared(_ id: UUID, _ result: Result<ConversationPendingFile, any Error>) {
        videoPreparations[id] = nil
        guard let card = attachments.first(where: { $0.id == id }), card.isPreparing else { return }
        switch result {
        case let .success(file):
            let poster = file.video?.poster.flatMap { UIImage(data: $0) } ?? card.image
            replaceAttachment(ComposerAttachment(id: id, video: file, poster: poster))
        case let .failure(error):
            removeAttachment(id: id)
            // The Photos drawer drops it from its selection, as for a removed card.
            onRemoveAttachment?(id)
            guard !(error is CancellationError) else { return }
            let host = sequence(first: self as UIResponder, next: \.next).first { $0 is UIViewController } as? UIViewController
            host?.presentVideoRefused(error as? ConversationVideoImport.Failure ?? .unreadable)
        }
    }

    func removeAttachment(id: UUID) {
        videoPreparations.removeValue(forKey: id)?.cancel()
        guard attachments.contains(where: { $0.id == id }) else { return }
        attachments.removeAll { $0.id == id }
        // The last photo leaves at once and the field collapses around it.
        if attachments.isEmpty {
            attachmentShelf.removeAll()
            attachmentShelf.isHidden = true
        } else {
            attachmentShelf.remove(id: id, animated: window != nil)
        }
        attachmentsChanged(shelfToggled: attachments.isEmpty)
    }

    /// Messages swaps the placeholder and the send button at once; the field
    /// grows or collapses on the shelf spring when the shelf opens or closes.
    private func attachmentsChanged(shelfToggled: Bool) {
        updateEmojiScale()
        updatePlaceholder()
        updateSendButton(animated: false)
        setNeedsLayout()
        updateHeight(animated: shelfToggled && window != nil)
        delegate?.composerDidChangeAttachments(self)
    }

    func clearAfterSend() {
        videoPreparations.values.forEach { $0.cancel() }
        videoPreparations = [:]
        attachments = []
        attachmentShelf.removeAll()
        attachmentShelf.isHidden = true
        textView.text = ""
        mentionController.reset()
        textView.resetFormatting()
        hideTextEffects()
        updateEmojiScale()
        linkPreview.reset()
        updatePlaceholder()
        // Messages swaps send for the mic in the send frame; the flying
        // bubble starts translucent over the cleared field.
        updateSendButton(animated: false)
        let previous = fieldHeight
        let width = max(1, fieldGlass.bounds.width - fieldTextInset - sendSize.width - 10)
        _ = width
        fieldHeight = ConversationTheme.composerMinHeight + sendLaterHeight
        textOverflows = false
        guard previous != fieldHeight else {
            delegate?.composerDidChangeText(self)
            return
        }
        // Collapse on ChatKit's entry-view spring, logged on iOS 26.5 and
        // 27.0 (mass 2, stiffness 447, damping 49: response 0.4203 s,
        // bounce 0.1806).
        UIView.animateUnlessReduceMotion(springDuration: 0.4203, bounce: 0.1806, options: [.beginFromCurrentState]) {
            self.layoutSubviews()
            self.delegate?.composerDidChangeHeight(self)
        }
        delegate?.composerDidChangeText(self)
    }

    /// Field frame in `view`'s coordinates (for the send animation).
    func fieldFrame(in view: UIView) -> CGRect {
        fieldGlass.convert(fieldGlass.bounds, to: view)
    }

    func textFrame(in view: UIView) -> CGRect {
        textView.convert(textView.bounds, to: view)
    }
}

/// Return inserts a newline (Messages sends only from the button).
/// Lines after the first step by the font's line height plus its leading,
/// as TextKit 2 lays them out in Messages' field: the tight-leading body
/// font is 20.29 pt with -0.29 pt leading, so the field grows 20 pt a line.
/// TextKit 1 (which the effect overlay needs) drops a negative leading, so
/// each later line fragment moves up by it here; the first line, and so the
/// one-line field and its text, stay as they are.
final class ComposerLinePitch: NSObject, NSLayoutManagerDelegate {
    func layoutManager(
        _ layoutManager: NSLayoutManager,
        shouldSetLineFragmentRect lineFragmentRect: UnsafeMutablePointer<CGRect>,
        lineFragmentUsedRect: UnsafeMutablePointer<CGRect>,
        baselineOffset: UnsafeMutablePointer<CGFloat>,
        in textContainer: NSTextContainer,
        forGlyphRange glyphRange: NSRange
    ) -> Bool {
        guard glyphRange.location > 0, let storage = layoutManager.textStorage, storage.length > 0 else { return false }
        let index = min(layoutManager.characterIndexForGlyph(at: glyphRange.location), storage.length - 1)
        guard let font = storage.attribute(.font, at: index, effectiveRange: nil) as? UIFont, font.leading < 0 else { return false }
        // The leading comes off above the line, as TextKit 2 places it:
        // baselines 20 pt apart from the first line on.
        lineFragmentRect.pointee.origin.y += font.leading
        lineFragmentUsedRect.pointee.origin.y += font.leading
        return true
    }
}

final class ComposerTextView: ComposerScrollingTextView {
    /// The layout manager's delegate (it holds it weakly).
    let linePitch = ComposerLinePitch()

    /// Gets the first chance at Delete (a mention deletes as one token).
    var deleteBackwardHandler: (() -> Bool)?

    override func deleteBackward() {
        if deleteBackwardHandler?() == true { return }
        super.deleteBackward()
    }

    /// Plain body attributes; formatting is layered on through the semantic keys.
    var baseTypingAttributes: [NSAttributedString.Key: Any] = [:]
    var onFormattingChanged: (() -> Void)?
    /// Draws non-semantic decorations (mention bold and colors) over the
    /// formatting each time it is re-derived, so both survive every restyle.
    var decorateStorage: ((NSTextStorage) -> Void)?
    let effectLayer = ConversationTextEffectLayer()

    /// A hardware keyboard's Return (no modifier): send. Shift- and Option-Return
    /// insert a line break; while text is being composed (marked text) Return
    /// belongs to the input method.
    var onHardwareReturn: (() -> Void)?

    override var keyCommands: [UIKeyCommand]? {
        var commands: [UIKeyCommand] = [
            UIKeyCommand(input: "b", modifierFlags: .command, action: #selector(toggleBoldface(_:))),
            UIKeyCommand(input: "i", modifierFlags: .command, action: #selector(toggleItalics(_:))),
            UIKeyCommand(input: "u", modifierFlags: .command, action: #selector(toggleUnderline(_:))),
        ]
        if onHardwareReturn != nil {
            commands += [
                UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(hardwareReturn)),
                UIKeyCommand(input: "\r", modifierFlags: .shift, action: #selector(hardwareLineBreak)),
                UIKeyCommand(input: "\r", modifierFlags: .alternate, action: #selector(hardwareLineBreak)),
            ]
        }
        commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return (super.keyCommands ?? []) + commands
    }

    @objc private func hardwareReturn() { onHardwareReturn?() }

    @objc private func hardwareLineBreak() {
        insertText("\n")
        // The edit already measured the draft (`updateHeight`); only a draft past the field scrolls.
        if textOverflows { scrollRangeToVisible(selectedRange) }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(hardwareReturn) || action == #selector(hardwareLineBreak) {
            return isEditable && markedTextRange == nil
        }
        if action == #selector(toggleBoldface(_:)) || action == #selector(toggleItalics(_:)) || action == #selector(toggleUnderline(_:)) {
            return isEditable
        }
        if action == #selector(paste(_:)), pastesAttachments {
            return isEditable
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func toggleBoldface(_ sender: Any?) { toggle(.bold) }
    override func toggleItalics(_ sender: Any?) { toggle(.italic) }
    override func toggleUnderline(_ sender: Any?) { toggle(.underline) }

    /// Scrolling stays on at every height, so the text container is as tall as the text and TextKit
    /// lays out every line whatever the frame is now. With scrolling off, UIKit sized the container
    /// to the frame: a line laid out before the frame grew to hold it did not fit, and it stayed
    /// undrawn (with the caret on it) after the field grew a line (iOS 26, a draft that wrapped under
    /// an attachment). While the text fits, the view is held at its top, so the offset the
    /// keyboard's own caret scroll set in a frame that had not grown yet never shows. No scroll
    /// indicator shows at any height (`ComposerScrollingTextView`).
    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        isScrollEnabled = true
        alwaysBounceVertical = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The text is taller than the view: the part past its edge is scrolled to, never cut.
    var textOverflows: Bool { contentSize.height > bounds.height + 0.5 }

    /// After an edit or a new height: a draft taller than the field (`overflows`) keeps the caret
    /// line in view; one that fits stays at its top.
    func followCaret(overflows: Bool) {
        if overflows {
            scrollRangeToVisible(selectedRange)
        } else {
            pinToTop()
        }
    }

    private func pinToTop() {
        let top = -adjustedContentInset.top
        if contentOffset.y != top { contentOffset.y = top }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let overflows = textOverflows
        if !overflows { pinToTop() }
        // A drag scrolls the draft only when there is more of it: otherwise the drag goes on to the
        // views under the field (the transcript's keyboard drag), as with scrolling off.
        if panGestureRecognizer.isEnabled != overflows { panGestureRecognizer.isEnabled = overflows }
        refreshEffects()
    }

    /// Spoken as the value while empty, as a text field speaks its placeholder.
    var accessibilityPlaceholder: String?

    override var accessibilityValue: String? {
        get { (text ?? "").isEmpty ? accessibilityPlaceholder : super.accessibilityValue }
        set { super.accessibilityValue = newValue }
    }

    /// Takes a pasted image or copied file. A plain text view offers no Paste
    /// for an image; this one does while `acceptsAttachments`. The paste is
    /// the person's own action, so reading the pasteboard asks nothing.
    var onPasteAttachments: (() -> Void)?
    var acceptsAttachments: () -> Bool = { false }

    /// An image or a copied file leads the pasteboard, and the composer takes
    /// one now. Text that came with an image (cells from Numbers, a note with
    /// a picture) still pastes as text. Reading the types asks nothing.
    private var pastesAttachments: Bool {
        guard onPasteAttachments != nil, acceptsAttachments() else { return false }
        let board = UIPasteboard.general
        // An image copied as an image object (Photos, Safari) leads with
        // UIKit's private `com.apple.uikit.image`, not an image type.
        if board.hasImages, !board.hasStrings { return true }
        // The first declared type, past an app's private ones: Files leads with
        // `com.apple.DocumentManager.FINode.File`, then the file's own type.
        guard let first = Self.leadingType(board) else { return board.hasImages }
        if first.conforms(to: .fileURL) { return true }
        if first.conforms(to: .image) { return board.hasImages || Self.isPastedFileType(first) }
        guard !board.hasStrings else { return false }
        return board.contains(pasteboardTypes: [UTType.fileURL.identifier]) || Self.isPastedFileType(first)
    }

    /// A copied file's own type (Files' Copy puts the file's bytes, a PDF or
    /// an archive): declared, and not text, a web link or an app's private format.
    static func leadingType(_ board: UIPasteboard) -> UTType? {
        board.types.lazy.compactMap { UTType($0) }.first(where: \.isDeclared)
    }

    /// The same rule as CmuxMobileDesign's `UIPasteboard.isComposerFileType`
    /// (another package).
    static func isPastedFileType(_ type: UTType) -> Bool {
        guard type.isDeclared, !type.isDynamic else { return false }
        if type.conforms(to: .image) { return true }
        let prose: [UTType] = [.text, .url, .rtfd, .flatRTFD, .webArchive]
        if prose.contains(where: { type.conforms(to: $0) }) { return false }
        return type.conforms(to: .data) || type.conforms(to: .package)
    }

    override func paste(_ sender: Any?) {
        if pastesAttachments, let onPasteAttachments {
            onPasteAttachments()
            return
        }
        super.paste(sender)
        delegate?.textViewDidChange?(self)
    }
}
/// The "+" button: its glyph sits `ComposerBarGeometry.plusGlyphOffsetY`
/// from the circle's center while the button (and its accessibility frame)
/// covers the whole circle.
final class ComposerPlusButton: UIButton {
    override func layoutSubviews() {
        super.layoutSubviews()
        let offset = ComposerBarGeometry.plusGlyphOffsetY(iOS27: ConversationComposerView.isIOS27)
        guard offset != 0, let imageView, imageView.image != nil else { return }
        imageView.center.y = bounds.midY + offset
    }
}
#endif

#if canImport(UIKit)
/// Holds the composer row. The recording field rises above the row (Messages'
/// 68.67 pt capsule over a 40 pt row): its stop, x, play and send must still
/// take touches there, so the host asks its subviews before its own bounds.
final class ComposerHostView: UIView {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if super.point(inside: point, with: event) { return true }
        return subviews.contains { !$0.isHidden && $0.alpha > 0.01 && $0.point(inside: convert(point, to: $0), with: event) }
    }
}

/// Where the views laid over the field's glass rest, before `ComposerGlassFollow` moves them.
struct ComposerOverGlassRest {
    var placeholder: CGRect = .zero
    var mic: CGRect = .zero
    var send: CGPoint = .zero
}

/// How far the glass's grow moves each view laid over it (pt).
struct ComposerOverGlassGrow: Equatable {
    var placeholder: CGVector = .zero
    var mic: CGVector = .zero
    var send: CGVector = .zero

    /// Under a hundredth of a point on every axis: at rest.
    var isZero: Bool {
        [placeholder, mic, send].allSatisfy { abs($0.dx) < 0.01 && abs($0.dy) < 0.01 }
    }

    /// Exactly zero when at rest, so the views land on their resting frames to the bit, not a hair off.
    var snapped: ComposerOverGlassGrow { isZero ? ComposerOverGlassGrow() : self }
}

/// Follows the field glass's own grow under a finger, frame by frame, for the views laid over it.
/// Interactive Liquid Glass animates its content's bounds and position in this process as it stands
/// out under a touch and settles back (iOS 27.2: the text view's leading edge 7.8 pt out); it runs from
/// the touch until `step` says the glass is back at rest, then stops. Nothing runs at rest. At the
/// display's full rate, as the glass's own animation is: it runs only while a finger is down and for
/// 30 frames after.
@MainActor
final class ComposerGlassFollow {
    /// How far each edge of the glass's content shows from its frame (pt; out is negative leading and
    /// top, positive trailing and bottom).
    struct Edges: Equatable {
        var leading: CGFloat, top: CGFloat, trailing: CGFloat, bottom: CGFloat

        init(model: CGRect, shown: CGRect) {
            leading = shown.minX - model.minX
            top = shown.minY - model.minY
            trailing = shown.maxX - model.maxX
            bottom = shown.maxY - model.maxY
        }

        /// Within a hundredth of a point of rest on every side.
        var isZero: Bool { [leading, top, trailing, bottom].allSatisfy { abs($0) < 0.01 } }
    }

    private let step: @MainActor () -> Bool
    private var link: CADisplayLink?
    /// Frames in a row at rest since the finger lifted; it stops after a few, as the glass's settle can
    /// pause on its way back.
    private var quiet = 0
    /// A finger is on the field: the glass may yet grow under it (a held finger sends no new touches).
    private var held = false

    init(step: @escaping @MainActor () -> Bool) {
        self.step = step
    }

    var isRunning: Bool { link != nil }

    /// From a touch on the field (`held` while the finger is down, false as it lifts): follow the glass
    /// while the finger is down and until the glass is back at rest after.
    func start(held: Bool) {
        self.held = held
        quiet = 0
        guard link == nil else { return }
        let link = CADisplayLink(target: Target(self), selector: #selector(Target.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    fileprivate func tick() {
        if step() || held {
            quiet = 0
        } else {
            quiet += 1
            if quiet >= 30 { stop() }
        }
    }

    func stop() {
        link?.invalidate()
        link = nil
        held = false
    }

    /// The display link holds its target: this one holds the follower weakly, so a composer that goes
    /// away mid-press ends the link at its next frame.
    private final class Target: NSObject {
        weak var owner: ComposerGlassFollow?

        init(_ owner: ComposerGlassFollow) {
            self.owner = owner
        }

        @MainActor @objc func tick(_ link: CADisplayLink) {
            guard let owner else {
                link.invalidate()
                return
            }
            owner.tick()
        }
    }
}
#endif
