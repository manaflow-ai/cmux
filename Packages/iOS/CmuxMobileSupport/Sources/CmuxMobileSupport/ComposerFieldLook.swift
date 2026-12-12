#if os(iOS)
public import SwiftUI
public import UIKit

/// The look of a one-line Liquid Glass composer field, which a taller field draws in place of the
/// glass on iOS 26, and the light a finger leaves on it (``ComposerTouchLight``, from
/// ``ComposerFieldPress``). One path for every composer: the terminal's field (SwiftUI,
/// `ComposerFieldSurface` in CmuxMobileTerminal), Chief's and New Message's (UIKit,
/// ``ComposerFieldSurfaceView`` in `ConversationComposerView`).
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

    /// What a one-line glass field reads over a gray backing (iOS 26.5, 17 Pro Max, dark style, a lab
    /// screen of real glass fields), 0-255: the rim's rings from the edge in, then the fill.
    struct Reading: Sendable {
        let backing: Double
        let rim: [Double]
        let fill: Double
    }

    /// The one-line glass over grays from black to 192, past the brightest dark backing (a gray of
    /// 187 is the last one with dark chrome). The glass steps between 64 and 80 (fill 41, 48, 54 and 55
    /// over 64, 72, 75 and 80); the readings keep the step.
    static let oneLineGlass: [Reading] = [
        Reading(backing: 0, rim: [47, 39, 32], fill: 19),
        Reading(backing: 16, rim: [51, 44, 36], fill: 23),
        Reading(backing: 27, rim: [56, 49, 40], fill: 26),
        Reading(backing: 32, rim: [59, 50, 42], fill: 28),
        Reading(backing: 40, rim: [62, 53, 45], fill: 31),
        Reading(backing: 48, rim: [66, 58, 49], fill: 34),
        Reading(backing: 56, rim: [71, 62, 52], fill: 37),
        Reading(backing: 64, rim: [74, 66, 56], fill: 41),
        Reading(backing: 72, rim: [84, 74, 64], fill: 48),
        Reading(backing: 75, rim: [90, 80, 71], fill: 54),
        Reading(backing: 80, rim: [93, 82, 72], fill: 55),
        Reading(backing: 88, rim: [101, 90, 79], fill: 62),
        Reading(backing: 96, rim: [110, 99, 87], fill: 69),
        Reading(backing: 104, rim: [118, 106, 94], fill: 75),
        Reading(backing: 112, rim: [125, 113, 100], fill: 81),
        Reading(backing: 120, rim: [130, 118, 105], fill: 85),
        Reading(backing: 128, rim: [135, 122, 108], fill: 88),
        Reading(backing: 144, rim: [141, 128, 114], fill: 93),
        Reading(backing: 160, rim: [145, 131, 118], fill: 97),
        Reading(backing: 192, rim: [152, 138, 123], fill: 102),
    ]

    /// How the glass carries a colored backing's color into one element (the fill or a ring): each
    /// channel's distance from the backing's luma, times `gain + gainPerLevel * luma`, added to the gray
    /// reading at that luma. A ring brightens the distance (the glass's vibrancy), and its bright side
    /// levels off past `knee` over `softness` (Borland's 0xa4 blue reads 208 on the outer ring, not 255).
    struct Chroma: Sendable {
        let gain: Double
        let gainPerLevel: Double
        let knee: Double
        let softness: Double

        func value(gray: Double, channel: Double, luma: Double) -> Double {
            let raw = gray + (gain + gainPerLevel * luma) * (channel - luma)
            let knee = max(knee, gray)
            let leveled = raw <= knee ? raw : knee + (raw - knee) * softness / (softness + raw - knee)
            return min(255, max(0, leveled))
        }
    }

    /// Fitted to the one-line glass over the 37 bundled dark Mac themes whose background has a channel
    /// above 64, ramps of one channel and mixed colors (iOS 26.5): the fill within 3.2 of the glass on
    /// every channel, the rings within 8.3 over Unikitty's pink (the most saturated) and within 3 over
    /// most themes.
    static let fillChroma = Chroma(gain: 0.725, gainPerLevel: -0.0014, knee: 255, softness: 1)
    static let rimChroma: [Chroma] = [
        Chroma(gain: 1.645, gainPerLevel: -0.0024, knee: 170, softness: 60),
        Chroma(gain: 1.38, gainPerLevel: -0.0019, knee: 130, softness: 140),
        Chroma(gain: 1.12, gainPerLevel: -0.0015, knee: 100, softness: 220),
    ]

    /// Whether `backing` is dark: relative luminance below one half, the rule the terminal page picks
    /// its dark chrome by (`CmuxMobileTerminalTheme.isDark`), and with it the glass's dark style.
    /// `backing` is resolved.
    public static func isDark(_ backing: UIColor) -> Bool {
        guard let channels = levels(backing) else { return false }
        let luminance = 0.2126 * linearLight(channels[0]) + 0.7152 * linearLight(channels[1]) + 0.0722 * linearLight(channels[2])
        return luminance < 0.5
    }

    /// The one-line glass over `backing` on iOS 26: for each ring and the fill, the gray reading at the
    /// backing's luma, then the backing's color (``Chroma``). Over a gray it is the reading itself; over
    /// Solarized Dark, Catppuccin Frappé or Tomorrow Night Blue it is within 2 of the real glass on every
    /// channel. Nil for a light backing (``isDark(_:)``), where the glass turns light. `backing` is a
    /// resolved color (a dynamic one resolves to its light form here).
    public static func glass26(over backing: UIColor) -> ComposerFieldLook? {
        guard isDark(backing), let channels = levels(backing) else { return nil }
        let luma = Self.luma(channels)
        func element(_ value: (Reading) -> Double, _ chroma: Chroma) -> Color {
            let gray = interpolate(luma, value)
            return color(channels.map { chroma.value(gray: gray, channel: $0, luma: luma) })
        }
        return ComposerFieldLook(fill: element({ $0.fill }, fillChroma),
                                 rim: (0..<3).map { ring in element({ $0.rim[ring] }, rimChroma[ring]) })
    }

    /// iOS 26 with Reduce Transparency or Increase Contrast: the one-line glass turns opaque, rim 48, 41,
    /// 33 and fill 20 over any gray, and a colored backing tints it, each channel's distance from the
    /// backing's luma times these gains. Over Tomorrow Night Blue the fill reads 11, 21, 33, over Hot
    /// Dog Stand's red 59, 10, 5 (iOS 26.5): within 3 of the glass over every dark theme with Reduce
    /// Transparency, and with Increase Contrast within 3.4 on the fill and 7 on the rim (Unikitty).
    static let opaqueGray: [Double] = [48, 41, 33, 20]
    static let opaqueGain: [Double] = [0.634, 0.524, 0.427, 0.268]

    /// The opaque one-line look over `backing` (Reduce Transparency, Increase Contrast), resolved.
    public static func opaque26(over backing: UIColor) -> ComposerFieldLook {
        let channels = levels(backing) ?? [0, 0, 0]
        let luma = Self.luma(channels)
        func element(_ index: Int) -> Color {
            color(channels.map { min(255, max(0, opaqueGray[index] + opaqueGain[index] * ($0 - luma))) })
        }
        return ComposerFieldLook(fill: element(3), rim: (0..<3).map(element))
    }

    /// The opaque look over black, or any gray: fill 20 and rim 48, 41, 33.
    public static let glass26Opaque = opaque26(over: .black)

    /// The drawn look for a field over `backing` (resolved), or nil where the field keeps the
    /// system's glass: before iOS 26 (no Liquid Glass), iOS 27 (over a dark backing its fill, sides
    /// and bottom keep one look at every height, and it adapts to what is behind it), and a light
    /// backing (``isDark(_:)``).
    public static func current(over backing: UIColor, reduceTransparency: Bool, increasedContrast: Bool) -> ComposerFieldLook? {
        if #available(iOS 27.0, *) { return nil }
        guard #available(iOS 26.0, *), let look = glass26(over: backing) else { return nil }
        return reduceTransparency || increasedContrast ? opaque26(over: backing) : look
    }

    /// `backing`'s sRGB levels (0-255), or nil for a color with no RGB form.
    static func levels(_ backing: UIColor) -> [Double]? {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard backing.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else { return nil }
        return [red, green, blue].map { min(255, max(0, Double($0) * 255)) }
    }

    /// The Rec. 709 luma of sRGB levels (0-255): the level a screenshot of that color reads.
    static func luma(_ channels: [Double]) -> Double {
        0.2126 * channels[0] + 0.7152 * channels[1] + 0.0722 * channels[2]
    }

    private static func color(_ channels: [Double]) -> Color {
        Color(.sRGB, red: channels[0] / 255, green: channels[1] / 255, blue: channels[2] / 255)
    }

    /// An sRGB level (0-255) in linear light (0-1).
    public static func linearLight(_ level: Double) -> Double {
        let value = level / 255
        return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }

    /// `value` of the gray readings at `luma`, linear between the two readings around it.
    private static func interpolate(_ luma: Double, _ value: (Reading) -> Double) -> Double {
        let upper = max(1, oneLineGlass.firstIndex { $0.backing >= luma } ?? oneLineGlass.count - 1)
        let low = oneLineGlass[upper - 1], high = oneLineGlass[upper]
        let t = min(1, max(0, (luma - low.backing) / (high.backing - low.backing)))
        return value(low) + t * (value(high) - value(low))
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
    /// The interactive glass grows about 1.6 pt a side under a finger and springs back as it lifts
    /// (a spring of `touchFade` with this bounce); a drawn field does the same, not with Reduce Motion.
    public static let touchGrow: CGFloat = 1.6
    public static let touchGrowBounce: Double = 0.3

    /// Whether a field's surface stands out by ``touchGrow``: a finger down on a drawn look, without
    /// Reduce Motion. The terminal's SwiftUI surface and Chief's UIKit one both ask this.
    public static func grows(isDown: Bool, drawn: Bool, reduceMotion: Bool) -> Bool {
        isDown && drawn && !reduceMotion
    }
}
#endif
