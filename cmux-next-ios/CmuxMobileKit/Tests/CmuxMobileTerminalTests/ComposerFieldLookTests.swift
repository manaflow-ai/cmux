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
        UIColor(color).getWhite(&white, alpha: &alpha)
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
        for (rt, ic) in [(true, false), (false, true), (true, true)] {
            let look = ComposerFieldLook.current(reduceTransparency: rt, increasedContrast: ic)
            #expect(look == ComposerFieldLook.glass26Opaque)
            #expect(abs(over(look.fill, backing: 0) - 20) <= 1)
            #expect(abs(over(look.fill, backing: 27) - 20) <= 1)
            for (ring, value) in [48.0, 41, 33].enumerated() {
                #expect(abs(over(look.rim[ring], backing: 27) - value) <= 1)
            }
        }
        #expect(ComposerFieldLook.current(reduceTransparency: false, increasedContrast: false) == ComposerFieldLook.glass26)
    }

    /// iOS 26 draws the look; iOS 27's glass keeps one look at every height, so it stays glass.
    @Test func drawsOnlyOnIOS26() {
        if #available(iOS 27.0, *) {
            #expect(!ComposerFieldLook.drawsField)
        } else {
            #expect(ComposerFieldLook.drawsField)
        }
    }
}
#endif
