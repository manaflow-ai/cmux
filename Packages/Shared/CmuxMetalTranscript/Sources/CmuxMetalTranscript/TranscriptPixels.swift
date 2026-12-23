import CoreGraphics
import Metal

/// A picture as the transcript draws it: 8-bit BGRA, premultiplied, sRGB, its first row on top. A host makes it off the main
/// thread, so that showing it is only a copy.
///
/// Not a `CGImage` through `MTKTextureLoader`: that takes any image's bytes to be in this order, and ImageIO's thumbnails have
/// alpha first (65217beb drew a green leaf pink).
public struct TranscriptPixels: Sendable {
    let width: Int, height: Int
    private let bytes: [UInt8]

    static var space: CGColorSpace { CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB() }
    /// The widest and tallest texture every supported GPU takes.
    private static let most = 16384

    public init?(_ image: CGImage) {
        let width = image.width, height = image.height
        guard (1...Self.most).contains(width), (1...Self.most).contains(height) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
            let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            guard let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: Self.space, bitmapInfo: info) else { return false }
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.width = width; self.height = height; self.bytes = bytes
    }

    /// The picture on the GPU, with the smaller copies it is drawn from where it shows smaller than it is.
    func texture(on queue: MTLCommandQueue) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: true)
        guard let texture = queue.device.makeTexture(descriptor: descriptor) else { return nil }
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: width * 4)
        }
        if texture.mipmapLevelCount > 1, let commands = queue.makeCommandBuffer(), let blit = commands.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            commands.commit()
        }
        return texture
    }
}
