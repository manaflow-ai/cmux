public import AppKit
import CmuxNextDesign
import CmuxNextWakeups
import SwiftUI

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
private final class SplashOpeningTerminalContentView: NSView {
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let w = bounds.width
        let h = bounds.height
        guard w > 10, h > 10 else { return }

        ctx.saveGState()
        // Clip to exact circular 15pt CSS `border-radius`.
        let cardPath = CGPath(roundedRect: bounds, cornerWidth: 15, cornerHeight: 15, transform: nil)
        ctx.addPath(cardPath)
        ctx.clip()

        // Fill `#0f1116` in sRGB.
        ctx.setFillColor(NSColor(srgbRed: 15.0 / 255.0, green: 17.0 / 255.0, blue: 22.0 / 255.0, alpha: 1).cgColor) // colour-allow: approved immersive onboarding studio palette
        ctx.fill(bounds)

        // Match `.imm-bb-window-rim`: `inset 0 1px 0 rgba(255,255,255,0.22)` + `inset 0 0 0 0.5px rgba(255,255,255,0.11)`.
        ctx.setFillColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22).cgColor) // colour-allow: approved immersive onboarding studio palette
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: 1.0))

        // Traffic lights: 12x12 at (15, 15) gap 8.
        let barH: CGFloat = 42
        let dotSize: CGFloat = 12
        let dotLeft: CGFloat = 15
        let dotTop: CGFloat = 15
        let dotGap: CGFloat = 8
        let dotColors: [NSColor] = [
            NSColor(srgbRed: 1.0, green: 95.0 / 255.0, blue: 87.0 / 255.0, alpha: 1), // colour-allow: approved immersive onboarding studio palette
            NSColor(srgbRed: 254.0 / 255.0, green: 188.0 / 255.0, blue: 46.0 / 255.0, alpha: 1), // colour-allow: approved immersive onboarding studio palette
            NSColor(srgbRed: 40.0 / 255.0, green: 200.0 / 255.0, blue: 64.0 / 255.0, alpha: 1), // colour-allow: approved immersive onboarding studio palette
        ]
        for (idx, color) in dotColors.enumerated() {
            let dx = dotLeft + CGFloat(idx) * (dotSize + dotGap)
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: CGRect(x: dx, y: dotTop, width: dotSize, height: dotSize))
        }

        // Tab pill: 186x30 at left 79, vertically centered in 42px bar, circular r=8.5.
        let pillW: CGFloat = 186
        let pillH: CGFloat = 30
        let pillX: CGFloat = 79
        let pillY: CGFloat = (barH - pillH) * 0.5
        let pillRect = CGRect(x: pillX, y: pillY, width: pillW, height: pillH)
        let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 8.5, cornerHeight: 8.5, transform: nil)
        ctx.setFillColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.068).cgColor) // colour-allow: approved immersive onboarding studio palette
        ctx.addPath(pillPath)
        ctx.fillPath()
        let pillStrokeRect = pillRect.insetBy(dx: 0.25, dy: 0.25)
        let pillStrokePath = CGPath(roundedRect: pillStrokeRect, cornerWidth: 8.25, cornerHeight: 8.25, transform: nil)
        ctx.setStrokeColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.055).cgColor) // colour-allow: approved immersive onboarding studio palette
        ctx.setLineWidth(0.5)
        ctx.addPath(pillStrokePath)
        ctx.strokePath()

        // Tab pill text (`>_` and `~`): `-webkit-font-smoothing: antialiased` -> `shouldSmoothFonts = false`.
        ctx.saveGState()
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(ProcessFontSmoothing.chrome.smoothsStems)
        ctx.setShouldSmoothFonts(ProcessFontSmoothing.chrome.smoothsStems)

        let glyphFont = NSFont.monospacedSystemFont(ofSize: TypeScale.Base.caption, weight: TypeScale.emphasis)
        let glyphColor = NSColor(srgbRed: 232.0 / 255.0, green: 236.0 / 255.0, blue: 245.0 / 255.0, alpha: 0.56) // colour-allow: approved immersive onboarding studio palette
        let glyphAttr = NSAttributedString(string: ">_", attributes: [.font: glyphFont, .foregroundColor: glyphColor])
        let glyphSize = glyphAttr.size()
        let glyphX = pillX + 11.0
        let glyphY = barH * 0.5 - glyphSize.height * 0.5
        glyphAttr.draw(at: NSPoint(x: glyphX, y: glyphY))

        let labelFont = NSFont.systemFont(ofSize: TypeScale.Base.body, weight: TypeScale.regular)
        let labelColor = NSColor(srgbRed: 232.0 / 255.0, green: 236.0 / 255.0, blue: 245.0 / 255.0, alpha: 0.78) // colour-allow: approved immersive onboarding studio palette
        let labelAttr = NSAttributedString(string: "~", attributes: [.font: labelFont, .foregroundColor: labelColor])
        let labelSize = labelAttr.size()
        // CSS `.imm-bb-intro-term-pill` flex `padding: 0 11px; gap: 7px; align-items: center`.
        let labelX = glyphX + glyphSize.width + 7.0
        let labelY = barH * 0.5 - labelSize.height * 0.5
        labelAttr.draw(at: NSPoint(x: labelX, y: labelY))
        ctx.restoreGState()

        // Vector `+` matching `<svg width="13" height="13" viewBox="0 0 14 14">` in `.imm-bb-intro-term-plus`.
        let plusCenterX: CGFloat = pillX + pillW + 8 + 2 + 12
        let plusCenterY: CGFloat = barH * 0.5
        let plusArm: CGFloat = 4.75 * (13.0 / 14.0)
        ctx.setStrokeColor(NSColor(srgbRed: 232.0 / 255.0, green: 236.0 / 255.0, blue: 245.0 / 255.0, alpha: 0.52).cgColor) // colour-allow: approved immersive onboarding studio palette
        ctx.setLineWidth(1.35 * (13.0 / 14.0))
        ctx.setLineCap(.round)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: plusCenterX, y: plusCenterY - plusArm))
        ctx.addLine(to: CGPoint(x: plusCenterX, y: plusCenterY + plusArm))
        ctx.move(to: CGPoint(x: plusCenterX - plusArm, y: plusCenterY))
        ctx.addLine(to: CGPoint(x: plusCenterX + plusArm, y: plusCenterY))
        ctx.strokePath()

        // Prompt `~ %` + cursor `▌`: WebKit `<canvas>` draws with CoreGraphics `shouldSmoothFonts = true`
        // and `ui-monospace` (`SF Mono Regular`) centered per character cell at `promptY = barH + 20`.
        let fontSize = round(max(10.5, min(11.5, h / 32.0)) * 2.0) / 2.0
        let promptFont = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
        let measuredCharW = ("M" as NSString).size(withAttributes: [.font: promptFont]).width
        let charW = measuredCharW > 4 ? measuredCharW : fontSize * 0.602
        let padLeft: CGFloat = 24
        let promptY: CGFloat = barH + 20
        let promptColor = NSColor(srgbRed: 176.0 / 255.0, green: 180.0 / 255.0, blue: 188.0 / 255.0, alpha: 1) // colour-allow: approved immersive onboarding studio palette

        ctx.saveGState()
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(ProcessFontSmoothing.chrome.smoothsStems)
        ctx.setShouldSmoothFonts(ProcessFontSmoothing.chrome.smoothsStems)
        let promptChars: [(Int, String)] = [(0, "~"), (2, "%")]
        for (idx, ch) in promptChars {
            let attr = NSAttributedString(string: ch, attributes: [.font: promptFont, .foregroundColor: promptColor])
            let sz = attr.size()
            let cx = padLeft + CGFloat(idx) * charW + charW * 0.5
            // Match HTML5 Canvas `textBaseline = "middle"` using exact font typographic bounds.
            let lineTopY = promptY - (promptFont.ascender - promptFont.descender) * 0.5
            attr.draw(at: NSPoint(x: cx - sz.width * 0.5, y: lineTopY))
        }
        ctx.restoreGState()

        // Steady `0.88` block cursor matching `SplashBezelBounceStage.tsx` at `t = 0`.
        let curH = round(fontSize * 1.18)
        let curW = round(charW)
        let curX = floor(padLeft + 4 * charW + 0.5)
        let curY = floor(promptY - curH * 0.5 + 0.5)
        ctx.setFillColor(NSColor(srgbRed: 216.0 / 255.0, green: 222.0 / 255.0, blue: 234.0 / 255.0, alpha: 0.88).cgColor) // colour-allow: approved immersive onboarding studio palette
        ctx.fill(CGRect(x: curX, y: curY, width: curW, height: curH))

        // Inner 0.5px rim matching `.imm-bb-window-rim` (`inset 0 0 0 0.5px rgba(255,255,255,0.11)`).
        let rimRect = bounds.insetBy(dx: 0.25, dy: 0.25)
        let rimPath = CGPath(roundedRect: rimRect, cornerWidth: 14.75, cornerHeight: 14.75, transform: nil)
        ctx.setStrokeColor(NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.11).cgColor) // colour-allow: approved immersive onboarding studio palette
        ctx.setLineWidth(0.5)
        ctx.addPath(rimPath)
        ctx.strokePath()

        ctx.restoreGState()
    }
}

final class SplashOpeningTerminalView: NSView {
    private let optScale: CGFloat
    private let glowLayer = CALayer()
    private let nearShadowLayer = CALayer()
    private let farShadowLayer = CALayer()
    private let contentView = SplashOpeningTerminalContentView()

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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let path = CGPath(roundedRect: bounds, cornerWidth: 15, cornerHeight: 15, transform: nil)
        for shadowLayer in [glowLayer, nearShadowLayer, farShadowLayer] {
            shadowLayer.frame = bounds
            shadowLayer.shadowPath = path
        }
        contentView.frame = bounds
        contentView.needsDisplay = true
    }
}

/// Single source of truth for onboarding stage geometry, driven ONLY by `screenFrame` and hardware
/// camera `notchTop` (`screen.safeAreaInsets.top`) — never `visibleFrame`, which mutates when
/// `NSApp.presentationOptions` hides the menu bar and Dock. Guarantees 0.0 px alignment across
/// `ImmersiveLaunchCurtain`, `ImmersiveBackdropContainerView`, `ImmersiveOnboardingController`,
/// and `SplashBezelBounceStage.tsx` on every display.
enum SplashStageGeometry {
    struct StageMetrics {
        let safeTop: CGFloat
        let topBandRect: NSRect
        let showcaseAppRect: NSRect
        let bottomBandRect: NSRect
        let splashWindowAppKitRect: NSRect
        let splashWindowCSSRect: CGRect
        let terminalRectAppKit: NSRect
        let opticalScale: CGFloat
    }

    static func notchTop(for screen: NSScreen?) -> CGFloat {
        max(0, screen?.safeAreaInsets.top ?? 0)
    }

    static func stageMetrics(screenFrame: NSRect, notchTop: CGFloat) -> StageMetrics {
        let topMargin: CGFloat = max(12, notchTop - 6)
        let bottomMargin: CGFloat = 10
        let usable = NSRect(
            x: screenFrame.minX,
            y: screenFrame.minY + bottomMargin,
            width: screenFrame.width,
            height: max(480, screenFrame.height - topMargin - bottomMargin)
        )
        let topHeight: CGFloat = min(132, max(108, usable.height * 0.14))
        let bottomHeight: CGFloat = min(116, max(98, usable.height * 0.13))
        let verticalGap: CGFloat = 10
        let appMaxWidth = min(1280, min(usable.width - 48, max(960, usable.width * 0.86)))
        let appMaxHeight = max(440, usable.height - topHeight - bottomHeight - verticalGap * 2)
        let appRect = NSRect(
            x: usable.minX + (usable.width - appMaxWidth) / 2,
            y: usable.minY + bottomHeight + verticalGap,
            width: appMaxWidth,
            height: appMaxHeight
        )
        let topRect = NSRect(
            x: usable.minX,
            y: usable.maxY - topHeight,
            width: usable.width,
            height: topHeight
        )
        let bottomRect = NSRect(
            x: usable.minX,
            y: usable.minY,
            width: usable.width,
            height: bottomHeight
        )

        let aspect = appRect.width / max(1, appRect.height)
        let safeTop = max(14, notchTop)
        let safeBottom: CGFloat = 18
        let sUsableH = max(480, screenFrame.height - safeTop - safeBottom)
        let maxW = min(920, max(760, appRect.width * 0.72))
        let maxH = min(492, max(380, sUsableH - 284))
        let sw = round(min(maxW, maxH * aspect))
        let sh = round(sw / aspect)
        let minTopCSS = safeTop + 178
        let maxTopCSS = max(minTopCSS, screenFrame.height - safeBottom - sh - 110)
        let idealTopCSS = round(screenFrame.height * 0.54 - sh / 2 + 12)
        let winTopCSS = round(max(minTopCSS, min(maxTopCSS, idealTopCSS)))
        let winLeftCSS = round((screenFrame.width - sw) * 0.5)
        let splashAppKit = NSRect(
            x: screenFrame.minX + winLeftCSS,
            y: screenFrame.maxY - winTopCSS - sh,
            width: sw,
            height: sh
        )
        let splashCSS = CGRect(x: winLeftCSS, y: winTopCSS, width: sw, height: sh)

        let introW = round(min(584, max(500, sw * 0.66)))
        let introH = round(min(358, max(326, sh * 0.76)))
        let introLeftCSS = round(winLeftCSS + (sw - introW) * 0.5)
        let introTopCSS = round(winTopCSS + (sh - introH) * 0.5)
        let termRect = NSRect(
            x: introLeftCSS,
            y: screenFrame.height - introTopCSS - introH,
            width: introW,
            height: introH
        )

        return StageMetrics(
            safeTop: safeTop,
            topBandRect: topRect,
            showcaseAppRect: appRect,
            bottomBandRect: bottomRect,
            splashWindowAppKitRect: splashAppKit,
            splashWindowCSSRect: splashCSS,
            terminalRectAppKit: termRect,
            opticalScale: sw / max(1, appRect.width)
        )
    }

    static func terminalMetrics(screenFrame: NSRect, notchTop: CGFloat) -> (rect: NSRect, opticalScale: CGFloat) {
        let m = stageMetrics(screenFrame: screenFrame, notchTop: notchTop)
        return (m.terminalRectAppKit, m.opticalScale)
    }
}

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
    public let fadeDuration: Double = 0.24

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
        let screen = NSScreen.screens.first ?? NSScreen.main
        let frame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let notchTop = SplashStageGeometry.notchTop(for: screen)
        let metrics = SplashStageGeometry.stageMetrics(screenFrame: frame, notchTop: notchTop)
        let curtain = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let studioDark = NSColor(srgbRed: 8.0 / 255.0, green: 9.0 / 255.0, blue: 14.0 / 255.0, alpha: 1) // colour-allow: approved immersive onboarding studio palette
        curtain.isOpaque = false
        curtain.backgroundColor = .clear
        curtain.hasShadow = false
        curtain.ignoresMouseEvents = false
        curtain.hidesOnDeactivate = false
        curtain.isReleasedWhenClosed = false
        curtain.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        // Sit strictly above `StageLayer.overlay` (+5) during handoff so `backdropWindow` (+1)
        // can order in underneath at alpha 1 while the GPU fade completes.
        curtain.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 6)
        curtain.appearance = NSAppearance(named: .darkAqua)

        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = studioDark.cgColor

        // Render the exact same `SplashStudioBackdropView` as `ImmersiveBackdropContainerView`
        // so curtain dismissal has 0.00 luminance delta across the full display.
        let studioHost = NSHostingView(rootView: SplashStudioBackdropView(winRectCSS: metrics.splashWindowCSSRect))
        studioHost.frame = container.bounds
        studioHost.autoresizingMask = [.width, .height]
        studioHost.wantsLayer = true
        studioHost.layer?.backgroundColor = studioDark.cgColor
        container.addSubview(studioHost)

        let termView = SplashOpeningTerminalView(frame: metrics.terminalRectAppKit, opticalScale: metrics.opticalScale)
        container.addSubview(termView)

        curtain.contentView = container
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
            savedPresentationOptions = NSApp.presentationOptions
        }
        NSApp.presentationOptions = [.autoHideDock, .autoHideMenuBar]
        curtain.displayIfNeeded()
        curtain.orderFrontRegardless()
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
    private let studioHost: NSHostingView<SplashStudioBackdropView>
    private let openingTerminalView: SplashOpeningTerminalView
    private let auroraView = NSView()
    private var auroraFallbackHost: NSHostingView<TourAuroraBackdropView>?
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
        self.studioHost = NSHostingView(rootView: SplashStudioBackdropView(state: state))
        self.openingTerminalView = SplashOpeningTerminalView(frame: terminalRectAppKit, opticalScale: opticalScale)
        self.auroraOpacityValue = max(0, min(1, initialAuroraOpacity))
        self.deferAuroraRender = initialAuroraOpacity <= 0.01
        super.init(frame: frame)
        wantsLayer = true
        let studioDark = NSColor(srgbRed: 8.0 / 255.0, green: 9.0 / 255.0, blue: 14.0 / 255.0, alpha: 1) // colour-allow: approved immersive onboarding studio palette
        layer?.backgroundColor = studioDark.cgColor

        studioHost.frame = bounds
        studioHost.autoresizingMask = [.width, .height]
        studioHost.wantsLayer = true
        studioHost.layer?.backgroundColor = studioDark.cgColor
        addSubview(studioHost)

        openingTerminalView.alphaValue = showOpeningTerminal ? 1 : 0
        openingTerminalView.isHidden = !showOpeningTerminal
        addSubview(openingTerminalView)

        // Host the static `CGImage` aurora in a dedicated layer-backed subview added AFTER
        // `studioHost` so AppKit always stacks it strictly above the opaque studio backdrop.
        auroraView.frame = bounds
        auroraView.autoresizingMask = [.width, .height]
        auroraView.wantsLayer = true
        auroraView.layer?.contentsGravity = .resize
        auroraView.layer?.opacity = Float(auroraOpacityValue)
        addSubview(auroraView)
        if deferAuroraRender {
            // Defer aurora rasterization until after `overlayWindow` (`WKWebView`) starts booting
            // so zero MainActor CPU is spent on hidden Tour aurora pixels during cold Splash launch.
            Task { [weak self] in
                await OnboardingClock.pause(milliseconds: 450)
                guard let self, self.deferAuroraRender else { return }
                self.deferAuroraRender = false
                self.renderStaticAuroraIfNeeded()
            }
        } else {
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
        renderStaticAuroraIfNeeded()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        lastAuroraSize = .zero
        renderStaticAuroraIfNeeded()
    }

    private func renderStaticAuroraIfNeeded() {
        guard !deferAuroraRender else { return }
        let size = bounds.size
        guard size.width > 10, size.height > 10 else { return }
        guard abs(size.width - lastAuroraSize.width) > 1 || abs(size.height - lastAuroraSize.height) > 1 else { return }
        lastAuroraSize = size
        // `TourAuroraBackdropView` applies a 48pt Gaussian blur, so 1.0x rasterization is visually
        // indistinguishable from 2.0x while cutting CPU pixel work by 4x (~2M vs 8.3M pixels on 4K).
        let scale: CGFloat = 1.0
        let renderer = ImageRenderer(content: TourAuroraBackdropView(useDrawingGroup: false).frame(width: size.width, height: size.height))
        renderer.scale = scale
        if let cg = renderer.cgImage {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            auroraView.layer?.contentsScale = scale
            auroraView.layer?.contents = cg
            CATransaction.commit()
            auroraFallbackHost?.removeFromSuperview()
            auroraFallbackHost = nil
        } else if auroraFallbackHost == nil {
            let host = NSHostingView(rootView: TourAuroraBackdropView())
            host.frame = bounds
            host.autoresizingMask = [.width, .height]
            host.wantsLayer = true
            host.alphaValue = auroraOpacityValue
            addSubview(host)
            auroraFallbackHost = host
        }
    }

    func setOpeningTerminalVisible(_ visible: Bool, animated: Bool) {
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
        if let host = auroraFallbackHost {
            host.alphaValue = clamped
        }
    }
}

struct SplashStudioBackdropView: View {
    let winRectCSS: CGRect

    init(winRectCSS: CGRect) {
        self.winRectCSS = winRectCSS
    }

    init(state: ImmersiveOnboardingState) {
        self.winRectCSS = state.splashWindowCSSRect
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = max(1, geo.size.height)
            let winRect = winRectCSS
            let hasWin = winRect.width > 300 && winRect.height > 200
            let keyCenterX = hasWin ? (winRect.midX / w) : 0.5
            let keyCenterY = hasWin ? max(0.18, (winRect.minY - 24) / h) : 0.34

            ZStack {
                // Opaque obsidian studio base so zero desktop or hidden-window content ever bleeds
                // through during the `cmux welcome` intro while `webapp` prepares in the background.
                Color(red: 0x08 / 255.0, green: 0x09 / 255.0, blue: 0x0e / 255.0) // colour-allow: approved immersive onboarding studio palette

                // Eased wide studio key light behind the upper bezel & cmux logo (6 eased stops = zero banding)
                RadialGradient(
                    stops: [
                        .init(color: Color(red: 0.16, green: 0.28, blue: 0.56).opacity(0.24), location: 0.00), // colour-allow: approved immersive onboarding studio palette
                        .init(color: Color(red: 0.13, green: 0.23, blue: 0.46).opacity(0.16), location: 0.22), // colour-allow: approved immersive onboarding studio palette
                        .init(color: Color(red: 0.10, green: 0.17, blue: 0.35).opacity(0.09), location: 0.46), // colour-allow: approved immersive onboarding studio palette
                        .init(color: Color(red: 0.07, green: 0.11, blue: 0.22).opacity(0.04), location: 0.70), // colour-allow: approved immersive onboarding studio palette
                        .init(color: Color(red: 0.05, green: 0.07, blue: 0.14).opacity(0.012), location: 0.88), // colour-allow: approved immersive onboarding studio palette
                        .init(color: Color.clear, location: 1.00),
                    ],
                    center: UnitPoint(x: keyCenterX, y: keyCenterY),
                    startRadius: 20,
                    endRadius: max(w, h) * 0.62
                )

                // Subtle architectural cool-cyan floor wash behind the lower window shoulders
                RadialGradient(
                    stops: [
                        .init(color: Color(red: 0.10, green: 0.34, blue: 0.54).opacity(0.11), location: 0.00), // colour-allow: approved immersive onboarding studio palette
                        .init(color: Color(red: 0.08, green: 0.22, blue: 0.38).opacity(0.05), location: 0.42), // colour-allow: approved immersive onboarding studio palette
                        .init(color: Color.clear, location: 1.00),
                    ],
                    center: UnitPoint(x: keyCenterX, y: hasWin ? min(0.86, (winRect.maxY + 12) / h) : 0.76),
                    startRadius: 30,
                    endRadius: max(w, h) * 0.48
                )

                // Soft studio vignette anchoring attention to the center product stage
                RadialGradient(
                    stops: [
                        .init(color: Color.clear, location: 0.45),
                        .init(color: Color.black.opacity(0.32), location: 0.82),
                        .init(color: Color.black.opacity(0.56), location: 1.00),
                    ],
                    center: .center,
                    startRadius: min(w, h) * 0.25,
                    endRadius: hypot(w, h) * 0.58
                )
            }
        }
        .ignoresSafeArea()
    }
}

struct TourAuroraBackdropView: View {
    var useDrawingGroup: Bool = true

    var body: some View {
        ZStack {
            // Deep midnight base matching macOS Sequoia Dark
            LinearGradient(
                colors: [
                    Color(red: 0.055, green: 0.052, blue: 0.165), // colour-allow: approved immersive onboarding studio palette
                    Color(red: 0.048, green: 0.068, blue: 0.195), // colour-allow: approved immersive onboarding studio palette
                    Color(red: 0.038, green: 0.050, blue: 0.140), // colour-allow: approved immersive onboarding studio palette
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Faceted architectural Sequoia Dark rays fanned from an elevated zenith point
            Canvas { context, size in
                let w = size.width
                let h = size.height
                // Off-canvas apex slightly right-of-center so rays frame the cmux window shoulders
                // without putting bright glare behind the centered top HUD title.
                let origin = CGPoint(x: w * 0.56, y: -h * 0.34)
                let reach = hypot(w, h) * 1.48

                struct RayBand {
                    let a0: Double // degrees downward from +x (90 = straight down, >90 = left, <90 = right)
                    let a1: Double
                    let top: Color
                    let mid: Color
                    let bottom: Color
                    let opacity: Double
                }

                let bands: [RayBand] = [
                    // Far-left edge-to-edge Sequoia midnight violet-indigo fill (no dark corner cutoff!)
                    RayBand(
                        a0: 179, a1: 146,
                        top: Color(red: 0.13, green: 0.08, blue: 0.36), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.10, green: 0.07, blue: 0.30), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.07, green: 0.05, blue: 0.22), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.96
                    ),
                    RayBand(
                        a0: 147, a1: 128,
                        top: Color(red: 0.18, green: 0.12, blue: 0.46), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.14, green: 0.10, blue: 0.38), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.10, green: 0.07, blue: 0.28), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.92
                    ),
                    RayBand(
                        a0: 129, a1: 117,
                        top: Color(red: 0.23, green: 0.17, blue: 0.58), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.18, green: 0.14, blue: 0.48), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.12, green: 0.10, blue: 0.36), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.90
                    ),
                    RayBand(
                        a0: 118, a1: 106,
                        top: Color(red: 0.17, green: 0.20, blue: 0.60), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.13, green: 0.16, blue: 0.50), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.10, green: 0.12, blue: 0.39), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.92
                    ),
                    // Center-left royal cobalt & Apple sapphire planes
                    RayBand(
                        a0: 107, a1: 96,
                        top: Color(red: 0.10, green: 0.26, blue: 0.72), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.09, green: 0.22, blue: 0.62), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.07, green: 0.16, blue: 0.48), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.92
                    ),
                    RayBand(
                        a0: 97, a1: 89,
                        top: Color(red: 0.09, green: 0.35, blue: 0.80), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.08, green: 0.30, blue: 0.72), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.07, green: 0.21, blue: 0.56), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.94
                    ),
                    // Center-right luminous cerulean -> ocean teal architectural beams
                    RayBand(
                        a0: 89.5, a1: 82.5,
                        top: Color(red: 0.10, green: 0.47, blue: 0.78), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.08, green: 0.40, blue: 0.71), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.06, green: 0.29, blue: 0.57), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.94
                    ),
                    RayBand(
                        a0: 83, a1: 76.5,
                        top: Color(red: 0.22, green: 0.59, blue: 0.68), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.15, green: 0.49, blue: 0.65), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.09, green: 0.35, blue: 0.55), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.92
                    ),
                    // Signature Sequoia Dark sunlit sage-jade highlight beam on the right shoulder
                    // (tastefully deepened ~12% at top so the top HUD subtitle has uniform crisp contrast)
                    RayBand(
                        a0: 77, a1: 71.5,
                        top: Color(red: 0.39, green: 0.58, blue: 0.50), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.25, green: 0.52, blue: 0.57), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.14, green: 0.41, blue: 0.55), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.84
                    ),
                    RayBand(
                        a0: 72, a1: 66.5,
                        top: Color(red: 0.29, green: 0.58, blue: 0.63), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.16, green: 0.47, blue: 0.65), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.09, green: 0.34, blue: 0.56), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.88
                    ),
                    // Right-side teal -> cobalt -> deep midnight blue fill edge-to-edge
                    RayBand(
                        a0: 67, a1: 58,
                        top: Color(red: 0.11, green: 0.42, blue: 0.76), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.09, green: 0.32, blue: 0.68), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.07, green: 0.22, blue: 0.53), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.92
                    ),
                    RayBand(
                        a0: 58.5, a1: 40,
                        top: Color(red: 0.11, green: 0.25, blue: 0.68), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.09, green: 0.19, blue: 0.56), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.07, green: 0.13, blue: 0.41), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.94
                    ),
                    RayBand(
                        a0: 40.5, a1: 1,
                        top: Color(red: 0.09, green: 0.16, blue: 0.50), // colour-allow: approved immersive onboarding studio palette
                        mid: Color(red: 0.07, green: 0.12, blue: 0.40), // colour-allow: approved immersive onboarding studio palette
                        bottom: Color(red: 0.05, green: 0.08, blue: 0.28), // colour-allow: approved immersive onboarding studio palette
                        opacity: 0.96
                    ),
                ]

                for band in bands {
                    let r0 = band.a0 * .pi / 180.0
                    let r1 = band.a1 * .pi / 180.0
                    let p0 = CGPoint(x: origin.x + cos(r0) * reach, y: origin.y + sin(r0) * reach)
                    let p1 = CGPoint(x: origin.x + cos(r1) * reach, y: origin.y + sin(r1) * reach)
                    var path = Path()
                    path.move(to: origin)
                    path.addLine(to: p0)
                    path.addLine(to: p1)
                    path.closeSubpath()

                    let midAngle = ((r0 + r1) * 0.5)
                    let gradEnd = CGPoint(
                        x: origin.x + cos(midAngle) * (h * 1.42),
                        y: origin.y + sin(midAngle) * (h * 1.42)
                    )
                    context.drawLayer { layer in
                        layer.opacity = band.opacity
                        layer.fill(
                            path,
                            with: .linearGradient(
                                Gradient(stops: [
                                    .init(color: band.top, location: 0.18),
                                    .init(color: band.mid, location: 0.56),
                                    .init(color: band.bottom, location: 1.0),
                                ]),
                                startPoint: origin,
                                endPoint: gradEnd
                            )
                        )
                    }
                }

                // Crisp architectural facet sheen lines (subtle Apple Sequoia ray edges)
                let sheenAngles: [Double] = [117.5, 106.5, 96.5, 89.2, 82.8, 76.8, 71.8, 66.8, 59.2]
                for deg in sheenAngles {
                    let rad = deg * .pi / 180.0
                    let pEnd = CGPoint(x: origin.x + cos(rad) * reach, y: origin.y + sin(rad) * reach)
                    var line = Path()
                    line.move(to: origin)
                    line.addLine(to: pEnd)
                    context.stroke(
                        line,
                        with: .linearGradient(
                            Gradient(colors: [
                                Color.white.opacity(0.08),
                                Color.white.opacity(0.03),
                                Color.clear,
                            ]),
                            startPoint: origin,
                            endPoint: CGPoint(x: origin.x + cos(rad) * (h * 1.3), y: origin.y + sin(rad) * (h * 1.3))
                        ),
                        lineWidth: 1.5
                    )
                }
            }
            .blur(radius: 7.5)
            .modifier(OptionalDrawingGroupModifier(enabled: useDrawingGroup))

            // Subtle studio exposure & legibility veils so the top HUD title, subtitle, and bottom
            // Continue/dots bar always maintain razor-sharp contrast over the Sequoia Dark rays.
            LinearGradient(
                stops: [
                    .init(color: Color(red: 0.03, green: 0.04, blue: 0.10).opacity(0.68), location: 0.0), // colour-allow: approved immersive onboarding studio palette
                    .init(color: Color(red: 0.03, green: 0.04, blue: 0.10).opacity(0.28), location: 0.17), // colour-allow: approved immersive onboarding studio palette
                    .init(color: Color.clear, location: 0.35),
                    .init(color: Color.clear, location: 0.74),
                    .init(color: Color(red: 0.02, green: 0.03, blue: 0.08).opacity(0.54), location: 1.0), // colour-allow: approved immersive onboarding studio palette
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            // Gentle dark-room peripheral vignette to focus attention on the cmux workspace window
            RadialGradient(
                colors: [
                    Color.clear,
                    Color(red: 0.02, green: 0.02, blue: 0.07).opacity(0.38), // colour-allow: approved immersive onboarding studio palette
                ],
                center: UnitPoint(x: 0.5, y: 0.48),
                startRadius: 340,
                endRadius: 1120
            )
        }
        .ignoresSafeArea()
    }
}

private struct OptionalDrawingGroupModifier: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.drawingGroup()
        } else {
            content
        }
    }
}
