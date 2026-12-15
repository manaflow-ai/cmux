import AppKit
import CmuxAgentCursorKit
import CmuxNextDesign
import QuartzCore

/// Pixel-faithful macOS Tahoe Dark Calculator floating demo window for Beat 3 (`@computer-use`),
/// driven by the shared `AgentCursorKite` (`CmuxAgentCursorKit`) pointer used by Browser Use and
/// desktop Computer Use, with critically damped CoreAnimation glides, comet trail, click ripples,
/// tactile key presses, live readout updates, and synced `mouse-click.wav` SFX. Completely
/// self-contained (zero real OS permissions or real Calculator.app side effects).
@MainActor
final class OnboardingCalculatorDemoController {
    private var window: NSWindow?
    private var cardView: OnboardingCalculatorDemoCardView?
    private var cursorOverlay: CalculatorCursorOverlayView?
    private var runTask: Task<Void, Never>?

    static let cardWidth: CGFloat = 254
    static let cardHeight: CGFloat = 436
    static let padX: CGFloat = 96
    static let padY: CGFloat = 64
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

        let scale = max(win.backingScaleFactor, WindowlessScale.current ?? 2)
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

        // Place & fade in the shared cmux AgentCursorKite pointer on the left edge (gliding in from Agent Chat)
        overlay.place(at: CGPoint(x: 24, y: Self.padY + 158))
        overlay.setCursorOpacity(1, duration: reduced ? 0 : 0.18) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)

        // Calm, human-paced 1,283 × 213 = 273,279: smooth glides that land cleanly before each press,
        // with natural variation between adjacent digits and deliberate beats on operators.
        let steps: [(key: String, display: String, expr: String, op: String?, speed: ClosedRange<Double>, press: ClosedRange<Int>, pause: ClosedRange<Int>)] = [
            ("1", "1",         "",          nil, 0.90...1.05, 58...76,   95...140),
            ("2", "12",        "",          nil, 1.25...1.45, 52...68,   80...120),
            ("8", "128",       "",          nil, 1.05...1.25, 56...74,  110...155),
            ("3", "1,283",     "",          nil, 0.95...1.15, 62...80,  185...245),
            ("×", "1,283×",    "",          "×", 0.88...1.05, 68...88,  210...275),
            ("2", "1,283×2",   "",          nil, 0.95...1.15, 54...70,   80...120),
            ("1", "1,283×21",  "",          nil, 1.25...1.45, 52...68,   95...135),
            ("3", "1,283×213", "",          nil, 1.05...1.25, 62...80,  195...260),
            ("=", "273,279",   "1,283×213", nil, 0.88...1.05, 74...92,  210...260),
        ]

        let animated = !reduced
        for step in steps {
            guard !Task.isCancelled, window === win else { return false }
            let center = Self.keyCenters[step.key] ?? CGPoint(x: Self.padX + 120, y: Self.padY + 260)
            let jitter = animated ? CGPoint(x: .random(in: -4.5...4.5), y: .random(in: -4.5...4.5)) : .zero
            let glideSec = overlay.glide(to: CGPoint(x: center.x + jitter.x, y: center.y + jitter.y), animated: animated, speed: .random(in: step.speed))
            let landDelayMs = animated ? max(110, Int(round(glideSec * 1000))) + Int.random(in: 24...48) : 70
            await OnboardingClock.pause(milliseconds: landDelayMs)
            guard !Task.isCancelled, window === win else { return false }
            card.setKeyState(pressedKeyID: step.key, activeOperatorID: card.activeOperatorID)
            overlay.pulseClick(animated: animated); onClick()
            await OnboardingClock.pause(milliseconds: Int.random(in: step.press))
            guard !Task.isCancelled, window === win else { return false }
            card.setReadout(display: step.display, expression: step.expr)
            card.setKeyState(pressedKeyID: step.key, activeOperatorID: step.op)
            await OnboardingClock.pause(milliseconds: Int.random(in: 36...56))
            guard !Task.isCancelled, window === win else { return false }
            card.setKeyState(pressedKeyID: nil, activeOperatorID: step.op)
            await OnboardingClock.pause(milliseconds: Int.random(in: step.pause))
        }

        guard !Task.isCancelled, window === win else { return false }
        // Glide pointer gracefully off the `=` key and fade out while result stays visible
        let exitPt = CGPoint(
            x: (Self.keyCenters["="]?.x ?? 260) + 28,
            y: (Self.keyCenters["="]?.y ?? 420) - 22
        )
        let exitSec = overlay.glide(to: exitPt, animated: animated, speed: 1.15)
        overlay.setCursorOpacity(0, duration: reduced ? 0 : max(0.24, exitSec)) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        await OnboardingClock.pause(milliseconds: animated ? max(260, Int(round(exitSec * 1000))) : 120)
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
            overlay?.invalidate()
            win.orderOut(nil)
            window = nil
            return
        }
        window = nil
        overlay?.setCursorOpacity(0, duration: 0.14) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        card?.setPresentation(opacity: 0, scale: 0.94, duration: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        Task {
            await OnboardingClock.pause(milliseconds: 190)
            overlay?.invalidate()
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
            let pressed = (id == pressedKeyID)
            entry.view.layer?.backgroundColor = Self.color(for: entry.kind, active: pressed || (entry.kind == .op && id == activeOperatorID)).cgColor
            let b = entry.view.bounds
            // pressed-state: allow simulated macOS Calculator keypad depression in onboarding demo
            entry.view.layer?.transform = pressed ? CATransform3DTranslate(CATransform3DScale(CATransform3DTranslate(CATransform3DIdentity, b.midX, b.midY, 0), 0.92, 0.92, 1), -b.midX, -b.midY, 0) : CATransform3DIdentity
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

/// Hosts the shared `AgentCursorKite` (`CmuxAgentCursorKit`) — the exact same cursor Browser Use
/// and desktop Computer Use render — over the floating Calculator demo card.
@MainActor
private final class CalculatorCursorOverlayView: NSView {
    override var isFlipped: Bool { true }

    private let kite: AgentCursorKite

    init(frame: NSRect, scale: CGFloat) {
        kite = AgentCursorKite(yDown: true, scale: scale)
        super.init(frame: frame)
        wantsLayer = true
        let host = CALayer()
        host.isGeometryFlipped = true
        host.backgroundColor = NSColor.clear.cgColor
        host.contentsScale = scale
        layer = host

        kite.label = "cmux"
        kite.root.opacity = 0
        host.addSublayer(kite.root)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func place(at point: CGPoint) {
        kite.place(at: point)
    }

    func setCursorOpacity(_ opacity: Float, duration: CFTimeInterval) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if duration > 0.001 {
            let anim = CABasicAnimation(keyPath: "opacity") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            anim.fromValue = kite.root.presentation()?.opacity ?? kite.root.opacity
            anim.toValue = opacity
            anim.duration = duration
            anim.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
            kite.root.add(anim, forKey: "calcCursor.opacity")
        }
        kite.root.opacity = opacity
        CATransaction.commit()
    }

    @discardableResult
    func glide(to target: CGPoint, animated: Bool, speed: Double) -> CFTimeInterval {
        kite.glide(to: target, animated: animated, speed: speed)
    }

    func pulseClick(animated: Bool) {
        kite.ripple(button: "left", count: 1, animated: animated, speed: 1.0)
    }

    func invalidate() {
        kite.invalidate()
    }
}
