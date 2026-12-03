import SwiftUI
import UIKit

/// An sRGB color value.
public struct RGBA: Sendable, Hashable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// `0xRRGGBB` with an optional alpha.
    public init(_ hex: UInt32, alpha: Double = 1) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            alpha: alpha
        )
    }

    /// `#RRGGBB` (the form a team color is stored in). Nil when the text is not six hex digits.
    public init?(hex: String, alpha: Double = 1) {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit), let value = UInt32(digits, radix: 16) else { return nil }
        self.init(value, alpha: alpha)
    }

    /// What a stored color that cannot be read draws as: mid gray.
    public static let unreadable = RGBA(red: 0.5, green: 0.5, blue: 0.5)

    /// `#RRGGBB`, with the alpha as a percentage when it is not opaque (`#EBEBF5 60%`).
    public var hexString: String {
        func byte(_ value: Double) -> Int { Int((min(max(value, 0), 1) * 255).rounded()) }
        let hex = String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
        return alpha >= 1 ? hex : "\(hex) \(Int((alpha * 100).rounded()))%"
    }

    public var uiColor: UIColor { UIColor(red: red, green: green, blue: blue, alpha: alpha) }

    /// WCAG relative luminance of the opaque color.
    public var luminance: Double {
        func channel(_ value: Double) -> Double {
            value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(red) + 0.7152 * channel(green) + 0.0722 * channel(blue)
    }

    /// This color drawn over an opaque `ground`.
    public func composited(over ground: RGBA) -> RGBA {
        RGBA(
            red: red * alpha + ground.red * (1 - alpha),
            green: green * alpha + ground.green * (1 - alpha),
            blue: blue * alpha + ground.blue * (1 - alpha)
        )
    }

    /// WCAG contrast ratio of this color (composited) on an opaque `ground`.
    public func contrast(on ground: RGBA) -> Double {
        let a = composited(over: ground).luminance, b = ground.luminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}

/// One semantic color: a dark and a light value, and optional Increase Contrast values.
///
/// It is a `ShapeStyle`, so a view takes it directly (`.foregroundStyle(Palette.label2)`,
/// `.background(Palette.surface)`), and it resolves from the view's own environment: a subtree
/// forced into the other appearance draws that appearance's value. UIKit takes `uiColor`.
public struct ColorToken: ShapeStyle, Sendable, Hashable {
    public let dark: RGBA
    public let light: RGBA
    public let darkHighContrast: RGBA?
    public let lightHighContrast: RGBA?

    public init(dark: RGBA, light: RGBA, darkHighContrast: RGBA? = nil, lightHighContrast: RGBA? = nil) {
        self.dark = dark
        self.light = light
        self.darkHighContrast = darkHighContrast
        self.lightHighContrast = lightHighContrast
    }

    /// One value in both appearances.
    public init(_ value: RGBA) {
        self.init(dark: value, light: value)
    }

    public func value(dark isDark: Bool, highContrast: Bool) -> RGBA {
        if isDark { return highContrast ? darkHighContrast ?? dark : dark }
        return highContrast ? lightHighContrast ?? light : light
    }

    public func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        let value = value(
            dark: environment.colorScheme == .dark,
            highContrast: environment.colorSchemeContrast == .increased
        )
        return Color.Resolved(
            colorSpace: .sRGB,
            red: Float(value.red), green: Float(value.green), blue: Float(value.blue), opacity: Float(value.alpha)
        )
    }

    /// A dynamic `UIColor` that resolves per trait collection.
    public var uiColor: UIColor {
        UIColor { traits in
            value(dark: traits.userInterfaceStyle == .dark, highContrast: traits.accessibilityContrast == .high).uiColor
        }
    }

    /// The token as a dynamic SwiftUI `Color`, for APIs that take only `Color`.
    public var color: Color { Color(uiColor: uiColor) }
}
