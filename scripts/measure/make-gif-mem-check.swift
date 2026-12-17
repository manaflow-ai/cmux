// Reads a GIF back for make-gif-mem.sh: its frame count, first frame's delay and size, and loop count. With the clip
// it came from, also how far the GIF's last frame, as a viewer composes it, is from the clip at that time: the mean
// absolute difference per RGB channel (0-255), which palette quantization keeps above 0 and a frame drawn at the
// wrong place or over the wrong frame sends far up. With the clip it also fails when the GIF's frame delays do not add
// up to the clip's length (a dropped frame's time lost) or that difference is over 20. LABEL names the line, as in
// make-gif-mem[still]:, for the harness's correctness cases, which the bench's rows leave out. A GIF of a clip with
// no change is one frame.
//   make-gif-mem-check GIF [CLIP [LABEL]]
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
let label = CommandLine.arguments.count > 3 ? "[\(CommandLine.arguments[3])]" : ""
var ok = count >= 1 && lastImage != nil
var line = "make-gif-mem\(label): frames=\(count) delay=\(delay) loop=\(loop) size=\(w)x\(h)"
    + " last_frame_decodes=\(lastImage != nil)"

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
    var delays = [Double]()
    for i in 0..<count {
        let g = gifProps(i)
        let unclamped = g?[kCGImagePropertyGIFUnclampedDelayTime] as? Double
        delays.append(unclamped ?? (g?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0)
    }
    let start = delays.dropLast().reduce(0, +), total = delays.reduce(0, +)
    let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[2]))
    let clipSeconds = CMTimeGetSeconds(asset.duration)
    line += String(format: " gif_seconds=%.2f clip_seconds=%.2f", total, clipSeconds)
    if abs(total - clipSeconds) > 0.05 { ok = false }
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 240)
    generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 240)
    generator.maximumSize = CGSize(width: w, height: 8192)
    if let clip = try? generator.copyCGImage(at: CMTime(seconds: start, preferredTimescale: 600), actualTime: nil) {
        let a = pixels(lastImage), b = pixels(clip)
        var sum = 0
        for i in 0..<(w * h) { for c in 0..<3 { sum += abs(Int(a[i * 4 + c]) - Int(b[i * 4 + c])) } }
        let diff = Double(sum) / Double(w * h * 3)
        line += String(format: " last_frame_mean_abs_diff=%.2f", diff)
        if diff > 20 { ok = false }
    } else {
        ok = false
    }
}
print(line)
exit(ok ? 0 : 1)
