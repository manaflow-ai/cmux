import Foundation
import Testing
@testable import CmuxMobileTerminal
#if os(iOS)
import UIKit
/// The cursor knob's fills (`JoystickInk`) in light and dark.
@Suite struct JoystickInkTests {
    /// The knob's thumb reads on the row it sits on in both looks. On a light terminal theme the row
    /// is light (glass over a page as light as Solarized Light's #fdf6e3 or plain white), and the
    /// thumb was a fixed white: 1.0:1 on white (Aziz, 2026-12-22, "white over white"). On the dark
    /// row every ink stays what it always was.
    @Test func knobInksContrastWithTheRowInBothLooks() {
        let light = UITraitCollection(userInterfaceStyle: .light)
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        // The light row's glass and the light pages behind it.
        for ground in [UIColor.white, UIColor(red: 0xfd / 255, green: 0xf6 / 255, blue: 0xe3 / 255, alpha: 1),
                       UIColor(white: 0.93, alpha: 1)] {
            let thumb = JoystickInk.thumb.resolvedColor(with: light).over(ground)
            #expect(thumb.contrast(with: ground) >= 4.5, "thumb on \(ground)")
        }
        // The dark row: the same inks as before light mode was handled.
        #expect(JoystickInk.thumb.resolvedColor(with: dark).rgba == [1, 1, 1, 0.9])
        #expect(JoystickInk.driveWash.resolvedColor(with: dark).rgba == [1, 1, 1, 0.15])
        let darkGround = UIColor(white: 0.12, alpha: 1)
        let darkThumb = JoystickInk.thumb.resolvedColor(with: dark).over(darkGround)
        #expect(darkThumb.contrast(with: darkGround) >= 4.5)
    }
}
#endif

#if os(iOS)
private extension UIColor {
    var rgba: [Double] {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b, a].map { (Double($0) * 1000).rounded() / 1000 }
    }

    /// This color drawn over an opaque `ground`.
    func over(_ ground: UIColor) -> UIColor {
        let top = rgba, bottom = ground.rgba, a = top[3]
        return UIColor(red: top[0] * a + bottom[0] * (1 - a), green: top[1] * a + bottom[1] * (1 - a),
                       blue: top[2] * a + bottom[2] * (1 - a), alpha: 1)
    }

    /// WCAG relative luminance.
    var luminance: Double {
        let channel: (Double) -> Double = { $0 <= 0.03928 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        let c = rgba
        return 0.2126 * channel(c[0]) + 0.7152 * channel(c[1]) + 0.0722 * channel(c[2])
    }

    /// WCAG contrast ratio, 1 to 21.
    func contrast(with other: UIColor) -> Double {
        let (l1, l2) = (luminance, other.luminance)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
}
#endif
