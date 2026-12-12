#if os(iOS)
import CmuxMobileDesign
import CmuxMobileSupport
@testable import CmuxMobileTerminal
import SwiftUI
import Testing
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// The composer field's drawn look (`ComposerFieldLook`, CmuxMobileSupport: the terminal's field and
/// Chief's and New Message's draw it) gives the one-line Liquid Glass field's pixels over the dock's
/// backing (iOS 26.5, 17 Pro Max, a lab screen of real glass fields over each backing): fill 19 and
/// rim 47, 39, 32 over black, and the glass's own colors over every dark theme, gray or colored.
@MainActor
struct ComposerFieldLookTests {
    /// `color`'s sRGB levels (0-255); the drawn colors are opaque.
    private func levels(_ color: Color) -> [Double] {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        #expect(UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha), "an RGB color")
        #expect(alpha == 1, "opaque")
        return [red, green, blue].map { Double($0) * 255 }
    }

    private static func rgb(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }

    /// One backing as the lab read the one-line glass over it: the rim's rings from the edge in, then
    /// the fill, each red, green, blue.
    struct Measured {
        let name: String
        let backing: UInt32
        let rim: [[Double]]
        let fill: [Double]
    }

    /// Grays: the readings the look interpolates.
    static let grays: [Measured] = [
        Measured(name: "black", backing: 0x000000, rim: [[47, 47, 47], [39, 39, 39], [32, 32, 32]], fill: [19, 19, 19]),
        Measured(name: "the phone's default", backing: 0x1b1b1b, rim: [[56, 56, 56], [49, 49, 49], [40, 40, 40]], fill: [26, 26, 26]),
        Measured(name: "a 40 gray", backing: 0x282828, rim: [[62, 62, 62], [53, 53, 53], [45, 45, 45]], fill: [31, 31, 31]),
        Measured(name: "a 56 gray", backing: 0x383838, rim: [[71, 71, 71], [62, 62, 62], [52, 52, 52]], fill: [37, 37, 37]),
        Measured(name: "a 64 gray", backing: 0x404040, rim: [[74, 74, 74], [66, 66, 66], [56, 56, 56]], fill: [41, 41, 41]),
        Measured(name: "Seoulbones Dark", backing: 0x4b4b4b, rim: [[90, 90, 90], [80, 80, 80], [71, 71, 71]], fill: [54, 54, 54]),
    ]
    /// Colored themes, the first three under the old limit (every channel at most 64), the rest past
    /// it: 37 of the 484 dark themes bundled with the Mac app have a channel above 64.
    static let themes: [Measured] = [
        Measured(name: "Solarized Dark", backing: 0x002b36, rim: [[6, 73, 89], [7, 62, 78], [7, 52, 63]], fill: [6, 35, 42]),
        Measured(name: "One Dark", backing: 0x282c34, rim: [[58, 65, 76], [50, 56, 67], [43, 48, 55]], fill: [30, 33, 38]),
        Measured(name: "Nord", backing: 0x2e3440, rim: [[60, 69, 86], [53, 61, 76], [45, 51, 63]], fill: [32, 36, 44]),
        Measured(name: "Catppuccin Frappé", backing: 0x303446, rim: [[61, 68, 95], [55, 59, 82], [46, 51, 68]], fill: [33, 36, 47]),
        Measured(name: "Tomorrow Night Blue", backing: 0x002451, rim: [[8, 66, 137], [8, 56, 115], [7, 47, 96]], fill: [6, 31, 62]),
        Measured(name: "Selenized Dark", backing: 0x103c48, rim: [[15, 82, 99], [15, 70, 86], [15, 59, 71]], fill: [13, 41, 49]),
    ]
    /// The most saturated dark themes: a deep blue, a bright red and a pink near the light limit.
    static let saturated: [Measured] = [
        Measured(name: "Borland", backing: 0x0000a4, rim: [[30, 30, 208], [26, 26, 188], [21, 21, 165]], fill: [13, 13, 129]),
        Measured(name: "Hot Dog Stand", backing: 0xea3323, rim: [[217, 49, 27], [200, 46, 27], [181, 43, 29]], fill: [151, 39, 30]),
        Measured(name: "Unikitty", backing: 0xff8cd9, rim: [[212, 113, 199], [193, 104, 176], [173, 96, 154]], fill: [139, 83, 120]),
    ]

    private func expectLook(_ measured: Measured, rimWithin rimTolerance: Double, fillWithin fillTolerance: Double) {
        guard let look = ComposerFieldLook.glass26(over: Self.rgb(measured.backing)) else {
            Issue.record("\(measured.name): drawn")
            return
        }
        #expect(look.rim.count == 3)
        for (ring, color) in look.rim.enumerated() {
            let drawn = levels(color)
            for channel in 0..<3 {
                #expect(abs(drawn[channel] - measured.rim[ring][channel]) <= rimTolerance,
                        "\(measured.name) ring \(ring) channel \(channel): \(drawn) for \(measured.rim[ring])")
            }
        }
        let fill = levels(look.fill)
        for channel in 0..<3 {
            #expect(abs(fill[channel] - measured.fill[channel]) <= fillTolerance,
                    "\(measured.name) fill channel \(channel): \(fill) for \(measured.fill)")
        }
    }

    @Test func matchesTheOneLineGlassOverGrays() {
        for measured in Self.grays {
            expectLook(measured, rimWithin: 1, fillWithin: 1)
        }
    }

    @Test func matchesTheOneLineGlassOverColoredThemes() {
        for measured in Self.themes {
            expectLook(measured, rimWithin: 3, fillWithin: 2)
        }
    }

    @Test func matchesTheOneLineGlassOverSaturatedThemes() {
        for measured in Self.saturated {
            expectLook(measured, rimWithin: 9, fillWithin: 3)
        }
    }

    /// Reduce Transparency and Increase Contrast make the one-line glass opaque: fill 20 and rim 48,
    /// 41, 33 over any gray, tinted by a colored backing.
    @Test func accessibilityLookIsOpaque() {
        let look = ComposerFieldLook.glass26Opaque
        for channel in levels(look.fill) { #expect(abs(channel - 20) <= 1) }
        for (ring, value) in [48.0, 41, 33].enumerated() {
            for channel in levels(look.rim[ring]) { #expect(abs(channel - value) <= 1) }
        }
        let overGray = ComposerFieldLook.opaque26(over: Self.rgb(0x1b1b1b))
        for (drawn, black) in zip([overGray.fill] + overGray.rim, [look.fill] + look.rim) {
            for (channel, value) in levels(drawn).enumerated() { #expect(abs(value - levels(black)[channel]) < 0.01, "the same over any gray") }
        }
        // With Reduce Transparency over Tomorrow Night Blue and Hot Dog Stand.
        for (hex, rim, fill) in [(UInt32(0x002451), [[27.0, 52, 81], [24, 43, 68], [19, 35, 54]], [11.0, 21, 33]),
                                 (0xea3323, [[143, 24, 16], [117, 21, 12], [95, 17, 9]], [59, 10, 5])] {
            let tinted = ComposerFieldLook.opaque26(over: Self.rgb(hex))
            for (channel, value) in levels(tinted.fill).enumerated() { #expect(abs(value - fill[channel]) <= 1.5, "fill over \(hex)") }
            for ring in 0..<3 {
                for (channel, value) in levels(tinted.rim[ring]).enumerated() {
                    #expect(abs(value - rim[ring][channel]) <= 3, "ring \(ring) over \(hex)")
                }
            }
        }
    }

    /// Dark terminal themes' backgrounds (relative luminance below one half): the field draws the
    /// one-line look over them on iOS 26, past the old limit of 64 a channel too.
    static let darkBackings: [(String, UInt32)] = [
        ("black", 0x000000), ("the phone's default", 0x1b1b1b), ("Solarized Dark", 0x002b36), ("Gruvbox Dark", 0x282828),
        ("Dracula", 0x282a36), ("One Dark", 0x282c34), ("Nord", 0x2e3440), ("Tokyo Night", 0x1a1b26),
        ("Catppuccin Frappé", 0x303446), ("Tomorrow Night Blue", 0x002451), ("Selenized Dark", 0x103c48),
        ("a dark blue", 0x00008b), ("Borland", 0x0000a4), ("Hot Dog Stand", 0xea3323), ("Unikitty", 0xff8cd9),
        ("a mid gray", 0x808080)]
    /// Light backgrounds (relative luminance one half or more): the page takes light chrome and the
    /// glass its light style, so the field stays glass.
    static let lightBackings: [(String, UInt32)] = [
        ("Solarized Light", 0xfdf6e3), ("white", 0xffffff), ("GitHub Light", 0xf6f8fa), ("a light gray", 0xc0c0c0),
        ("Catppuccin Latte", 0xeff1f5)]

    /// iOS 26 draws over a dark theme and keeps the glass over a light one; iOS 27 always keeps it.
    @Test func drawsOverDarkThemesOnIOS26() {
        for (name, hex) in Self.darkBackings + Self.lightBackings {
            let backing = Self.rgb(hex)
            let dark = Self.darkBackings.contains { $0.1 == hex }
            #expect(ComposerFieldLook.isDark(backing) == dark, "\(name): dark")
            let plain = ComposerFieldLook.current(over: backing, reduceTransparency: false, increasedContrast: false)
            let opaque = ComposerFieldLook.current(over: backing, reduceTransparency: true, increasedContrast: false)
            let contrast = ComposerFieldLook.current(over: backing, reduceTransparency: false, increasedContrast: true)
            if #available(iOS 27.0, *) {
                #expect(plain == nil && opaque == nil && contrast == nil, "\(name): iOS 27 keeps the glass")
            } else if dark {
                #expect(plain != nil && plain == ComposerFieldLook.glass26(over: backing), "\(name): drawn")
                #expect(opaque == ComposerFieldLook.opaque26(over: backing) && contrast == opaque, "\(name): opaque")
            } else {
                #expect(plain == nil && opaque == nil && contrast == nil, "\(name): glass")
            }
        }
    }

    /// The theme the page shows and the look agree on which backings are dark (both by relative
    /// luminance), so the field never draws the dark look on a page with light chrome.
    @Test func agreesWithTheTerminalThemeOnDark() {
        for (_, hex) in Self.darkBackings + Self.lightBackings {
            let text = String(format: "#%06x", hex)
            let theme = CmuxMobileTerminalTheme(lines: ["background = \(text)", "foreground = #808080"])
            #expect(theme?.isDark == ComposerFieldLook.isDark(Self.rgb(hex)), "\(text)")
        }
    }

    /// The touch light at the finger: the interactive glass read +17 over a fill of 15 there.
    @Test func touchLightMatchesTheGlass() throws {
        let center = try #require(ComposerFieldLook.touchLightStops.first)
        var white: CGFloat = 0, alpha: CGFloat = 0
        #expect(UIColor(center.color).getWhite(&white, alpha: &alpha))
        #expect(abs(white - 1) < 0.001 && center.location == 0)
        let lift = Double(alpha) * (255 - 15)
        #expect(lift >= 15 && lift <= 18, "the light adds \(lift) at the finger")
        #expect(ComposerFieldLook.touchLightStops.last?.location == 1)
    }

    /// The press model: a finger landing counts once, moving keeps it down, lifting ends it.
    @Test func pressFollowsTheFinger() {
        let press = ComposerFieldPress()
        press.update(CGPoint(x: 10, y: 20))
        #expect(press.isDown && press.touches == 1 && press.point == CGPoint(x: 10, y: 20))
        press.update(CGPoint(x: 30, y: 25))
        #expect(press.isDown && press.touches == 1 && press.point == CGPoint(x: 30, y: 25))
        press.update(nil)
        #expect(!press.isDown && press.touches == 1)
        press.update(CGPoint(x: 5, y: 5))
        #expect(press.isDown && press.touches == 2)
    }

    /// The field's touch watcher takes no touch from the text view: typing, the caret, selection
    /// and scrolling run as without it.
    @Test func pressObserverTakesNoTouches() {
        let observer = ComposerFieldPress.touchWatcher { _ in }
        #expect(!observer.cancelsTouchesInView)
        #expect(!observer.delaysTouchesBegan)
        #expect(!observer.delaysTouchesEnded)
        let other = UIPanGestureRecognizer()
        #expect(observer.delegate?.gestureRecognizer?(observer, shouldRecognizeSimultaneouslyWith: other) == true)
    }

    /// The watcher ends each touch sequence by reporting the lift (UIKit resets it after the last
    /// finger lifts or the touch is cancelled), so the light never stays on.
    @Test func pressObserverReportsTheLiftOnReset() {
        let press = ComposerFieldPress()
        let observer = ComposerFieldPress.touchWatcher { press.update($0) }
        press.update(CGPoint(x: 40, y: 12))
        #expect(press.isDown)
        observer.reset()
        #expect(!press.isDown && press.touches == 1)
        #expect(observer.state == .possible)
    }
}
#endif
