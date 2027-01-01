import AppKit
import CmuxNextDesign

/// One scope hint of the empty root's foot: the prefix that enters the scope ("@") and its short title ("Tabs").
struct PaletteFooterHint: Equatable {
    let prefix: String
    let title: String
}

/// The foot, as Yab's (yab-palette-spec.md 6), Raycast's action bar: the current page on the left; on the right one
/// pill, 34 pt high and 8 from the card's right and bottom edges, with its buttons touching: the selected row's
/// primary action and ↩ (strong), the row's close command and ⌘W (when it has one), and "Actions" and ⌘K. The pill
/// steps aside while the Actions panel is up, which takes its place. Every part is clickable.
final class PaletteFooterView: NSView {
    var onPrimary: (() -> Void)?
    var onActions: (() -> Void)?
    var onClose: (() -> Void)?
    /// A click on footer segment `index` (`PalettePageSpec.crumbs`).
    var onCrumb: ((Int) -> Void)?
    private var crumbs: [(button: PaletteClickView, label: NSTextField)] = []

    private let pageIcon = NSImageView()
    private let pageLabel = PaletteText.label(PaletteLayout.rowFont, tone: .secondary)
    /// The scope hints, one line drawn in two inks (``hintText``), a size under the rows.
    private let hintsLabel = PaletteText.label(PaletteLayout.headerFont, tone: nil)
    private var hints: [PaletteFooterHint] = []
    private let primaryButton = PaletteClickView()
    private let primaryLabel = PaletteText.label(PaletteLayout.rowFont, tone: nil)
    private let primaryKeys = PaletteKeycapsView()
    private let actionsButton = PaletteClickView()
    private let actionsLabel = PaletteText.label(PaletteLayout.rowFont, tone: nil)
    private let actionsKeys = PaletteKeycapsView()
    private let closeButton = PaletteClickView()
    private let closeLabel = PaletteText.label(PaletteLayout.rowFont, tone: nil)
    private let closeKeys = PaletteKeycapsView()
    /// The pill behind the buttons: Yab's Liquid Glass capsule (`FieldGlass(shape: Capsule())`), on the card's own
    /// glass, with Raycast's lift and rim over it (`fillPill`, Lucas 2026-12-08: "more like liquid glass"; glass on
    /// glass alone read flat on a dark card). Under Reduce Transparency the theme's hover fill with a hairline rim.
    private let glassPill = Glass.makePanel(style: .regular, cornerRadius: PaletteLayout.footPillHeight / 2) // radius-allow: Yab's foot capsule
    private let fillPill = NSView()
    /// The pill's 1 pt rim and its outer hairline, two layers over the lift so the hairline draws on top: Raycast's
    /// rim is two-toned, a bright outer pixel over a softer inner one, which reads as Liquid Glass's edge catching
    /// the light. (A layer's own border would draw over its sublayers and hide the hairline.)
    private let rim = CALayer()
    private let outerRim = CALayer()
    struct ColorKey: Equatable {
        let red, green, blue, alpha: CGFloat
        init(_ c: NSColor) { red = c.redComponent; green = c.greenComponent; blue = c.blueComponent; alpha = c.alphaComponent }
        @MainActor init?(_ c: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance { resolved = c.usingColorSpace(.extendedSRGB) }
            guard let resolved else { return nil }
            self.init(resolved)
        }
    }
    struct ThemeKey: Equatable {
        let opaque: Bool; let hairline, scale: CGFloat
        let primary, secondary, glassTint, hoverFill, separator: ColorKey
    }
    private struct HintsCacheKey: Equatable {
        let hints: [PaletteFooterHint]
        let titleFont: NSFont
        let prefixFont: NSFont
        let gap4: CGFloat
        let gap14: CGFloat
        let secondary: ColorKey
        let tertiary: ColorKey
    }
    private var pill: NSView { ReduceTransparency.shared.isEnabled ? fillPill : glassPill }
    private var menuOpen = false
    private var renderedPageIcon: (symbol: String, size: CGFloat)?
    private var renderedHintsKey: HintsCacheKey?
    private(set) var appliedThemeKey: ThemeKey?
    var resolvePageSymbol: @MainActor (String, CGFloat) -> NSImage? = { PaletteText.symbol($0, size: $1) }
    var buildHintText: @MainActor ([PaletteFooterHint]) -> NSAttributedString = { PaletteFooterView.hintText($0) }
    /// The glass pill's lift, rim and outer hairline: the ink at these alphas. Raycast's foot on a 2x capture
    /// (Lucas 2026-12-08: "more like raycast, with the liquid glass"): the pill 14 levels over the card, its rim 30
    /// and its outer pixel 44; the old 4.5 % and 8 % gave 9 and 18.
    static let pillLift: CGFloat = 0.07
    static let pillRim: CGFloat = 0.14
    static let pillOuterRim: CGFloat = 0.1

    /// How far the pill ends from the foot's right edge: the Actions panel anchors its right edge there.
    static var pillTrailing: CGFloat { PaletteLayout.footInset }

    override init(frame: NSRect) {
        super.init(frame: frame)
        closeKeys.keycaps = ["⌘", "W"]
        closeButton.onClick = { [weak self] in self?.onClose?() }
        closeButton.addSubview(closeLabel)
        closeButton.addSubview(closeKeys)
        closeButton.isHidden = true
        primaryKeys.keycaps = ["↩"]
        actionsKeys.keycaps = ["⌘", "K"]
        actionsLabel.stringValue = PaletteStrings.actions
        glassPill.translatesAutoresizingMaskIntoConstraints = true
        fillPill.wantsLayer = true
        let rimActions: [String: any CAAction] = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "cornerRadius": NSNull(), "cornerCurve": NSNull(),
            "borderColor": NSNull(), "borderWidth": NSNull(), "hidden": NSNull(),
        ]
        rim.actions = rimActions
        outerRim.actions = rimActions
        fillPill.layer?.addSublayer(rim)
        fillPill.layer?.addSublayer(outerRim)
        addSubview(glassPill)
        addSubview(fillPill)
        primaryButton.onClick = { [weak self] in self?.onPrimary?() }
        actionsButton.onClick = { [weak self] in self?.onActions?() }
        primaryButton.addSubview(primaryLabel)
        primaryButton.addSubview(primaryKeys)
        actionsButton.addSubview(actionsLabel)
        actionsButton.addSubview(actionsKeys)
        for button in [primaryButton, closeButton, actionsButton] {
            button.highlightsOnHover = true
            button.setAccessibilityElement(true)
            button.setAccessibilityRole(.button)
        }
        [pageIcon, pageLabel, hintsLabel, closeButton, primaryButton, actionsButton].forEach(addSubview)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// `menuOpen`: the Actions panel is up over the pill, so the pill and its buttons step aside.
    /// `hints`: the empty root's scope hints, drawn in place of `pageTitle`.
    func update(pageTitle: String, pageSymbol: String, primaryTitle: String?, actionsEnabled: Bool, closeTitle: String? = nil,
                crumbs titles: [String] = [], hints: [PaletteFooterHint] = [], menuOpen: Bool = false) {
        if titles != crumbs.map(\.label.stringValue) { setCrumbs(titles) }
        self.menuOpen = menuOpen
        self.hints = titles.isEmpty ? hints : []
        hintsLabel.isHidden = self.hints.isEmpty
        pageLabel.isHidden = !titles.isEmpty || !self.hints.isEmpty
        let closeText = closeTitle ?? ""
        if closeLabel.stringValue != closeText { closeLabel.stringValue = closeText }
        closeButton.isHidden = closeTitle == nil || menuOpen
        let iconSize = Metrics.smallIconSize
        if pageSymbol.isEmpty {
            renderedPageIcon = nil
            if pageIcon.image != nil { pageIcon.image = nil }
        } else if renderedPageIcon?.symbol != pageSymbol || renderedPageIcon?.size != iconSize || pageIcon.image == nil {
            let symbol = resolvePageSymbol(pageSymbol, iconSize)
            pageIcon.image = symbol
            renderedPageIcon = symbol == nil ? nil : (pageSymbol, iconSize)
        }
        let hidePageIcon = pageSymbol.isEmpty
        if pageIcon.isHidden != hidePageIcon { pageIcon.isHidden = hidePageIcon }
        if pageLabel.stringValue != pageTitle { pageLabel.stringValue = pageTitle }
        let primaryText = primaryTitle ?? ""
        if primaryLabel.stringValue != primaryText { primaryLabel.stringValue = primaryText }
        if primaryLabel.lineBreakMode != .byTruncatingMiddle { primaryLabel.lineBreakMode = .byTruncatingMiddle }
        let hidePrimary = primaryTitle == nil || menuOpen
        if primaryButton.isHidden != hidePrimary { primaryButton.isHidden = hidePrimary }
        if actionsButton.isHidden != menuOpen { actionsButton.isHidden = menuOpen }
        let actionsAlpha: CGFloat = actionsEnabled ? 1 : 0.4
        if actionsButton.alphaValue != actionsAlpha { actionsButton.alphaValue = actionsAlpha }
        primaryButton.setAccessibilityLabel(primaryTitle)
        closeButton.setAccessibilityLabel(closeTitle)
        actionsButton.setAccessibilityLabel(PaletteStrings.actions)
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsLayout = true }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); needsLayout = true }

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        let hairline = 1 / max(scale, 1)
        let opaque = ReduceTransparency.shared.isEnabled
        let hideGlass = menuOpen || opaque
        if glassPill.isHidden != hideGlass { glassPill.isHidden = hideGlass }
        if fillPill.isHidden != menuOpen { fillPill.isHidden = menuOpen }
        for keys in [primaryKeys, closeKeys, actionsKeys] where keys.outlined != !opaque { keys.outlined = !opaque }
        performWithTheme {
            let primaryColor = Palette.textPrimary, secondaryColor = Palette.textSecondary
            let glassColor = GlassLevel.chrome.tint(Palette.glassTint)
            let hoverColor = Palette.hoverFill, sepColor = Palette.separator
            let themeKey: ThemeKey? = if let pk = ColorKey(primaryColor, in: effectiveAppearance),
                                         let sk = ColorKey(secondaryColor, in: effectiveAppearance),
                                         let gk = ColorKey(glassColor, in: effectiveAppearance),
                                         let hk = ColorKey(hoverColor, in: effectiveAppearance),
                                         let sp = ColorKey(sepColor, in: effectiveAppearance) {
                ThemeKey(opaque: opaque, hairline: hairline, scale: scale, primary: pk, secondary: sk,
                         glassTint: gk, hoverFill: hk, separator: sp)
            } else { nil }
            if themeKey == nil || appliedThemeKey != themeKey {
                pageIcon.contentTintColor = secondaryColor
                glassPill.tintColor = glassColor
                // Set without implicit animations: the rim layers are not a view's own layers, so a change would
                // fade in over a quarter second each time the palette opens.
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    if opaque {
                        fillPill.layer?.backgroundColor = hoverColor.cgColor
                        rim.borderColor = sepColor.cgColor
                        rim.borderWidth = hairline
                        outerRim.borderWidth = 0
                    } else {
                        // Raycast's foot pill on its dark card: a lift over the glass, a 1 pt rim all round, and a brighter
                        // outer hairline on the rim's outside pixel.
                        fillPill.layer?.backgroundColor = primaryColor.withAlphaComponent(Self.pillLift).cgColor
                        rim.borderColor = primaryColor.withAlphaComponent(Self.pillRim).cgColor
                        rim.borderWidth = 1
                        outerRim.borderColor = primaryColor.withAlphaComponent(Self.pillOuterRim).cgColor
                        outerRim.borderWidth = hairline
                    }
                }
                CATransaction.commit()
                // The primary action is strong (the ink); the others the ink at 0.72, as Yab's foot buttons.
                primaryLabel.textColor = primaryColor
                let muted = primaryColor.withAlphaComponent(0.72)
                closeLabel.textColor = muted
                actionsLabel.textColor = muted
                appliedThemeKey = themeKey
            }
            if !hints.isEmpty {
                // Set only on a change: a text field's value set on every pass asks for another one.
                let font = PaletteLayout.headerFont, prefixFont = PaletteLayout.emphasized(font.pointSize)
                var resolvedSecondary: NSColor?, resolvedTertiary: NSColor?
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    resolvedSecondary = Palette.textSecondary.usingColorSpace(.extendedSRGB)
                    resolvedTertiary = Palette.textTertiary.usingColorSpace(.extendedSRGB)
                }
                let key = resolvedSecondary.flatMap { sec in
                    resolvedTertiary.map { ter in
                        HintsCacheKey(hints: hints, titleFont: font, prefixFont: prefixFont,
                                      gap4: PaletteLayout.length(4), gap14: PaletteLayout.length(14),
                                      secondary: ColorKey(sec), tertiary: ColorKey(ter))
                    }
                }
                if hintsLabel.font != font { hintsLabel.font = font }
                if key == nil || renderedHintsKey != key || hintsLabel.attributedStringValue.length == 0 {
                    let text = buildHintText(hints)
                    if !hintsLabel.attributedStringValue.isEqual(to: text) { hintsLabel.attributedStringValue = text }
                    renderedHintsKey = key
                }
            }
        }
        let padding = PaletteLayout.horizontalPadding
        let midY = bounds.midY
        let iconBox = Metrics.smallIconSize + Metrics.space1 * 2
        place(pageIcon, NSRect(x: padding, y: midY - iconBox / 2, width: iconBox, height: iconBox))
        let pillHeight = PaletteLayout.footPillHeight
        let pillPadding = PaletteLayout.footPillPadding
        let pillRight = bounds.maxX - Self.pillTrailing
        var right = pillRight - pillPadding
        let buttonHeight = max(0, pillHeight - pillPadding * 2)
        if !actionsButton.isHidden {
            right = layoutButton(actionsButton, label: actionsLabel, keys: actionsKeys, right: right, height: buttonHeight)
        }
        if !closeButton.isHidden {
            right = layoutButton(closeButton, label: closeLabel, keys: closeKeys, right: right, height: buttonHeight)
        }
        if !primaryButton.isHidden {
            right = layoutButton(primaryButton, label: primaryLabel, keys: primaryKeys, right: right, height: buttonHeight)
        }
        var leftEnd = bounds.maxX - padding
        if !pill.isHidden {
            let pillLeft = right - pillPadding
            let frame = pixelAligned(NSRect(x: pillLeft, y: midY - pillHeight / 2, width: pillRight - pillLeft, height: pillHeight))
            place(glassPill, frame)
            place(fillPill, frame)
            let pillRadius = frame.height / 2
            // A capsule (radius-allow: Yab's foot pill, concentric with its capsule buttons).
            if glassPill.cornerRadius != pillRadius { glassPill.cornerRadius = pillRadius } // concentric-allow: capsule pill concentric with capsule buttons
            let pillBounds = fillPill.bounds
            let fillRadiusChanged = fillPill.layer?.cornerRadius != pillRadius || fillPill.layer?.cornerCurve != .continuous
            if fillRadiusChanged || rim.frame != pillBounds || rim.cornerRadius != pillRadius || outerRim.frame != pillBounds || outerRim.cornerRadius != pillRadius {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                if fillPill.layer?.cornerRadius != pillRadius { fillPill.layer?.cornerRadius = pillRadius }
                if fillPill.layer?.cornerCurve != .continuous { fillPill.layer?.cornerCurve = .continuous }
                for layer in [rim, outerRim] {
                    if layer.frame != pillBounds { layer.frame = pillBounds }
                    if layer.cornerRadius != pillRadius { layer.cornerRadius = pillRadius }
                    if layer.cornerCurve != .continuous { layer.cornerCurve = .continuous }
                }
                CATransaction.commit()
            }
            leftEnd = pill.frame.minX - Metrics.space4
        }
        let labelX = pageIcon.isHidden ? padding - PaletteText.textInset(pageLabel) : pageIcon.frame.maxX + Metrics.space3
        let height = PaletteText.height(pageLabel)
        place(pageLabel, pixelAligned(NSRect(x: labelX, y: PaletteText.capCenteredY(pageLabel, height: height, midY: midY),
                                             width: max(0, leftEnd - labelX), height: height)))
        if !crumbs.isEmpty { layoutCrumbs(from: labelX, to: leftEnd) }
        if !hints.isEmpty {
            let hintsX = padding - PaletteText.textInset(hintsLabel)
            let hintsHeight = PaletteText.height(hintsLabel)
            place(hintsLabel, pixelAligned(NSRect(x: hintsX, y: PaletteText.capCenteredY(hintsLabel, height: hintsHeight, midY: midY),
                                                  width: max(0, leftEnd - hintsX), height: hintsHeight)))
        }
    }

    private func place(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    /// "@ Tabs  # Workspaces  …" as the foot draws it (Lucas 2026-12-07: "more concise; colours and font sizes"):
    /// each prefix in the medium face and the secondary ink, as a key to type, its title in the regular face and the
    /// tertiary ink, 4 pt apart; 14 pt between hints. Built in `layout` (inside `performWithTheme`), so the inks follow
    /// the theme. theme-scoped: called inside `performWithTheme`.
    static func hintText(_ hints: [PaletteFooterHint]) -> NSAttributedString {
        let titleFont = PaletteLayout.headerFont, prefixFont = PaletteLayout.emphasized(titleFont.pointSize)
        // Each gap rides on a real space, so the line still reads "@ Tabs # Workspaces" to VoiceOver and a copy.
        let space = (" " as NSString).size(withAttributes: [.font: titleFont]).width
        let gap4 = NSAttributedString(string: " ", attributes: [.font: titleFont, .kern: PaletteLayout.length(4) - space])
        let gap14 = NSAttributedString(string: " ", attributes: [.font: titleFont, .kern: PaletteLayout.length(14) - space])
        let prefixAttrs: [NSAttributedString.Key: Any] = [.font: prefixFont, .foregroundColor: Palette.textSecondary]
        let titleAttrs: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: Palette.textTertiary]
        let text = NSMutableAttributedString()
        for (index, hint) in hints.enumerated() {
            if index > 0 { text.append(gap14) }
            text.append(NSAttributedString(string: hint.prefix, attributes: prefixAttrs))
            text.append(gap4)
            text.append(NSAttributedString(string: hint.title, attributes: titleAttrs))
        }
        return text
    }

    private func setCrumbs(_ titles: [String]) {
        crumbs.forEach { $0.button.removeFromSuperview() }
        crumbs = titles.enumerated().map { index, title in
            let button = PaletteClickView()
            let label = PaletteText.label(PaletteLayout.rowFont, tone: index == titles.count - 1 ? .primary : .secondary)
            label.stringValue = index == 0 ? title : "\u{203A} " + title
            button.addSubview(label)
            button.onClick = { [weak self] in self?.onCrumb?(index) }
            button.setAccessibilityRole(.button)
            button.setAccessibilityLabel(title)
            addSubview(button)
            return (button, label)
        }
    }

    /// The segments left to right from `x`; leading ones hide when the
    /// path is wider than `right` (the folder shown stays visible).
    private func layoutCrumbs(from x: CGFloat, to right: CGFloat) {
        let widths = crumbs.map { PaletteText.fittingWidth($0.label) + Metrics.space2 }
        var first = 0
        while first < crumbs.count - 1, widths[first...].reduce(0, +) > right - x { first += 1 }
        var left = x
        let crumbHeight = crumbs.first.map { PaletteText.height($0.label) } ?? 0
        for (index, crumb) in crumbs.enumerated() {
            let hidden = index < first
            if crumb.button.isHidden != hidden { crumb.button.isHidden = hidden }
            guard !hidden else { continue }
            let y = PaletteText.capCenteredY(crumb.label, height: crumbHeight, midY: bounds.midY)
            place(crumb.button, pixelAligned(NSRect(x: left, y: y, width: widths[index], height: crumbHeight)))
            place(crumb.label, crumb.button.bounds)
            left += widths[index]
        }
    }

    /// One pill button ending at `right`, `height` tall on the foot's middle: 14 before its words, 6 from the words
    /// to its plates, 5 after them (7 from the pill's round end for the last button). The label's capitals and the
    /// plates' legends center on the foot's middle, so every button shares one center line at every text size
    /// (#48512). Returns the button's left edge.
    private func layoutButton(_ button: NSView, label: NSTextField, keys: PaletteKeycapsView, right: CGFloat, height: CGFloat) -> CGFloat {
        let midY = bounds.midY
        let inset = PaletteText.textInset(label)
        // A Return label naming a long row truncates rather than pushing the page title out.
        let labelSize = NSSize(width: min(PaletteText.fittingWidth(label), bounds.width * 0.45), height: PaletteText.height(label))
        let keySize = keys.intrinsicContentSize
        let leading = PaletteLayout.footButtonLeading
        let trailing = keySize.width > 0 ? PaletteLayout.footKeysTrailing : PaletteLayout.footButtonTrailing
        let wordsToKeys = keySize.width > 0 ? PaletteLayout.footWordsToKeys : 0
        let textWidth = max(0, labelSize.width - inset * 2)
        let width = leading + textWidth + wordsToKeys + keySize.width + trailing
        place(button, pixelAligned(NSRect(x: right - width, y: midY - height / 2, width: width, height: height)))
        let bottom = button.frame.minY
        let labelY = PaletteText.capCenteredY(label, height: labelSize.height, midY: midY)
        place(label, button.pixelAligned(NSRect(x: leading - inset, y: labelY - bottom, width: labelSize.width, height: labelSize.height)))
        place(keys, button.pixelAligned(NSRect(x: leading + textWidth + wordsToKeys, y: midY - keySize.height / 2 - bottom,
                                               width: keySize.width, height: keySize.height)))
        // The legends center on the foot's middle, not on the snapped frame's (PaletteKeycapsView.legendMidY).
        keys.legendMidY = keys.convert(NSPoint(x: 0, y: midY), from: self).y
        return button.frame.minX
    }
}
