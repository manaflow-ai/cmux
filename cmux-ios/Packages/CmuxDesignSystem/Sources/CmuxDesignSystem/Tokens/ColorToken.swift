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

    /// `#RRGGBB` with an optional alpha. Input that is not six hex digits yields mid gray.
    public init(hex: String, alpha: Double = 1) {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else {
            self.init(red: 0.5, green: 0.5, blue: 0.5, alpha: alpha)
            return
        }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255,
            alpha: alpha
        )
    }

    /// The same color at another alpha.
    public func opacity(_ alpha: Double) -> RGBA {
        RGBA(red: red, green: green, blue: blue, alpha: alpha)
    }

    var uiColor: UIColor { UIColor(red: red, green: green, blue: blue, alpha: alpha) }
}

/// One semantic color: a dark and a light value, each with an optional Increase Contrast value.
///
/// It is a `ShapeStyle`, so a view writes `.foregroundStyle(theme.colors.label)` and the token
/// resolves against that view's own color scheme. UIKit containers use ``uiColor``.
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

    /// A token from two `#RRGGBB` strings.
    public init(dark: String, light: String, darkAlpha: Double = 1, lightAlpha: Double = 1) {
        self.init(dark: RGBA(hex: dark, alpha: darkAlpha), light: RGBA(hex: light, alpha: lightAlpha))
    }

    /// The value for one appearance.
    public func value(isDark: Bool, highContrast: Bool) -> RGBA {
        if isDark { return highContrast ? darkHighContrast ?? dark : dark }
        return highContrast ? lightHighContrast ?? light : light
    }

    public func resolve(in environment: EnvironmentValues) -> Color.Resolved {
        let value = value(isDark: environment.colorScheme == .dark, highContrast: environment.colorSchemeContrast == .increased)
        return Color.Resolved(
            colorSpace: .sRGB, red: Float(value.red), green: Float(value.green), blue: Float(value.blue), opacity: Float(value.alpha)
        )
    }

    /// A dynamic `UIColor` that resolves per trait collection.
    public var uiColor: UIColor {
        let token = self
        return UIColor { traits in
            token.value(isDark: traits.userInterfaceStyle == .dark, highContrast: traits.accessibilityContrast == .high).uiColor
        }
    }

    /// The token as a dynamic SwiftUI `Color`, for APIs that take a `Color` (`.tint`).
    public var color: Color { Color(uiColor: uiColor) }
}
