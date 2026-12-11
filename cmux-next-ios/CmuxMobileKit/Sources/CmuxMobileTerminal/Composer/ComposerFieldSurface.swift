#if os(iOS)
import CmuxMobileSupport
import SwiftUI
import UIKit

/// The terminal composer field's surface: the look of a one-line Liquid Glass field at every
/// height.
///
/// Liquid Glass on iOS 26 draws a shape by the shape's own height. Over the dock's backing a
/// 40-64 pt field reads fill 26 and rim 56-57 (iOS 26.5, 17 Pro Max, over a 27 gray), an 84 pt
/// one 34 and 63-70, a 161 pt one 26 and 53-60, and from about 200 pt on the rim is 68 on every
/// edge (Aziz, 2026-12-06, TestFlight on iOS 26.4: "I still [see the] glass border change after
/// 7 lines"). SwiftUI and UIKit glass, interactive or not, in a container or not, and a fixed-size
/// view whose glass shape is a taller or shorter path all do the same (a lab screen that stepped one
/// glass field through 20 heights, 13 variants).
///
/// The dock's backing is solid (`TerminalViewController.bottomBacking`, the terminal theme's
/// background): nothing scrolls behind the field, so the glass has nothing to bend, and its look
/// there is a fill and a 1 pt rim. Over a dark backing this draws the one-line glass's fill and rim
/// for that backing (`ComposerFieldLook.glass26(over:)`), so the field keeps that look as it grows,
/// and a touch lights it the way the interactive glass does (`ComposerFieldPress`). That look follows
/// any dark theme, gray or colored (Catppuccin Frappé's slate, Tomorrow Night Blue's navy): the gray
/// glass at the backing's luma, tinted by its color. Over a light theme's backing (relative luminance
/// one half or more, where the page takes light chrome) the iOS 26 glass turns light and moves by at
/// most 6 as it grows, so the field stays glass there. The paperclip and voice circles beside it stay
/// real glass: they are always 40 pt, and the drawn field reads as they do.
struct ComposerFieldSurface: ViewModifier {
    let cornerRadius: CGFloat
    /// What the dock paints behind the field: the terminal theme's background.
    let backing: UIColor
    /// The finger on the field, for the drawn look's touch light; nil: none is tracked.
    let press: ComposerFieldPress?

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let look = ComposerFieldLook.current(over: backing, reduceTransparency: reduceTransparency,
                                             increasedContrast: contrast == .increased)
        // One view structure for both: the backing follows the Mac's theme live, and a branch
        // change would make a new text view and drop the keyboard.
        content
            .background {
                let drawn = look ?? .glass26Opaque
                ZStack {
                    shape.inset(by: ComposerFieldLook.rimWidth).fill(drawn.fill)
                    if look != nil, let press { touchLight(press, in: shape) }
                    // visible-only: the rim's three fixed rings, always drawn and never reordered, not a list.
                    ForEach(drawn.rim.indices, id: \.self) { ring in
                        shape.inset(by: CGFloat(ring) * ComposerFieldLook.ringWidth)
                            .strokeBorder(drawn.rim[ring], lineWidth: ComposerFieldLook.ringWidth)
                    }
                }
                .modifier(TouchGrow(press: look == nil || reduceMotion ? nil : press))
                .opacity(look == nil ? 0 : 1)
            }
            .glassEffect(look == nil ? .regular.interactive() : .identity, in: shape)
    }

    /// The interactive glass's light under a finger: a soft white glow centered on the touch that
    /// follows it, flares as the finger lands and settles while it stays, and fades as it lifts.
    private func touchLight(_ press: ComposerFieldPress, in shape: RoundedRectangle) -> some View {
        let radius = ComposerFieldLook.touchLightRadius
        let down = press.isDown
        return Circle()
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
            .animation(down ? nil : .easeOut(duration: ComposerFieldLook.touchFade), value: down)
            .clipShape(shape.inset(by: ComposerFieldLook.rimWidth))
            .allowsHitTesting(false)
    }
}

/// The interactive glass grows about 1.6 pt a side under a finger and settles back as it lifts; the
/// drawn surface does the same. Not with Reduce Motion.
private struct TouchGrow: ViewModifier {
    let press: ComposerFieldPress?

    func body(content: Content) -> some View {
        let down = press?.isDown ?? false
        content
            .padding(down ? -ComposerFieldLook.touchGrow : 0)
            .animation(.spring(duration: ComposerFieldLook.touchFade, bounce: 0.3), value: down)
    }
}

extension View {
    /// The composer field's surface over the dock's `backing` (`ComposerFieldSurface`).
    func composerFieldSurface(cornerRadius: CGFloat, backing: UIColor, press: ComposerFieldPress? = nil) -> some View {
        modifier(ComposerFieldSurface(cornerRadius: cornerRadius, backing: backing, press: press))
    }
}
#endif
