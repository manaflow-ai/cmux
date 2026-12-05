import CmuxTheme
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import Foundation
import Testing

/// The tab row's backing in a see-through window (``TabRowBacking``): the least surface under the row that keeps its
/// labels readable over a black and a white desktop, and no more. Leo, 2026-11-23: "proper contrast that is only as
/// contrasty as necessary and probably not much more to not [mess] up themes and bgs".
struct TabRowBackingTests {
    /// (surface, unselected label, selected label): a dark, a light and a mid-dark theme.
    static let themes: [(ThemeRGB, ThemeRGB, ThemeRGB)] = [
        (ThemeRGB(hex: 0x282C34), ThemeRGB(hex: 0x9DA5B4), ThemeRGB(hex: 0xFFFFFF)),
        (ThemeRGB(hex: 0xFFFFFF), ThemeRGB(hex: 0x5C5C5C), ThemeRGB(hex: 0x1F1F1F)),
        (ThemeRGB(hex: 0x1E1E1E), ThemeRGB(hex: 0x9D9D9D), ThemeRGB(hex: 0xD4D4D4)),
    ]

    static func input(_ theme: (ThemeRGB, ThemeRGB, ThemeRGB), tint: Double, shade: Double = 0.02) -> TabRowBacking.Input {
        TabRowBacking.Input(surface: theme.0, ink: ThemeRGB(hex: 0x000000), label: theme.1, selectedLabel: theme.2,
                            windowTint: tint, frameShade: shade)
    }

    static func reads(_ input: TabRowBacking.Input, coverage: Double, _ backing: TabRowBacking) -> Bool {
        let c = TabRowBacking.labelContrasts(input, coverage: coverage)
        return c.unselected >= backing.target - 1e-9 && c.selected >= backing.selectedTarget - 1e-9
    }

    @Test(arguments: [0.0, 0.3, 0.6])
    func liftsASeeThroughRowToTheMinimumAndNoFurther(tint: Double) {
        for theme in Self.themes {
            let input = Self.input(theme, tint: tint)
            let backing = TabRowBacking.fit(input)
            // Before: the windows behind bleed through under the titles.
            #expect(!Self.reads(input, coverage: tint, backing), "\(theme.0) at \(tint) already read")
            #expect(Self.reads(input, coverage: backing.coverage, backing), "\(theme.0) at \(tint)")
            // The least: a step less no longer reads.
            #expect(!Self.reads(input, coverage: backing.coverage - TabRowBacking.step, backing), "\(theme.0) at \(tint)")
            #expect(backing.coverage <= 0.9, "\(theme.0) at \(tint): \(backing.coverage) is near opaque")
            #expect(abs(backing.alpha - FrameTone.wash(rung: backing.coverage, over: tint)) < 1e-9)
            #expect(backing.target == ThemeTokens.minimumMarkContrast)
            #expect(backing.selectedTarget == ThemeTokens.minimumTextContrast)
        }
    }

    @Test func needsNothingWhereTheTintAlreadyReads() {
        let input = TabRowBacking.Input(surface: ThemeRGB(hex: 0x000000), ink: ThemeRGB(hex: 0x000000),
                                        label: ThemeRGB(hex: 0xC0C0C0), selectedLabel: ThemeRGB(hex: 0xFFFFFF),
                                        windowTint: 0.95, frameShade: 0)
        let backing = TabRowBacking.fit(input)
        #expect(backing.alpha == 0)
        #expect(backing.coverage == 0.95)
    }

    @Test func neverAsksMoreThanTheThemeHasOpaque() {
        // A low-contrast theme: its own opaque contrast is under the floor, so the fit stops there, not at opaque.
        let input = TabRowBacking.Input(surface: ThemeRGB(hex: 0x3A3A3A), ink: ThemeRGB(hex: 0x000000),
                                        label: ThemeRGB(hex: 0x6A6A6A), selectedLabel: ThemeRGB(hex: 0xE0E0E0),
                                        windowTint: 0.5, frameShade: 0.02)
        let opaque = TabRowBacking.labelContrasts(input, coverage: 1)
        let backing = TabRowBacking.fit(input)
        #expect(backing.target == min(ThemeTokens.minimumMarkContrast, opaque.unselected))
        #expect(backing.after >= backing.target - 1e-9)
        #expect(backing.coverage <= 1)
    }

    /// Rust decides; the Swift mirror answers the same wherever the linked core has the op.
    @Test func mirrorsRust() throws {
        for theme in Self.themes {
            for tint in [0.0, 0.3, 0.6, 0.85] {
                let input = Self.input(theme, tint: tint)
                guard let rust = try? DesignCore.call("tokens.frame_tone_row_backing", input, as: TabRowBacking.self) else {
                    return // The linked core predates the op (the FFI pin follows the Rust a release behind).
                }
                let swift = TabRowBacking.fit(input)
                #expect(abs(rust.coverage - swift.coverage) < 1e-9, "\(theme.0) at \(tint)")
                #expect(abs(rust.alpha - swift.alpha) < 1e-9, "\(theme.0) at \(tint)")
                #expect(abs(rust.after - swift.after) < 1e-6, "\(theme.0) at \(tint)")
            }
        }
    }
}
