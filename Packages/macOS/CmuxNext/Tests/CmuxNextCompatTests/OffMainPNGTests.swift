import CmuxNextCompat
import CoreGraphics
import Foundation
import Testing

/// `CGImage.pngDataOffMain()` and `PNGDataURLCache` never encode on the main thread (hang-watch 3cbda935f7).
@MainActor
struct OffMainPNGTests {
    private static func image(side: Int = 64) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return try #require(context.makeImage())
    }

    @Test func pngDataOffMainAnswersAPNG() async throws {
        let data = try await Self.image().pngDataOffMain()
        #expect(data?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true)
    }

    @Test func writePNGOffMainCreatesParentAndWritesValidPNG() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("off-main-png-\(UUID().uuidString)")
        let file = dir.appendingPathComponent("nested/out.png")
        defer { try? FileManager.default.removeItem(at: dir) }
        try await Self.image().writePNGOffMain(to: file, createDirectory: true)
        let data = try Data(contentsOf: file)
        #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }
}
