import AppKit
import CmuxNextDesign
import CmuxNextHome
import CmuxNextHomeModel
import UniformTypeIdentifiers

/// The Chief's avatar in the settings card: its picture (or text) in a disc;
/// a click opens the menu that changes it. Shows a subtle camera overlay on hover when enabled.
private struct ControlColorKey: Equatable {
    let red: CGFloat
    let green: CGFloat
    let blue: CGFloat
    let alpha: CGFloat

    @MainActor
    init?(_ color: NSColor, in appearance: NSAppearance) {
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = color.usingColorSpace(.extendedSRGB)
        }
        guard let resolved else { return nil }
        red = resolved.redComponent
        green = resolved.greenComponent
        blue = resolved.blueComponent
        alpha = resolved.alphaComponent
    }
}

@MainActor
final class HomeChiefAvatarButton: NSButton {
    private struct MonogramKey: Equatable {
        let text: String
        let light: Bool
    }

    private struct ThemeKey: Equatable {
        let scale: CGFloat
        let bare: Bool
        let showsFill: Bool
        let fill: ControlColorKey?
        let border: ControlColorKey?
        let tint: ControlColorKey
    }

    private let size: CGFloat
    /// An emoji face's size against the disc: picture-sized, as the first-run hero draws it
    /// (`HomeFirstRunHero`, 56 on 72). Leo's screenshot (2026-10-20) had a small 🫡 on a large
    /// grey disc beside the header's full-size one.
    static let emojiScale: CGFloat = 0.78

    /// A picture file dropped on the avatar (one PNG, JPEG, HEIC, GIF or WebP, as Choose Picture… offers).
    var onDropPicture: ((URL) -> Void)?
    private let cameraScrim = NSView()
    private let cameraGlyph = NSImageView()
    private var hover: PointerHover?
    struct ShowKey: Equatable {
        let pictureID: ObjectIdentifier?
        let text: String?
        let isLightAppearance: Bool
    }
    struct LayerState: Equatable {
        let backgroundColor: CGColor?
        let borderWidth: CGFloat
        let borderColor: CGColor?
        let tintColor: CGColor
    }
    private var isHovering = false {
        didSet { if isHovering != oldValue { updateHoverScrim() } }
    }
    private(set) var appliedShowKey: ShowKey?
    private(set) var appliedLayerState: LayerState?
    private var cachedMonogram: (key: MonogramKey, image: NSImage)?
    private var appliedThemeKey: ThemeKey?
    var renderMonogram: @MainActor (String, CGFloat, Bool) -> NSImage? = {
        HomeChiefAvatar.monogramImage($0, side: $1, light: $2)
    }
    var onApplyTheme: (@MainActor () -> Void)?

    init(size: CGFloat) {
        self.size = size
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        registerForDraggedTypes([.fileURL])
        isBordered = false
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyUpOrDown
        wantsLayer = true
        layer?.cornerRadius = size / 2 // radius-allow: Chief's avatar picture is a circle, not a button face
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: size), heightAnchor.constraint(equalToConstant: size)])
        font = Self.monogramFont(for: size)
        setupCameraScrim()
        hover = PointerHover(self) { [weak self] hovering in
            self?.isHovering = hovering
        }
        hover?.isHoverable = { [weak self] in self?.isEnabled == true }
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            hover?.refresh()
            updateHoverScrim()
        }
    }

    override var contentTintColor: NSColor? {
        didSet {
            appliedThemeKey = nil
            appliedLayerState = nil
        }
    }

    private static func monogramFont(for size: CGFloat) -> NSFont {
        Typography.system(size: size <= 44 ? TypeScale.body : TypeScale.heading, weight: TypeScale.emphasis)
    }

    private func setupCameraScrim() {
        cameraScrim.wantsLayer = true
        cameraScrim.layer?.backgroundColor = NSColor(white: 0.05, alpha: 0.58).cgColor  // colour-allow: dark camera scrim over avatar photo in both themes
        cameraScrim.isHidden = true
        cameraScrim.translatesAutoresizingMaskIntoConstraints = false
        cameraGlyph.image = NSImage(systemSymbolName: "camera", accessibilityDescription: nil)
        cameraGlyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: size <= 44 ? 13 : 16, weight: TypeScale.regular)
        cameraGlyph.contentTintColor = NSColor.white  // colour-allow: white camera icon over dark avatar hover scrim
        cameraGlyph.setAccessibilityElement(false)
        cameraGlyph.translatesAutoresizingMaskIntoConstraints = false
        cameraScrim.addSubview(cameraGlyph)
        addSubview(cameraScrim)
        NSLayoutConstraint.activate([
            cameraScrim.leadingAnchor.constraint(equalTo: leadingAnchor),
            cameraScrim.trailingAnchor.constraint(equalTo: trailingAnchor),
            cameraScrim.topAnchor.constraint(equalTo: topAnchor),
            cameraScrim.bottomAnchor.constraint(equalTo: bottomAnchor),
            cameraGlyph.centerXAnchor.constraint(equalTo: cameraScrim.centerXAnchor),
            cameraGlyph.centerYAnchor.constraint(equalTo: cameraScrim.centerYAnchor),
        ])
    }

    private func updateHoverScrim() {
        let hidden = !(isEnabled && isHovering)
        if cameraScrim.isHidden != hidden { cameraScrim.isHidden = hidden }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    /// The one picture file a drag carries; nil for none, several, or another type.
    private func picture(in drag: any NSDraggingInfo) -> URL? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true,
                                                             .urlReadingContentsConformToTypes: HomeChiefFiles.pictureTypes.map(\.identifier)]
        let files = drag.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
        return files.count == 1 ? files[0] : nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let takes = onDropPicture != nil && picture(in: sender) != nil
        highlight(takes)
        return takes ? .copy : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        highlight(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        highlight(false)
        guard let onDropPicture, let file = picture(in: sender) else { return false }
        onDropPicture(file)
        return true
    }

    /// The letters drawn as the header's monogram; nil for a picture or an emoji.
    private(set) var monogram: String?

    /// The picture fills the disc; letters draw as the header's monogram (``HomeChiefAvatar/monogramImage(_:side:light:)``,
    /// one face in the header and here), and an emoji (or any other face that is not letters or digits)
    /// fills the disc itself, with no fill behind it.
    private var isLightAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) != .darkAqua
    }

    func show(picture: NSImage?, text: String?) {
        let showKey = ShowKey(pictureID: picture.map(ObjectIdentifier.init), text: text, isLightAppearance: isLightAppearance)
        guard appliedShowKey != showKey else { return }
        appliedShowKey = showKey
        monogram = picture == nil ? text.flatMap { face in face.isEmpty || !face.allSatisfy { $0.isLetter || $0.isNumber } ? nil : face } : nil
        let nextImage = picture ?? monogramImage()
        if image !== nextImage { image = nextImage }
        let nextPosition: NSControl.ImagePosition = image == nil ? .noImage : .imageOnly
        if imagePosition != nextPosition { imagePosition = nextPosition }
        let nextTitle = image == nil ? (text ?? "") : ""
        if title != nextTitle { title = nextTitle }
        let nextFont = showsEmoji ? Typography.system(size: size * Self.emojiScale, weight: TypeScale.regular)
            : Self.monogramFont(for: size)
        if font != nextFont { font = nextFont }
        applyTheme()
    }

    /// The monogram at the disc's size in this view's appearance; nil without one.
    private func monogramImage() -> NSImage? {
        guard let monogram else { return nil }
        let light = isLightAppearance
        let key = MonogramKey(text: monogram, light: light)
        if let cachedMonogram, cachedMonogram.key == key {
            return cachedMonogram.image
        }
        guard let rendered = renderMonogram(monogram, size, light) else { return nil }
        cachedMonogram = (key, rendered)
        return rendered
    }

    /// Text that is not a monogram (an emoji, a flag, a symbol) and so draws picture-sized.
    var showsEmoji: Bool {
        image == nil && !title.isEmpty && !title.allSatisfy { $0.isLetter || $0.isNumber }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let light = isLightAppearance
        if monogram != nil, appliedShowKey?.isLightAppearance != light {
            let nextImage = monogramImage()
            if image !== nextImage { image = nextImage }
            if let prev = appliedShowKey {
                appliedShowKey = ShowKey(pictureID: prev.pictureID, text: prev.text, isLightAppearance: light)
            }
        }
        applyTheme()
    }

    private func applyTheme() {
        let scale = window?.backingScaleFactor ?? 2
        let bare = showsEmoji || monogram != nil  // the face draws its own disc
        let showsFill = image == nil && !showsEmoji
        performWithTheme {
            let fillColor = showsFill ? Palette.hoverFill : nil
            let borderColor = bare ? nil : Palette.paneBorder
            let tintColor = Palette.textPrimary
            let bw: CGFloat = bare ? 0 : Metrics.lineWidth(1 / scale)
            let bg = fillColor?.cgColor
            let bc = borderColor?.cgColor
            let state = LayerState(backgroundColor: bg, borderWidth: bw, borderColor: bc, tintColor: tintColor.cgColor)
            let fillKey = fillColor.flatMap { ControlColorKey($0, in: effectiveAppearance) }
            let borderKey = borderColor.flatMap { ControlColorKey($0, in: effectiveAppearance) }
            let key: ThemeKey?
            if let tintKey = ControlColorKey(tintColor, in: effectiveAppearance),
               (!showsFill || fillKey != nil),
               (bare || borderKey != nil) {
                key = ThemeKey(
                    scale: scale,
                    bare: bare,
                    showsFill: showsFill,
                    fill: fillKey,
                    border: borderKey,
                    tint: tintKey
                )
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key, appliedLayerState == state { return }
            if layer?.backgroundColor != bg { layer?.backgroundColor = bg }
            if layer?.borderWidth != bw { layer?.borderWidth = bw }
            if layer?.borderColor != bc { layer?.borderColor = bc }
            if contentTintColor != tintColor { contentTintColor = tintColor }
            appliedThemeKey = key
            appliedLayerState = state
            onApplyTheme?()
        }
    }
}

/// A borderless text button drawn as a plain link: the theme's accent (or
/// `ink`), underlined while hovered. Show Traces, Show Memory, Diagnostics.
/// The accent is ``Palette/litGlyph``, never the raw `accent`: a theme that
/// names no accent draws `accent` (its focus ring) at 40% of the text, and
/// Show Traces and Show Memory read as dim grey (Leo's screenshot, 2026-10-20).
@MainActor
final class HomeChiefLinkButton: NSButton {
    private struct TitleRenderKey: Equatable {
        let text: String
        let font: NSFont
        let hovered: Bool
        let color: ControlColorKey
    }

    /// Nil draws the theme's accent, lifted to read at least as well as secondary text.
    var ink: ThemeInk? { didSet { if ink != oldValue || renderedTitleKey == nil { applyTitle() } } }
    var textFont: NSFont = Typography.caption { didSet { if textFont != oldValue || renderedTitleKey == nil { applyTitle() } } }
    private var text = ""
    override var title: String {
        get { text }
        set { linkTitle = newValue }
    }
    override var attributedTitle: NSAttributedString {
        didSet {
            renderedTitleKey = nil
            cachedTitleKey = nil
        }
    }
    /// The link's words; a change redraws it (Connect, Disconnect).
    var linkTitle: String {
        get { text }
        set {
            guard newValue != text || renderedTitleKey == nil else { return }
            text = newValue
            setAccessibilityLabel(newValue)
            applyTitle()
        }
    }
    private var isHovering = false { didSet { if isHovering != oldValue { applyTitle() } } }
    private var tracking: NSTrackingArea?
    private var renderedTitleKey: TitleRenderKey?
    private(set) var cachedTitleKey: (text: String, font: NSFont, color: NSColor, underlined: Bool)?
    var makeAttributedTitle: @MainActor (String, NSFont, NSColor, Bool) -> NSAttributedString = { text, font, color, hovered in
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if hovered { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        return NSAttributedString(string: text, attributes: attributes)
    }

    init(title: String, target: AnyObject? = nil, action: Selector) {
        super.init(frame: .zero)
        text = title
        self.target = target
        self.action = action
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        setAccessibilityLabel(title)
        applyTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeAlways])
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    /// The borderless cell draws its title inset from the frame: the text, not the frame, lines up
    /// with the column's edge.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: Self.titleInset, bottom: 0, right: Self.titleInset) }
    static let titleInset: CGFloat = 2

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTitle()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTitle()
    }

    private func applyTitle() {
        let color = performWithTheme { () -> NSColor in
            switch ink {
            case .primary?: Palette.textPrimary
            case .secondary?: Palette.textSecondary
            case .tertiary?: Palette.textTertiary
            case .danger?: Palette.danger
            case nil: Palette.litGlyph
            }
        }
        let key = ControlColorKey(color, in: effectiveAppearance).map {
            TitleRenderKey(text: text, font: textFont, hovered: isHovering, color: $0)
        }
        if let key, renderedTitleKey == key, attributedTitle.string == text { return }
        let sizeChanged = renderedTitleKey?.text != text || renderedTitleKey?.font != textFont || attributedTitle.string != text
        attributedTitle = makeAttributedTitle(text, textFont, color, isHovering)
        renderedTitleKey = key
        cachedTitleKey = (text, textFont, color, isHovering)
        if sizeChanged { invalidateIntrinsicContentSize() }
    }
}
