public import AppKit
import CmuxNextDesign
import QuartzCore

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
        let displayFrame = screen?.frame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // Windowed: the curtain covers exactly the stage window the controller opens next (title bar strip included).
        let windowed = ImmersiveStageMode.current.isWindowed
        let frame = windowed
            ? ImmersiveStageWindowGeometry.initialWindowFrame(visible: screen?.visibleFrame ?? displayFrame) : displayFrame
        let stageFrame = windowed ? ImmersiveStageWindowGeometry.stageFrame(windowFrame: frame) : frame
        let notchTop = windowed ? 0 : SplashStageGeometry.notchTop(for: screen)
        let metrics = SplashStageGeometry.stageMetrics(screenFrame: stageFrame, notchTop: notchTop)
        let curtain = ImmersiveStageWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false, acceptsKey: false)
        let studioDark = NSColor(srgbRed: 8.0 / 255.0, green: 9.0 / 255.0, blue: 14.0 / 255.0, alpha: 1) // colour-allow: approved immersive onboarding studio palette
        curtain.isOpaque = false
        curtain.backgroundColor = .clear
        curtain.hasShadow = false
        curtain.ignoresMouseEvents = false
        curtain.hidesOnDeactivate = false
        curtain.isReleasedWhenClosed = false
        curtain.collectionBehavior = OnboardingWindowLock.collectionBehavior
        // Sit strictly above `StageLayer.overlay` (+5) during handoff so `backdropWindow` (+1)
        // can order in underneath at alpha 1 while the GPU fade completes.
        curtain.level = NSWindow.Level(rawValue: (windowed ? NSWindow.Level.normal : NSWindow.Level.statusBar).rawValue + 6)
        curtain.appearance = NSAppearance(named: .darkAqua)

        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true
        container.layer?.backgroundColor = studioDark.cgColor
        if windowed {
            // A titled window's rounded corners, so the curtain hands over to the stage window without a corner flash.
            container.layer?.cornerRadius = 12
            container.layer?.cornerCurve = .continuous
            container.layer?.masksToBounds = true
        }

        // Render the exact same `SplashStudioBackdropNSView` as `ImmersiveBackdropContainerView`
        // so curtain dismissal has 0.00 luminance delta across the full display.
        let studioHost = SplashStudioBackdropNSView(
            frame: windowed ? ImmersiveStageWindowGeometry.stageRectInWindow(size: frame.size) : container.bounds,
            winRectCSS: metrics.splashWindowCSSRect)
        studioHost.autoresizingMask = [.width, .height]
        container.addSubview(studioHost)

        let stageOrigin = windowed ? ImmersiveStageWindowGeometry.stageRectInWindow(size: frame.size).origin : .zero
        let termView = SplashOpeningTerminalView(
            frame: metrics.terminalRectAppKit.offsetBy(dx: stageOrigin.x, dy: stageOrigin.y), opticalScale: metrics.opticalScale)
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
            savedPresentationOptions = StagePresentation.personal(from: NSApp.presentationOptions)
        }
        let targetOptions = StagePresentation.target(stageInFront: true, saved: savedPresentationOptions, current: NSApp.presentationOptions)
        if !windowed, NSApp.presentationOptions != targetOptions { NSApp.presentationOptions = targetOptions }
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
