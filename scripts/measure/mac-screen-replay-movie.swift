// The test movie for mac-screen-replay-nightly.py on a Mac with no ffmpeg (most fleet Macs: the tick's
// four 11-29 replays, each on a different Mac, all ended "no ffmpeg on this Mac").
// AVAssetWriter, H.264 through VideoToolbox, the same shape ffmpeg's testsrc2 movie had: WIDTHxHEIGHT, FPS,
// SECONDS, BITRATE bits/s, moving content so every frame decodes as new.
//   xcrun swiftc -O -o enc scripts/measure/mac-screen-replay-movie.swift && ./enc OUT.mp4 1920 1080 60 10 20000000
import AVFoundation
import CoreVideo
import Foundation

let a = CommandLine.arguments
guard a.count == 7, let w = Int(a[2]), let h = Int(a[3]), let fps = Int32(a[4]), let secs = Int(a[5]),
      let bitrate = Int(a[6]), w > 0, h > 0, fps > 0, secs > 0 else {
    FileHandle.standardError.write("usage: OUT.mp4 WIDTH HEIGHT FPS SECONDS BITRATE\n".data(using: .utf8)!)
    exit(2)
}
let out = URL(fileURLWithPath: a[1])
try? FileManager.default.removeItem(at: out)

func fail(_ why: String) -> Never {
    FileHandle.standardError.write("mac-screen-replay-movie: \(why)\n".data(using: .utf8)!)
    exit(1)
}

let writer: AVAssetWriter
do { writer = try AVAssetWriter(outputURL: out, fileType: .mp4) } catch { fail("writer: \(error)") }
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264,
    AVVideoWidthKey: w,
    AVVideoHeightKey: h,
    AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: bitrate,
        AVVideoExpectedSourceFrameRateKey: Int(fps),
        AVVideoMaxKeyFrameIntervalKey: Int(fps),
        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
    ],
])
input.expectsMediaDataInRealTime = false
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: w,
    kCVPixelBufferHeightKey as String: h,
])
guard writer.canAdd(input) else { fail("cannot add an H.264 \(w)x\(h) input") }
writer.add(input)
guard writer.startWriting() else { fail("startWriting: \(String(describing: writer.error))") }
writer.startSession(atSourceTime: .zero)

let frames = secs * Int(fps)
for i in 0..<frames {
    while !input.isReadyForMoreMediaData { usleep(1000) }
    guard let pool = adaptor.pixelBufferPool else { fail("no pixel buffer pool") }
    var buf: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buf) == kCVReturnSuccess, let px = buf else {
        fail("no pixel buffer for frame \(i)")
    }
    CVPixelBufferLockBaseAddress(px, [])
    let base = CVPixelBufferGetBaseAddress(px)!.assumingMemoryBound(to: UInt32.self)
    let stride = CVPixelBufferGetBytesPerRow(px) / 4
    // Diagonal colour bands that scroll 8 px a frame, plus a bar sweeping down: every frame differs everywhere.
    let bar = (i * 12) % h
    for y in 0..<h {
        let row = base + y * stride
        if abs(y - bar) < 24 {
            for x in 0..<w { row[x] = 0xFFFF_FFFF }
            continue
        }
        for x in 0..<w {
            let t = UInt32(truncatingIfNeeded: (x + y + i * 8) & 0x3FF)
            let r = t & 0xFF, g = (t >> 2) &+ UInt32(y & 0x7F), b = UInt32((x ^ y) & 0xFF)
            row[x] = 0xFF00_0000 | (r << 16) | ((g & 0xFF) << 8) | b
        }
    }
    CVPixelBufferUnlockBaseAddress(px, [])
    guard adaptor.append(px, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: fps)) else {
        fail("append frame \(i): \(String(describing: writer.error))")
    }
}
input.markAsFinished()
let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
guard writer.status == .completed else { fail("finishWriting: \(String(describing: writer.error))") }
