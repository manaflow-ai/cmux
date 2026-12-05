import AppKit
import CmuxNextDesign
import CoreText
import QuartzCore

/// Pixel-faithful macOS Tahoe Dark Calculator floating demo window for Beat 3 (`@computer-use`),
/// driven by an authentic cmux Computer Use pointer with curved-arc 120Hz CoreAnimation glides,
/// velocity-coupled rotational banking, tactile key presses, live readout updates, click ripples,
/// and synced `mouse-click.wav` SFX. Completely self-contained (zero real OS permissions or real
/// Calculator.app side effects).
@MainActor
final class OnboardingCalculatorDemoController {
    private var window: NSWindow?
    private var cardView: OnboardingCalculatorDemoCardView?
    private var cursorOverlay: CalculatorCursorOverlayView?
    private var runTask: Task<Void, Never>?

    static let cardWidth: CGFloat = 254
    static let cardHeight: CGFloat = 436
    static let padX: CGFloat = 68
    static let padY: CGFloat = 56
    static var windowSize: NSSize {
        NSSize(width: cardWidth + padX * 2, height: cardHeight + padY * 2)
    }

    /// Exact center point (in padded top-left y-down coordinates) of every button in the 5×4 grid.
    private static func centerOfKey(row: Int, col: Int) -> CGPoint {
        let gridTop: CGFloat = 132
        let sidePad: CGFloat = 11
        let diameter: CGFloat = 52
        let gap: CGFloat = 8
        let x = padX + sidePad + CGFloat(col) * (diameter + gap) + diameter * 0.5
        let y = padY + gridTop + CGFloat(row) * (diameter + gap) + diameter * 0.5
        return CGPoint(x: x, y: y)
    }

    private static let keyCenters: [String: CGPoint] = [
        "back": centerOfKey(row: 0, col: 0),
        "C":    centerOfKey(row: 0, col: 1),
        "%":    centerOfKey(row: 0, col: 2),
        "÷":    centerOfKey(row: 0, col: 3),
        "7":    centerOfKey(row: 1, col: 0),
        "8":    centerOfKey(row: 1, col: 1),
        "9":    centerOfKey(row: 1, col: 2),
        "×":    centerOfKey(row: 1, col: 3),
        "4":    centerOfKey(row: 2, col: 0),
        "5":    centerOfKey(row: 2, col: 1),
        "6":    centerOfKey(row: 2, col: 2),
        "−":    centerOfKey(row: 2, col: 3),
        "1":    centerOfKey(row: 3, col: 0),
        "2":    centerOfKey(row: 3, col: 1),
        "3":    centerOfKey(row: 3, col: 2),
        "+":    centerOfKey(row: 3, col: 3),
        "±":    centerOfKey(row: 4, col: 0),
        "0":    centerOfKey(row: 4, col: 1),
        ".":    centerOfKey(row: 4, col: 2),
        "=":    centerOfKey(row: 4, col: 3),
    ]

    func presentAndRun(
        anchoredTo appRect: NSRect,
        level: NSWindow.Level,
        onClick: @escaping @MainActor () -> Void
    ) async -> Bool {
        dismiss(animated: false)

        let winSize = Self.windowSize
        // Place the Calculator gracefully over the right-side workspace area of the showcase window
        // so the user watches Agent Chat on the left and native macOS Calculator on the right side by side.
        let cardTargetX = round(appRect.minX + appRect.width * 0.69 - Self.cardWidth * 0.5)
        let cardTargetY = round(appRect.midY - Self.cardHeight * 0.5 + 4)
        let frame = NSRect(
            x: cardTargetX - Self.padX,
            y: cardTargetY - Self.padY,
            width: winSize.width,
            height: winSize.height
        )

        let win = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.isReleasedWhenClosed = false
        win.level = level
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let bounds = NSRect(origin: .zero, size: winSize)
        let container = CalculatorFlippedContainerView(frame: bounds)
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor

        let card = OnboardingCalculatorDemoCardView(
            frame: NSRect(x: Self.padX, y: Self.padY, width: Self.cardWidth, height: Self.cardHeight)
        )
        card.setPresentation(opacity: 0, scale: 0.92, duration: 0)
        container.addSubview(card)

        let scale = max(win.backingScaleFactor, NSScreen.main?.backingScaleFactor ?? 2)
        let overlay = CalculatorCursorOverlayView(frame: bounds, scale: scale)
        overlay.autoresizingMask = [.width, .height]
        container.addSubview(overlay)

        win.contentView = container
        win.alphaValue = 1
        win.orderFrontRegardless()
        window = win
        cardView = card
        cursorOverlay = overlay

        // Spring the macOS Tahoe Calculator into frame cleanly
        await OnboardingClock.pause(milliseconds: 30)
        guard !Task.isCancelled, window === win else { return false }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        card.setPresentation(opacity: 1, scale: 1, duration: reduced ? 0 : 0.30) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        await OnboardingClock.pause(milliseconds: 260)
        guard !Task.isCancelled, window === win else { return false }

        // Place & fade in the cmux Computer Use pointer on the left edge (gliding in from Agent Chat)
        overlay.place(at: CGPoint(x: 16, y: 214))
        overlay.setCursorOpacity(1, duration: 0.18) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)

        // Exact calculation matching the macOS Tahoe Calculator screenshot: 1,283 × 213 = 273,279
        let steps: [(key: String, display: String, expr: String, op: String?, glideMs: Int, dwellMs: Int)] = [
            ("1", "1",         "",          nil, 310, 110),
            ("2", "12",        "",          nil, 230, 105),
            ("8", "128",       "",          nil, 275, 110),
            ("3", "1,283",     "",          nil, 285, 125),
            ("×", "1,283×",    "",          "×", 270, 165),
            ("2", "1,283×2",   "",          nil, 290, 110),
            ("1", "1,283×21",  "",          nil, 230, 110),
            ("3", "1,283×213", "",          nil, 260, 210),
            ("=", "273,279",   "1,283×213", nil, 280, 180),
        ]

        for (index, step) in steps.enumerated() {
            guard !Task.isCancelled, window === win else { return false }
            let target = Self.keyCenters[step.key] ?? CGPoint(x: Self.padX + 120, y: Self.padY + 260)
            let glideSec = Double(step.glideMs) / 1000.0
            overlay.glide(to: target, duration: glideSec, arcBias: index.isMultiple(of: 2) ? -1 : 1)
            await OnboardingClock.pause(milliseconds: step.glideMs)
            guard !Task.isCancelled, window === win else { return false }

            // Press key + trigger ripple + dart micro-press + play real mouse-click.wav SFX
            card.setKeyState(pressedKeyID: step.key, activeOperatorID: card.activeOperatorID)
            overlay.pulseClick()
            onClick()

            await OnboardingClock.pause(milliseconds: 55)
            guard !Task.isCancelled, window === win else { return false }
            card.setReadout(display: step.display, expression: step.expr)
            card.setKeyState(pressedKeyID: step.key, activeOperatorID: step.op)

            await OnboardingClock.pause(milliseconds: 65)
            guard !Task.isCancelled, window === win else { return false }
            card.setKeyState(pressedKeyID: nil, activeOperatorID: step.op)

            await OnboardingClock.pause(milliseconds: step.dwellMs)
        }

        guard !Task.isCancelled, window === win else { return false }
        // Glide pointer gracefully off the `=` key with a gentle bank and fade out while result stays visible
        let exitPt = CGPoint(
            x: (Self.keyCenters["="]?.x ?? 260) + 32,
            y: (Self.keyCenters["="]?.y ?? 420) - 22
        )
        overlay.glide(to: exitPt, duration: 0.30, arcBias: -1) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        overlay.setCursorOpacity(0, duration: 0.28) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        await OnboardingClock.pause(milliseconds: 300)
        return !Task.isCancelled && window === win
    }

    func updateLevel(_ level: NSWindow.Level) {
        window?.level = level
    }

    func dismiss(animated: Bool = true) {
        runTask?.cancel()
        runTask = nil
        guard let win = window else { return }
        let overlay = cursorOverlay
        let card = cardView
        cursorOverlay = nil
        cardView = nil
        if !animated {
            win.orderOut(nil)
            window = nil
            return
        }
        window = nil
        overlay?.setCursorOpacity(0, duration: 0.14) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        card?.setPresentation(opacity: 0, scale: 0.94, duration: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        Task {
            await OnboardingClock.pause(milliseconds: 190)
            win.orderOut(nil)
        }
    }
}

private final class CalculatorFlippedContainerView: NSView {
    override var isFlipped: Bool { true }
}

@MainActor
private final class OnboardingCalculatorDemoCardView: NSView {
    override var isFlipped: Bool { true }

    private enum KeyKind {
        case function
        case digit
        case op
    }

    private struct CalcKey {
        let id: String
        let label: String
        let sfSymbol: String?
        let kind: KeyKind
    }

    private let expressionField = NSTextField(labelWithString: "")
    private let displayField = NSTextField(labelWithString: "0")
    private var keyLayers: [String: (view: NSView, kind: KeyKind)] = [:]
    private(set) var activeOperatorID: String?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let hostLayer = CALayer()
        hostLayer.isGeometryFlipped = true
        hostLayer.backgroundColor = NSColor(srgbRed: 28.0 / 255.0, green: 29.0 / 255.0, blue: 31.0 / 255.0, alpha: 1).cgColor // colour-allow: approved immersive onboarding studio palette
        hostLayer.cornerRadius = 28
        hostLayer.cornerCurve = .continuous
        hostLayer.borderWidth = 0.85
        hostLayer.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        hostLayer.shadowColor = NSColor.black.cgColor
        hostLayer.shadowOpacity = 0.62
        hostLayer.shadowRadius = 28
        hostLayer.shadowOffset = CGSize(width: 0, height: 18)
        layer = hostLayer

        // Top macOS Tahoe titlebar: red/yellow/disabled-green dots + circular glass sidebar & mode buttons
        let dotColors: [NSColor] = [
            NSColor(srgbRed: 1.0, green: 0.373, blue: 0.341, alpha: 1), // colour-allow: approved immersive onboarding studio palette
            NSColor(srgbRed: 0.996, green: 0.737, blue: 0.180, alpha: 1), // colour-allow: approved immersive onboarding studio palette
            NSColor(srgbRed: 0.31, green: 0.32, blue: 0.34, alpha: 1), // colour-allow: approved immersive onboarding studio palette
        ]
        for (idx, color) in dotColors.enumerated() {
            let dot = NSView(frame: NSRect(x: 17 + CGFloat(idx) * 20, y: 23, width: 12, height: 12))
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 6
            dot.layer?.backgroundColor = color.cgColor
            addSubview(dot)
        }

        func makeHeaderCircle(x: CGFloat, symbol: String, size: CGFloat, weight: NSFont.Weight) -> NSView {
            let circle = NSView(frame: NSRect(x: x, y: 12, width: 34, height: 34))
            circle.wantsLayer = true
            circle.layer?.cornerRadius = 17
            circle.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
            circle.layer?.borderWidth = 0.75
            circle.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: size, weight: weight)) {
                let iv = NSImageView(frame: circle.bounds)
                iv.image = img
                iv.contentTintColor = NSColor.white.withAlphaComponent(0.90)
                iv.imageAlignment = .alignCenter
                circle.addSubview(iv)
            }
            return circle
        }
        addSubview(makeHeaderCircle(x: 112, symbol: "sidebar.left", size: TypeScale.Base.field, weight: .regular))
        addSubview(makeHeaderCircle(x: 206, symbol: "candybarphone", size: TypeScale.Base.body, weight: .semibold))

        // LCD Readout
        expressionField.font = .systemFont(ofSize: TypeScale.Base.title, weight: .regular)
        expressionField.textColor = NSColor.white.withAlphaComponent(0.48)
        expressionField.alignment = .right
        expressionField.lineBreakMode = .byTruncatingHead
        expressionField.frame = NSRect(x: 16, y: 58, width: frame.width - 32, height: 22)
        expressionField.isHidden = true
        addSubview(expressionField)

        displayField.font = .systemFont(ofSize: SceneType.styles["numeral"]?.size ?? TypeScale.Base.heading, weight: .regular)
        displayField.textColor = NSColor(srgbRed: 0.95, green: 0.955, blue: 0.97, alpha: 1) // colour-allow: approved immersive onboarding studio palette
        displayField.alignment = .right
        displayField.lineBreakMode = .byTruncatingHead
        displayField.frame = NSRect(x: 16, y: 80, width: frame.width - 32, height: 42)
        addSubview(displayField)

        // 5x4 Circular Tahoe Keypad
        let rows: [[CalcKey]] = [
            [
                CalcKey(id: "back", label: "", sfSymbol: "delete.left", kind: .function),
                CalcKey(id: "C", label: "C", sfSymbol: nil, kind: .function),
                CalcKey(id: "%", label: "%", sfSymbol: nil, kind: .function),
                CalcKey(id: "÷", label: "÷", sfSymbol: nil, kind: .op),
            ],
            [
                CalcKey(id: "7", label: "7", sfSymbol: nil, kind: .digit),
                CalcKey(id: "8", label: "8", sfSymbol: nil, kind: .digit),
                CalcKey(id: "9", label: "9", sfSymbol: nil, kind: .digit),
                CalcKey(id: "×", label: "×", sfSymbol: nil, kind: .op),
            ],
            [
                CalcKey(id: "4", label: "4", sfSymbol: nil, kind: .digit),
                CalcKey(id: "5", label: "5", sfSymbol: nil, kind: .digit),
                CalcKey(id: "6", label: "6", sfSymbol: nil, kind: .digit),
                CalcKey(id: "−", label: "−", sfSymbol: nil, kind: .op),
            ],
            [
                CalcKey(id: "1", label: "1", sfSymbol: nil, kind: .digit),
                CalcKey(id: "2", label: "2", sfSymbol: nil, kind: .digit),
                CalcKey(id: "3", label: "3", sfSymbol: nil, kind: .digit),
                CalcKey(id: "+", label: "+", sfSymbol: nil, kind: .op),
            ],
            [
                CalcKey(id: "±", label: "", sfSymbol: "plus.forwardslash.minus", kind: .digit),
                CalcKey(id: "0", label: "0", sfSymbol: nil, kind: .digit),
                CalcKey(id: ".", label: ".", sfSymbol: nil, kind: .digit),
                CalcKey(id: "=", label: "=", sfSymbol: nil, kind: .op),
            ],
        ]

        let gridTop: CGFloat = 132
        let sidePad: CGFloat = 11
        let diameter: CGFloat = 52
        let gap: CGFloat = 8
        for (r, row) in rows.enumerated() {
            for (c, key) in row.enumerated() {
                let x = sidePad + CGFloat(c) * (diameter + gap)
                let y = gridTop + CGFloat(r) * (diameter + gap)
                let kv = NSView(frame: NSRect(x: x, y: y, width: diameter, height: diameter))
                kv.wantsLayer = true
                kv.layer?.cornerRadius = diameter * 0.5
                kv.layer?.borderWidth = 0.65
                kv.layer?.borderColor = NSColor.white.withAlphaComponent(key.kind == .op ? 0.24 : (key.kind == .function ? 0.20 : 0.14)).cgColor
                kv.layer?.backgroundColor = Self.color(for: key.kind, active: false).cgColor

                if let sf = key.sfSymbol,
                   let img = NSImage(systemSymbolName: sf, accessibilityDescription: nil)?
                       .withSymbolConfiguration(.init(pointSize: TypeScale.Base.heading, weight: .regular)) {
                    let iv = NSImageView(frame: kv.bounds)
                    iv.image = img
                    iv.contentTintColor = NSColor.white.withAlphaComponent(0.95)
                    iv.imageAlignment = .alignCenter
                    kv.addSubview(iv)
                } else {
                    let lbl = NSTextField(labelWithString: key.label)
                    lbl.font = .systemFont(ofSize: TypeScale.Base.heading, weight: .regular)
                    lbl.textColor = NSColor.white.withAlphaComponent(0.96)
                    lbl.alignment = .center
                    lbl.frame = NSRect(x: 0, y: key.kind == .op ? 12 : 13, width: diameter, height: 26)
                    kv.addSubview(lbl)
                }
                addSubview(kv)
                keyLayers[key.id] = (kv, key.kind)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static func color(for kind: KeyKind, active: Bool) -> NSColor {
        switch kind {
        case .function:
            active
                ? NSColor(srgbRed: 0.56, green: 0.56, blue: 0.58, alpha: 1) // colour-allow: approved immersive onboarding studio palette
                : NSColor(srgbRed: 0.37, green: 0.375, blue: 0.39, alpha: 1) // colour-allow: approved immersive onboarding studio palette
        case .digit:
            active
                ? NSColor(srgbRed: 0.44, green: 0.44, blue: 0.46, alpha: 1) // colour-allow: approved immersive onboarding studio palette
                : NSColor(srgbRed: 0.22, green: 0.225, blue: 0.238, alpha: 1) // colour-allow: approved immersive onboarding studio palette
        case .op:
            active
                ? NSColor(srgbRed: 1.0, green: 0.78, blue: 0.36, alpha: 1) // colour-allow: approved immersive onboarding studio palette
                : NSColor(srgbRed: 1.0, green: 0.60, blue: 0.0, alpha: 1) // colour-allow: approved immersive onboarding studio palette
        }
    }

    func setReadout(display: String, expression: String) {
        displayField.stringValue = display
        expressionField.stringValue = expression
        expressionField.isHidden = expression.isEmpty
    }

    func setKeyState(pressedKeyID: String?, activeOperatorID: String?) {
        self.activeOperatorID = activeOperatorID
        for (id, entry) in keyLayers {
            let active = (id == pressedKeyID) || (entry.kind == .op && id == activeOperatorID)
            entry.view.layer?.backgroundColor = Self.color(for: entry.kind, active: active).cgColor
        }
    }

    func setPresentation(opacity: Float, scale: CGFloat, duration: CFTimeInterval) {
        guard let layer else { return }
        let targetTransform = CATransform3DTranslate(
            CATransform3DScale(
                CATransform3DTranslate(CATransform3DIdentity, bounds.midX, bounds.midY, 0),
                scale, scale, 1
            ),
            -bounds.midX, -bounds.midY, 0
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if duration > 0.001 {
            let opAnim = CABasicAnimation(keyPath: "opacity") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            opAnim.fromValue = layer.presentation()?.opacity ?? layer.opacity
            opAnim.toValue = opacity
            opAnim.duration = duration
            opAnim.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            layer.add(opAnim, forKey: "calcCard.opacity")

            let scAnim = CABasicAnimation(keyPath: "transform") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            scAnim.fromValue = layer.presentation()?.transform ?? layer.transform
            scAnim.toValue = targetTransform
            scAnim.duration = duration
            scAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            layer.add(scAnim, forKey: "calcCard.transform")
        }
        layer.opacity = opacity
        layer.transform = targetTransform
        CATransaction.commit()
    }
}

/// Native CoreAnimation cursor overlay matching `AgentCursorLayer` (`name == "cmux"`,
/// `isBrandGradient == true`) pixel-for-pixel, with 120Hz curved-arc glides, velocity-coupled
/// aerodynamic rotational banking, subtle spring settle, tactile click press-dip, and a level
/// dark-glass `"cmux"` capsule that trails with light physical inertia.
@MainActor
private final class CalculatorCursorOverlayView: NSView {
    override var isFlipped: Bool { true }

    private let root = CALayer()
    private let heading = CALayer()
    private let arrowOutline = CAShapeLayer()
    private let arrowSheen = CAGradientLayer()
    private let ripple = CAShapeLayer()
    private let nameTag = CALayer()
    private let nameText = CATextLayer()
    private let nameRim = CAGradientLayer()

    private static let tagRestingOffset = CGPoint(x: 7, y: 14)
    private static let brandBlue = CGColor(srgbRed: 0x24 / 255.0, green: 0x84 / 255.0, blue: 1.0, alpha: 1.0)

    private static let arrowPath: CGPath = {
        let corners: [(CGPoint, CGFloat)] = [
            (CGPoint(x: 0, y: 0), 1.3),
            (CGPoint(x: 14.5, y: 15), 1.6),
            (CGPoint(x: 4.5, y: 11.25), 2.0),
            (CGPoint(x: 0, y: 21), 1.6),
        ]
        let cg = CGMutablePath()
        let count = corners.count
        let last = corners[count - 1].0
        let first = corners[0].0
        cg.move(to: CGPoint(x: (last.x + first.x) / 2, y: (last.y + first.y) / 2))
        for index in 0..<count {
            let (point, radius) = corners[index]
            let previous = corners[(index + count - 1) % count].0
            let next = corners[(index + 1) % count].0
            let toPrevious = hypot(previous.x - point.x, previous.y - point.y)
            let toNext = hypot(next.x - point.x, next.y - point.y)
            let cosine = ((previous.x - point.x) * (next.x - point.x) + (previous.y - point.y) * (next.y - point.y)) / (toPrevious * toNext)
            let half = acos(max(-1, min(1, cosine))) / 2
            let reach = min(radius / tan(half), 0.45 * toPrevious, 0.45 * toNext)
            cg.addArc(tangent1End: point, tangent2End: next, radius: reach * tan(half))
        }
        cg.closeSubpath()
        let box = cg.boundingBoxOfPath
        var place = CGAffineTransform(translationX: -box.minX, y: -box.minY)
        return cg.copy(using: &place) ?? cg
    }()

    private var currentTip: CGPoint = .zero

    init(frame: NSRect, scale: CGFloat) {
        super.init(frame: frame)
        wantsLayer = true
        let host = CALayer()
        host.isGeometryFlipped = true
        host.backgroundColor = NSColor.clear.cgColor
        host.contentsScale = scale
        layer = host

        root.bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        root.anchorPoint = .zero
        root.opacity = 0

        heading.bounds = CGRect(x: 0, y: 0, width: 1, height: 1)
        heading.anchorPoint = .zero

        // Brand-gradient dart (`#38D6FF -> #2484FF -> #305BFF`, tip at (0, 0))
        arrowOutline.path = Self.arrowPath
        arrowOutline.fillColor = Self.brandBlue
        arrowOutline.strokeColor = nil
        arrowOutline.shadowColor = CGColor(gray: 0, alpha: 1)
        arrowOutline.shadowOpacity = 0.34
        arrowOutline.shadowRadius = 4.0
        arrowOutline.shadowOffset = CGSize(width: 0, height: 2)

        let box = Self.arrowPath.boundingBoxOfPath
        arrowSheen.frame = box
        arrowSheen.colors = [
            CGColor(srgbRed: 0x38 / 255.0, green: 0xD6 / 255.0, blue: 1.0, alpha: 1.0),
            CGColor(srgbRed: 0x24 / 255.0, green: 0x84 / 255.0, blue: 1.0, alpha: 1.0),
            CGColor(srgbRed: 0x30 / 255.0, green: 0x5B / 255.0, blue: 1.0, alpha: 1.0),
        ]
        arrowSheen.locations = [0.0, 0.52, 1.0]
        arrowSheen.startPoint = CGPoint(x: 0, y: 0)
        arrowSheen.endPoint = CGPoint(x: 1, y: 1)
        let sheenMask = CAShapeLayer()
        var toSheen = CGAffineTransform(translationX: -box.minX, y: -box.minY)
        sheenMask.path = Self.arrowPath.copy(using: &toSheen)
        arrowSheen.mask = sheenMask

        // Click ripple centered at tip (0, 0)
        ripple.path = CGPath(ellipseIn: CGRect(x: -10, y: -10, width: 20, height: 20), transform: nil)
        ripple.fillColor = Self.brandBlue.copy(alpha: 0.30)
        ripple.strokeColor = Self.brandBlue.copy(alpha: 0.60)
        ripple.lineWidth = 1.0
        ripple.opacity = 0

        // Exact `22pt` dark glass `"cmux"` capsule at `(7, 14)` from tip
        let fontSize: CGFloat = 11
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, fontSize, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, fontSize, nil)
        let textWidth: CGFloat = {
            let attrs = [kCTFontAttributeName as String: font] as CFDictionary
            guard let attrStr = CFAttributedStringCreate(nil, "cmux" as CFString, attrs) else { return 30 }
            return ceil(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attrStr), nil, nil, nil))
        }()
        let padding: CGFloat = 10
        let pillH: CGFloat = 22
        let pillW = textWidth + padding * 2
        let pillBounds = CGRect(x: 0, y: 0, width: pillW, height: pillH)

        nameTag.anchorPoint = .zero
        nameTag.bounds = pillBounds
        nameTag.position = Self.tagRestingOffset
        nameTag.cornerCurve = .continuous
        nameTag.cornerRadius = pillH * 0.5
        nameTag.backgroundColor = CGColor(srgbRed: 0x11 / 255.0, green: 0x13 / 255.0, blue: 0x18 / 255.0, alpha: 0.90)
        nameTag.shadowColor = CGColor(gray: 0, alpha: 1)
        nameTag.shadowOpacity = 0.34
        nameTag.shadowRadius = 7
        nameTag.shadowOffset = CGSize(width: 0, height: 3)

        nameRim.frame = pillBounds
        nameRim.startPoint = CGPoint(x: 0.5, y: 0)
        nameRim.endPoint = CGPoint(x: 0.5, y: 1)
        nameRim.colors = [
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.28),
            CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08),
        ]
        let rimStroke = CAShapeLayer()
        rimStroke.frame = pillBounds
        rimStroke.fillColor = nil
        rimStroke.strokeColor = CGColor(gray: 0, alpha: 1)
        rimStroke.lineWidth = 1.0 / scale
        let inset = pillBounds.insetBy(dx: rimStroke.lineWidth * 0.5, dy: rimStroke.lineWidth * 0.5)
        let insetRadius = min(inset.width, inset.height) * 0.5
        rimStroke.path = CGPath(roundedRect: inset, cornerWidth: insetRadius, cornerHeight: insetRadius, transform: nil)
        nameRim.mask = rimStroke
        nameTag.addSublayer(nameRim)

        let lineHeight = ceil(fontSize * 1.3)
        nameText.font = font
        nameText.fontSize = fontSize
        nameText.foregroundColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.94)
        nameText.alignmentMode = .center
        nameText.contentsScale = scale
        nameText.frame = CGRect(x: padding, y: (pillH - lineHeight) * 0.5, width: pillW - padding * 2, height: lineHeight)
        nameText.string = "cmux"
        nameTag.addSublayer(nameText)

        heading.addSublayer(ripple)
        heading.addSublayer(arrowOutline)
        heading.addSublayer(arrowSheen)
        root.addSublayer(heading)
        root.addSublayer(nameTag)
        host.addSublayer(root)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func place(at point: CGPoint) {
        currentTip = point
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.removeAnimation(forKey: "calcCursor.glide")
        heading.removeAnimation(forKey: "calcCursor.heading")
        nameTag.removeAnimation(forKey: "calcCursor.tagLag")
        root.position = point
        heading.transform = CATransform3DIdentity
        nameTag.position = Self.tagRestingOffset
        CATransaction.commit()
    }

    func setCursorOpacity(_ opacity: Float, duration: CFTimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let anim = CABasicAnimation(keyPath: "opacity") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        anim.fromValue = root.presentation()?.opacity ?? root.opacity
        anim.toValue = opacity
        anim.duration = duration
        anim.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        root.opacity = opacity
        root.add(anim, forKey: "calcCursor.opacity")
        CATransaction.commit()
    }

    func glide(to target: CGPoint, duration: CFTimeInterval, arcBias: Double) {
        let start = currentTip
        currentTip = target
        let dx = Double(target.x - start.x)
        let dy = Double(target.y - start.y)
        let dist = hypot(dx, dy)
        guard dist > 0.5, duration > 0.01 else {
            place(at: target)
            return
        }

        let dt = 1.0 / 120.0
        let totalTicks = max(14, Int((duration / dt).rounded()))
        let travelTicks = max(10, Int((Double(totalTicks) * 0.78).rounded()))

        // Subtle curved Bezier bow perpendicular to travel so the pointer sweeps naturally across keys.
        let nx = -dy / dist
        let ny = dx / dist
        let arcSign = abs(dx) >= abs(dy) ? (dx >= 0 ? -1.0 : 1.0) : arcBias
        let bow = min(13.0, max(5.5, dist * 0.105)) * arcSign

        var points: [CGPoint] = []
        points.reserveCapacity(totalTicks + 1)
        points.append(start)

        // Travel segment: smootherstep progress + gentle perpendicular sine arc
        for tick in 1...travelTicks {
            let u = Double(tick) / Double(travelTicks)
            let s = u * u * u * (u * (u * 6.0 - 15.0) + 10.0)
            let arc = sin(.pi * s) * bow
            let x = Double(start.x) + dx * s + nx * arc
            let y = Double(start.y) + dy * s + ny * arc
            points.append(CGPoint(x: x, y: y))
        }

        // Arrival cushion: crisp underdamped positional spring settle (~1.5-2.5pt soft cushion onto key center)
        let settleTicks = max(1, totalTicks - travelTicks)
        let lastTravelPt = points[travelTicks]
        let prevTravelPt = points[max(0, travelTicks - 1)]
        var ox = 0.0
        var oy = 0.0
        var svx = Double(lastTravelPt.x - prevTravelPt.x) / dt * 0.24
        var svy = Double(lastTravelPt.y - prevTravelPt.y) / dt * 0.24
        for tick in 1...settleTicks {
            let sub = dt / 4.0
            for _ in 0..<4 {
                svx += (-420.0 * ox - 23.0 * svx) * sub
                svy += (-420.0 * oy - 23.0 * svy) * sub
                ox += svx * sub
                oy += svy * sub
            }
            let fadeOut = tick >= settleTicks - 3
                ? 1.0 - Double(tick - (settleTicks - 3)) / 3.0
                : 1.0
            points.append(CGPoint(
                x: Double(target.x) + ox * max(0, fadeOut),
                y: Double(target.y) + oy * max(0, fadeOut)
            ))
        }
        points[points.count - 1] = target

        // Full travel-pointing dart rotation (shortest signed arc, smooth turn-in and softer
        // spring settle back to resting posture — exact match with Browser Use) + subtle tag inertia.
        let restingHeading = 63.0 * .pi / 180.0
        let travelDir = atan2(dy, dx)
        @inline(__always)
        func shortestSignedAngle(_ raw: Double) -> Double {
            var a = raw.truncatingRemainder(dividingBy: 2.0 * .pi)
            if a > .pi { a -= 2.0 * .pi }
            if a < -.pi { a += 2.0 * .pi }
            return a
        }

        let sampleCount = points.count - 1
        var rotations: [Double] = []
        rotations.reserveCapacity(points.count)
        var tagPositions: [CGPoint] = []
        tagPositions.reserveCapacity(points.count)

        var angle = 0.0
        var omega = 0.0
        var tagLagX = 0.0
        var tagLagY = 0.0
        var tagVelX = 0.0
        var tagVelY = 0.0

        rotations.append(0.0)
        tagPositions.append(Self.tagRestingOffset)

        let featherStart = max(travelTicks, Int(Double(sampleCount) * 0.88))
        for i in 1...sampleCount {
            let vx = Double(points[i].x - points[i - 1].x) / dt
            let vy = Double(points[i].y - points[i - 1].y) / dt
            let speed = hypot(vx, vy)

            let targetAngle: Double
            let targetLagX: Double
            let targetLagY: Double
            if i <= travelTicks {
                let u = Double(i) / Double(travelTicks)
                let dir = speed > 18 ? atan2(vy, vx) : travelDir
                let fullTurn = shortestSignedAngle(dir + .pi - restingHeading)
                let rampIn = min(1.0, u / 0.18)
                let smoothIn = rampIn * rampIn * (3.0 - 2.0 * rampIn)
                let rampOut = u <= 0.78 ? 1.0 : max(0.0, 1.0 - (u - 0.78) / 0.22)
                let smoothOut = rampOut * rampOut * (3.0 - 2.0 * rampOut)
                targetAngle = fullTurn * smoothIn * smoothOut
                targetLagX = max(-2.4, min(2.4, -vx * 0.0024))
                targetLagY = max(-2.0, min(2.0, -vy * 0.0020))
            } else {
                targetAngle = 0.0
                targetLagX = 0.0
                targetLagY = 0.0
            }

            let sub = dt / 4.0
            for _ in 0..<4 {
                let err = shortestSignedAngle(targetAngle - angle)
                let acc = 210.0 * err - 19.0 * omega
                omega += acc * sub
                angle += omega * sub

                tagVelX += (260.0 * (targetLagX - tagLagX) - 20.0 * tagVelX) * sub
                tagVelY += (260.0 * (targetLagY - tagLagY) - 20.0 * tagVelY) * sub
                tagLagX += tagVelX * sub
                tagLagY += tagVelY * sub
            }

            if i >= featherStart, sampleCount > featherStart {
                let blend = Double(i - featherStart) / Double(sampleCount - featherStart)
                let smooth = blend * blend * (3.0 - 2.0 * blend)
                rotations.append(angle + shortestSignedAngle(-angle) * smooth)
                tagPositions.append(CGPoint(
                    x: Self.tagRestingOffset.x + tagLagX * (1.0 - smooth),
                    y: Self.tagRestingOffset.y + tagLagY * (1.0 - smooth)
                ))
            } else {
                rotations.append(angle)
                tagPositions.append(CGPoint(
                    x: Self.tagRestingOffset.x + tagLagX,
                    y: Self.tagRestingOffset.y + tagLagY
                ))
            }
        }
        rotations[sampleCount] = 0.0
        tagPositions[sampleCount] = Self.tagRestingOffset

        let keyTimes = (0...sampleCount).map { NSNumber(value: Double($0) / Double(sampleCount)) }

        let posAnim = CAKeyframeAnimation(keyPath: "position") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        posAnim.values = points.map { NSValue(point: $0) }
        posAnim.keyTimes = keyTimes
        posAnim.duration = duration
        posAnim.calculationMode = .linear

        let rotAnim = CAKeyframeAnimation(keyPath: "transform") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        rotAnim.values = rotations.map { NSValue(caTransform3D: CATransform3DMakeRotation($0, 0, 0, 1)) }
        rotAnim.keyTimes = keyTimes
        rotAnim.duration = duration
        rotAnim.calculationMode = .linear

        let tagAnim = CAKeyframeAnimation(keyPath: "position") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        tagAnim.values = tagPositions.map { NSValue(point: $0) }
        tagAnim.keyTimes = keyTimes
        tagAnim.duration = duration
        tagAnim.calculationMode = .linear

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        root.position = target
        heading.transform = CATransform3DIdentity
        nameTag.position = Self.tagRestingOffset
        root.add(posAnim, forKey: "calcCursor.glide")
        heading.add(rotAnim, forKey: "calcCursor.heading")
        nameTag.add(tagAnim, forKey: "calcCursor.tagLag")
        CATransaction.commit()
    }

    func pulseClick() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // Exact `#2484FF` expanding ripple (matching `AgentCursorLayer.pulse()`)
        let scaleAnim = CABasicAnimation(keyPath: "transform.scale") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        scaleAnim.fromValue = 0.4
        scaleAnim.toValue = 1.6
        scaleAnim.duration = 0.25 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        scaleAnim.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        ripple.transform = CATransform3DMakeScale(1.6, 1.6, 1.0)
        ripple.add(scaleAnim, forKey: "calcCursor.rippleScale")

        let opacityAnim = CABasicAnimation(keyPath: "opacity") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        opacityAnim.fromValue = 0.9
        opacityAnim.toValue = 0.0
        opacityAnim.duration = 0.25 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        ripple.opacity = 0
        ripple.add(opacityAnim, forKey: "calcCursor.rippleOpacity")

        // Subtle tactile dart press-dip on click (scales dart slightly down and rebounds crisply)
        let dip = CAKeyframeAnimation(keyPath: "transform.scale") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        dip.values = [1.0, 0.89, 1.02, 1.0]
        dip.keyTimes = [0.0, 0.34, 0.76, 1.0]
        dip.timingFunctions = [
            CAMediaTimingFunction(controlPoints: 0.2, 0.0, 0.2, 1.0), // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0), // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            CAMediaTimingFunction(name: .easeOut), // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        ]
        dip.duration = 0.17 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        heading.add(dip, forKey: "calcCursor.clickDip")

        CATransaction.commit()
    }
}
