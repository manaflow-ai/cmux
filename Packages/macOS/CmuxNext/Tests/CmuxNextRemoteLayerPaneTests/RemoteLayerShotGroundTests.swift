import AppKit
@testable import CmuxNextRemoteLayerPane
import Testing

/// `helper shot` shows what the pane shows: a helper's canvas is clear (its glass samples cmux's ground), so the picture
/// it sends is transparent where it draws nothing, and cmux puts the pane's ground under it.
@Suite struct RemoteLayerShotGroundTests {
    static func pixel(_ image: CGImage, x: Int, y: Int) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &out, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: -x, y: -y, width: image.width, height: image.height))
        return out
    }

    @Test func aTransparentPictureGetsThePanesGroundAndItsDrawingStaysOnTop() async throws {
        // Left half clear, right half opaque red.
        let drawn = try #require(CGContext(data: nil, width: 20, height: 10, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                           bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        drawn.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        drawn.fill(CGRect(x: 10, y: 0, width: 10, height: 10))
        let picture = try #require(drawn.makeImage())
        let ground = CGColor(srgbRed: 0x20 / 255.0, green: 0x40 / 255.0, blue: 0x60 / 255.0, alpha: 1)
        let shot = try #require(await RemoteLayerPanes.composite(picture, over: ground))
        #expect(shot.width == 20 && shot.height == 10)
        #expect(Self.pixel(shot, x: 2, y: 5) == [0x20, 0x40, 0x60, 0xff])
        #expect(Self.pixel(shot, x: 15, y: 5) == [0xff, 0x00, 0x00, 0xff])
    }
}
