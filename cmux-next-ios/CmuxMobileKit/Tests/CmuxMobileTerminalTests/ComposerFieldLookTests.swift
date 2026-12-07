#if os(iOS)
@testable import CmuxMobileTerminal
import SwiftUI
import Testing
import UIKit

/// The terminal composer field's drawn look (`ComposerFieldLook`) gives the one-line Liquid Glass
/// field's pixels over the dock's backing (iOS 26.5, 17 Pro Max): fill 19 and rim 47, 39, 32 over
/// black; fill 26 and rim 56, 49, 40 over a 27 gray.
@MainActor
struct ComposerFieldLookTests {
    /// `color` composited over a gray of `backing` (0-255), in 0-255.
    private func over(_ color: Color, backing: Double) -> Double {
        var white: CGFloat = 0, alpha: CGFloat = 0
        #expect(UIColor(color).getWhite(&white, alpha: &alpha), "a gray")
        return Double(white * alpha) * 255 + backing * Double(1 - alpha)
    }

    @Test func fillMatchesTheOneLineGlass() {
        let look = ComposerFieldLook.glass26
        #expect(abs(over(look.fill, backing: 0) - 19) <= 1)
        #expect(abs(over(look.fill, backing: 27) - 26) <= 1)
    }

    @Test func rimMatchesTheOneLineGlass() {
        let look = ComposerFieldLook.glass26
        let overBlack: [Double] = [47, 39, 32], overGray: [Double] = [56, 49, 40]
        #expect(look.rim.count == 3)
        for (ring, color) in look.rim.enumerated() {
            #expect(abs(over(color, backing: 0) - overBlack[ring]) <= 1, "ring \(ring) over black")
            #expect(abs(over(color, backing: 27) - overGray[ring]) <= 1, "ring \(ring) over gray")
        }
    }

    /// Reduce Transparency and Increase Contrast make the one-line glass opaque: the same pixels
    /// over any backing.
    @Test func accessibilityLookIsOpaque() {
        let look = ComposerFieldLook.glass26Opaque
        #expect(abs(over(look.fill, backing: 0) - 20) <= 1)
        #expect(abs(over(look.fill, backing: 27) - 20) <= 1)
        for (ring, value) in [48.0, 41, 33].enumerated() {
            #expect(abs(over(look.rim[ring], backing: 27) - value) <= 1)
        }
    }

    private static func rgb(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: 1)
    }

    /// Dark terminal themes' backgrounds: the field draws the one-line look over them on iOS 26.
    static let darkBackings: [(String, UInt32)] = [
        ("black", 0x000000), ("the phone's default", 0x1b1b1b), ("Solarized Dark", 0x002b36), ("Gruvbox Dark", 0x282828),
        ("Dracula", 0x282a36), ("One Dark", 0x282c34), ("Nord", 0x2e3440)]
    /// Light and mid themes' backgrounds: the glass there turns light, so the field stays glass.
    static let lightBackings: [(String, UInt32)] = [
        ("a mid gray", 0x808080), ("Solarized Light", 0xfdf6e3), ("white", 0xffffff), ("GitHub Light", 0xf6f8fa)]

    /// iOS 26 draws over a dark theme and keeps the glass over a light one; iOS 27 always keeps it.
    @Test func drawsOverDarkThemesOnIOS26() {
        for (name, hex) in Self.darkBackings + Self.lightBackings {
            let backing = Self.rgb(hex)
            let plain = ComposerFieldLook.current(over: backing, reduceTransparency: false, increasedContrast: false)
            let opaque = ComposerFieldLook.current(over: backing, reduceTransparency: true, increasedContrast: false)
            let contrast = ComposerFieldLook.current(over: backing, reduceTransparency: false, increasedContrast: true)
            if #available(iOS 27.0, *) {
                #expect(plain == nil && opaque == nil && contrast == nil, "\(name): iOS 27 keeps the glass")
            } else if Self.darkBackings.contains(where: { $0.1 == hex }) {
                #expect(plain == ComposerFieldLook.glass26, "\(name): drawn")
                #expect(opaque == ComposerFieldLook.glass26Opaque && contrast == ComposerFieldLook.glass26Opaque, "\(name): opaque")
            } else {
                #expect(plain == nil && opaque == nil && contrast == nil, "\(name): glass")
            }
        }
    }

    @Test func lumaReadsTheBacking() {
        #expect(ComposerFieldLook.luma(Self.rgb(0x000000)) == 0)
        #expect(abs((ComposerFieldLook.luma(Self.rgb(0xffffff)) ?? 0) - 255) < 0.01)
        #expect(abs((ComposerFieldLook.luma(Self.rgb(0x002b36)) ?? 0) - 31.4) < 0.1)
    }
}
#endif
