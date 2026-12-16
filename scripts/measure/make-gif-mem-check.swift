// Reads a GIF back for make-gif-mem.sh: its frame count, first frame's delay and size, and loop count.
//   make-gif-mem-check GIF
import Foundation
import ImageIO

let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { print("make-gif-mem: unreadable gif"); exit(1) }
let count = CGImageSourceGetCount(source)
let file = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
let loop = (file?[kCGImagePropertyGIFDictionary] as? [CFString: Any])?[kCGImagePropertyGIFLoopCount] ?? "none"
let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
let gif = props?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
let delay = gif?[kCGImagePropertyGIFUnclampedDelayTime] ?? gif?[kCGImagePropertyGIFDelayTime] ?? "none"
let w = props?[kCGImagePropertyPixelWidth] ?? 0, h = props?[kCGImagePropertyPixelHeight] ?? 0
let last = CGImageSourceCreateImageAtIndex(source, max(0, count - 1), nil) != nil
print("make-gif-mem: frames=\(count) delay=\(delay) loop=\(loop) size=\(w)x\(h) last_frame_decodes=\(last)")
exit(count > 1 && last ? 0 : 1)
