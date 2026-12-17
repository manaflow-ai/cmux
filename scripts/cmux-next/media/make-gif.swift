// A looping GIF from a video, with AVFoundation and ImageIO, which every Mac has. hot-verify.py's look uses it where
// there is no ffmpeg, which is every fleet display worker, to turn a flow's clip into a GIF a PR comment shows inline.
//   make-gif IN OUT FPS WIDTH
// FPS frames a second, WIDTH pixels wide (the height follows). Exit 0 with OUT written, else 1 with the reason on stderr.
//
// Frames stream to OUT one at a time, so the footprint stays at about two frames whatever the clip's length. One
// CGImageDestination for the whole clip held every frame until Finalize, so the footprint grew with the clip;
// scripts/measure/make-gif-mem.sh (`cmux-bench make-gif-mem`) measures it. Each frame is drawn into a bitmap and
// compared with the previous one: a frame with no change adds its time to the previous frame's delay, and a changed
// frame is encoded alone by ImageIO cropped to the rectangle that changed, placed at its offset over the frame
// before (disposal "leave in place"). Its blocks are appended to OUT after our own header and loop extension.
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

var screenW = 0, screenH = 0
var prev: [UInt32] = [], cur: [UInt32] = []
var space = CGColorSpace(name: CGColorSpace.sRGB)!
// The frame written last is held until the next changed frame, so a run of frames with no change adds to its delay.
var pending: (flags: UInt8, transparent: UInt8, body: Data, delay: Int)?
var written = 0
// Frame indices make-gif-mem.sh has us treat as unreadable, to check their time is kept (MAKE_GIF_UNREADABLE=1,5,9).
let unreadableForTest = Set((ProcessInfo.processInfo.environment["MAKE_GIF_UNREADABLE"] ?? "")
    .split(separator: ",").compactMap { Int($0) })
// Time of unreadable frames before the first written one, which that frame takes on.
var unwritten = 0

func flush() {
    guard let frame = pending else { return }
    var delay = frame.delay
    // A delay field holds 655.35 s; a longer still stretch is the same image again with the rest.
    while delay > 0 {
        let part = min(delay, 0xFFFF)
        file.write(Data([0x21, 0xF9, 0x04, 0x04 | frame.flags] + le16(part) + [frame.transparent, 0x00]))
        file.write(frame.body)
        delay -= part
    }
    pending = nil
}

for index in 0..<count {
    let ok: Bool = autoreleasepool {
        let time = CMTime(seconds: min(Double(index) / fps, max(0, seconds - 0.01)), preferredTimescale: 600)
        guard !unreadableForTest.contains(index),
              let frame = try? generator.copyCGImage(at: time, actualTime: nil) else {
            // An unreadable frame keeps its time: the frame on screen stays up for it, so the GIF lasts as the clip.
            if pending != nil { pending!.delay += delayCS } else { unwritten += delayCS }
            return true
        }
        if screenW == 0 {
            screenW = frame.width
            screenH = frame.height
            if let own = frame.colorSpace, own.model == .rgb { space = own }
            prev = [UInt32](repeating: 0, count: screenW * screenH)
            cur = prev
            var head = Data("GIF89a".utf8)
            head.append(contentsOf: le16(screenW) + le16(screenH) + [0x70, 0x00, 0x00])
            head.append(contentsOf: [0x21, 0xFF, 0x0B] + Array("NETSCAPE2.0".utf8) + [0x03, 0x01, 0x00, 0x00, 0x00])
            file.write(head)
        }
        let w = screenW, h = screenH
        let drawn: CGImage? = cur.withUnsafeMutableBytes { raw in
            guard let context = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: w * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            context.clear(CGRect(x: 0, y: 0, width: w, height: h))
            context.draw(frame, in: CGRect(x: 0, y: 0, width: w, height: h))
            return context.makeImage()
        }
        guard let drawn else { return false }
        let rect: CGRect? = written == 0 && pending == nil
            ? CGRect(x: 0, y: 0, width: w, height: h)
            : prev.withUnsafeBufferPointer { p in cur.withUnsafeBufferPointer { c in changed(p, c, w: w, h: h) } }
        guard let rect else {
            pending?.delay += delayCS
            return true
        }
        guard let part = drawn.cropping(to: rect),
              let blocks = imageBlocks(part, left: Int(rect.minX), top: Int(rect.minY)) else { return false }
        flush()
        pending = (blocks.flags, blocks.transparent, blocks.body, delayCS + unwritten)
        unwritten = 0
        swap(&prev, &cur)
        written += 1
        return true
    }
    guard ok else { fail("cannot encode frame \(index) of \(arguments[1])") }
}
guard written > 0 else { fail("no frame could be read from \(arguments[1])") }
flush()
file.write(Data([0x3B]))
do { try file.close() } catch { fail("cannot finish \(output.path): \(error)") }
