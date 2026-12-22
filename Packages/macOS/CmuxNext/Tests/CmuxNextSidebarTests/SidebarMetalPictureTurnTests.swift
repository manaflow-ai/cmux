import AppKit
@testable import CmuxNextSidebar
import QuartzCore
import Testing

/// A picture of a turned layer shows it turned. `render(in:)` draws a layer without its own transform, so an open
/// group's disclosure chevron (`DisclosureChevronView`, a glyph turned a quarter about its center) drew pointing
/// right on the Metal list while the row view pointed it down.
@MainActor
struct SidebarMetalPictureTurnTests {
    @Test func aQuarterTurnedLayerIsDrawnTurned() throws {
        let still = Self.halfFilled()
        let turned = Self.halfFilled()
        turned.setAffineTransform(CGAffineTransform(rotationAngle: .pi / 2))
        let flat = try #require(SidebarMetalLayerCompiler.picture(of: still, view: nil, frame: still.frame, topDown: true, scale: 1))
        let quarter = try #require(SidebarMetalLayerCompiler.picture(of: turned, view: nil, frame: turned.frame, topDown: true,
                                                                     scale: 1))
        // Unturned: the left half is filled, the right half clear, in every row.
        #expect(Self.alpha(flat, x: 2, y: 2) > 200 && Self.alpha(flat, x: 2, y: 17) > 200)
        #expect(Self.alpha(flat, x: 17, y: 2) == 0 && Self.alpha(flat, x: 17, y: 17) == 0)
        // A quarter turn about the center: the filled half is now the top or the bottom one, across the whole width.
        let top = Self.alpha(quarter, x: 2, y: 2) > 200 && Self.alpha(quarter, x: 17, y: 2) > 200
        let bottom = Self.alpha(quarter, x: 2, y: 17) > 200 && Self.alpha(quarter, x: 17, y: 17) > 200
        #expect(top != bottom, "the turned layer was drawn unturned")
    }

    /// A 20 pt square, its left half filled, standing at (0, 0) of its parent.
    static func halfFilled() -> CALayer {
        let layer = CALayer()
        layer.bounds = CGRect(x: 0, y: 0, width: 20, height: 20)
        layer.position = CGPoint(x: 10, y: 10)
        let fill = CALayer()
        fill.frame = CGRect(x: 0, y: 0, width: 10, height: 20)
        fill.backgroundColor = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        layer.addSublayer(fill)
        return layer
    }

    /// The alpha of pixel (x, y), y from the image's top.
    static func alpha(_ image: CGImage, x: Int, y: Int) -> UInt8 {
        var pixel = [UInt8](repeating: 0, count: 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        pixel.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        }
        return pixel[3]
    }
}
