// blank_pane self-test video (scripts/measure/update-handoff-blank-selftest.sh): 3 s at 10 fps, 1440x900. Its page area (the bench's PAGE_AREA)
// is a checkerboard except frames 10..19, flat white (a forced-white new pane): the detector must find one 1 s span.
import AVFoundation
import CoreVideo
let out = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.removeItem(at: out)
let w = 1440, h = 900
let writer = try! AVAssetWriter(outputURL: out, fileType: .mov)
let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h])
let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: w, kCVPixelBufferHeightKey as String: h])
writer.add(input); writer.startWriting(); writer.startSession(atSourceTime: .zero)
// The white pane overhangs PAGE_AREA by 2% on each side, as a real page pane does: the bench measures inside the pane.
let (px, py, px2, py2) = (0.215, 0.175, 0.995, 0.92)
for i in 0..<30 {
    while !input.isReadyForMoreMediaData { usleep(1000) }
    var pb: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &pb)
    CVPixelBufferLockBaseAddress(pb!, [])
    let base = CVPixelBufferGetBaseAddress(pb!)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(pb!)
    let white = (10..<20).contains(i)
    for y in 0..<h { for x in 0..<w {
        let inPage = Double(x) >= px * Double(w) && Double(x) < px2 * Double(w) && Double(y) >= py * Double(h) && Double(y) < py2 * Double(h)
        let v: UInt8 = (inPage && white) ? 255 : UInt8(((x / 24) + (y / 24) + i) % 2 == 0 ? 30 : 220)
        let p = base + y * row + x * 4; p[0] = v; p[1] = v; p[2] = v; p[3] = 255
    } }
    CVPixelBufferUnlockBaseAddress(pb!, [])
    adaptor.append(pb!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 10))
}
input.markAsFinished()
let done = DispatchSemaphore(value: 0); writer.finishWriting { done.signal() }; done.wait()
print("wrote \(out.path) status=\(writer.status.rawValue)")
