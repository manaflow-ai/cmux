import AppKit
import CmuxAgentBrands
import CmuxNextDesign

/// One harness on Meet Chief's harness step, as the lab's `.harness-card`: 8 by 10 points of padding, a 10 point
/// radius on the inset fill with a hairline; the harness's mark in a 20 point tile, its name (13, semibold: the type scale's step for the lab's 12.5), a tag
/// (Default), a radio mark at the end, and one line under them (11). The picked one sits on
/// the selection fill with a lit ring. A click picks it.
final class HomeChiefOnboardingHarnessTile: NSView {
    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct AppliedPaintKey: Equatable {
        let bg, border, ringBorder, fill: ColorKey
        let borderWidth, ringWidth: CGFloat
        let isOn, radioHidden: Bool
    }

    private struct DetailHeightKey: Equatable {
        let text: String
        let scale: CGFloat
        let width: CGFloat
    }

    private struct SetupKey: Equatable {
        let state: SetupState?
        let line: String
    }

    let id: String
    private let mark = NSImageView()
    private let markTile = NSView()
    private let title = ChromeLabel(labelWithString: "")
    private let tagLabel = ChromeLabel(labelWithString: "")
    private let tagFill = NSView()
    private let detail = ChromeLabel(wrappingLabelWithString: "")
    /// The harness's setup at the trailing edge, in the radio's place (A Tiles): Ready with a check, Set up with an
    /// info mark, both grey (Lucas 2026-12-09: "less aggressive towards the user"), or a spinner with Installing or
    /// Signing in. Nil shows the radio, as before.
    private let stateLabel = ChromeLabel(labelWithString: "")
    private let stateCheck = NSImageView()
    private let stateSpinner = StatusIndicatorView.spinner()
    private(set) var setupState: SetupState?
    enum SetupState: Equatable { case ready, setUp, installing, signingIn }
    private let radio = CALayer()
    /// The radio's parts: the ring (off), the accent disc that grows over it (on) and the white dot on the disc.
    private let ring = CALayer()
    private let fill = CALayer()
    private let dot = CALayer()
    private var scale: CGFloat = 1
    private var appliedScale: CGFloat?
    private var ink: HomeChiefOnboardingInk?
    private var accent = NSColor.systemBlue
    private var appliedPaintKey: AppliedPaintKey?
    private var appliedSetupKey: SetupKey?
    private var cachedDetailHeight: (key: DetailHeightKey, height: CGFloat)?
    var onPaint: (@MainActor () -> Void)?
    var onMeasureDetailHeight: (@MainActor () -> Void)?
    private var isHovered = false { didSet { if isHovered != oldValue { paint() } } }
    private var tracking: NSTrackingArea?
    var onClick: () -> Void = {}
    var isOn = false {
        didSet {
            guard isOn != oldValue else { return }
            paint()
            setAccessibilityValue(isOn)
            animateRadio()
        }
    }
    var isEnabled = true { didSet { alphaValue = isEnabled ? 1 : 0.5; setAccessibilityEnabled(isEnabled) } }

    static let padX: CGFloat = 10
    static let padY: CGFloat = 8
    static let radius: CGFloat = 10
    static let markSide: CGFloat = 20
    static let markGlyph: CGFloat = 13
    static let radioSide: CGFloat = 14
    static let rowGap: CGFloat = 3
    static let labelInset: CGFloat = 2

    init(id: String, title text: String, detail line: String?, tag tagText: String?) {
        self.id = id
        super.init(frame: .zero)
        wantsLayer = true
        markTile.wantsLayer = true
        mark.imageScaling = .scaleProportionallyDown
        mark.image = Self.markImage(for: id, dark: true)
        title.stringValue = text
        detail.stringValue = line ?? ""
        detail.maximumNumberOfLines = 2
        tagLabel.stringValue = tagText ?? ""
        tagLabel.isHidden = tagText == nil
        tagFill.isHidden = tagLabel.isHidden
        tagFill.wantsLayer = true
        for label in [title, tagLabel, detail, stateLabel] { label.isSelectable = false; label.setAccessibilityElement(false) }
        for view in [markTile, mark, tagFill, tagLabel, title, detail, stateLabel, stateCheck, stateSpinner] as [NSView] { addSubview(view) }
        showSetup(nil, line: line)
        layer?.addSublayer(radio)
        for part in [ring, fill, dot] { radio.addSublayer(part) }
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(text)
        setAccessibilityValue(false)
        applyScale(1)
    }

    required init?(coder: NSCoder) { nil }

    /// The harnesses whose lab mark is in the brand's own colours (Claude's orange, Antigravity's Gemini star);
    /// the others draw in the text colour (`currentColor`).
    private static let colouredMarks: Set<String> = ["claude", "gemini"]
    private static let checkmarkImage = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
    private static let infoCircleImage = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)

    /// The harness's mark, filling its 13 point box as the lab's SVG does: in the brand's colours for `dark` or
    /// light surfaces, or a template the tile tints.
    static func markImage(for id: String, dark: Bool) -> NSImage? {
        let brandID = AgentBrandCatalog.brand(for: id)
        guard let brandID, let spec = AgentBrandCatalog.spec(for: brandID)?.variant(forPointSize: Double(markGlyph)) else {
            return NSImage(systemSymbolName: "sparkle", accessibilityDescription: nil)
        }
        let coloured = colouredMarks.contains(brandID.rawValue)
        let image = NSImage(size: NSSize(width: markGlyph, height: markGlyph), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            AgentBrandRenderer.draw(spec, in: context, rect: rect, style: coloured ? .brand : .mono, dark: dark,
                                    monoColor: CGColor(gray: 0, alpha: 1), flipped: false) // colour-allow: the mono mark's template ink, tinted by the tile
            return true
        }
        image.isTemplate = !coloured
        image.accessibilityDescription = spec.name
        return image
    }

    nonisolated override var isFlipped: Bool { true }

    func applyScale(_ scale: CGFloat) {
        guard appliedScale != scale else { return }
        appliedScale = scale
        self.scale = scale
        layer?.cornerRadius = Self.radius * scale
        markTile.layer?.cornerRadius = 5 * scale
        title.font = .systemFont(ofSize: TypeScale.Base.body * scale, weight: TypeScale.emphasis)
        tagLabel.font = .systemFont(ofSize: TypeScale.Base.caption * scale, weight: TypeScale.regular)
        tagFill.layer?.cornerRadius = 4 * scale
        detail.font = .systemFont(ofSize: TypeScale.Base.caption * scale)
        stateLabel.font = .systemFont(ofSize: TypeScale.Base.caption * scale, weight: TypeScale.regular)
        stateCheck.symbolConfiguration = .init(pointSize: 9.5 * scale, weight: TypeScale.emphasis)
        paint()
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk, accent: NSColor) { // theme-scoped
        self.ink = ink
        self.accent = accent
        markTile.layer?.backgroundColor = ink.insetStrong.cgColor
        mark.image = Self.markImage(for: id, dark: ink.isDark)
        mark.contentTintColor = ink.text
        title.textColor = ink.text
        detail.textColor = ink.secondary
        tagLabel.textColor = ink.secondary
        tagFill.layer?.backgroundColor = ink.insetStrong.cgColor
        paintState()
        paint()
    }

    /// Shows the harness's setup at the trailing edge (nil: the radio) and `line` under its name.
    func showSetup(_ state: SetupState?, line: String?) {
        let nextLine = line ?? ""
        let setupKey = SetupKey(state: state, line: nextLine)
        guard appliedSetupKey != setupKey else { return }
        appliedSetupKey = setupKey
        if detail.stringValue != nextLine { detail.stringValue = nextLine }
        setupState = state
        let nextLabel = switch state {
        case .ready: HomeChiefOnboardingStrings.stateReady
        case .setUp: HomeChiefOnboardingStrings.stateSetUp
        case .installing: HomeChiefOnboardingStrings.stateInstalling
        case .signingIn: HomeChiefOnboardingStrings.stateSigningIn
        case nil: ""
        }
        if stateLabel.stringValue != nextLabel { stateLabel.stringValue = nextLabel }
        if stateLabel.isHidden != (state == nil) { stateLabel.isHidden = state == nil }
        let nextCheck: NSImage? = switch state {
        case .ready: Self.checkmarkImage
        case .setUp: Self.infoCircleImage
        default: nil
        }
        if stateCheck.image !== nextCheck { stateCheck.image = nextCheck }
        stateCheck.isHidden = state != .ready && state != .setUp
        let busy = state == .installing || state == .signingIn
        stateSpinner.spin(busy)
        setAccessibilityValue(state == nil ? isOn : (stateLabel.stringValue as Any))
        paintState()
        paint()
        needsLayout = true
    }

    private func paintState() {
        guard let ink else { return }
        stateLabel.textColor = ink.secondary
        stateCheck.contentTintColor = setupState == .ready ? ink.switchOn : ink.secondary
    }

    private var hairline: CGFloat { 1 / max(1, window?.backingScaleFactor ?? 2) }

    private func paint() {
        guard let ink else { return }
        let bg = isOn ? ink.selection : isHovered ? ink.hover : ink.inset
        let border = isOn ? ink.ring : ink.separator
        let borderWidth = hairline
        let ringWidth = 1.5 * scale
        let radioHidden = setupState != nil
        let key = AppliedPaintKey(
            bg: ColorKey(bg), border: ColorKey(border), ringBorder: ColorKey(ink.tertiary), fill: ColorKey(accent),
            borderWidth: borderWidth, ringWidth: ringWidth, isOn: isOn, radioHidden: radioHidden
        )
        guard appliedPaintKey != key else { return }
        appliedPaintKey = key
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.backgroundColor = bg.cgColor
        layer?.borderColor = border.cgColor
        layer?.borderWidth = borderWidth
        ring.borderWidth = ringWidth
        ring.borderColor = ink.tertiary.cgColor
        fill.backgroundColor = accent.cgColor
        dot.backgroundColor = NSColor.white.cgColor
        // At rest: the disc and its dot whole when on, gone when off (`animateRadio` plays the change).
        radio.isHidden = radioHidden
        let shown = isOn ? CATransform3DIdentity : CATransform3DMakeScale(0.001, 0.001, 1)
        fill.transform = shown
        dot.transform = shown
        dot.opacity = isOn ? 1 : 0
        CATransaction.commit()
        onPaint?()
    }

    private func textHeight(_ label: ChromeLabel, width: CGFloat) -> CGFloat {
        let key = DetailHeightKey(text: label.stringValue, scale: scale, width: width)
        if let cached = cachedDetailHeight, cached.key == key { return cached.height }
        let measured = ceil(label.size(forWidth: width + 2 * Self.labelInset * scale).height)
        cachedDetailHeight = (key, measured)
        onMeasureDetailHeight?()
        return measured
    }

    /// The tile's height when `width` wide.
    func height(for width: CGFloat) -> CGFloat {
        let inner = max(0, width - 2 * Self.padX * scale)
        let top = max(Self.markSide * scale, ceil(title.intrinsicContentSize.height))
        let below = detail.stringValue.isEmpty ? 0 : Self.rowGap * scale + textHeight(detail, width: inner)
        return ceil(2 * Self.padY * scale + top + below)
    }

    private func place(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    override func layout() {
        super.layout()
        let s = scale, x0 = Self.padX * s, inner = max(0, bounds.width - 2 * x0)
        let titleSize = title.intrinsicContentSize
        let top = max(Self.markSide * s, ceil(titleSize.height)), y0 = Self.padY * s
        let side = Self.markSide * s
        place(markTile, CGRect(x: x0, y: y0 + (top - side) / 2, width: side, height: side))
        let glyph = Self.markGlyph * s
        place(mark, CGRect(x: markTile.frame.midX - glyph / 2, y: markTile.frame.midY - glyph / 2, width: glyph, height: glyph))
        let radioSide = Self.radioSide * s, radioX = bounds.width - x0 - radioSide
        let radioFrame = CGRect(x: radioX, y: y0 + (top - radioSide) / 2, width: radioSide, height: radioSide)
        let dotSide = 5 * s, dotBounds = CGRect(x: 0, y: 0, width: dotSide, height: dotSide)
        if radio.frame != radioFrame || radio.cornerRadius != radioSide / 2 || dot.bounds != dotBounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            radio.frame = radioFrame
            radio.cornerRadius = radioSide / 2
            let partBounds = CGRect(x: 0, y: 0, width: radioSide, height: radioSide)
            let center = CGPoint(x: radioSide / 2, y: radioSide / 2)
            for part in [ring, fill] { part.bounds = partBounds; part.position = center; part.cornerRadius = radioSide / 2 }
            dot.bounds = dotBounds; dot.position = center; dot.cornerRadius = dotSide / 2
            CATransaction.commit()
        }
        // The setup state in the radio's place: its text at the trailing edge, a check or spinner before it.
        var accessoryX = radioX
        if !stateLabel.isHidden {
            let size = stateLabel.intrinsicContentSize
            let labelX = bounds.width - x0 - ceil(size.width)
            place(stateLabel, CGRect(x: labelX - Self.labelInset * s, y: y0 + (top - ceil(size.height)) / 2,
                                     width: ceil(size.width) + 2 * Self.labelInset * s, height: ceil(size.height)))
            let glyph = 10 * s, glyphFrame = CGRect(x: labelX - 3 * s - glyph, y: y0 + (top - glyph) / 2, width: glyph, height: glyph)
            place(stateCheck, glyphFrame)
            place(stateSpinner, glyphFrame)
            accessoryX = glyphFrame.minX
        }
        let titleX = markTile.frame.maxX + 7 * s
        let tagSize = tagLabel.isHidden ? .zero : tagLabel.intrinsicContentSize
        // A label's intrinsic width is its text alone; its frame adds the 2 pt padding each side. The tag is the text
        // with the lab's 5 pt each side (`.tag-pill` padding 0 5px).
        let tagWidth = tagLabel.isHidden ? 0 : ceil(tagSize.width) + 10 * s
        let titleWidth = min(ceil(titleSize.width), max(0, accessoryX - 6 * s - titleX - (tagLabel.isHidden ? 0 : tagWidth + 7 * s)))
        place(title, CGRect(x: titleX - Self.labelInset * s, y: y0 + (top - titleSize.height) / 2,
                            width: titleWidth + 2 * Self.labelInset * s, height: ceil(titleSize.height)))
        if !tagLabel.isHidden {
            let tagHeight = 16 * s
            place(tagFill, CGRect(x: title.frame.maxX + 7 * s - Self.labelInset * s, y: y0 + (top - tagHeight) / 2, width: tagWidth, height: tagHeight))
            place(tagLabel, CGRect(x: tagFill.frame.minX + 5 * s - Self.labelInset * s, y: tagFill.frame.midY - ceil(tagSize.height) / 2,
                                   width: ceil(tagSize.width) + 2 * Self.labelInset * s, height: ceil(tagSize.height)))
        }
        if !detail.stringValue.isEmpty {
            let h = textHeight(detail, width: inner)
            place(detail, CGRect(x: x0 - Self.labelInset * s, y: y0 + top + Self.rowGap * s, width: inner + 2 * Self.labelInset * s, height: h))
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        // The harness already on is no new pick: a click on it changes nothing (its model and effort stay).
        guard isEnabled, !isOn, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        // A pick taps the trackpad (Lucas 2026-12-08), as the radio pops.
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        onClick()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        paint()
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onClick()
        return true
    }
}

extension HomeChiefOnboardingHarnessTile {
    /// The pick's motion, from Lucas's reference clip (2026-12-08, read frame by frame at 53 fps): the radio pops to
    /// 112 % and back in 0.23 s while the accent disc grows from its middle with a small overshoot in 0.16 s and its
    /// dot follows 0.05 s later; unpicked, the disc shrinks into its middle in 0.11 s. Under Reduce Motion, or with no
    /// window to show it, the state changes at once.
    private func animateRadio() {
        guard window != nil, Motion.canAnimate(in: self), !Motion.reduceMotion else { return }
        func keyframes(_ layer: CALayer, _ keyPath: String, _ values: [CGFloat], _ times: [NSNumber],
                       _ duration: CFTimeInterval, delay: CFTimeInterval = 0) {
            // Motion has no keyframe API; the guard above keeps this to Motion.canAnimate without Reduce Motion.
            // motion: allow a keyframed pop measured from the reference clip.
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = values
            animation.keyTimes = times
            animation.duration = duration
            // motion: allow the keyframes' ease-out, part of the measured pop above.
            animation.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeOut), count: max(0, values.count - 1))
            if delay > 0 {
                animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
                animation.fillMode = .backwards
            }
            layer.add(animation, forKey: "pick.\(keyPath)")
        }
        keyframes(radio, "transform.scale", [1, 1.12, 1], [0, 0.5, 1], 0.23)
        if isOn {
            keyframes(fill, "transform.scale", [0.001, 1.06, 1], [0, 0.7, 1], 0.16)
            keyframes(dot, "transform.scale", [0.001, 1.15, 1], [0, 0.7, 1], 0.16, delay: 0.05)
        } else {
            keyframes(fill, "transform.scale", [1, 0.001], [0, 1], 0.11)
            keyframes(dot, "transform.scale", [1, 0.001], [0, 1], 0.08)
            keyframes(dot, "opacity", [1, 0], [0, 1], 0.08)
        }
    }
}
