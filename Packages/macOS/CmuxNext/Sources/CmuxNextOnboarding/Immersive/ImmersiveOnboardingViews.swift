public import AppKit
import CmuxNextDesign
import CmuxNextWakeups
import CoreImage
import CoreImage.CIFilterBuiltins
import QuartzCore

// MARK: - Shared Splash Opening Terminal Window + 240ms Ease-Out Launch Curtain

/// Crisp Retina native AppKit compact cmux terminal window matching `.imm-bb-intro-terminal`
/// in `SplashBezelBounceStage.tsx` to 0.0 px (rounded `#0f1116` frame, traffic lights, `>_ ~` tab
/// pill, and blinking `~ % ▌` shell prompt). Used identically by `ImmersiveLaunchCurtain` and
/// `ImmersiveBackdropContainerView` so frame 1 of the curtain shows the terminal window immediately
/// (no dead black screen, no stray top logo) and hands off invisibly into live `cmux welcome` typing.
/// Top-down (`isFlipped = true`) CoreGraphics text + chrome renderer inside `SplashOpeningTerminalView`.
/// Uses the exact macOS `ui-monospace` (`SF Mono`) and `system-ui` (`SF Pro`) fonts with the exact
/// per-element font-smoothing mode WebKit uses (`shouldSmoothFonts = false` for `-webkit-font-smoothing:
/// antialiased` HTML pill text, `shouldSmoothFonts = true` for HTML5 `<canvas>` prompt glyphs) so
/// font weight, glyph shape, and sRGB color match `.imm-bb-intro-terminal` identically on handoff.
final class SplashOpeningTerminalContentView: NSView {
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    private static let cardBg = NSColor(srgbRed: 15.0 / 255.0, green: 17.0 / 255.0, blue: 22.0 / 255.0, alpha: 1).cgColor // colour-allow: approved immersive onboarding studio palette
    private static let topRimColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22).cgColor // colour-allow: approved immersive onboarding studio palette
    private static let dotColors: [CGColor] = [
        NSColor(srgbRed: 1.0, green: 95.0 / 255.0, blue: 87.0 / 255.0, alpha: 1).cgColor, // colour-allow: approved immersive onboarding studio palette
        NSColor(srgbRed: 254.0 / 255.0, green: 188.0 / 255.0, blue: 46.0 / 255.0, alpha: 1).cgColor, // colour-allow: approved immersive onboarding studio palette
        NSColor(srgbRed: 40.0 / 255.0, green: 200.0 / 255.0, blue: 64.0 / 255.0, alpha: 1).cgColor, // colour-allow: approved immersive onboarding studio palette
    ]
    private static let pillRect = CGRect(x: 79, y: 6, width: 186, height: 30)
    private static let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 8.5, cornerHeight: 8.5, transform: nil)
    private static let pillStrokePath = CGPath(roundedRect: pillRect.insetBy(dx: 0.25, dy: 0.25), cornerWidth: 8.25, cornerHeight: 8.25, transform: nil)
    private static let pillFillColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.068).cgColor // colour-allow: approved immersive onboarding studio palette
    private static let pillStrokeColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.055).cgColor // colour-allow: approved immersive onboarding studio palette
    private static let plusStrokeColor = NSColor(srgbRed: 232.0 / 255.0, green: 236.0 / 255.0, blue: 245.0 / 255.0, alpha: 0.52).cgColor // colour-allow: approved immersive onboarding studio palette
    private static let innerRimColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.11).cgColor // colour-allow: approved immersive onboarding studio palette
    // The page's weights are the font's own axis values: 600 for the glyph, 500 for the label.
    private static let glyphAttr: NSAttributedString = {
        let font = NSFont.monospacedSystemFont(ofSize: TypeScale.Base.caption, weight: TypeScale.regular).withPageWeight(600)
        let color = NSColor(srgbRed: 232.0 / 255.0, green: 236.0 / 255.0, blue: 245.0 / 255.0, alpha: 0.56) // colour-allow: approved immersive onboarding studio palette
        return NSAttributedString(string: ">_", attributes: [.font: font, .foregroundColor: color])
    }()
    private static let glyphSize = glyphAttr.size()
    private static let labelAttr: NSAttributedString = {
        let font = NSFont.systemFont(ofSize: TypeScale.Base.body, weight: TypeScale.regular).withPageWeight(500)
        let color = NSColor(srgbRed: 232.0 / 255.0, green: 236.0 / 255.0, blue: 245.0 / 255.0, alpha: 0.78) // colour-allow: approved immersive onboarding studio palette
        return NSAttributedString(string: "~", attributes: [.font: font, .foregroundColor: color])
    }()
    private static let labelSize = labelAttr.size()
    private(set) var cachedBoundsPaths: (bounds: CGRect, card: CGPath, rim: CGPath)?

    private func boundsPaths(for rect: CGRect) -> (card: CGPath, rim: CGPath) {
        if let cached = cachedBoundsPaths, cached.bounds == rect { return (cached.card, cached.rim) }
        let cardR = min(15, min(rect.width, rect.height) / 2)
        let card = CGPath(roundedRect: rect, cornerWidth: cardR, cornerHeight: cardR, transform: nil)
        let rimRect = rect.insetBy(dx: 0.25, dy: 0.25)
        let rimR = max(0, min(14.75, min(rimRect.width, rimRect.height) / 2))
        let rim = CGPath(roundedRect: rimRect, cornerWidth: rimR, cornerHeight: rimR, transform: nil)
        cachedBoundsPaths = (rect, card, rim)
        return (card, rim)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let w = bounds.width, h = bounds.height
        guard w > 10, h > 10 else { return }
        let paths = boundsPaths(for: bounds)

        ctx.saveGState()
        // Clip to exact circular 15pt CSS `border-radius`, fill `#0f1116` + top 1px rim in sRGB.
        ctx.addPath(paths.card); ctx.clip()
        ctx.setFillColor(Self.cardBg); ctx.fill(bounds)
        ctx.setFillColor(Self.topRimColor); ctx.fill(CGRect(x: 0, y: 0, width: w, height: 1.0))

        // Traffic lights: 12x12 at (15, 15) gap 8.
        let barH: CGFloat = 42, dotSize: CGFloat = 12, dotLeft: CGFloat = 15, dotTop: CGFloat = 15, dotGap: CGFloat = 8
        for (idx, color) in Self.dotColors.enumerated() {
            ctx.setFillColor(color)
            ctx.fillEllipse(in: CGRect(x: dotLeft + CGFloat(idx) * (dotSize + dotGap), y: dotTop, width: dotSize, height: dotSize))
        }

        // Tab pill: 186x30 at left 79, vertically centered in 42px bar, circular r=8.5.
        ctx.setFillColor(Self.pillFillColor); ctx.addPath(Self.pillPath); ctx.fillPath()
        ctx.setStrokeColor(Self.pillStrokeColor); ctx.setLineWidth(0.5); ctx.addPath(Self.pillStrokePath); ctx.strokePath()

        // Tab pill text (`>_` and `~`): `-webkit-font-smoothing: antialiased` -> `shouldSmoothFonts = false`.
        ctx.saveGState()
        ctx.setAllowsAntialiasing(true); ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(ProcessFontSmoothing.chrome.smoothsStems)
        ctx.setShouldSmoothFonts(ProcessFontSmoothing.chrome.smoothsStems)
        let glyphX = Self.pillRect.minX + 11.5
        Self.glyphAttr.draw(at: NSPoint(x: glyphX, y: barH * 0.5 - Self.glyphSize.height * 0.5 + 0.5))
        let labelX = glyphX + Self.glyphSize.width + 7.0
        Self.labelAttr.draw(at: NSPoint(x: labelX, y: barH * 0.5 - Self.labelSize.height * 0.5))
        ctx.restoreGState()

        // Vector `+` matching `<svg width="13" height="13" viewBox="0 0 14 14">` in `.imm-bb-intro-term-plus`.
        let plusCenterX: CGFloat = Self.pillRect.maxX + 8 + 2 + 12 + 0.5, plusCenterY: CGFloat = barH * 0.5 + 0.5
        let plusArm: CGFloat = 4.75 * (13.0 / 14.0)
        ctx.setStrokeColor(Self.plusStrokeColor); ctx.setLineWidth(1.35 * (13.0 / 14.0)); ctx.setLineCap(.round)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: plusCenterX, y: plusCenterY - plusArm))
        ctx.addLine(to: CGPoint(x: plusCenterX, y: plusCenterY + plusArm))
        ctx.move(to: CGPoint(x: plusCenterX - plusArm, y: plusCenterY))
        ctx.addLine(to: CGPoint(x: plusCenterX + plusArm, y: plusCenterY))
        ctx.strokePath()

        // Inner 0.5px rim matching `.imm-bb-window-rim` (`inset 0 0 0 0.5px rgba(255,255,255,0.11)`).
        ctx.setStrokeColor(Self.innerRimColor); ctx.setLineWidth(0.5); ctx.addPath(paths.rim); ctx.strokePath()
        ctx.restoreGState()
    }
}

final class SplashOpeningTerminalView: NSView {
    private let optScale: CGFloat
    private let wakeView = SplashOpeningWakeView()
    private let glowLayer = CALayer()
    private let nearShadowLayer = CALayer()
    private let farShadowLayer = CALayer()
    let contentView = SplashOpeningTerminalContentView(); private var lastShadowSize: CGSize?

    init(frame: NSRect, opticalScale: CGFloat = 0.64) {
        self.optScale = max(0.35, min(1.0, opticalScale))
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false

        let cardBg = NSColor(srgbRed: 15.0 / 255.0, green: 17.0 / 255.0, blue: 22.0 / 255.0, alpha: 1).cgColor // colour-allow: approved immersive onboarding studio palette

        // Stack all three `.imm-bb-intro-terminal` CSS box-shadows in exact painter order:
        // 1. `0 -4px 44px rgba(64, 128, 240, 0.16)` (bottom-most blue top glow)
        glowLayer.cornerRadius = 15
        glowLayer.cornerCurve = .circular
        glowLayer.backgroundColor = cardBg
        glowLayer.shadowColor = NSColor(srgbRed: 64.0 / 255.0, green: 128.0 / 255.0, blue: 240.0 / 255.0, alpha: 1).cgColor // colour-allow: approved immersive onboarding studio palette
        glowLayer.shadowOpacity = 0.16
        glowLayer.shadowRadius = 22
        glowLayer.shadowOffset = CGSize(width: 0, height: 4)
        layer?.addSublayer(glowLayer)

        // 2. `0 12px 28px rgba(0, 0, 0, 0.58)` (tight close bottom shadow)
        nearShadowLayer.cornerRadius = 15
        nearShadowLayer.cornerCurve = .circular
        nearShadowLayer.backgroundColor = cardBg
        nearShadowLayer.shadowColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1).cgColor // colour-allow: approved immersive onboarding studio palette
        nearShadowLayer.shadowOpacity = 0.58
        nearShadowLayer.shadowRadius = 14
        nearShadowLayer.shadowOffset = CGSize(width: 0, height: -12)
        layer?.addSublayer(nearShadowLayer)

        // 3. `0 32px 84px rgba(0, 0, 0, 0.80)` (wide deep bottom shadow)
        farShadowLayer.cornerRadius = 15
        farShadowLayer.cornerCurve = .circular
        farShadowLayer.backgroundColor = cardBg
        farShadowLayer.shadowColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1).cgColor // colour-allow: approved immersive onboarding studio palette
        farShadowLayer.shadowOpacity = 0.80
        farShadowLayer.shadowRadius = 42
        farShadowLayer.shadowOffset = CGSize(width: 0, height: -32)
        layer?.addSublayer(farShadowLayer)

        contentView.wantsLayer = true
        contentView.layer?.masksToBounds = false
        addSubview(contentView)

        // The prompt line: hidden until `startWake(at:)` plays the intro's first part here.
        addSubview(wakeView)
    }

    /// Plays the intro's first part in this terminal from `beginTime` (``SplashOpeningWakeView/start(at:)``).
    func startWake(at beginTime: CFTimeInterval) {
        wakeView.frame = bounds
        wakeView.start(at: beginTime)
    }

    /// Ends ``startWake(at:)``: the page draws the prompt line from here.
    func stopWake() {
        wakeView.stop()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        if lastShadowSize != bounds.size || glowLayer.shadowPath == nil {
            lastShadowSize = bounds.size; let r = min(15, min(bounds.width, bounds.height) / 2)
            let path = bounds.width > 0 && bounds.height > 0 ? CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil) : nil
            for shadowLayer in [glowLayer, nearShadowLayer, farShadowLayer] { shadowLayer.frame = bounds; shadowLayer.shadowPath = path }
        }
        if contentView.frame != bounds { contentView.frame = bounds; contentView.needsDisplay = true }
        if wakeView.frame != bounds { wakeView.frame = bounds }
    }
}

        // Stage geometry & surface chrome live in `TheaterStageGeometry.swift`.

/// Instant studio launch curtain shown inside `applicationDidFinishLaunching` when
/// `--immersive-onboarding` is set. Fades in over 240 ms ease-out using a GPU-side
/// `CABasicAnimation` on the content layer (so WindowServer renders every frame smoothly at 120 Hz
/// even while `finishLaunching` runs synchronously on MainActor) and displays the centered 54x54
/// `cmux` icon + breathing sapphire halo from frame 1 (zero dead black screen).
@MainActor
public final class ImmersiveLaunchCurtain {
    public private(set) var savedPresentationOptions: NSApplication.PresentationOptions?
    private var window: NSWindow?
    private var shownAt: CFTimeInterval = 0
    public let fadeDuration: Double = 0.18

    public init() {}

    /// Waits for the GPU curtain fade-in to finish, invokes `present` with the captured pre-curtain
    /// presentation options, and dismisses the curtain once onboarding's backdrop is ordered in.
    public static func handoff(
        _ curtain: ImmersiveLaunchCurtain?,
        present: @MainActor (NSApplication.PresentationOptions?) -> Void
    ) async {
        let remaining = curtain?.remainingFadeSeconds ?? 0
        if remaining > 0.01 {
            await OnboardingClock.pause(milliseconds: Int(ceil(remaining * 1000)))
        }
        present(curtain?.savedPresentationOptions)
        curtain?.dismiss()
    }

    public func show() {
        guard window == nil else { return }
        let screen = OnboardingScreen.preferred()
        let visibleFrame = screen?.visibleFrame ?? screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let metrics = SplashStageGeometry.stageMetrics(visibleFrame: visibleFrame)
        let frame = metrics.stageFrame
        let curtain = ImmersiveStageWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false, acceptsKey: false)
        let studioDark = NSColor(srgbRed: 8.0 / 255.0, green: 9.0 / 255.0, blue: 14.0 / 255.0, alpha: 1) // colour-allow: approved immersive onboarding studio palette
        curtain.isOpaque = false
        curtain.backgroundColor = .clear
        curtain.hasShadow = true
        curtain.ignoresMouseEvents = false
        curtain.hidesOnDeactivate = false
        curtain.isReleasedWhenClosed = false
        curtain.title = "cmux"
        curtain.collectionBehavior = OnboardingWindowLock.theaterCollectionBehavior
        curtain.level = .normal
        curtain.appearance = NSAppearance(named: .darkAqua)

        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = studioDark.cgColor

        // Render the exact same `SplashStudioBackdropNSView` as `ImmersiveBackdropContainerView`
        // so curtain dismissal has 0.00 luminance delta across the Theater Window.
        let studioHost = SplashStudioBackdropNSView(frame: container.bounds, winRectCSS: metrics.splashWindowCSSRect)
        studioHost.autoresizingMask = [.width, .height]
        container.addSubview(studioHost)

        let termView = SplashOpeningTerminalView(frame: metrics.terminalRectAppKit, opticalScale: metrics.opticalScale)
        container.addSubview(termView)

        let catchlight = CALayer()
        curtain.contentView = container
        SplashStageGeometry.applyTheaterSurfaceChrome(to: container, topCatchlight: catchlight)
        curtain.alphaValue = 1
        container.layer?.opacity = 1
        let fade = CABasicAnimation(keyPath: "opacity") // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        fade.fromValue = 0.0
        fade.toValue = 1.0
        fade.duration = fadeDuration
        fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.25, 0.46, 0.45, 0.94) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
        fade.fillMode = .backwards
        container.layer?.add(fade, forKey: "curtainEaseOutFadeIn")

        if savedPresentationOptions == nil {
            savedPresentationOptions = StagePresentation.personal(from: NSApp.presentationOptions)
        }
        curtain.displayIfNeeded()
        curtain.invalidateShadow()
        curtain.orderFront(nil)
        FocusRoute(.person, "immersive launch curtain").activateApp()
        shownAt = CACurrentMediaTime()
        window = curtain
    }

    /// Remaining seconds until the GPU-side 240ms ease-out fade completes.
    public var remainingFadeSeconds: Double {
        guard shownAt > 0 else { return 0 }
        return max(0, (shownAt + fadeDuration + 0.02) - CACurrentMediaTime())
    }

    public func dismiss() {
        guard let curtain = window else { return }
        window = nil
        curtain.orderOut(nil)
    }
}

// MARK: - Full-Screen Backdrop Window View

/// Layer-backed AppKit container hosting the static studio backdrop, the initial Splash opening
/// icon (matching `ImmersiveLaunchCurtain` to 0.0 px until `SplashBezelBounceStage` mounts), and
/// a static pre-rendered Retina `CGImage` aurora layer. Updating `setAuroraOpacity(_:)` mutates
/// only a single `CALayer.opacity` float (~0.002 ms, zero SwiftUI or Metal blur re-rasterization
/// during 120 Hz optical scaling).
final class ImmersiveBackdropContainerView: NSView {
    private let studioView: SplashStudioBackdropNSView
    private let openingTerminalView: SplashOpeningTerminalView
    private let auroraView = NSView()
    private let topCatchlight = CALayer()
    private var lastAuroraSize: CGSize = .zero
    private var auroraOpacityValue: CGFloat
    private var deferAuroraRender: Bool

    init(
        frame: NSRect,
        state: ImmersiveOnboardingState,
        initialAuroraOpacity: CGFloat,
        showOpeningTerminal: Bool,
        terminalRectAppKit: NSRect,
        opticalScale: CGFloat = 0.64
    ) {
        self.studioView = SplashStudioBackdropNSView(frame: NSRect(origin: .zero, size: frame.size), winRectCSS: state.splashWindowCSSRect)
        self.openingTerminalView = SplashOpeningTerminalView(frame: terminalRectAppKit, opticalScale: opticalScale)
        self.auroraOpacityValue = max(0, min(1, initialAuroraOpacity))
        self.deferAuroraRender = initialAuroraOpacity <= 0.01
        super.init(frame: frame)
        wantsLayer = true
        let studioDark = NSColor(srgbRed: 8.0 / 255.0, green: 9.0 / 255.0, blue: 14.0 / 255.0, alpha: 1) // colour-allow: approved immersive onboarding studio palette
        layer?.backgroundColor = studioDark.cgColor

        studioView.frame = bounds
        studioView.autoresizingMask = [.width, .height]
        addSubview(studioView)

        openingTerminalView.alphaValue = showOpeningTerminal ? 1 : 0
        openingTerminalView.isHidden = !showOpeningTerminal
        addSubview(openingTerminalView)

        // Host the static `CGImage` aurora in a dedicated layer-backed subview added AFTER
        // `studioView` so AppKit always stacks it strictly above the opaque studio backdrop.
        auroraView.frame = bounds
        auroraView.autoresizingMask = [.width, .height]
        auroraView.wantsLayer = true
        auroraView.layer?.contentsGravity = .resize
        auroraView.layer?.opacity = Float(auroraOpacityValue)
        addSubview(auroraView)
        SplashStageGeometry.applyTheaterSurfaceChrome(to: self, topCatchlight: topCatchlight)
        if !deferAuroraRender {
            renderStaticAuroraIfNeeded()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        auroraView.frame = bounds
        SplashStageGeometry.applyTheaterSurfaceChrome(to: self, topCatchlight: topCatchlight)
        renderStaticAuroraIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        SplashStageGeometry.applyTheaterSurfaceChrome(to: self, topCatchlight: topCatchlight)
        lastAuroraSize = .zero
        renderStaticAuroraIfNeeded()
    }

    private func renderStaticAuroraIfNeeded() {
        guard !deferAuroraRender else { return }
        let size = bounds.size
        guard size.width > 10, size.height > 10 else { return }
        guard abs(size.width - lastAuroraSize.width) > 1 || abs(size.height - lastAuroraSize.height) > 1 else { return }
        lastAuroraSize = size
        let scale: CGFloat = 1.0
        Task { [weak self] in
            let cg = await Task.detached(priority: .userInitiated) {
                TourAuroraRenderer.render(size: size)
            }.value
            guard let self, let cg, abs(self.lastAuroraSize.width - size.width) <= 1, abs(self.lastAuroraSize.height - size.height) <= 1 else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.auroraView.layer?.contentsScale = scale
            self.auroraView.layer?.contents = cg
            CATransaction.commit()
        }
    }

    /// Plays the intro's first part in the opening terminal (``SplashOpeningTerminalView/startWake(at:)``).
    func startOpeningTerminalWake(at beginTime: CFTimeInterval) {
        guard !openingTerminalView.isHidden else { return }
        openingTerminalView.startWake(at: beginTime)
    }

    func setOpeningTerminalVisible(_ visible: Bool, animated: Bool) {
        if !visible { openingTerminalView.stopWake() }
        if visible {
            openingTerminalView.isHidden = false
            if animated {
                NSAnimationContext.runAnimationGroup { ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    ctx.duration = 0.16 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    openingTerminalView.animator().alphaValue = 1 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                }
            } else {
                openingTerminalView.alphaValue = 1
            }
        } else {
            guard !openingTerminalView.isHidden else { return }
            if animated {
                NSAnimationContext.runAnimationGroup({ ctx in // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    ctx.duration = 0.14 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut) // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                    openingTerminalView.animator().alphaValue = 0 // motion-allow: approved immersive onboarding choreography (honors Reduce Motion)
                }, completionHandler: { [weak self] in
                    MainDelivery().run { [weak self] in
                        if let view = self?.openingTerminalView, view.alphaValue <= 0.01 {
                            view.isHidden = true
                        }
                    }
                })
            } else {
                openingTerminalView.alphaValue = 0
                openingTerminalView.isHidden = true
            }
        }
    }

    func updateStageGeometry(winRectCSS: CGRect, terminalRectAppKit: NSRect) {
        studioView.updateWinRectCSS(winRectCSS)
        if openingTerminalView.frame != terminalRectAppKit {
            openingTerminalView.frame = terminalRectAppKit
        }
    }

    func invalidateBackdropCache() { lastAuroraSize = .zero; renderStaticAuroraIfNeeded(); studioView.needsDisplay = true }

    func warmStaticAuroraIfNeeded() {
        guard deferAuroraRender else { return }
        deferAuroraRender = false
        renderStaticAuroraIfNeeded()
    }

    func setAuroraOpacity(_ value: CGFloat) {
        let clamped = max(0, min(1, value))
        if clamped > 0.01 && deferAuroraRender {
            deferAuroraRender = false
            renderStaticAuroraIfNeeded()
        }
        guard abs(auroraOpacityValue - clamped) > 0.0005 else { return }
        auroraOpacityValue = clamped
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        auroraView.layer?.opacity = Float(clamped)
        CATransaction.commit()
    }
}

/// CoreGraphics + CoreImage renderer for the static Sequoia Dark faceted Tour aurora backdrop.
private nonisolated enum TourAuroraRenderer {
    private struct RayBand {
        let a0: Double
        let a1: Double
        let top: (CGFloat, CGFloat, CGFloat)
        let mid: (CGFloat, CGFloat, CGFloat)
        let bottom: (CGFloat, CGFloat, CGFloat)
        let opacity: CGFloat
    }

    private static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private static let sheenStrokeColor = makeColor((1, 1, 1), alpha: 0.05)
    private static func makeColor(_ rgb: (CGFloat, CGFloat, CGFloat), alpha: CGFloat = 1.0) -> CGColor {
        CGColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: alpha) // colour-allow: approved immersive onboarding studio palette
    }
    static func render(size: CGSize) -> CGImage? {
        let iw = max(1, Int(ceil(size.width))), ih = max(1, Int(ceil(size.height)))
        let w = CGFloat(iw), h = CGFloat(ih), cs = srgbSpace
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        // Pass 1: draw rays + sheen lines in flipped (top-down) coordinates, then apply 7.5px Gaussian blur
        guard let rayCtx = CGContext(data: nil, width: iw, height: ih, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: bitmapInfo) else {
            return nil
        }
        rayCtx.translateBy(x: 0, y: h)
        rayCtx.scaleBy(x: 1, y: -1)

        let origin = CGPoint(x: w * 0.56, y: -h * 0.34)
        let reach = hypot(w, h) * 1.48
        let bands: [RayBand] = [
            RayBand(a0: 179, a1: 146, top: (0.13, 0.08, 0.36), mid: (0.10, 0.07, 0.30), bottom: (0.07, 0.05, 0.22), opacity: 0.96),
            RayBand(a0: 147, a1: 128, top: (0.18, 0.12, 0.46), mid: (0.14, 0.10, 0.38), bottom: (0.10, 0.07, 0.28), opacity: 0.92),
            RayBand(a0: 129, a1: 117, top: (0.23, 0.17, 0.58), mid: (0.18, 0.14, 0.48), bottom: (0.12, 0.10, 0.36), opacity: 0.90),
            RayBand(a0: 118, a1: 106, top: (0.17, 0.20, 0.60), mid: (0.13, 0.16, 0.50), bottom: (0.10, 0.12, 0.39), opacity: 0.92),
            RayBand(a0: 107, a1: 96, top: (0.10, 0.26, 0.72), mid: (0.09, 0.22, 0.62), bottom: (0.07, 0.16, 0.48), opacity: 0.92),
            RayBand(a0: 97, a1: 89, top: (0.09, 0.35, 0.80), mid: (0.08, 0.30, 0.72), bottom: (0.07, 0.21, 0.56), opacity: 0.94),
            RayBand(a0: 89.5, a1: 82.5, top: (0.10, 0.47, 0.78), mid: (0.08, 0.40, 0.71), bottom: (0.06, 0.29, 0.57), opacity: 0.94),
            RayBand(a0: 83, a1: 76.5, top: (0.22, 0.59, 0.68), mid: (0.15, 0.49, 0.65), bottom: (0.09, 0.35, 0.55), opacity: 0.92),
            RayBand(a0: 77, a1: 71.5, top: (0.39, 0.58, 0.50), mid: (0.25, 0.52, 0.57), bottom: (0.14, 0.41, 0.55), opacity: 0.84),
            RayBand(a0: 72, a1: 66.5, top: (0.29, 0.58, 0.63), mid: (0.16, 0.47, 0.65), bottom: (0.09, 0.34, 0.56), opacity: 0.88),
            RayBand(a0: 67, a1: 58, top: (0.11, 0.42, 0.76), mid: (0.09, 0.32, 0.68), bottom: (0.07, 0.22, 0.53), opacity: 0.92),
            RayBand(a0: 58.5, a1: 40, top: (0.11, 0.25, 0.68), mid: (0.09, 0.19, 0.56), bottom: (0.07, 0.13, 0.41), opacity: 0.94),
            RayBand(a0: 40.5, a1: 1, top: (0.09, 0.16, 0.50), mid: (0.07, 0.12, 0.40), bottom: (0.05, 0.08, 0.28), opacity: 0.96),
        ]

        for band in bands {
            let r0 = band.a0 * .pi / 180.0
            let r1 = band.a1 * .pi / 180.0
            let p0 = CGPoint(x: origin.x + cos(r0) * reach, y: origin.y + sin(r0) * reach)
            let p1 = CGPoint(x: origin.x + cos(r1) * reach, y: origin.y + sin(r1) * reach)
            let midAngle = (r0 + r1) * 0.5
            let gradEnd = CGPoint(x: origin.x + cos(midAngle) * (h * 1.42), y: origin.y + sin(midAngle) * (h * 1.42))

            rayCtx.saveGState()
            rayCtx.setAlpha(band.opacity)
            rayCtx.beginPath()
            rayCtx.move(to: origin)
            rayCtx.addLine(to: p0)
            rayCtx.addLine(to: p1)
            rayCtx.closePath()
            rayCtx.clip()
            if let grad = CGGradient(
                colorsSpace: cs,
                colors: [makeColor(band.top), makeColor(band.mid), makeColor(band.bottom)] as CFArray,
                locations: [0.18, 0.56, 1.0]
            ) {
                rayCtx.drawLinearGradient(grad, start: origin, end: gradEnd, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            rayCtx.restoreGState()
        }

        let sheenAngles: [Double] = [117.5, 106.5, 96.5, 89.2, 82.8, 76.8, 71.8, 66.8, 59.2]
        for deg in sheenAngles {
            let rad = deg * .pi / 180.0
            rayCtx.saveGState()
            rayCtx.setStrokeColor(Self.sheenStrokeColor)
            rayCtx.setLineWidth(1.5)
            rayCtx.beginPath()
            rayCtx.move(to: origin)
            rayCtx.addLine(to: CGPoint(x: origin.x + cos(rad) * (h * 1.3), y: origin.y + sin(rad) * (h * 1.3)))
            rayCtx.strokePath()
            rayCtx.restoreGState()
        }

        var blurredRays = rayCtx.makeImage()
        if let rawRays = blurredRays {
            let blur = CIFilter.gaussianBlur()
            blur.inputImage = CIImage(cgImage: rawRays).clampedToExtent()
            blur.radius = 7.5
            if let out = blur.outputImage {
                blurredRays = Self.ciContext.createCGImage(out, from: CGRect(x: 0, y: 0, width: w, height: h)) ?? rawRays
            }
        }

        // Pass 2: composite midnight base + blurred rays + exposure veils + vignette
        guard let ctx = CGContext(data: nil, width: iw, height: ih, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: bitmapInfo) else {
            return blurredRays
        }
        ctx.translateBy(x: 0, y: h)
        ctx.scaleBy(x: 1, y: -1)

        if let baseGrad = CGGradient(
            colorsSpace: cs,
            colors: [makeColor((0.055, 0.052, 0.165)), makeColor((0.048, 0.068, 0.195)), makeColor((0.038, 0.050, 0.140))] as CFArray,
            locations: [0.0, 0.5, 1.0]
        ) {
            ctx.drawLinearGradient(baseGrad, start: .zero, end: CGPoint(x: w, y: h), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }

        if let blurredRays {
            ctx.saveGState()
            ctx.translateBy(x: 0, y: h)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(blurredRays, in: CGRect(x: 0, y: 0, width: w, height: h))
            ctx.restoreGState()
        }

        if let veilGrad = CGGradient(
            colorsSpace: cs,
            colors: [
                makeColor((0.03, 0.04, 0.10), alpha: 0.68),
                makeColor((0.03, 0.04, 0.10), alpha: 0.28),
                makeColor((0.0, 0.0, 0.0), alpha: 0.0),
                makeColor((0.0, 0.0, 0.0), alpha: 0.0),
                makeColor((0.02, 0.03, 0.08), alpha: 0.54),
            ] as CFArray,
            locations: [0.0, 0.17, 0.35, 0.74, 1.0]
        ) {
            ctx.drawLinearGradient(veilGrad, start: .zero, end: CGPoint(x: 0, y: h), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }

        if let vigGrad = CGGradient(
            colorsSpace: cs,
            colors: [makeColor((0.0, 0.0, 0.0), alpha: 0.0), makeColor((0.02, 0.02, 0.07), alpha: 0.38)] as CFArray,
            locations: [0.0, 1.0]
        ) {
            let center = CGPoint(x: w * 0.5, y: h * 0.48)
            ctx.drawRadialGradient(
                vigGrad,
                startCenter: center,
                startRadius: min(w, h) * 0.36,
                endCenter: center,
                endRadius: hypot(w, h) * 0.66,
                options: [.drawsAfterEndLocation]
            )
        }

        return ctx.makeImage()
    }
}
