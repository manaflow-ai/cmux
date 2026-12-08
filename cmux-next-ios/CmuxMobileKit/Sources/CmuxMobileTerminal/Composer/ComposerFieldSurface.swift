#if os(iOS)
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
/// and a touch lights it the way the interactive glass does (`ComposerFieldPress`). Over a light
/// theme's backing the iOS 26 glass turns light and moves by at most 6 as it grows, so the field
/// stays glass there. A dark theme with a channel past the measured grays (64, as Catppuccin
/// Frappé's 0x46 blue) keeps the glass too, and with it the glass's height change. The paperclip
/// and voice circles beside it stay real glass: they are always 40 pt.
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

/// The one-line glass field's fill and rim, per system, backing and setting (`ComposerFieldSurface`).
struct ComposerFieldLook: Equatable {
    /// The fill inside the rim.
    let fill: Color
    /// The rim's rings, outermost first, one pixel each at 3x.
    let rim: [Color]

    static let ringWidth: CGFloat = 1.0 / 3.0
    static let rimWidth: CGFloat = 1

    /// What a one-line glass field reads over a gray backing (iOS 26.5, 17 Pro Max, a lab screen of
    /// real glass fields), 0-255: the rim's rings from the edge in, then the fill.
    struct Reading: Sendable {
        let backing: Double
        let rim: [Double]
        let fill: Double
    }

    /// The one-line glass over five grays, black to 64.
    static let oneLineGlass: [Reading] = [
        Reading(backing: 0, rim: [47, 39, 32], fill: 19),
        Reading(backing: 26.775, rim: [56, 49, 40], fill: 26),
        Reading(backing: 40, rim: [62, 53, 45], fill: 31),
        Reading(backing: 56, rim: [71, 62, 51], fill: 37),
        Reading(backing: 64, rim: [74, 66, 55], fill: 41),
    ]

    /// The brightest backing channel (0-255) the drawn look stands in for: the top of the measured
    /// grays. Past it the glass turns toward its light style (a mid gray of 128 gives fill 88, and
    /// Solarized Light's cream fill 251), which no drawn color can follow, so the field stays glass.
    static let measuredBackingLimit: Double = 64

    /// The one-line glass over `backing` on iOS 26: each color channel of each ring and the fill
    /// interpolated in linear light between the two measured grays around it. Over Solarized Dark,
    /// One Dark and Nord, which it was not fitted to, it is within 1 of the real glass. Nil for a
    /// backing past ``measuredBackingLimit``.
    static func glass26(over backing: UIColor) -> ComposerFieldLook? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard backing.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        let channels = [red, green, blue].map { max(0, Double($0) * 255) }
        guard channels.allSatisfy({ $0 <= measuredBackingLimit + 0.5 }) else { return nil }
        func element(_ value: (Reading) -> Double) -> Color {
            let linear = channels.map { interpolate(linearLight($0), value) }
            return Color(.sRGBLinear, red: linear[0], green: linear[1], blue: linear[2])
        }
        return ComposerFieldLook(fill: element { $0.fill }, rim: (0..<3).map { ring in element { $0.rim[ring] } })
    }

    /// iOS 26 with Reduce Transparency or Increase Contrast: the one-line glass turns opaque, fill
    /// 20 and rim 48, 41, 33 over black and over a 27 gray alike.
    static let glass26Opaque = ComposerFieldLook(
        fill: Color(white: 20.0 / 255),
        rim: [Color(white: 48.0 / 255), Color(white: 41.0 / 255), Color(white: 33.0 / 255)])

    /// The drawn look for a field over `backing`, or nil where the field keeps the system's glass:
    /// iOS 27 (over a dark theme its fill, sides and bottom keep one look at every height, and it
    /// adapts to what is behind it), and a backing past ``measuredBackingLimit``.
    static func current(over backing: UIColor, reduceTransparency: Bool, increasedContrast: Bool) -> ComposerFieldLook? {
        if #available(iOS 27.0, *) { return nil }
        guard let look = glass26(over: backing) else { return nil }
        return reduceTransparency || increasedContrast ? glass26Opaque : look
    }

    /// An sRGB level (0-255) in linear light (0-1).
    static func linearLight(_ level: Double) -> Double {
        let value = level / 255
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    private static func interpolate(_ backing: Double, _ value: (Reading) -> Double) -> Double {
        let points = oneLineGlass.map { (linearLight($0.backing), linearLight(value($0))) }
        let upper = max(1, points.firstIndex { $0.0 >= backing } ?? points.count - 1)
        let (x0, y0) = points[upper - 1], (x1, y1) = points[upper]
        return y0 + (backing - x0) / (x1 - x0) * (y1 - y0)
    }

    // The interactive glass under a finger (the every-line test's drag over a 16-line field,
    // iOS 26.5, 10 frames a second): at the touch the fill reads 15 + 17, half that about 110 pt
    // away and nothing past about 220 pt. It lands within a frame, is +11 0.2 s later with the
    // finger still down, and is gone 0.3 s after the finger lifts.

    /// White over the fill at the touch and outward: +17 over a fill of 15 at the center.
    static var touchLightStops: [Gradient.Stop] {
        [
            .init(color: .white.opacity(0.070), location: 0),
            .init(color: .white.opacity(0.058), location: 0.25),
            .init(color: .white.opacity(0.035), location: 0.5),
            .init(color: .white.opacity(0.014), location: 0.75),
            .init(color: .white.opacity(0), location: 1),
        ]
    }
    static let touchLightRadius: CGFloat = 230
    static let touchFlare: TimeInterval = 0.06
    static let touchSettle: TimeInterval = 0.25
    static let touchHeld: Double = 0.65
    static let touchFade: TimeInterval = 0.3
    static let touchGrow: CGFloat = 1.6
}
#endif
