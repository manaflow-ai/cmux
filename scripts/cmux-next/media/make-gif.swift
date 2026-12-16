// A looping GIF from a video, with AVFoundation and ImageIO, which every Mac has. hot-verify.py's look uses it where
// there is no ffmpeg, which is every fleet display worker, to turn a flow's clip into a GIF a PR comment shows inline.
//   make-gif IN OUT FPS WIDTH
// FPS frames a second, WIDTH pixels wide (the height follows). Exit 0 with OUT written, else 1 with the reason on stderr.
//
// Frames stream to OUT one at a time: each is encoded alone by ImageIO and its blocks are appended to the file, so the
// process holds one frame, not the clip. One CGImageDestination for the whole clip kept every frame until Finalize,
// and a 60 s look at 50 fps spiked the fleet worker to 7-26 GiB footprint for a GIF of a few MB (cmuxterm-hq#59870);
// scripts/measure/make-gif-mem.sh (`cmux-bench make-gif-mem`) measures it.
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
let delay = max(0.02, (100.0 / fps).rounded() / 100.0)
let delayCS = UInt16((delay * 100).rounded())

func le16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xff), UInt8(value >> 8)] }

/// One frame as a single-image GIF from ImageIO, cut into the blocks a multi-image GIF repeats: a graphic control
/// extension carrying the delay, then the image descriptor with the frame's palette as its local color table and the
/// LZW data. Returns the frame's size too, for the logical screen.
func frameBlocks(_ frame: CGImage) -> (bytes: Data, width: UInt16, height: UInt16)? {
    let encoded = NSMutableData()
    guard let one = CGImageDestinationCreateWithData(encoded as CFMutableData, UTType.gif.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(one, frame, nil)
    guard CGImageDestinationFinalize(one) else { return nil }
    let gif = [UInt8](encoded as Data)
    guard gif.count > 13, gif[0..<6].elementsEqual("GIF89a".utf8) || gif[0..<6].elementsEqual("GIF87a".utf8)
    else { return nil }
    let screenWidth = UInt16(gif[6]) | UInt16(gif[7]) << 8
    let screenHeight = UInt16(gif[8]) | UInt16(gif[9]) << 8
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
    var control: [UInt8] = [0x21, 0xF9, 0x04, 0x00] + le16(delayCS) + [0x00, 0x00]
    while at < gif.count {
        switch gif[at] {
        case 0x21:
            guard at + 1 < gif.count, let end = skipSubBlocks(at + 2) else { return nil }
            if gif[at + 1] == 0xF9, end - at == 8 {
                // Keep ImageIO's disposal and transparency; the delay is ours.
                control = [0x21, 0xF9, 0x04, gif[at + 3]] + le16(delayCS) + [gif[at + 6], 0x00]
            }
            at = end
        case 0x2C:
            guard at + 10 <= gif.count else { return nil }
            var descriptor = Array(gif[at..<(at + 10)])
            at += 10
            var table: ArraySlice<UInt8> = []
            if descriptor[9] & 0x80 != 0 {
                let size = 3 << (Int(descriptor[9] & 0x07) + 1)
                guard at + size <= gif.count else { return nil }
                table = gif[at..<(at + size)]
                at += size
            } else if !global.isEmpty {
                // The screen's palette becomes the frame's own: each frame of the output has its own colors.
                descriptor[9] = (descriptor[9] & 0x40) | 0x80 | ((screenPacked & 0x08) << 2) | (screenPacked & 0x07)
                table = global
            }
            guard at < gif.count, let end = skipSubBlocks(at + 1) else { return nil }
            var bytes = Data(control)
            bytes.append(contentsOf: descriptor)
            bytes.append(contentsOf: table)
            bytes.append(contentsOf: gif[at..<end])
            return (bytes, screenWidth, screenHeight)
        default:
            return nil
        }
    }
    return nil
}

var written = 0
var screen: (UInt16, UInt16)?
for index in 0..<count {
    let ok: Bool = autoreleasepool {
        let time = CMTime(seconds: min(Double(index) / fps, max(0, seconds - 0.01)), preferredTimescale: 600)
        guard let frame = try? generator.copyCGImage(at: time, actualTime: nil) else { return true }
        guard let blocks = frameBlocks(frame) else { return false }
        if screen == nil {
            screen = (blocks.width, blocks.height)
            // Header, a logical screen with no global palette, and the loop-forever application extension.
            var head = Data("GIF89a".utf8)
            head.append(contentsOf: le16(blocks.width) + le16(blocks.height) + [0x70, 0x00, 0x00])
            head.append(contentsOf: [0x21, 0xFF, 0x0B] + Array("NETSCAPE2.0".utf8) + [0x03, 0x01, 0x00, 0x00, 0x00])
            file.write(head)
        }
        file.write(blocks.bytes)
        written += 1
        return true
    }
    guard ok else { fail("cannot encode frame \(index) of \(arguments[1])") }
}
guard written > 0 else { fail("no frame could be read from \(arguments[1])") }
file.write(Data([0x3B]))
do { try file.close() } catch { fail("cannot finish \(output.path): \(error)") }
