import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Aziz, 2026-12-19: the picker showed no Claude logo ("we don't see claude icons"), and the
/// provider whose model is in force had no checkmark. Each provider row has its mark; the chat's
/// own has the mark with a check badge, the same size so the rows line up.
@MainActor @Suite struct AgentPickerMarkTests {
    @Test(arguments: ["claude", "codex", "cursor", "antigravity"])
    func everyKnownProviderHasAMark(agent: String) {
        #expect(AgentPickerList.mark(agent, dark: false) != nil)
        #expect(AgentPickerList.mark(agent, dark: true, checked: true) != nil)
    }

    @Test func checkBadgeKeepsTheLogoSize() {
        let logo = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { _ in
            UIColor.red.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        let badged = AgentPickerList.badged(logo, dark: false)
        #expect(badged.size == logo.size)
        // The badge's blue is in the lower trailing corner, the logo's red in the upper leading.
        #expect(pixel(badged, x: 0.8, y: 0.8).blue > 0.8)
        #expect(pixel(badged, x: 0.1, y: 0.1).red > 0.9)
    }

    private func pixel(_ image: UIImage, x: CGFloat, y: CGFloat) -> (red: CGFloat, blue: CGFloat) {
        let cg = image.cgImage!
        var data = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &data, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(cg, in: CGRect(x: -CGFloat(cg.width) * x, y: -CGFloat(cg.height) * (1 - y), width: CGFloat(cg.width), height: CGFloat(cg.height)))
        return (CGFloat(data[0]) / 255, CGFloat(data[2]) / 255)
    }
}
