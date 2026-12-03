import SwiftUI
import UIKit

/// The Mac's workspace color swatch: one of its nine palette names (a hue and a relative chroma
/// each, as the Mac draws its own swatch) or a custom `#RRGGBB`.
public enum WorkspaceSwatch {
    private static func hueAndChroma(_ name: String) -> (hue: Double, chroma: Double)? {
        switch name.lowercased() {
        case "grey": (0, 0)
        case "blue": (214, 1)
        case "red": (4, 1)
        case "yellow": (46, 1)
        case "green": (136, 0.9)
        case "pink": (330, 0.95)
        case "purple": (272, 0.9)
        case "cyan": (186, 0.9)
        case "orange": (24, 1)
        default: nil
        }
    }

    /// A palette name's color, or nil for a name the palette does not have.
    public static func color(named name: String) -> Color? {
        guard let (hue, chroma) = hueAndChroma(name) else { return nil }
        return Color(UIColor { traits in
            let dark = traits.userInterfaceStyle == .dark
            return UIColor(hue: hue / 360, saturation: (dark ? 0.40 : 0.42) * chroma, brightness: dark ? 0.68 : 0.64, alpha: 1)
        })
    }

    /// A stored color: a palette name, or `#RRGGBB`. Nil for none and for a value that is neither.
    public static func color(stored: String?) -> Color? {
        guard let stored else { return nil }
        if let palette = color(named: stored) { return palette }
        guard stored.hasPrefix("#"), let custom = RGBA(hex: stored) else { return nil }
        return Color(red: custom.red, green: custom.green, blue: custom.blue)
    }

    /// A menu icon: a filled 16 pt circle in the color (a menu draws images, not shapes), the same
    /// in both appearances because a menu's image is drawn once.
    @MainActor public static func image(named name: String) -> Image {
        let key = name.lowercased()
        if let image = images[key] { return Image(uiImage: image) }
        let (hue, chroma) = hueAndChroma(key) ?? (0, 0)
        let fill = UIColor(hue: hue / 360, saturation: 0.42 * chroma, brightness: 0.64, alpha: 1)
        let size = CGSize(width: 16, height: 16)
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            fill.setFill()
            UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).fill()
        }.withRenderingMode(.alwaysOriginal)
        images[key] = image
        return Image(uiImage: image)
    }

    @MainActor private static var images: [String: UIImage] = [:]
}

/// A line of text that says something is under way: the text in the secondary label color with a
/// band of the primary label color sweeping across it, leading to trailing, once per
/// `Motion.shimmerPeriod`. The phase comes from the clock, so every such line on screen moves
/// together and a row that scrolls back in is in step. Still under Reduce Motion.
public struct ShimmeringText: View {
    let text: Text
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(_ text: Text) {
        self.text = text
    }

    public var body: some View {
        text
            .foregroundStyle(Palette.label2)
            .overlay {
                if !reduceMotion {
                    TimelineView(.animation) { timeline in
                        let period = Motion.shimmerPeriod
                        let phase = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
                        text
                            .foregroundStyle(Palette.label)
                            .mask { ShimmerBand(phase: phase) }
                    }
                    .accessibilityHidden(true)
                }
            }
    }
}

/// The band a ``ShimmeringText`` shows its highlight through: 40% of the line wide (30 pt at
/// least), fading out at both of its edges.
private struct ShimmerBand: View {
    let phase: Double

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width * 0.4, 30)
            LinearGradient(colors: [.clear, .black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: width)
                .offset(x: -width + (proxy.size.width + width) * phase)
        }
    }
}
