#if os(iOS)
public import SwiftUI

/// The interactive glass's light under a finger, for a composer field that draws its own surface: a
/// soft white glow centered on the touch that follows it, flares as the finger lands and settles
/// while it stays, and fades as it lifts (``ComposerFieldLook``'s touch light). Clipped to the
/// field's shape inside its rim, so it lies over the fill and under the text.
///
/// One view for every drawn field: the terminal's (`ComposerFieldSurface`, SwiftUI) lays it between
/// its fill and rim, and Chief's and New Message's (``ComposerFieldSurfaceView``, UIKit) hosts it over
/// its rings. `press` points are in the field's own space.
public struct ComposerTouchLight: View {
    private let press: ComposerFieldPress
    private let cornerRadius: CGFloat

    public init(press: ComposerFieldPress, cornerRadius: CGFloat) {
        self.press = press
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let radius = ComposerFieldLook.touchLightRadius
        let down = press.isDown
        Circle()
            .fill(RadialGradient(stops: ComposerFieldLook.touchLightStops, center: .center, startRadius: 0, endRadius: radius))
            .frame(width: 2 * radius, height: 2 * radius)
            .position(press.point)
            .keyframeAnimator(initialValue: 0.0, trigger: press.touches) { light, level in
                light.opacity(level)
            } keyframes: { _ in
                KeyframeTrack {
                    LinearKeyframe(1.0, duration: ComposerFieldLook.touchFlare)
                    CubicKeyframe(ComposerFieldLook.touchHeld, duration: ComposerFieldLook.touchSettle)
                }
            }
            .opacity(down ? 1 : 0)
            // motion: allow an opacity fade: nothing moves, so it stays with Reduce Motion, as the glass's own light does.
            .animation(down ? nil : .easeOut(duration: ComposerFieldLook.touchFade), value: down)
            .clipShape(shape.inset(by: ComposerFieldLook.rimWidth))
            .allowsHitTesting(false)
    }
}
#endif
