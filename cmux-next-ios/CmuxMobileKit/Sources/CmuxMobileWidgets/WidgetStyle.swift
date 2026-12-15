#if canImport(SwiftUI)
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Maps the strings a script uses for colors, fonts and alignment onto SwiftUI. Unknown
/// values fall back to a default rather than failing the widget.
enum WidgetStyle {
    static let palette: [String: Color] = [
        "accent": .accentColor, "primary": .primary, "secondary": .secondary,
        "red": .red, "orange": .orange, "yellow": .yellow, "green": .green, "mint": .mint,
        "teal": .teal, "cyan": .cyan, "blue": .blue, "indigo": .indigo, "purple": .purple,
        "pink": .pink, "brown": .brown, "gray": .gray, "white": .white, "black": .black,
        "clear": .clear,
        // cmux's own: Claude's and Codex's brand tints.
        "claude": Color(red: 0.85, green: 0.47, blue: 0.34), "codex": Color(red: 0.36, green: 0.45, blue: 0.98),
    ]

    static func color(_ name: String) -> Color? {
        let key = name.trimmingCharacters(in: .whitespaces).lowercased()
        if let color = palette[key] { return color }
        if key.hasPrefix("#") { return hex(String(key.dropFirst())) }
        if let status = statusColorNames[key] { return palette[status] }
        return nil
    }

    static let statusColorNames: [String: String] = [
        "running": "green", "working": "green", "waiting": "orange", "needs": "orange",
        "idle": "gray", "done": "blue", "failed": "red", "error": "red",
        "passing": "green", "failing": "red", "pending": "yellow", "merged": "purple",
        "open": "green", "draft": "gray", "closed": "red", "none": "gray",
    ]

    static func statusColorName(_ status: String?) -> String {
        statusColorNames[(status ?? "").lowercased()] ?? "gray"
    }

    static func foreground(_ name: String?) -> AnyShapeStyle {
        switch name?.lowercased() {
        case nil, "primary": AnyShapeStyle(.primary)
        case "secondary": AnyShapeStyle(.secondary)
        case "tertiary": AnyShapeStyle(.tertiary)
        case let other?: color(other).map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary)
        }
    }

    static func hex(_ text: String) -> Color? {
        guard text.count == 6 || text.count == 8, let value = UInt64(text, radix: 16) else { return nil }
        let hasAlpha = text.count == 8
        let r = Double((value >> (hasAlpha ? 24 : 16)) & 0xFF) / 255
        let g = Double((value >> (hasAlpha ? 16 : 8)) & 0xFF) / 255
        let b = Double((value >> (hasAlpha ? 8 : 0)) & 0xFF) / 255
        let a = hasAlpha ? Double(value & 0xFF) / 255 : 1
        return Color(red: r, green: g, blue: b, opacity: a)
    }

    /// A color name, a `["#from", "#to"]` gradient, or `{ light, dark }` / `{ from, to }`.
    @ViewBuilder static func background(_ value: WidgetValue?) -> some View {
        switch value {
        case .string(let name)?:
            if let color = color(name) { color } else { Color.clear }
        case .array(let stops)?:
            LinearGradient(colors: stops.compactMap { $0.string.flatMap(color) }, startPoint: .topLeading, endPoint: .bottomTrailing)
        case .object(let object)?:
            if let light = object["light"]?.string.flatMap(color), let dark = object["dark"]?.string.flatMap(color) {
                AdaptiveFill(light: light, dark: dark)
            } else {
                LinearGradient(
                    colors: [object["from"]?.string.flatMap(color) ?? .clear, object["to"]?.string.flatMap(color) ?? .clear],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                )
            }
        default:
            Color.clear
        }
    }

    static func font(_ node: WidgetNode) -> Font {
        let design: Font.Design = switch node.string("design") ?? node.string("font") {
        case "rounded": .rounded
        case "mono", "monospaced", "pixel": .monospaced
        case "serif": .serif
        default: .default
        }
        let weight = weight(node.string("weight"))
        if let size = node.number("size") {
            return .system(size: CGFloat(min(max(size, 6), 96)), weight: weight ?? .regular, design: design)
        }
        let style: Font.TextStyle = switch node.string("style") {
        case "largeTitle": .largeTitle
        case "title": .title
        case "title2": .title2
        case "title3": .title3
        case "headline": .headline
        case "subheadline": .subheadline
        case "callout": .callout
        case "caption": .caption
        case "caption2": .caption2
        case "footnote": .footnote
        default: .body
        }
        return .system(style, design: design, weight: weight)
    }

    static func weight(_ name: String?) -> Font.Weight? {
        switch name {
        case "ultralight": .ultraLight
        case "thin": .thin
        case "light": .light
        case "regular": .regular
        case "medium": .medium
        case "semibold": .semibold
        case "bold": .bold
        case "heavy": .heavy
        case "black": .black
        default: nil
        }
    }

    static func horizontal(_ name: String?) -> HorizontalAlignment {
        switch name {
        case "center": .center
        case "trailing": .trailing
        default: .leading
        }
    }

    static func vertical(_ name: String?) -> VerticalAlignment {
        switch name {
        case "top": .top
        case "bottom": .bottom
        case "baseline", "firstTextBaseline": .firstTextBaseline
        default: .center
        }
    }

    static func textAlignment(_ name: String?) -> TextAlignment {
        switch name {
        case "center": .center
        case "trailing": .trailing
        default: .leading
        }
    }

    static func frameAlignment(_ name: String) -> Alignment {
        switch name {
        case "center": .center
        case "top": .top
        case "bottom": .bottom
        case "leading": .leading
        case "trailing": .trailing
        case "topTrailing": .topTrailing
        case "bottomLeading": .bottomLeading
        case "bottomTrailing": .bottomTrailing
        default: .topLeading
        }
    }

    /// A SF Symbol the system has, or a neutral square.
    static func symbolName(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "square.dashed" }
        #if canImport(UIKit)
        return UIImage(systemName: name) == nil ? "square.dashed" : name
        #else
        return name
        #endif
    }

    /// Widgets may only open cmux itself or a web page: `cmux*://` and `https://`.
    static func safeURL(_ text: String) -> URL? {
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else { return nil }
        return scheme == "https" || scheme.hasPrefix("cmux") ? url : nil
    }
}

private struct AdaptiveFill: View {
    let light: Color
    let dark: Color
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        scheme == .dark ? dark : light
    }
}
#endif
