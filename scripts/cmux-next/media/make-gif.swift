// A looping GIF from a video, with AVFoundation and ImageIO, which every Mac has. hot-verify.py's look uses it where
// there is no ffmpeg, which is every fleet display worker, to turn a flow's clip into a GIF a PR comment shows inline.
//   make-gif IN OUT FPS WIDTH
// FPS frames a second, WIDTH pixels wide (the height follows). Exit 0 with OUT written, else 1 with the reason on stderr.
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(("make-gif: " + message + "\n").data(using: .utf8)!)
    exit(1)
}

let arguments = CommandLine.arguments
guard arguments.count == 5, let fps = Double(arguments[3]), let width = Double(arguments[4]),
      fps > 0, fps <= 50, width >= 16, width <= 4096 else { fail("usage: make-gif IN OUT FPS WIDTH (FPS at most 50)") }

let asset = AVURLAsset(url: URL(fileURLWithPath: arguments[1]))
guard asset.tracks(withMediaType: .video).first != nil else { fail("\(arguments[1]) has no video track") }
let seconds = CMTimeGetSeconds(asset.duration)
guard seconds.isFinite, seconds > 0 else { fail("\(arguments[1]) has no duration") }
let generator = AVAssetImageGenerator(asset: asset)
generator.appliesPreferredTrackTransform = true
generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 240)
generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 240)
generator.maximumSize = CGSize(width: width, height: 8192)

let count = max(1, Int((seconds * fps).rounded(.down)))
let output = URL(fileURLWithPath: arguments[2])
try? FileManager.default.removeItem(at: output)
guard let destination = CGImageDestinationCreateWithURL(output as CFURL, UTType.gif.identifier as CFString, count, nil) else {
    fail("cannot write \(output.path)")
}
CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
// A GIF delay is whole hundredths of a second: 50 fps is 2 cs exactly; never under 2 cs, which browsers clamp to 10.
let delay = max(0.02, (100.0 / fps).rounded() / 100.0)
let frameProperties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay,
                                                       kCGImagePropertyGIFUnclampedDelayTime: delay]] as CFDictionary
var written = 0
for index in 0..<count {
    let time = CMTime(seconds: min(Double(index) / fps, max(0, seconds - 0.01)), preferredTimescale: 600)
    guard let frame = try? generator.copyCGImage(at: time, actualTime: nil) else { continue }
    CGImageDestinationAddImage(destination, frame, frameProperties)
    written += 1
}
guard written > 0 else { fail("no frame could be read from \(arguments[1])") }
guard CGImageDestinationFinalize(destination) else { fail("cannot finish \(output.path)") }
