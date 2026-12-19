// A looping GIF from a video, with AVFoundation and ImageIO, which every Mac has. hot-verify.py's look uses it where
// there is no ffmpeg, which is every fleet display worker, to turn a flow's clip into a GIF a PR comment shows inline.
//   make-gif IN OUT FPS WIDTH [MAX_BYTES]
// FPS frames a second, WIDTH pixels wide (the height follows). With MAX_BYTES, exits 2 and removes OUT as soon as the
// streaming GIF would exceed MAX_BYTES instead of encoding the rest of the clip. Exit 0 with OUT written, 2 when over
// MAX_BYTES, else 1 with the reason on stderr.
//
// Frames decode sequentially via AVAssetReader (one hardware-accelerated pass, skipping duplicate source frames in O(1))
// for unrotated tracks, falling back to AVAssetImageGenerator for transformed tracks. Frames stream to OUT one at a
// time, so the footprint stays at about two frames whatever the clip's length. One CGImageDestination for the whole
// clip held every frame until Finalize, so the footprint grew with the clip; scripts/measure/make-gif-mem.sh
// (`cmux-bench make-gif-mem`) measures it. Each frame is drawn into a bitmap and compared with the previous one: a
// frame with no change adds its time to the previous frame's delay, and a changed frame is encoded alone by ImageIO
// cropped to the rectangle that changed, placed at its offset over the frame before (disposal "leave in place"). Its
// blocks are appended to OUT after our own header and loop extension.
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(("make-gif: " + message + "\n").data(using: .utf8)!)
    exit(code)
}

let arguments = CommandLine.arguments
guard (arguments.count == 5 || arguments.count == 6),
      let fps = Double(arguments[3]), let width = Double(arguments[4]),
      fps > 0, fps <= 50, width >= 16, width <= 4096 else {
    fail("usage: make-gif IN OUT FPS WIDTH [MAX_BYTES] (FPS at most 50)")
}
let maxBytes: Int
if arguments.count == 6 {
    guard let parsed = Int(arguments[5]), parsed > 0 else {
        fail("MAX_BYTES must be a positive integer")
    }
    maxBytes = parsed
} else {
    maxBytes = 0
}

let asset = AVURLAsset(url: URL(fileURLWithPath: arguments[1]))
guard let videoTrack = asset.tracks(withMediaType: .video).first else { fail("\(arguments[1]) has no video track") }
let seconds = CMTimeGetSeconds(asset.duration)
guard seconds.isFinite, seconds > 0 else { fail("\(arguments[1]) has no duration") }

let count = max(1, Int((seconds * fps).rounded(.down)))
let output = URL(fileURLWithPath: arguments[2])
try? FileManager.default.removeItem(at: output)
guard FileManager.default.createFile(atPath: output.path, contents: nil),
      let file = try? FileHandle(forWritingTo: output) else { fail("cannot write \(output.path)") }
// A GIF delay is whole hundredths of a second: 50 fps is 2 cs exactly; never under 2 cs, which browsers clamp to 10.
let delayCS = Int((max(0.02, (100.0 / fps).rounded() / 100.0) * 100).rounded())

func le16(_ value: Int) -> [UInt8] { [UInt8(value & 0xff), UInt8((value >> 8) & 0xff)] }

/// One image as a single-image GIF from ImageIO, cut to the blocks a multi-image GIF repeats: the image descriptor
/// (moved to LEFT, TOP) with the image's palette as its local color table, and the LZW data. Also ImageIO's graphic
/// control flags and transparent index, which the caller writes with the delay.
func imageBlocks(_ image: CGImage, left: Int, top: Int) -> (flags: UInt8, transparent: UInt8, body: Data)? {
    let encoded = NSMutableData()
    guard let one = CGImageDestinationCreateWithData(encoded as CFMutableData, UTType.gif.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(one, image, nil)
    guard CGImageDestinationFinalize(one) else { return nil }
    let gif = [UInt8](encoded as Data)
    guard gif.count > 13, gif[0..<3].elementsEqual("GIF".utf8) else { return nil }
    let screenPacked = gif[10]
    var at = 13
    var global: ArraySlice<UInt8> = []
    if screenPacked & 0x80 != 0 {
        let size = 3 << (Int(screenPacked & 0x07) + 1)
        guard at + size <= gif.count else { return nil }
        global = gif[at..<(at + size)]
        at += size
    }
    func skipSubBlocks(_ from: Int) -> Int? {
        var i = from
        while i < gif.count {
            let length = Int(gif[i])
            i += 1
            if length == 0 { return i }
            i += length
        }
        return nil
    }
    var flags: UInt8 = 0, transparent: UInt8 = 0
    while at < gif.count {
        switch gif[at] {
        case 0x21:
            guard at + 1 < gif.count, let end = skipSubBlocks(at + 2) else { return nil }
            if gif[at + 1] == 0xF9, end - at == 8 { flags = gif[at + 3] & 0x01; transparent = gif[at + 6] }
            at = end
        case 0x2C:
            guard at + 10 <= gif.count else { return nil }
            var descriptor = Array(gif[at..<(at + 10)])
            descriptor.replaceSubrange(1..<5, with: le16(left) + le16(top))
            at += 10
            var table: ArraySlice<UInt8> = []
            if descriptor[9] & 0x80 != 0 {
                let size = 3 << (Int(descriptor[9] & 0x07) + 1)
                guard at + size <= gif.count else { return nil }
                table = gif[at..<(at + size)]
                at += size
            } else if !global.isEmpty {
                // The screen's palette becomes the image's own: each frame of the output has its own colors.
                descriptor[9] = (descriptor[9] & 0x40) | 0x80 | ((screenPacked & 0x08) << 2) | (screenPacked & 0x07)
                table = global
            }
            guard at < gif.count, let end = skipSubBlocks(at + 1) else { return nil }
            var body = Data(descriptor)
            body.append(contentsOf: table)
            body.append(contentsOf: gif[at..<end])
            return (flags, transparent, body)
        default:
            return nil
        }
    }
    return nil
}

/// The rows and columns where CUR differs from PREV (RGBA, W x H), or nil when they are the same.
func changed(_ prev: UnsafeBufferPointer<UInt32>, _ cur: UnsafeBufferPointer<UInt32>, w: Int, h: Int) -> CGRect? {
    var minY = -1, maxY = -1
    for y in 0..<h where memcmp(prev.baseAddress! + y * w, cur.baseAddress! + y * w, w * 4) != 0 {
        if minY < 0 { minY = y }
        maxY = y
    }
    guard minY >= 0 else { return nil }
    var minX = w, maxX = -1
    for y in minY...maxY {
        let row = y * w
        var x = 0
        while x < minX, prev[row + x] == cur[row + x] { x += 1 }
        minX = min(minX, x)
        var r = w - 1
        while r > maxX, prev[row + r] == cur[row + r] { r -= 1 }
        maxX = max(maxX, r)
    }
    return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
}

/// Sequential video decoder holding at most two decoded CMSampleBuffers so memory stays bounded while avoiding
/// AVAssetImageGenerator's per-frame keyframe seeks.
final class SequentialReader {
    struct Sample {
        let id: Int
        let pts: Double
        let buffer: CMSampleBuffer
    }

    let targetW: Int
    let targetH: Int
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private var nextID = 1
    private var prevSample: Sample?
    private var nextSample: Sample?
    private var eof = false
    private(set) var readError: String? = nil

    init?(asset: AVURLAsset, track: AVAssetTrack, width: Double) {
        guard track.preferredTransform.isIdentity else { return nil }
        let natW = track.naturalSize.width, natH = track.naturalSize.height
        guard natW > 0, natH > 0 else { return nil }
        let scale = min(1.0, min(width / natW, 8192.0 / natH))
        self.targetW = max(1, Int((natW * scale).rounded()))
        self.targetH = max(1, Int((natH * scale).rounded()))
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let settings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        self.reader = reader
        self.output = output
        self.nextSample = readNext()
        if self.nextSample == nil {
            reader.cancelReading()
            return nil
        }
    }

    deinit {
        if reader.status == .reading {
            reader.cancelReading()
        }
    }

    private func readNext() -> Sample? {
        if eof { return nil }
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetImageBuffer(sample) != nil else { continue }
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
            let id = nextID
            nextID += 1
            return Sample(id: id, pts: pts.isFinite ? pts : 0.0, buffer: sample)
        }
        eof = true
        if reader.status == .failed {
            readError = reader.error?.localizedDescription ?? "AVAssetReader failed"
        }
        return nil
    }

    func sample(at target: Double) -> Sample? {
        while let nf = nextSample, nf.pts <= target {
            prevSample = nf
            nextSample = readNext()
        }
        if let prev = prevSample {
            if let next = nextSample, (next.pts - target) <= (1.0 / 240.0) {
                return next
            }
            return prev
        }
        return nextSample
    }
}

let sequential = SequentialReader(asset: asset, track: videoTrack, width: width)
let generator: AVAssetImageGenerator? = sequential == nil ? {
    let g = AVAssetImageGenerator(asset: asset)
    g.appliesPreferredTrackTransform = true
    g.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 240)
    g.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 240)
    g.maximumSize = CGSize(width: width, height: 8192)
    return g
}() : nil

var screenW = 0, screenH = 0
var prev: [UInt32] = [], cur: [UInt32] = []
var space = CGColorSpace(name: CGColorSpace.sRGB)!
// The frame written last is held until the next changed frame, so a run of frames with no change adds to its delay.
var pending: (flags: UInt8, transparent: UInt8, body: Data, delay: Int)?
var written = 0
var writtenBytes = 0
var lastSampleID = 0
// Frame indices make-gif-mem.sh has us treat as unreadable, to check their time is kept (MAKE_GIF_UNREADABLE=1,5,9).
let unreadableForTest = Set((ProcessInfo.processInfo.environment["MAKE_GIF_UNREADABLE"] ?? "")
    .split(separator: ",").compactMap { Int($0) })
// Time of unreadable frames before the first written one, which that frame takes on.
var unwritten = 0

func writeData(_ data: Data) {
    file.write(data)
    writtenBytes += data.count
}

func encodedPendingBytes() -> Int {
    guard let frame = pending else { return 0 }
    let chunks = max(1, (frame.delay + 0xFFFF - 1) / 0xFFFF)
    return chunks * (8 + frame.body.count)
}

func checkMaxBytes(at index: Int) {
    guard maxBytes > 0 else { return }
    let projected = writtenBytes + encodedPendingBytes() + 1
    if projected > maxBytes {
        try? file.close()
        try? FileManager.default.removeItem(at: output)
        fail("over-limit bytes=\(projected) limit=\(maxBytes) at=\(index + 1)/\(count)", code: 2)
    }
}

func flush() {
    guard let frame = pending else { return }
    var delay = frame.delay
    // A delay field holds 655.35 s; a longer still stretch is the same image again with the rest.
    while delay > 0 {
        let part = min(delay, 0xFFFF)
        writeData(Data([0x21, 0xF9, 0x04, 0x04 | frame.flags] + le16(part) + [frame.transparent, 0x00]))
        writeData(frame.body)
        delay -= part
    }
    pending = nil
}

func ensureHeader(width w: Int, height h: Int, colorSpace: CGColorSpace?) {
    guard screenW == 0 else { return }
    screenW = w
    screenH = h
    if let own = colorSpace, own.model == .rgb { space = own }
    prev = [UInt32](repeating: 0, count: screenW * screenH)
    cur = prev
    var head = Data("GIF89a".utf8)
    head.append(contentsOf: le16(screenW) + le16(screenH) + [0x70, 0x00, 0x00])
    head.append(contentsOf: [0x21, 0xFF, 0x0B] + Array("NETSCAPE2.0".utf8) + [0x03, 0x01, 0x00, 0x00, 0x00])
    writeData(head)
}

func drawPixelBuffer(_ pb: CVPixelBuffer, intoTarget w: Int, height h: Int) -> CGImage? {
    guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
    let pbW = CVPixelBufferGetWidth(pb), pbH = CVPixelBufferGetHeight(pb)
    let bpr = CVPixelBufferGetBytesPerRow(pb)
    let pbSpace = CVImageBufferGetColorSpace(pb)?.takeUnretainedValue()
    let srcSpace = (pbSpace?.model == .rgb ? pbSpace : nil) ?? CGColorSpace(name: CGColorSpace.sRGB)!
    ensureHeader(width: w, height: h, colorSpace: srcSpace)
    guard let provider = CGDataProvider(dataInfo: nil, data: base, size: bpr * pbH, releaseData: { _, _, _ in }),
          let srcImage = CGImage(
              width: pbW, height: pbH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr,
              space: srcSpace,
              bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                                       | CGImageAlphaInfo.premultipliedFirst.rawValue),
              provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    else { return nil }
    return cur.withUnsafeMutableBytes { raw in
        guard let context = CGContext(data: raw.baseAddress, width: screenW, height: screenH, bitsPerComponent: 8,
                                      bytesPerRow: screenW * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: screenW, height: screenH))
        context.draw(srcImage, in: CGRect(x: 0, y: 0, width: screenW, height: screenH))
        return context.makeImage()
    }
}

func commitFrame(_ drawn: CGImage, index: Int) -> Bool {
    let w = screenW, h = screenH
    let rect: CGRect? = written == 0 && pending == nil
        ? CGRect(x: 0, y: 0, width: w, height: h)
        : prev.withUnsafeBufferPointer { p in cur.withUnsafeBufferPointer { c in changed(p, c, w: w, h: h) } }
    guard let rect else {
        pending?.delay += delayCS
        checkMaxBytes(at: index)
        return true
    }
    guard let part = drawn.cropping(to: rect),
          let blocks = imageBlocks(part, left: Int(rect.minX), top: Int(rect.minY)) else { return false }
    flush()
    pending = (blocks.flags, blocks.transparent, blocks.body, delayCS + unwritten)
    unwritten = 0
    swap(&prev, &cur)
    written += 1
    checkMaxBytes(at: index)
    return true
}

for index in 0..<count {
    let ok: Bool = autoreleasepool {
        let targetSeconds = min(Double(index) / fps, max(0, seconds - 0.01))
        if unreadableForTest.contains(index) {
            if pending != nil { pending!.delay += delayCS } else { unwritten += delayCS }
            return true
        }
        if let seq = sequential {
            let sample = seq.sample(at: targetSeconds)
            if let err = seq.readError {
                try? file.close()
                try? FileManager.default.removeItem(at: output)
                fail("decoder failed reading \(arguments[1]): \(err)")
            }
            guard let sample,
                  let pb = CMSampleBufferGetImageBuffer(sample.buffer) else {
                if pending != nil { pending!.delay += delayCS } else { unwritten += delayCS }
                return true
            }
            if sample.id == lastSampleID && pending != nil {
                pending!.delay += delayCS
                checkMaxBytes(at: index)
                return true
            }
            guard let drawn = drawPixelBuffer(pb, intoTarget: seq.targetW, height: seq.targetH) else { return false }
            lastSampleID = sample.id
            return commitFrame(drawn, index: index)
        } else {
            let time = CMTime(seconds: targetSeconds, preferredTimescale: 600)
            guard let frame = try? generator?.copyCGImage(at: time, actualTime: nil) else {
                // An unreadable frame keeps its time: the frame on screen stays up for it, so the GIF lasts as the clip.
                if pending != nil { pending!.delay += delayCS } else { unwritten += delayCS }
                return true
            }
            ensureHeader(width: frame.width, height: frame.height, colorSpace: frame.colorSpace)
            let drawn: CGImage? = cur.withUnsafeMutableBytes { raw in
                guard let context = CGContext(data: raw.baseAddress, width: screenW, height: screenH,
                                              bitsPerComponent: 8, bytesPerRow: screenW * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
                context.clear(CGRect(x: 0, y: 0, width: screenW, height: screenH))
                context.draw(frame, in: CGRect(x: 0, y: 0, width: screenW, height: screenH))
                return context.makeImage()
            }
            guard let drawn else { return false }
            return commitFrame(drawn, index: index)
        }
    }
    guard ok else { fail("cannot encode frame \(index) of \(arguments[1])") }
}
if let err = sequential?.readError {
    try? file.close()
    try? FileManager.default.removeItem(at: output)
    fail("decoder failed reading \(arguments[1]): \(err)")
}
guard written > 0 else { fail("no frame could be read from \(arguments[1])") }
flush()
writeData(Data([0x3B]))
do { try file.close() } catch { fail("cannot finish \(output.path): \(error)") }
