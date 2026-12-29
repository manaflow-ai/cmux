public import AppKit
import CmuxNextCompat
import CmuxNextDesign

/// Where the Chief runs, as a small chip (the Chief Teleport playground; the Chief card has no Runs On row since
/// 2026-11-23, and moves run from the command palette's `chief.moveTo` and `chief.moveRollback`): This
/// Mac, cmux Cloud or the host's name, or the running move's step. A click
/// opens the Teleport menu (``ChiefTeleportMenuBuilder``), whose picks run the app's `chief.moveTo`
/// and `chief.moveRollback` through ``ChiefTeleportModel``.
///
/// It follows ``ChiefTeleportModel/location``, ``ChiefTeleportModel/shownPhase`` (a move the home's
/// hold says runs too) and the fork, and reads the home's
/// marker again each time it joins a window. No animation: each change draws in one frame.
@MainActor
public final class ChiefTeleportChip: NSView {
    /// How it draws (``ChiefTeleportChipStyle/plain`` ships).
    public var style: ChiefTeleportChipStyle { didSet { if style != oldValue { applyShape(); show() } } }
    private let model: ChiefTeleportModel
    private let glyph = ThemedImageView()
    private let label = ThemedLabel(labelWithString: "")
    private let chevron = ThemedImageView()
    private let dot = NSView()
    private lazy var menuBuilder = ChiefTeleportMenuBuilder(model: model)
    private var watch: Task<Void, Never>?
    /// What the chip shows now: cmux-home-rules `dock.teleport_chip`, read in ``show()``.
    private var chip = ChiefTeleportChipLook.idle
    private struct SymbolKey: Hashable {
        let name: String
        let scale: Int
        let pointSize: CGFloat
    }
    struct LayoutKey: Equatable {
        let boundsSize: NSSize, chip: ChiefTeleportChipLook, labelSize: NSSize
        let glyphSize: NSSize?, chevronSize: NSSize?
    }
    struct ShowState: Equatable {
        let style: ChiefTeleportChipStyle, chip: ChiefTeleportChipLook, text: String
        let glyphImageID: ObjectIdentifier?, accessibilityLabel: String, accessibilityHelp: String
    }
    struct LayerState: Equatable {
        let backgroundColor: CGColor?, borderWidth: CGFloat, borderColor: CGColor, dotColor: CGColor
    }
    private var cachedSymbols: [SymbolKey: NSImage] = [:]
    private(set) var cachedLabelNaturalSize: (text: String, font: NSFont?, size: NSSize)?
    private(set) var cachedLayoutKey: LayoutKey?
    private(set) var appliedShowState: ShowState?
    private(set) var appliedLayerState: LayerState?
    var resolveSymbol: @MainActor (String, NSImage.SymbolScale, CGFloat) -> NSImage? = ChiefTeleportChip.symbol

    static let height: CGFloat = 20
    private static let dotSize: CGFloat = 6
    private static let gap: CGFloat = 4
    /// The label's own side padding (its frame is wider than its ink by this on each side).
    static let labelInset: CGFloat = 2
    /// docs/cmux-next/ui-guidelines.md: a chevron starts at least this far (LayoutGrid.gap) from the last ink of the text it follows.
    static let textToChevron: CGFloat = LayoutGrid.gap
    /// The gap placed after the label's frame so the ink-to-chevron distance is `textToChevron`.
    static var afterLabel: CGFloat { max(gap, textToChevron - labelInset) }

    /// - Parameters:
    ///   - model: The app's teleport state (or a playground's).
    ///   - style: How it draws.
    public init(model: ChiefTeleportModel, style: ChiefTeleportChipStyle = .plain) {
        self.model = model
        self.style = style
        super.init(frame: NSRect(x: 0, y: 0, width: 80, height: Self.height))
        wantsLayer = true
        applyShape()
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        dot.wantsLayer = true
        dot.layer?.cornerRadius = Self.dotSize / 2
        for view in [glyph, label, chevron, dot] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.popUpButton)
        setAccessibilityIdentifier("cmux.home.chief.teleport")
        show()
        startWatching()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override public var isFlipped: Bool { true }
    override public var wantsUpdateLayer: Bool { true }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            watch?.cancel()
            watch = nil
            return
        }
        if watch == nil { startWatching() }
        model.refresh()
    }

    private func startWatching() {
        // task-owner: this view (cancelled when it leaves its window; it ends at the first change after
        // the view is released); event-driven (Observation).
        watch = Task { [weak self, model] in
            for await _ in ObservationStream({ ChiefTeleportChipShown(location: model.location, phase: model.shownPhase, fork: model.marks.fork?.name,
                                                                      language: DesignSettings.shared.appLanguage, thisMac: ChiefTeleportStrings.thisMac) }) {
                self?.show()
            }
        }
    }

    // MARK: Drawing

    /// Reads the model and draws the chip for it: the rules decide the tone, words, glyph and parts.
    func show() {
        let phase = model.shownPhase
        let current = model.menu().currentTitle
        let status = ChiefTeleportMenuBuilder.statusLine(phase)
        chip = Self.look(phase: phase, location: model.location, style: style, current: current != nil, status: status != nil, fork: model.marks.fork != nil) ?? chip
        let place = Self.placeTitle(model.location, current: current)
        let text = switch chip.text {
        case .status: status ?? place
        case .place: place
        case .withFork: ChiefTeleportStrings.withFork(place)
        }
        let glyphImage = cachedSymbol(chip.symbol, scale: .medium)
        let a11yLabel = ChiefTeleportStrings.label(text)
        let a11yHelp = ChiefTeleportStrings.help
        let showState = ShowState(style: style, chip: chip, text: text, glyphImageID: glyphImage.map(ObjectIdentifier.init),
                                  accessibilityLabel: a11yLabel, accessibilityHelp: a11yHelp)
        guard appliedShowState != showState else { return }
        appliedShowState = showState
        if label.stringValue != text { label.stringValue = text; cachedLabelNaturalSize = nil }
        if label.ink != chip.labelInk.theme { label.ink = chip.labelInk.theme }
        if glyph.image !== glyphImage { glyph.image = glyphImage }
        if glyph.ink != chip.glyphInk.theme { glyph.ink = chip.glyphInk.theme }
        if chevron.ink != chip.chevronInk.theme { chevron.ink = chip.chevronInk.theme }  // a field's arrows read like the pop-ups beside it
        if glyph.isHidden != !chip.showsGlyph { glyph.isHidden = !chip.showsGlyph }
        if label.isHidden != !chip.showsText { label.isHidden = !chip.showsText }
        if chevron.isHidden != !chip.showsChevron { chevron.isHidden = !chip.showsChevron }
        if dot.isHidden != !chip.showsDot { dot.isHidden = !chip.showsDot }
        setAccessibilityLabel(a11yLabel)
        // With its words shown it needs no tooltip (a1315's cut 2); a glyph alone is named by it.
        let tip = chip.tooltip ? text : nil
        if themedToolTip != tip { themedToolTip = tip }
        setAccessibilityHelp(a11yHelp)
        cachedLayoutKey = nil
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
        superview?.needsLayout = true
    }

    /// cmux-home-rules `dock.teleport_chip` for this state (nil when the rules fail: the chip keeps what it drew).
    static func look(phase: ChiefTeleportPhase, location: ChiefLocation, style: ChiefTeleportChipStyle,
                     current: Bool, status: Bool, fork: Bool) -> ChiefTeleportChipLook? {
        struct Request: Encodable {
            let phase: String, location: String, style: String
            let hasCurrentTitle: Bool, hasStatusLine: Bool, hasFork: Bool
        }
        let request = Request(phase: phase.wire, location: location.wire, style: style.wire,
                              hasCurrentTitle: current, hasStatusLine: status, hasFork: fork)
        return dockRule("dock.teleport_chip", request, fallback: ChiefTeleportChipLook?.none)
    }

    override public func updateLayer() {
        performWithTheme {
            let bg = chip.fill.map { $0 == .selection ? Palette.selectionFill : Palette.hoverFill }?.cgColor
            let bw = CGFloat(chip.borderWidth)
            let bc = Palette.separator.cgColor
            let dc = chip.dotInk.color.cgColor
            let state = LayerState(backgroundColor: bg, borderWidth: bw, borderColor: bc, dotColor: dc)
            guard appliedLayerState != state else { return }
            appliedLayerState = state
            if layer?.backgroundColor != bg { layer?.backgroundColor = bg }
            if layer?.borderWidth != bw { layer?.borderWidth = bw }
            if layer?.borderColor != bc { layer?.borderColor = bc }
            if dot.layer?.backgroundColor != dc { dot.layer?.backgroundColor = dc }
        }
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    private var padding: CGFloat { CGFloat(chip.padding) }
    private var chipHeight: CGFloat { chip.fieldShape ? Metrics.controlHeight : Self.height }

    private func measuredLabelNaturalSize() -> NSSize {
        let text = label.stringValue
        let font = label.font
        if let cached = cachedLabelNaturalSize, cached.text == text, cached.font == font { return cached.size }
        let size = label.naturalSize
        cachedLabelNaturalSize = (text, font, size)
        return size
    }

    /// Height, corners, text and chevron for the style: a field is as tall as the pickers beside it.
    private func applyShape() {
        let field = style == .field
        let radius = field ? Metrics.controlCornerRadius : Self.height / 2
        if let layer, layer.cornerRadius != radius { layer.cornerRadius = radius }
        let font = field ? Typography.body : Typography.caption
        if label.font != font { label.font = font; cachedLabelNaturalSize = nil; cachedLayoutKey = nil }
        let chevronImage = field ? cachedSymbol("chevron.up.chevron.down", scale: .medium) : cachedSymbol("chevron.down", scale: .small)
        if chevron.image !== chevronImage { chevron.image = chevronImage; cachedLayoutKey = nil }
    }

    override public var intrinsicContentSize: NSSize {
        var width = padding * 2
        var partCount = 0
        if chip.showsDot { width += Self.dotSize; partCount += 1 }
        if chip.showsGlyph { width += glyph.image?.size.width ?? 0; partCount += 1 }
        if chip.showsText { width += ceil(measuredLabelNaturalSize().width); partCount += 1 }
        if chip.showsChevron { width += chevron.image?.size.width ?? 0; partCount += 1 }
        width += Self.gap * CGFloat(max(partCount - 1, 0))
        if chip.showsText, chip.showsChevron { width += Self.afterLabel - Self.gap }
        return NSSize(width: ceil(width), height: chipHeight)
    }

    override public func layout() {
        super.layout()
        let labelSize = chip.showsText ? measuredLabelNaturalSize() : .zero
        let glyphSize = chip.showsGlyph ? glyph.image?.size : nil
        let chevronSize = chip.showsChevron ? chevron.image?.size : nil
        let key = LayoutKey(boundsSize: bounds.size, chip: chip, labelSize: labelSize, glyphSize: glyphSize, chevronSize: chevronSize)
        guard cachedLayoutKey != key else { return }
        cachedLayoutKey = key
        var x = padding
        let midY = bounds.midY
        func place(_ view: NSView, width: CGFloat, height: CGFloat) {
            let frame = NSRect(x: x, y: (midY - height / 2).rounded(), width: width, height: height)
            if view.frame != frame { view.frame = frame }
            x += width + (view === label && chip.showsChevron ? Self.afterLabel : Self.gap)
        }
        if chip.showsDot { place(dot, width: Self.dotSize, height: Self.dotSize) }
        if let size = glyphSize { place(glyph, width: size.width, height: size.height) }
        if chip.showsText {
            let chevronWidth = chip.showsChevron ? (chevronSize?.width ?? 0) + Self.afterLabel : 0
            place(label, width: max(0, min(ceil(labelSize.width), bounds.width - x - padding - chevronWidth)), height: ceil(labelSize.height))
        }
        if let size = chevronSize {
            if chip.fieldShape { x = bounds.width - padding - size.width }
            place(chevron, width: size.width, height: size.height)
        }
    }

    // MARK: Menu

    override public func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override public func mouseDown(with event: NSEvent) {
        openMenu()
    }

    override public func accessibilityPerformPress() -> Bool {
        openMenu()
        return true
    }

    /// Pops the Teleport menu up under the chip.
    public func openMenu() {
        let menu = menuBuilder.makeMenu()
        menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(for: menu, in: self), in: self)
    }

    /// The menu the chip would open now (the playground and tests read it without popping it up).
    public func makeMenu() -> NSMenu { menuBuilder.makeMenu() }

    // MARK: Words and glyphs

    /// The place's words: the menu's name for it (a host's group name), else the chip's own.
    nonisolated static func placeTitle(_ location: ChiefLocation, current: String?) -> String {
        if let current { return current }
        return switch location {
        case .thisMac: ChiefTeleportStrings.thisMac
        case .cloud: ChiefTeleportStrings.cloud
        case .host(let host): host
        }
    }

    private func cachedSymbol(_ name: String, scale: NSImage.SymbolScale) -> NSImage? {
        let pointSize = TypeScale.caption
        let key = SymbolKey(name: name, scale: scale.rawValue, pointSize: pointSize)
        if let cached = cachedSymbols[key] { return cached }
        guard let image = resolveSymbol(name, scale, pointSize) else { return nil }
        cachedSymbols[key] = image
        return image
    }

    private static func symbol(_ name: String, scale: NSImage.SymbolScale, pointSize: CGFloat) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: TypeScale.regular, scale: scale))
    }
}

/// What the chip follows (one value, so an equal re-read wakes nothing).
private nonisolated struct ChiefTeleportChipShown: Equatable {
    var location: ChiefLocation
    var phase: ChiefTeleportPhase
    var fork: String?
    /// `app.language` and the chip's words in it: the chip draws again in a new language, live (the
    /// words register the strings bundle's language with Observation; the setting, a change before
    /// the launch warm-up adopted the bundle).
    var language: String?
    var thisMac: String
}

/// cmux-home-rules `dock.teleport_chip`'s answer: what the chip shows for a state (the words stay in the String Catalogs).
nonisolated struct ChiefTeleportChipLook: Decodable, Equatable {
    enum Text: String, Decodable { case status, place, withFork }
    enum Ink: String, Decodable {
        case primary, secondary, tertiary, danger
        var theme: ThemeInk {
            switch self {
            case .primary: .primary
            case .secondary: .secondary
            case .tertiary: .tertiary
            case .danger: .danger
            }
        }
        /// theme-scoped, for a layer fill (ThemeInk's own colour is internal to CmuxNextDesign)
        @MainActor var color: NSColor {
            switch self {
            case .primary: Palette.textPrimary
            case .secondary: Palette.textSecondary
            case .tertiary: Palette.textTertiary
            case .danger: Palette.danger
            }
        }
    }
    enum Fill: String, Decodable { case selection, hover }

    var text: Text
    var symbol: String
    var labelInk: Ink
    var glyphInk: Ink
    var chevronInk: Ink
    var showsGlyph: Bool
    var showsText: Bool
    var showsChevron: Bool
    var showsDot: Bool
    var tooltip: Bool
    var fill: Fill?
    var borderWidth: Int
    var dotInk: Ink
    var padding: Int
    var fieldShape: Bool

    /// Before the first answer: nothing drawn yet (``ChiefTeleportChip/show()`` reads the rules in init).
    static let idle = ChiefTeleportChipLook(text: .place, symbol: "laptopcomputer", labelInk: .secondary, glyphInk: .secondary,
                                            chevronInk: .tertiary, showsGlyph: true, showsText: true, showsChevron: true,
                                            showsDot: false, tooltip: false, fill: nil, borderWidth: 0, dotInk: .tertiary,
                                            padding: 2, fieldShape: false)
}

private extension ChiefTeleportPhase {
    var wire: String {
        switch self {
        case .idle: "idle"
        case .checking: "checking"
        case .moving: "moving"
        case .verifying: "verifying"
        case .done: "done"
        case .failed: "failed"
        case .rollingBack: "rollingBack"
        case .rolledBack: "rolledBack"
        }
    }
}

private extension ChiefLocation {
    var wire: String {
        switch self {
        case .thisMac: "thisMac"
        case .cloud: "cloud"
        case .host: "host"
        }
    }
}

private extension ChiefTeleportChipStyle {
    var wire: String {
        switch self {
        case .plain: "plain"
        case .capsule: "capsule"
        case .outline: "outline"
        case .dot: "dot"
        case .iconOnly: "iconOnly"
        case .awayBadge: "awayBadge"
        case .field: "field"
        }
    }
}
