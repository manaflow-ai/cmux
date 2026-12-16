// A test clip for make-gif-mem.sh: an H.264 MP4 of SECONDS at 30 fps, 1440x900, every frame different.
//   make-gif-mem-clip OUT SECONDS
import AVFoundation
import CoreVideo
import Foundation

let args = CommandLine.arguments
guard args.count == 3, let seconds = Int(args[2]), seconds > 0 else {
    FileHandle.standardError.write("usage: make-gif-mem-clip OUT SECONDS\n".data(using: .utf8)!)
    exit(1)
}
let url = URL(fileURLWithPath: args[1])
try? FileManager.default.removeItem(at: url)
let width = 1440, height = 900, fps: Int32 = 30
let writer = try! AVAssetWriter(outputURL: url, fileType: .mp4)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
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
        for y in 0..<height {
            let p = base + y * row
            for x in 0..<width {
                p[x * 4] = UInt8(truncatingIfNeeded: x + f * 3)
                p[x * 4 + 1] = UInt8(truncatingIfNeeded: y + f * 5)
                p[x * 4 + 2] = UInt8(truncatingIfNeeded: (x ^ y) + f * 7)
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
