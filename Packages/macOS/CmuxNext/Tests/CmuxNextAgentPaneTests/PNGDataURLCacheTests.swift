import CmuxNextAgentPane
import CmuxNextCompat
import CoreGraphics
import Foundation
import os
import Testing

/// `PNGDataURLCache` never encodes on the main thread (hang-watch 3cbda935f7).
@MainActor
struct PNGDataURLCacheTests {
    private static func image(side: Int = 64) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        return try #require(context.makeImage())
    }

    @Test func cacheMissAnswersNilAndEncodesOffTheMainThreadOnce() async throws {
        let image = try Self.image()
        let threads = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let cache = PNGDataURLCache { image in
            let main = Thread.isMainThread
            threads.withLock { $0.append(main) }
            return image.pngDataURL()
        }
        #expect(cache.dataURL(image) == nil)
        #expect(cache.dataURL(image) == nil) // one encode in flight per image
        let revision = cache.revision
        let urls = await cache.dataURLs([image])
        #expect(cache.revision == revision + 1)
        #expect(threads.withLock { $0 } == [false])
        let encoded = try #require(urls.first.flatMap { $0 })
        #expect(encoded.hasPrefix("data:image/png;base64,"))
        #expect(cache.dataURL(image) == encoded)
    }
}
