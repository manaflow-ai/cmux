#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
import CmuxNextDesign

/// The look a bench run measures, set the way a person sets it: the app's appearance (System Settings' Light or
/// Dark), which the theme resolver follows to the config theme's light or dark half. A window's own `appearance`
/// is not enough: views draw in their ``ThemeScope``'s colors, and the scopes follow the config theme, not the
/// window.
///
/// A config theme that is one theme (no light/dark pair) keeps one look in either appearance. Then the bench
/// window's own scope, never ``ThemeScope/app``, takes a plain light or dark theme so the other look is still
/// measured, and the route says so (`fallback`).
///
/// ```swift
/// ListBenchAppearance.begin("dark")
/// await frames.idle(1)            // the resolver and the scopes repaint
/// let look = ListBenchAppearance.settle("dark", view: subject.hostView)
/// ```
@MainActor
public enum ListBenchAppearance {
    /// How the look was reached, for the record: `system` (the app's appearance), `fallback` (the bench scope's
    /// plain theme) or `unmatched` (the view's scope is the app's own, which the bench leaves alone).
    public struct Look: Equatable, Sendable {
        public var dark: Bool
        public var route: String
    }

    /// Sets the app's appearance for `appearance` (`light` or `dark`).
    public static func begin(_ appearance: String) {
        NSApp.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
    }

    /// After the appearance change has settled: the look `view` draws in, the bench scope's plain theme set when
    /// the config theme did not follow, and cleared when it did.
    public static func settle(_ appearance: String, view: NSView) -> Look {
        let wantsDark = appearance == "dark"
        let scope = view.themeScope
        guard scope !== ThemeScope.app else {
            return Look(dark: scope.tokens.isDark, route: scope.tokens.isDark == wantsDark ? "system" : "unmatched")
        }
        scope.setOverride(nil, input: nil, animated: false)
        if scope.tokens.isDark == wantsDark { return Look(dark: wantsDark, route: "system") }
        scope.setOverride(ThemeSpec(wantsDark ? "Bench Dark" : "Bench Light"), input: wantsDark ? dark : light, animated: false)
        return Look(dark: scope.tokens.isDark, route: "fallback")
    }

    private static let light = ThemeInput(background: ThemeRGB(hex: 0xFFFFFF), foreground: ThemeRGB(hex: 0x1D1D1F))
    private static let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xE6E6E6))
}
#endif
