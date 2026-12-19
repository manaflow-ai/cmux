import Testing

#if os(iOS)
import SwiftUI
import UIKit
@testable import CmuxMobileSettings

/// Settings > App Icon draws its ring from ``AppIconPreview/cornerFraction``. The previews carry the Home
/// Screen's own mask (ictool's renditions), so that radius has to be the mask's: a guessed one drew a
/// ring, and a hairline, whose corners missed the icon's.
@MainActor @Suite struct AppIconPreviewGeometryTests {
    /// Pixels of a 180 px preview (60 pt at 3x) whose mask and the continuous rounded rectangle at
    /// `fraction` disagree about inside and outside.
    private func mismatch(_ choice: AppIconChoice, _ style: UIUserInterfaceStyle, fraction: CGFloat) throws -> Int {
        let traits = UITraitCollection(userInterfaceStyle: style)
        let image = try #require(UIImage(named: choice.previewName, in: .module, compatibleWith: traits)?.cgImage,
                                 "no preview \(choice.previewName)")
        let side = 180
        #expect(image.width == side && image.height == side, "\(choice.previewName) is \(image.width) px")
        func alpha(_ draw: (CGContext) -> Void) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: side * side)
            bytes.withUnsafeMutableBytes { buffer in
                let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                        bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                        bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)!
                draw(context)
            }
            return bytes
        }
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let mask = alpha { $0.draw(image, in: rect) }
        let shape = alpha { context in
            context.addPath(RoundedRectangle(cornerRadius: CGFloat(side) * fraction, style: .continuous).path(in: rect).cgPath)
            context.fillPath()
        }
        return zip(mask, shape).filter { ($0 >= 128) != ($1 >= 128) }.count
    }

    /// The radius SwiftUI's continuous rounded rectangle fits each preview's mask best at, scanned in
    /// 0.25% steps, is the picker's: the ring follows the icon's real corners.
    @Test func ringRadiusIsTheHomeScreenMask() throws {
        let fractions = stride(from: 0.20, through: 0.30, by: 0.0025).map { CGFloat($0) }
        for choice in AppIconChoice.allCases {
            for style in [UIUserInterfaceStyle.light, .dark] {
                let fits = try fractions.map { ($0, try mismatch(choice, style, fraction: $0)) }
                let best = try #require(fits.min { $0.1 < $1.1 })
                #expect(abs(best.0 - AppIconPreview.cornerFraction) <= 0.0026,
                        "\(choice.previewName) \(style == .dark ? "dark" : "light"): fits best at \(best.0) (\(best.1) px off), the picker uses \(AppIconPreview.cornerFraction)")
            }
        }
        // The radius the picker drew before misses the mask by far more than the fit.
        let fit = try mismatch(.dark, .dark, fraction: AppIconPreview.cornerFraction)
        let old = try mismatch(.dark, .dark, fraction: 0.224)
        #expect(old > fit * 4, "0.224 is \(old) px off, the fit \(fit) px")
    }

    @Test func ringIsConcentricWithTheIcon() {
        let side: CGFloat = 60
        #expect(AppIconPreview.ringCornerRadius(side: side)
            == side * AppIconPreview.cornerFraction + AppIconPreview.ringGap + AppIconPreview.ringWidth)
        // Whole points: both ring edges land on pixel boundaries at 2x and 3x.
        for value in [AppIconPreview.ringGap, AppIconPreview.ringWidth] {
            #expect(value == value.rounded())
        }
    }
}
#endif
