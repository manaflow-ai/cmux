// A test clip for make-gif-mem.sh: a video of SECONDS at 30 fps, 1440x900. MODE busy (the default) changes
// every pixel on every frame; still repeats one frame; partial holds one frame for the first half, then moves a
// square over it.
//   make-gif-mem-clip OUT SECONDS [busy|still|partial]
import AVFoundation
import CoreVideo
import Foundation

let args = CommandLine.arguments
let mode = args.count > 3 ? args[3] : "busy"
guard args.count == 3 || args.count == 4, let seconds = Int(args[2]), seconds > 0,
      ["busy", "still", "partial"].contains(mode) else {
    FileHandle.standardError.write("usage: make-gif-mem-clip OUT SECONDS [busy|still|partial]\n".data(using: .utf8)!)
    exit(1)
}
let url = URL(fileURLWithPath: args[1])
try? FileManager.default.removeItem(at: url)
let width = 1440, height = 900, fps: Int32 = 30
let writer = try! AVAssetWriter(outputURL: url, fileType: mode == "busy" ? .mp4 : .mov)
// still and partial are ProRes, whose every frame is coded alone, so an unchanged frame decodes to the same pixels;
// an H.264 frame predicted from the one before comes back a little different every time.
let codec = mode == "busy" ? AVVideoCodecType.h264 : AVVideoCodecType.proRes422
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
])
input.expectsMediaDataInRealTime = false
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
])
writer.add(input)
writer.startWriting()
writer.startSession(atSourceTime: .zero)
for f in 0..<(seconds * Int(fps)) {
    autoreleasepool {
        while !input.isReadyForMoreMediaData { usleep(1000) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
        let pb = buffer!
        CVPixelBufferLockBaseAddress(pb, [])
        let base = CVPixelBufferGetBaseAddress(pb)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(pb)
        let t = mode == "busy" ? f : 0
        let moving = mode == "partial" && f >= seconds * Int(fps) / 2
        let side = 120, top = 390, left = (f * 12) % (width - side)
        for y in 0..<height {
            let p = base + y * row
            for x in 0..<width {
                if moving, y >= top, y < top + side, x >= left, x < left + side {
                    p[x * 4] = 255; p[x * 4 + 1] = 255; p[x * 4 + 2] = 255; p[x * 4 + 3] = 255
                    continue
                }
                p[x * 4] = UInt8(truncatingIfNeeded: x + t * 3)
                p[x * 4 + 1] = UInt8(truncatingIfNeeded: y + t * 5)
                p[x * 4 + 2] = UInt8(truncatingIfNeeded: (x ^ y) + t * 7)
                p[x * 4 + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: fps))
    }
}
input.markAsFinished()
let done = DispatchSemaphore(value: 0)
writer.finishWriting { done.signal() }
done.wait()
guard writer.status == .completed else {
    FileHandle.standardError.write("make-gif-mem-clip: \(String(describing: writer.error))\n".data(using: .utf8)!)
    exit(1)
}
