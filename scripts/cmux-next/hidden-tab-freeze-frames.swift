// Reads a screen recording frame by frame and prints, per frame, the color of one rectangle of it, for
// hidden-tab-freeze-live.py's first-frame check (what a page shows in each frame after it is shown).
//
//   swift hidden-tab-freeze-frames.swift VIDEO X Y W H
//
// X Y W H: the rectangle in the video's pixels, origin at its top left. Prints one JSON object per line: the frame's
// presentation time (`t`, seconds from the video's first frame), the median of a 24 x 24 grid of samples in the
// rectangle (`rgb`), and the share of those samples within 24 of that median in every channel (`uniform`). The first
// line is the video's size (`width`, `height`). Exit 1 when the video cannot be read.
import AVFoundation
import CoreVideo
import Foundation

let args = CommandLine.arguments
guard args.count == 6, let x = Int(args[2]), let y = Int(args[3]), let w = Int(args[4]), let h = Int(args[5]) else {
    FileHandle.standardError.write("usage: hidden-tab-freeze-frames.swift VIDEO X Y W H\n".data(using: .utf8)!)
    exit(2)
}
let asset = AVURLAsset(url: URL(fileURLWithPath: args[1]))
let done = DispatchSemaphore(value: 0)
var status: Int32 = 0
Task {
    defer { done.signal() }
    guard let track = try? await asset.loadTracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else {
        status = 1
        return
    }
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
    output.alwaysCopiesSampleData = false
    reader.add(output)
    guard reader.startReading() else {
        status = 1
        return
    }
    var first: Double?
    var printedSize = false
    while let sample = output.copyNextSampleBuffer() {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
        let t = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        first = first ?? t
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        if !printedSize {
            print("{\"width\": \(width), \"height\": \(height)}")
            printedSize = true
        }
        let row = CVPixelBufferGetBytesPerRow(pixels)
        let base = CVPixelBufferGetBaseAddress(pixels)!.assumingMemoryBound(to: UInt8.self)
        var r: [Int] = [], g: [Int] = [], b: [Int] = []
        for i in 0..<24 {
            for j in 0..<24 {
                let px = min(width - 1, max(0, x + (w * (2 * j + 1)) / 48))
                let py = min(height - 1, max(0, y + (h * (2 * i + 1)) / 48))
                let p = base + py * row + px * 4
                b.append(Int(p[0])); g.append(Int(p[1])); r.append(Int(p[2]))
            }
        }
        CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
        let median = [r, g, b].map { $0.sorted()[$0.count / 2] }
        let near = (0..<r.count).filter { abs(r[$0] - median[0]) <= 24 && abs(g[$0] - median[1]) <= 24 && abs(b[$0] - median[2]) <= 24 }.count
        print("{\"t\": \(((t - first!) * 1000).rounded() / 1000), \"rgb\": [\(median[0]), \(median[1]), \(median[2])], \"uniform\": \(Double(near) / Double(r.count))}")
    }
    if reader.status == .failed { status = 1 }
}
done.wait()
exit(status)
