// blank-frames VIDEO X Y X2 Y2: for each frame of VIDEO, prints "pts_s,ymin,ymax" of the luma (video range, as
// ffprobe's signalstats YMIN/YMAX) inside the area (fractions of the frame). update-handoff-bench.py's blank_pane reads
// it on a Mac with no ffprobe, so every fleet run measures the blank pane itself.
import AVFoundation
import CoreVideo

let args = CommandLine.arguments
guard args.count == 6, let x = Double(args[2]), let y = Double(args[3]), let x2 = Double(args[4]), let y2 = Double(args[5]) else {
    FileHandle.standardError.write("usage: blank-frames VIDEO X Y X2 Y2\n".data(using: .utf8)!)
    exit(2)
}
let asset = AVURLAsset(url: URL(fileURLWithPath: args[1]))
let semaphore = DispatchSemaphore(value: 0)
var track: AVAssetTrack?
Task {
    track = try? await asset.loadTracks(withMediaType: .video).first
    semaphore.signal()
}
semaphore.wait()
guard let track, let reader = try? AVAssetReader(asset: asset) else { exit(1) }
let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
])
reader.add(output)
guard reader.startReading() else { exit(1) }
var lines = ""
while let sample = output.copyNextSampleBuffer() {
    guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
    let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    let width = CVPixelBufferGetWidthOfPlane(buffer, 0), height = CVPixelBufferGetHeightOfPlane(buffer, 0)
    let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
    var low: UInt8 = 255, high: UInt8 = 0
    for py in Int(Double(height) * y)..<Int(Double(height) * y2) {
        let line = base + py * row
        for px in Int(Double(width) * x)..<Int(Double(width) * x2) {
            let v = line[px]
            if v < low { low = v }
            if v > high { high = v }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
    lines += "\(pts),\(low),\(high)\n"
}
print(lines, terminator: "")
exit(reader.status == .completed ? 0 : 1)
