#if os(iOS)
import SwiftUI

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
/// The dock's backing is solid (`TerminalViewController.bottomBacking`): nothing scrolls behind
/// the field, so the glass has nothing to bend, and its look there is a fill and a 1 pt rim. This
/// draws those, measured from the one-line glass over black and over a 27 gray, so the field
/// keeps that look as it grows. The paperclip and voice circles beside it stay real glass: they
/// are always 40 pt.
struct ComposerFieldSurface: ViewModifier {
    let cornerRadius: CGFloat

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        // One branch per system, never per setting, so a setting change keeps the text view.
        if ComposerFieldLook.drawsField {
            let look = ComposerFieldLook.current(reduceTransparency: reduceTransparency,
                                                 increasedContrast: contrast == .increased)
            content.background {
                ZStack {
                    shape.inset(by: ComposerFieldLook.rimWidth).fill(look.fill)
                    ForEach(look.rim.indices, id: \.self) { ring in
                        shape.inset(by: CGFloat(ring) * ComposerFieldLook.ringWidth)
                            .strokeBorder(look.rim[ring], lineWidth: ComposerFieldLook.ringWidth)
                    }
                }
                // Hit-testable, as the glass was: a touch on the field's edge stays in the field.
            }
        } else {
            content.glassSurface(in: shape)
        }
    }
}

extension View {
    /// The composer field's surface (`ComposerFieldSurface`).
    func composerFieldSurface(cornerRadius: CGFloat) -> some View {
        modifier(ComposerFieldSurface(cornerRadius: cornerRadius))
    }
}

/// The one-line glass field's fill and rim, per system and setting (`ComposerFieldSurface`).
/// Each color is what the glass adds over the backing: measured over black and over a 27 gray,
/// solved for the color and opacity that give both (iOS 26.5, 17 Pro Max).
struct ComposerFieldLook: Equatable {
    /// The fill inside the rim.
    let fill: Color
    /// The rim's rings, outermost first, one pixel each at 3x.
    let rim: [Color]

    static let ringWidth: CGFloat = 1.0 / 3.0
    static let rimWidth: CGFloat = 1

    /// iOS 26, dark (the terminal's dock is always dark): the one-line glass over black reads
    /// fill 19 and rim 47, 39, 32 from the edge in; over a 27 gray, 26 and 56, 49, 40.
    static let glass26 = ComposerFieldLook(
        fill: Color(white: 0.1004, opacity: 0.741),
        rim: [Color(white: 0.2765, opacity: 0.667), Color(white: 0.2427, opacity: 0.630), Color(white: 0.1784, opacity: 0.704)])

    /// Whether the field draws this look (iOS 26) or keeps the system's glass.
    static var drawsField: Bool {
        if #available(iOS 27.0, *) { return false }
        return true
    }

    /// iOS 26 with Reduce Transparency or Increase Contrast: the one-line glass turns opaque, fill
    /// 20 and rim 48, 41, 33 over black and over a 27 gray alike.
    static let glass26Opaque = ComposerFieldLook(
        fill: Color(white: 20.0 / 255),
        rim: [Color(white: 48.0 / 255), Color(white: 41.0 / 255), Color(white: 33.0 / 255)])

    /// The look for the current settings.
    static func current(reduceTransparency: Bool, increasedContrast: Bool) -> ComposerFieldLook {
        reduceTransparency || increasedContrast ? glass26Opaque : glass26
    }
}
#endif
