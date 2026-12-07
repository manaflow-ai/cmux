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
/// there is a fill and a 1 pt rim. Over a dark backing this draws those, measured from the one-line
/// glass over black and over a 27 gray, so the field keeps that look as it grows. Over a light
/// theme's backing the glass turns light and already keeps one look at every height, so the field
/// stays glass there (`ComposerFieldLook.current(over:)`). The paperclip and voice circles beside
/// it stay real glass: they are always 40 pt.
struct ComposerFieldSurface: ViewModifier {
    let cornerRadius: CGFloat
    /// What the dock paints behind the field: the terminal theme's background.
    let backing: UIColor

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let look = ComposerFieldLook.current(over: backing, reduceTransparency: reduceTransparency,
                                             increasedContrast: contrast == .increased)
        // One view structure for both: the backing follows the Mac's theme live, and a branch
        // change would make a new text view and drop the keyboard.
        content
            .background {
                let drawn = look ?? .glass26
                ZStack {
                    shape.inset(by: ComposerFieldLook.rimWidth).fill(drawn.fill)
                    ForEach(drawn.rim.indices, id: \.self) { ring in
                        shape.inset(by: CGFloat(ring) * ComposerFieldLook.ringWidth)
                            .strokeBorder(drawn.rim[ring], lineWidth: ComposerFieldLook.ringWidth)
                    }
                }
                .opacity(look == nil ? 0 : 1)
            }
            .glassEffect(look == nil ? .regular.interactive() : .identity, in: shape)
    }
}

extension View {
    /// The composer field's surface over the dock's `backing` (`ComposerFieldSurface`).
    func composerFieldSurface(cornerRadius: CGFloat, backing: UIColor) -> some View {
        modifier(ComposerFieldSurface(cornerRadius: cornerRadius, backing: backing))
    }
}

/// The one-line glass field's fill and rim, per system, backing and setting (`ComposerFieldSurface`).
/// Each color is what the glass adds over the backing: measured over black and over a 27 gray,
/// solved for the color and opacity that give both (iOS 26.5, 17 Pro Max).
struct ComposerFieldLook: Equatable {
    /// The fill inside the rim.
    let fill: Color
    /// The rim's rings, outermost first, one pixel each at 3x.
    let rim: [Color]

    static let ringWidth: CGFloat = 1.0 / 3.0
    static let rimWidth: CGFloat = 1

    /// iOS 26, a dark backing (the field is always in the dark style): the one-line glass over
    /// black reads fill 19 and rim 47, 39, 32 from the edge in; over a 27 gray, 26 and 56, 49, 40.
    static let glass26 = ComposerFieldLook(
        fill: Color(white: 0.1004, opacity: 0.741),
        rim: [Color(white: 0.2765, opacity: 0.667), Color(white: 0.2427, opacity: 0.630), Color(white: 0.1784, opacity: 0.704)])

    /// iOS 26 with Reduce Transparency or Increase Contrast: the one-line glass turns opaque, fill
    /// 20 and rim 48, 41, 33 over black and over a 27 gray alike.
    static let glass26Opaque = ComposerFieldLook(
        fill: Color(white: 20.0 / 255),
        rim: [Color(white: 48.0 / 255), Color(white: 41.0 / 255), Color(white: 33.0 / 255)])

    /// The brightest backing (luma, 0-255) the drawn look stands in for. Over Solarized Dark's
    /// navy (33) it reads within 3 of the glass; a mid gray (128) turns the glass to fill 88, and
    /// Solarized Light's cream (239) to fill 251, which the drawn colors cannot give.
    static let darkBackingLimit: Double = 56

    /// The drawn look for a field over `backing`, or nil where the field keeps the system's glass:
    /// iOS 27 (its glass keeps one look at every height and adapts to what is behind it), and a
    /// backing brighter than ``darkBackingLimit``.
    static func current(over backing: UIColor, reduceTransparency: Bool, increasedContrast: Bool) -> ComposerFieldLook? {
        if #available(iOS 27.0, *) { return nil }
        guard let luma = luma(backing), luma <= darkBackingLimit else { return nil }
        return reduceTransparency || increasedContrast ? glass26Opaque : glass26
    }

    /// `color`'s luma (Rec. 601 over its sRGB components), 0-255; nil when it has none.
    static func luma(_ color: UIColor) -> Double? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        return (0.299 * Double(red) + 0.587 * Double(green) + 0.114 * Double(blue)) * 255
    }
}
#endif
