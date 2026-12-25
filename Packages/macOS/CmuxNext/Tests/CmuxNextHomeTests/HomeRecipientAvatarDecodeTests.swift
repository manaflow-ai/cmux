import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import CmuxNextHome

@Suite("HomeRecipientAvatarView ImageIO downsampling")
struct HomeRecipientAvatarDecodeTests {
    @Test("Downsamples 512px avatar file to <= 96px")
    func downsamplesOversizedAvatar() throws {
        let context = try #require(CGContext(
            data: nil, width: 512, height: 512, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
        let image = try #require(context.makeImage())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-avatar-test-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))

        let decoded = try #require(HomeRecipientAvatarView.decodeAvatar(at: url))
        #expect(decoded.width <= 96)
        #expect(decoded.height <= 96)
    }
}
