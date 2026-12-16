// Reads a GIF back for make-gif-mem.sh: its frame count, first frame's delay and size, and loop count. With the clip
// it came from, also how far the GIF's last frame, as a viewer composes it, is from the clip at that time: the mean
// absolute difference per RGB channel (0-255), which palette quantization keeps above 0 and a frame drawn at the
// wrong place or over the wrong frame sends far up.
//   make-gif-mem-check GIF [CLIP]
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { print("make-gif-mem: unreadable gif"); exit(1) }
let count = CGImageSourceGetCount(source)
let file = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
let loop = (file?[kCGImagePropertyGIFDictionary] as? [CFString: Any])?[kCGImagePropertyGIFLoopCount] ?? "none"
func gifProps(_ i: Int) -> [CFString: Any]? {
    (CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary]
        as? [CFString: Any]
}
let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
let gif = gifProps(0)
let delay = gif?[kCGImagePropertyGIFUnclampedDelayTime] ?? gif?[kCGImagePropertyGIFDelayTime] ?? "none"
let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0, h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
let lastImage = CGImageSourceCreateImageAtIndex(source, max(0, count - 1), nil)
var line = "make-gif-mem: frames=\(count) delay=\(delay) loop=\(loop) size=\(w)x\(h) last_frame_decodes=\(lastImage != nil)"

func pixels(_ image: CGImage) -> [UInt8] {
    var data = [UInt8](repeating: 0, count: w * h * 4)
    data.withUnsafeMutableBytes { raw in
        let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return data
}
if CommandLine.arguments.count > 2, let lastImage, w > 0, h > 0 {
    var start = 0.0
    for i in 0..<max(0, count - 1) {
        let g = gifProps(i)
        start += (g?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (g?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0
    }
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[2])))
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 240)
    generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 240)
    generator.maximumSize = CGSize(width: w, height: 8192)
    if let clip = try? generator.copyCGImage(at: CMTime(seconds: start, preferredTimescale: 600), actualTime: nil) {
        let a = pixels(lastImage), b = pixels(clip)
        var sum = 0
        for i in 0..<(w * h) { for c in 0..<3 { sum += abs(Int(a[i * 4 + c]) - Int(b[i * 4 + c])) } }
        line += String(format: " last_frame_mean_abs_diff=%.2f", Double(sum) / Double(w * h * 3))
    }
}
print(line)
exit(count > 1 && lastImage != nil ? 0 : 1)
