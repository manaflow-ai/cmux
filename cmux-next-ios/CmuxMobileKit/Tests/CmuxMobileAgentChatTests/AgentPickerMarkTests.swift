#if os(iOS)
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Aziz, 2026-12-19: the picker showed no Claude logo ("we don't see claude icons"), and the
/// provider whose model is in force had no checkmark. Each provider row has its mark; the chat's
/// own has a check left of its mark, every row the same width so the logos line up.
@MainActor @Suite struct AgentPickerMarkTests {
    @Test(arguments: ["claude", "codex", "cursor", "antigravity"])
    func everyKnownProviderHasAMark(agent: String) {
        #expect(AgentPickerList.mark(agent, dark: false) != nil)
        #expect(AgentPickerList.mark(agent, dark: true, checked: true) != nil)
    }

    /// Aziz, 2026-12-21: the check goes left of the logo, not on it. The check sits in a column
    /// of its own; the logo keeps its pixels; unchecked rows keep the column empty so logos line up.
    @Test func checkIsLeftOfTheLogo() {
        let logo = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { _ in
            UIColor.red.setFill()
            UIRectFill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        let checked = AgentPickerList.withCheckColumn(logo, checked: true, dark: false)
        let unchecked = AgentPickerList.withCheckColumn(logo, checked: false, dark: false)
        #expect(checked.size == CGSize(width: 40, height: 20))
        #expect(unchecked.size == checked.size)
        // The logo, whole, in the right half; the check's ink in the left half only when checked.
        #expect(pixel(checked, x: 0.75, y: 0.5).red > 0.9)
        #expect(pixel(checked, x: 0.97, y: 0.97).red > 0.9)
        #expect(ink(checked, x: 0...0.5) > 0)
        #expect(ink(unchecked, x: 0...0.5) == 0)
    }

    /// Opaque pixels in the image's horizontal range `x` (fractions of its width).
    private func ink(_ image: UIImage, x: ClosedRange<CGFloat>) -> Int {
        let cg = image.cgImage!
        let (w, h) = (cg.width, cg.height)
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let context = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var count = 0
        for row in 0..<h {
            for col in Int(CGFloat(w) * x.lowerBound)..<Int(CGFloat(w) * x.upperBound) where data[(row * w + col) * 4 + 3] > 40 {
                count += 1
            }
        }
        return count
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
#endif
