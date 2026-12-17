// The test movie for scripts/measure/mac-screen-replay-nightly.py on a Mac with no ffmpeg: moving test
// content at a share's codec and rate (H.264 through AVFoundation's VideoToolbox encoder, 20 Mbit/s), drawn
// with CoreGraphics so every frame differs: a scrolling grid of colored cells and a gradient bar sweeping
// across, the text-edge, flat and large-moving regions a shared screen has. Nothing from the screen is read.
//   screen-share-test-movie OUT.mp4 [WIDTH HEIGHT FPS SECONDS]   (default 1920 1080 60 10); prints OUT at the end.
import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("screen-share-test-movie: \(message)\n".utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 2 || args.count == 6 else { fail("usage: OUT.mp4 [WIDTH HEIGHT FPS SECONDS]") }
let out = URL(fileURLWithPath: args[1])
let numbers = args.count == 6 ? args[2...5].compactMap { Int($0) } : [1920, 1080, 60, 10]
guard numbers.count == 4, numbers.allSatisfy({ $0 > 0 }) else { fail("WIDTH HEIGHT FPS SECONDS are positive integers") }
let (width, height, fps, seconds) = (numbers[0], numbers[1], numbers[2], numbers[3])

try? FileManager.default.removeItem(at: out)
let writer: AVAssetWriter
do { writer = try AVAssetWriter(outputURL: out, fileType: .mp4) } catch { fail("cannot write \(out.path): \(error)") }
writer.shouldOptimizeForNetworkUse = true
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264,
    AVVideoWidthKey: width,
    AVVideoHeightKey: height,
    AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: 20_000_000,
        AVVideoExpectedSourceFrameRateKey: fps,
        AVVideoMaxKeyFrameIntervalKey: fps,
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
    ],
])
input.expectsMediaDataInRealTime = false
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: width,
    kCVPixelBufferHeightKey as String: height,
])
guard writer.canAdd(input) else { fail("the writer refuses an H.264 \(width)x\(height) input") }
writer.add(input)
guard writer.startWriting() else { fail("cannot start writing: \(String(describing: writer.error))") }
writer.startSession(atSourceTime: .zero)

let space = CGColorSpaceCreateDeviceRGB()
let sweep = CGGradient(colorsSpace: space, colors: [
    CGColor(red: 0.2, green: 0.4, blue: 1, alpha: 0), CGColor(red: 0.2, green: 0.4, blue: 1, alpha: 0.7),
    CGColor(red: 1, green: 0.2, blue: 0.5, alpha: 0),
] as CFArray, locations: [0, 0.5, 1])!

func draw(_ buffer: CVPixelBuffer, frame: Int) {
    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
    guard let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    else { fail("cannot draw into a pixel buffer") }
    context.setFillColor(CGColor(gray: 0.97, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    // Cells scroll two pixels a frame; each cell's shade depends on its row number, so no two frames repeat.
    let cell = 20, scroll = frame * 2
    var row = scroll / cell
    var y = height + scroll % cell - cell
    while y > -cell {
        for column in stride(from: 0, to: width / (cell * 2), by: 1) {
            let n = (row &* 2654435761 &+ column &* 40503) & 0xffff
            context.setFillColor(CGColor(red: CGFloat(n & 0xff) / 255 * 0.6, green: CGFloat(n >> 8) / 255 * 0.6, blue: 0.2, alpha: 1))
            context.fill(CGRect(x: 24 + column * cell * 2, y: y + 4, width: cell * 2 - 6, height: cell - 8))
        }
        y -= cell
        row += 1
    }
    let x = CGFloat((frame * 9) % (width + 400) - 400)
    context.drawLinearGradient(sweep, start: CGPoint(x: x, y: 0), end: CGPoint(x: x + 400, y: 0), options: [])
}

let total = fps * seconds
var frame = 0
while frame < total {
    let waitDeadline84 = ContinuousClock.now + .seconds(60)
    while !input.isReadyForMoreMediaData, ContinuousClock.now < waitDeadline84 { usleep(2_000) }
    if !input.isReadyForMoreMediaData { fatalError("timed out after 60 s waiting for: !input.isReadyForMoreMediaData") }
    guard let pool = adaptor.pixelBufferPool else { fail("no pixel buffer pool: \(String(describing: writer.error))") }
    var buffer: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { fail("no pixel buffer") }
    draw(buffer, frame: frame)
    guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps))) else {
        fail("append failed at frame \(frame): \(String(describing: writer.error))")
    }
    frame += 1
}
input.markAsFinished()
let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
guard writer.status == .completed else { fail("finish failed: \(String(describing: writer.error))") }
print(out.path)
