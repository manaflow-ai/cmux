public import AppKit

/// How every menu and menu-like popover leaves, in every ``MenuStyle``: as the system menu does on
/// macOS 26/27, measured on cmux-lawrence-2 (Prototypes/MenuMotionProbe: the window's alpha read from the
/// window server every frame, and the picked row's pixels, 2026-12-03).
///
/// - Open: none. The card is at full size and opacity in the frame of the click (``NSWindow/openPopup(pivot:)``).
/// - Close: opacity only, no scale and no movement, along ``opacityKeyframes`` at one step per 1/120 s:
///   225 ms, an ease-out that starts steep and ends in a long tail (AppKit's own per-frame alpha steps).
/// - A picked row blinks first: its highlight goes off for ``blinkOff`` and back on for ``blinkOn``, then the
///   fade starts. AppKit runs the row's action after the fade; cmux runs it when the fade starts (``GlassMenu``),
///   so a pick never waits on the fade.
/// - Submenus: Right and Left open and close one at once; a whole-chain close fades every open menu together.
/// - Reduce Motion keeps the fade (it is opacity only, as the system's is); Animations off closes at once.
public enum MenuDismissMotion {
    /// The window's alpha at each 1/120 s step of the system menu's close, first to last (measured).
    public static let opacityKeyframes: [Float] = [
        1, 0.961, 0.918, 0.861, 0.790, 0.712, 0.631, 0.553, 0.481, 0.415, 0.357, 0.305, 0.259, 0.219,
        0.183, 0.152, 0.125, 0.101, 0.081, 0.063, 0.048, 0.036, 0.025, 0.017, 0.010, 0.005, 0.002, 0,
    ]

    /// One keyframe step: the system steps the alpha once per frame of a 120 Hz display.
    public static let frameInterval: CFTimeInterval = 1.0 / 120

    /// The close's length: 27 steps of 1/120 s, 225 ms (measured 218-225 ms on four closes).
    public static var duration: CFTimeInterval { CFTimeInterval(opacityKeyframes.count - 1) * frameInterval }

    /// A picked row's highlight is off this long first (measured 68-75 ms).
    public static let blinkOff: TimeInterval = 0.070
    /// Then on again this long before the fade starts (measured 42-50 ms).
    public static let blinkOn: TimeInterval = 0.045

    /// The pointer rests on a submenu's row this long before the system opens it (measured 215 ms; a
    /// keyboard highlight 225 ms). cmux opens a hovered submenu at once today.
    public static let measuredSubmenuHoverDelay: TimeInterval = 0.215

    /// The page twin of ``opacityKeyframes`` (webviews `ui/popupSurface.css`, `--menu-dismiss-easing`):
    /// the same steps as CSS `linear()` stops of the faded share.
    public static var cssEasing: String {
        "linear(" + opacityKeyframes.map { value in
            var text = String(format: "%.3f", 1 - Double(value))
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
            return text
        }.joined(separator: ", ") + ")"
    }

    /// The close as one Core Animation keyframe animation of `opacity`, holding 0 at the end.
    public static func fadeAnimation() -> CAKeyframeAnimation {
        // The callers gate it on Motion.canAnimate and Motion.overlays (Animations off closes at once).
        // motion: allow the system menu's measured per-frame close steps, a curve no Motion token draws; gated by its callers
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = opacityKeyframes.map { NSNumber(value: $0) }
        animation.keyTimes = opacityKeyframes.indices.map { NSNumber(value: Double($0) / Double(opacityKeyframes.count - 1)) }
        animation.calculationMode = .linear
        animation.duration = duration
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        return animation
    }
}
