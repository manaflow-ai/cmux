#if os(iOS)
public import SwiftUI
public import UIKit

/// The look of a one-line Liquid Glass composer field, which a taller field draws in place of the
/// glass on iOS 26, and the light a finger leaves on it. One path for every composer: the terminal's
/// field (SwiftUI, `ComposerFieldSurface` in CmuxMobileTerminal), Chief's and New Message's
/// (UIKit, ``ComposerFieldSurfaceView`` in `ConversationComposerView`).
///
/// Liquid Glass on iOS 26 draws a shape by the shape's own height. Over a 27 gray a 40-64 pt field
/// reads fill 26 and rim 56-57 (iOS 26.5, 17 Pro Max), an 84 pt one 34 and 63-70, a 161 pt one 26
/// and 53-60, and from about 200 pt on the rim is 68 on every edge (Aziz, 2026-12-06, TestFlight on
/// iOS 26.4: "I still [see the] glass border change after 7 lines"). Chief's field over black read
/// fill 19 and rim 46-47 at one line, 28 and 58-60 at three, 16 and 54-55 from about nine on. SwiftUI
/// and UIKit glass, interactive or not, in a container or not, and a fixed-size view whose glass shape
/// is a taller or shorter path all do the same (a lab screen that stepped one glass field through 20
/// heights, 13 variants). Over a solid dark backing the glass is a fill and a 1 pt rim of three rings,
/// so a field draws those for its backing (``current(over:reduceTransparency:increasedContrast:)``)
/// and keeps that look as it grows. Over a light backing the iOS 26 glass turns light and moves by at
/// most 6 as it grows, so the field stays glass there; iOS 27's glass keeps its fill and sides at
/// every height, and stays too.
public struct ComposerFieldLook: Equatable, Sendable {
    /// The fill inside the rim.
    public let fill: Color
    /// The rim's rings, outermost first, one pixel each at 3x.
    public let rim: [Color]

    public static let ringWidth: CGFloat = 1.0 / 3.0
    public static let rimWidth: CGFloat = 1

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
    public static let measuredBackingLimit: Double = 64

    /// The one-line glass over `backing` on iOS 26: each color channel of each ring and the fill
    /// interpolated in linear light between the two measured grays around it. Over Solarized Dark,
    /// One Dark and Nord, which it was not fitted to, it is within 1 of the real glass. Nil for a
    /// backing past ``measuredBackingLimit``. `backing` is a resolved color (a dynamic one resolves
    /// to its light form here).
    public static func glass26(over backing: UIColor) -> ComposerFieldLook? {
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
    public static let glass26Opaque = ComposerFieldLook(
        fill: Color(white: 20.0 / 255),
        rim: [Color(white: 48.0 / 255), Color(white: 41.0 / 255), Color(white: 33.0 / 255)])

    /// The drawn look for a field over `backing` (resolved), or nil where the field keeps the
    /// system's glass: before iOS 26 (no Liquid Glass), iOS 27 (over a dark backing its fill, sides
    /// and bottom keep one look at every height, and it adapts to what is behind it), and a backing
    /// past ``measuredBackingLimit``.
    public static func current(over backing: UIColor, reduceTransparency: Bool, increasedContrast: Bool) -> ComposerFieldLook? {
        if #available(iOS 27.0, *) { return nil }
        guard #available(iOS 26.0, *), let look = glass26(over: backing) else { return nil }
        return reduceTransparency || increasedContrast ? glass26Opaque : look
    }

    /// An sRGB level (0-255) in linear light (0-1).
    public static func linearLight(_ level: Double) -> Double {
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
    public static var touchLightStops: [Gradient.Stop] {
        [
            .init(color: .white.opacity(0.070), location: 0),
            .init(color: .white.opacity(0.058), location: 0.25),
            .init(color: .white.opacity(0.035), location: 0.5),
            .init(color: .white.opacity(0.014), location: 0.75),
            .init(color: .white.opacity(0), location: 1),
        ]
    }
    public static let touchLightRadius: CGFloat = 230
    public static let touchFlare: TimeInterval = 0.06
    public static let touchSettle: TimeInterval = 0.25
    public static let touchHeld: Double = 0.65
    public static let touchFade: TimeInterval = 0.3
    public static let touchGrow: CGFloat = 1.6
}
#endif
