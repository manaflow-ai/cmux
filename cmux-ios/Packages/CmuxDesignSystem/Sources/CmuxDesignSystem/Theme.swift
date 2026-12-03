import SwiftUI

/// The design system's one entry point. A view reads it from the environment:
///
/// ```swift
/// @Environment(\.theme) private var theme
/// Text("Hello").font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
/// ```
///
/// Because it is a value in the environment, a subtree can be re-themed (another accent, a denser
/// metric) with `.theme(_:)`, and a component never reaches for a global.
public struct Theme: Sendable {
    public var colors = ThemeColors()
    public var type = ThemeTypography()
    public var metrics = ThemeMetrics()
    public var motion = ThemeMotion()
    public var haptics = Haptics()

    public init() {}

    public static let standard = Theme()

    /// This theme with another accent pair.
    public func accent(_ accent: ColorToken, on onAccent: ColorToken) -> Theme {
        var copy = self
        copy.colors.accent = accent
        copy.colors.onAccent = onAccent
        return copy
    }
}

extension EnvironmentValues {
    /// The theme components draw with.
    @Entry public var theme: Theme = .standard
}

extension View {
    /// Draws this subtree with `theme`.
    public func theme(_ theme: Theme) -> some View {
        environment(\.theme, theme)
    }

    /// The app's root treatment: the theme, the neutral control tint, and green switches.
    public func themedRoot(_ theme: Theme = .standard) -> some View {
        self.theme(theme).neutralControlTint(theme)
    }

    /// Controls take the label color (selected tab, menu values, checkmarks); switches stay green.
    public func neutralControlTint(_ theme: Theme = .standard) -> some View {
        tint(theme.colors.label.color).toggleStyle(GreenSwitchToggleStyle(theme: theme))
    }
}

/// A switch in the `success` green whatever tint surrounds it. Without it the neutral tint
/// makes an on switch a white track under a white knob.
public struct GreenSwitchToggleStyle: ToggleStyle {
    let theme: Theme

    public init(theme: Theme = .standard) {
        self.theme = theme
    }

    public func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch).tint(theme.colors.success.color)
    }
}
