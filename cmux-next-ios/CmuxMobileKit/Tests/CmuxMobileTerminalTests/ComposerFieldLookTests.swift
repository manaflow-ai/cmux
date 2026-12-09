#if os(iOS)
import CmuxMobileSupport
@testable import CmuxMobileTerminal
import SwiftUI
import Testing
import UIKit

/// The composer field's drawn look (`ComposerFieldLook`, CmuxMobileSupport: the terminal's field and
/// Chief's and New Message's draw it) gives the one-line Liquid Glass
/// field's pixels over the dock's backing (iOS 26.5, 17 Pro Max, a lab screen of real glass fields):
/// fill 19 and rim 47, 39, 32 over black, and the measured reading over every dark theme.
@MainActor
struct ComposerFieldLookTests {
    /// `color`'s luma (Rec. 601 over its sRGB components), 0-255; the drawn colors are opaque.
    private func level(_ color: Color) -> Double {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        #expect(UIColor(color).getRed(&red, green: &green, blue: &blue, alpha: &alpha), "an RGB color")
        #expect(alpha == 1, "opaque")
        return (0.299 * Double(red) + 0.587 * Double(green) + 0.114 * Double(blue)) * 255
    }

    private static func rgb(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }

    /// The one-line glass field over each backing as the lab read it: rim rings from the edge in,
    /// then the fill.
    static let measured: [(String, UInt32, [Double])] = [
        ("black", 0x000000, [47, 39, 32, 19]),
        ("the phone's default", 0x1b1b1b, [56, 49, 40, 26]),
        ("a 40 gray", 0x282828, [62, 53, 45, 31]),
        ("a 56 gray", 0x383838, [71, 62, 51, 37]),
        ("a 64 gray", 0x404040, [74, 66, 55, 41]),
    ]
    /// Themes the look was not fitted to, read the same way.
    static let heldOut: [(String, UInt32, [Double])] = [
        ("Solarized Dark", 0x002b36, [59, 51, 43, 29]),
        ("One Dark", 0x282c34, [64, 55, 47, 33]),
        ("Nord", 0x2e3440, [68, 60, 50, 36]),
    ]

    private func expectLook(over hex: UInt32, _ name: String, reads values: [Double], within tolerance: Double) {
        guard let look = ComposerFieldLook.glass26(over: Self.rgb(hex)) else {
            Issue.record("\(name): drawn")
            return
        }
        #expect(look.rim.count == 3)
        for (ring, color) in look.rim.enumerated() {
            #expect(abs(level(color) - values[ring]) <= tolerance, "\(name) ring \(ring): \(level(color)) for \(values[ring])")
        }
        #expect(abs(level(look.fill) - values[3]) <= tolerance, "\(name) fill: \(level(look.fill)) for \(values[3])")
    }

    @Test func matchesTheOneLineGlassOverTheMeasuredGrays() {
        for (name, hex, values) in Self.measured {
            expectLook(over: hex, name, reads: values, within: 1)
        }
    }

    @Test func matchesTheOneLineGlassOverThemesItWasNotFittedTo() {
        for (name, hex, values) in Self.heldOut {
            expectLook(over: hex, name, reads: values, within: 1.5)
        }
    }

    /// Reduce Transparency and Increase Contrast make the one-line glass opaque: the same pixels
    /// over any backing.
    @Test func accessibilityLookIsOpaque() {
        let look = ComposerFieldLook.glass26Opaque
        #expect(abs(level(look.fill) - 20) <= 1)
        for (ring, value) in [48.0, 41, 33].enumerated() {
            #expect(abs(level(look.rim[ring]) - value) <= 1)
        }
    }

    /// Dark terminal themes' backgrounds: the field draws the one-line look over them on iOS 26.
    static let darkBackings: [(String, UInt32)] = [
        ("black", 0x000000), ("the phone's default", 0x1b1b1b), ("Solarized Dark", 0x002b36), ("Gruvbox Dark", 0x282828),
        ("Dracula", 0x282a36), ("One Dark", 0x282c34), ("Nord", 0x2e3440), ("Tokyo Night", 0x1a1b26)]
    /// Backgrounds past the measured grays (a channel over 64): the glass there moves toward its light
    /// style, so the field stays glass.
    static let otherBackings: [(String, UInt32)] = [
        ("a mid gray", 0x808080), ("Solarized Light", 0xfdf6e3), ("white", 0xffffff), ("GitHub Light", 0xf6f8fa),
        ("a dark blue", 0x00008b)]

    /// iOS 26 draws over a dark theme and keeps the glass over any other; iOS 27 always keeps it.
    @Test func drawsOverDarkThemesOnIOS26() {
        for (name, hex) in Self.darkBackings + Self.otherBackings {
            let backing = Self.rgb(hex)
            let plain = ComposerFieldLook.current(over: backing, reduceTransparency: false, increasedContrast: false)
            let opaque = ComposerFieldLook.current(over: backing, reduceTransparency: true, increasedContrast: false)
            let contrast = ComposerFieldLook.current(over: backing, reduceTransparency: false, increasedContrast: true)
            if #available(iOS 27.0, *) {
                #expect(plain == nil && opaque == nil && contrast == nil, "\(name): iOS 27 keeps the glass")
            } else if Self.darkBackings.contains(where: { $0.1 == hex }) {
                #expect(plain != nil && plain == ComposerFieldLook.glass26(over: backing), "\(name): drawn")
                #expect(opaque == ComposerFieldLook.glass26Opaque && contrast == ComposerFieldLook.glass26Opaque, "\(name): opaque")
            } else {
                #expect(plain == nil && opaque == nil && contrast == nil, "\(name): glass")
            }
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
        let observer = ComposerPressObserver { _ in }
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
        let observer = ComposerPressObserver { press.update($0) }
        press.update(CGPoint(x: 40, y: 12))
        #expect(press.isDown)
        observer.reset()
        #expect(!press.isDown && press.touches == 1)
        #expect(observer.state == .possible)
    }
}
#endif
