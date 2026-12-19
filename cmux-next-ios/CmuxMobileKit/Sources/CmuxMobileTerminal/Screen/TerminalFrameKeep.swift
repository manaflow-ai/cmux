#if os(iOS)
import CoreGraphics
import UIKit

/// The one gate a terminal page's frame passes before it may replace a tab's
/// cached frame (in memory or on disk). Leo, 2026-11-12, on LTE: "wack
/// reconnection state / just show the cache".
///
/// A frame is kept only when the page drew the Mac's output while attached
/// (`TerminalModel.drewLiveOutput`) and the frame is not blank. A surface that
/// never attached (a tab cooled or closed before its first attach, a relaunch
/// still reconnecting) is an empty page: saving it wrote a blank page over the
/// good cached frame, and the next launch showed nothing.
public enum TerminalFrameKeep {
    /// `image`, if it may replace the cached frame; nil if the caller keeps
    /// the cached frame it has.
    public static func kept(_ image: UIImage?, drewLiveOutput: Bool) -> UIImage? {
        guard drewLiveOutput, let image, !isBlank(image) else { return nil }
        return image
    }

    /// Every pixel is one color (within `tolerance` per channel): the page
    /// background with no rows drawn, or an image with no pixels at all.
    /// Checked on a copy at most `sampleWidth` wide, averaged down so one
    /// glyph's strokes still move its block off the background.
    public static func isBlank(_ image: UIImage, tolerance: Int = 6, sampleWidth: Int = 128) -> Bool {
        guard let sample = sample(image, width: sampleWidth) else { return true }
        return !(0..<(sample.width * sample.height)).contains { !sample.matches($0, 0, tolerance: tolerance) }
    }

    /// Where the rows drawn in a still of the page end, as a fraction of its height from the top:
    /// the bottom of the lowest line that is not the page's ground alone. Nil for a blank still.
    /// The ground is read at the still's bottom corner, which a still of the page always leaves
    /// empty (the band under the rows, where the dock sits: `TerminalStillPlan.rowsClip`).
    /// A shell with a few lines of output draws them on the page's first rows and leaves the rest
    /// empty, so its grid card ends under them (`TerminalCardCrop.bottomTrim`), not at the page's
    /// bottom, which cut the card to the empty part and left the rows off its top.
    public static func rowsEnd(_ image: UIImage, tolerance: Int = 6, sampleWidth: Int = 128) -> CGFloat? {
        guard let sample = sample(image, width: sampleWidth) else { return nil }
        let ground = sample.width * sample.height - 1
        var row = sample.height - 1
        while row >= 0 {
            let start = row * sample.width
            if (start..<(start + sample.width)).contains(where: { !sample.matches($0, ground, tolerance: tolerance) }) {
                return CGFloat(row + 1) / CGFloat(sample.height)
            }
            row -= 1
        }
        return nil
    }

    /// A copy of `image` at most `width` wide (RGBA, 8 bits), averaged down.
    private struct Sample {
        var pixels: [UInt8]
        var width: Int
        var height: Int

        /// Pixels `a` and `b` are one color within `tolerance` per channel.
        func matches(_ a: Int, _ b: Int, tolerance: Int) -> Bool {
            let a = a * 4, b = b * 4
            return abs(Int(pixels[a]) - Int(pixels[b])) <= tolerance && abs(Int(pixels[a + 1]) - Int(pixels[b + 1])) <= tolerance
                && abs(Int(pixels[a + 2]) - Int(pixels[b + 2])) <= tolerance && abs(Int(pixels[a + 3]) - Int(pixels[b + 3])) <= tolerance
        }
    }

    private static func sample(_ image: UIImage, width sampleWidth: Int) -> Sample? {
        guard let cg = image.cgImage ?? render(image), cg.width > 0, cg.height > 0 else { return nil }
        let width = min(cg.width, sampleWidth)
        let height = max(1, Int((Double(cg.height) * Double(width) / Double(cg.width)).rounded()))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? Sample(pixels: pixels, width: width, height: height) : nil
    }

    /// An image with no CGImage backing (a CIImage one): drawn once to get one.
    private static func render(_ image: UIImage) -> CGImage? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: image.size, format: format).image { _ in image.draw(at: .zero) }.cgImage
    }
}
#endif
