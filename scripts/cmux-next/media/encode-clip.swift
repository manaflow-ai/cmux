// Native macOS AVFoundation high-FPS (60/120 Hz) H.264 MP4 clip encoder and prober.
// Works with zero ffmpeg dependency; produces faststart MP4s playable in browsers and GitHub PRs.
//
// Usage:
//   encode-clip encode --frames-dir DIR --out CLIP.mp4 [--fps 120] [--timestamps PTS.json]
//   encode-clip probe --in CLIP.mp4
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO

enum ToolError: Error, CustomStringConvertible {
    case message(String)
    var description: String {
        switch self {
        case .message(let m): return m
        }
    }
}

func loadCGImage(at url: URL) throws -> CGImage {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        throw ToolError.message("failed to decode image: \(url.path)")
    }
    return img
}

func makePixelBuffer(from image: CGImage, width: Int, height: Int, pool: CVPixelBufferPool) throws -> CVPixelBuffer {
    var pbOpt: CVPixelBuffer? = nil
    let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pbOpt)
    guard status == kCVReturnSuccess, let pb = pbOpt else {
        throw ToolError.message("CVPixelBufferPoolCreatePixelBuffer failed: \(status)")
    }
    CVPixelBufferLockBaseAddress(pb, [])
    defer { CVPixelBufferUnlockBaseAddress(pb, []) }
    guard let base = CVPixelBufferGetBaseAddress(pb) else {
        throw ToolError.message("pixel buffer has nil base address")
    }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: base,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    ) else {
        throw ToolError.message("failed to create CGContext")
    }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return pb
}

func runEncode(args: [String]) async throws {
    var framesDir: String? = nil
    var outPath: String? = nil
    var fps: Int32 = 120
    var timestampsPath: String? = nil

    var i = 0
    while i < args.count {
        switch args[i] {
        case "--frames-dir":
            guard i + 1 < args.count else { throw ToolError.message("--frames-dir requires a value") }
            framesDir = args[i + 1]; i += 2
        case "--out":
            guard i + 1 < args.count else { throw ToolError.message("--out requires a value") }
            outPath = args[i + 1]; i += 2
        case "--fps":
            guard i + 1 < args.count, let v = Int32(args[i + 1]), (1...240).contains(v) else {
                throw ToolError.message("--fps takes 1..240")
            }
            fps = v; i += 2
        case "--timestamps":
            guard i + 1 < args.count else { throw ToolError.message("--timestamps requires a value") }
            timestampsPath = args[i + 1]; i += 2
        default:
            throw ToolError.message("unknown argument: \(args[i])")
        }
    }
    guard let dir = framesDir, let out = outPath else {
        throw ToolError.message("usage: encode-clip encode --frames-dir DIR --out CLIP.mp4 [--fps 120] [--timestamps PTS.json]")
    }
    let fm = FileManager.default
    let dirURL = URL(fileURLWithPath: dir)
    let entries = try fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil)
        .filter { ["png", "jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    guard !entries.isEmpty else {
        throw ToolError.message("no PNG/JPG frames found in \(dir)")
    }

    var customPtsMs: [Double]? = nil
    if let tsPath = timestampsPath {
        let raw = try Data(contentsOf: URL(fileURLWithPath: tsPath))
        if let obj = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
           let arr = obj["pts_ms"] as? [Double], arr.count == entries.count {
            customPtsMs = arr
        }
    }

    let firstImg = try loadCGImage(at: entries[0])
    let width = max(2, (firstImg.width / 2) * 2)
    let height = max(2, (firstImg.height / 2) * 2)

    let outURL = URL(fileURLWithPath: out)
    try? fm.removeItem(at: outURL)
    try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
    writer.shouldOptimizeForNetworkUse = true

    let bitrate = max(2_000_000, width * height * Int(fps) / 8)
    let videoSettings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: Int(fps),
            AVVideoMaxKeyFrameIntervalKey: Int(fps),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        ],
    ]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    input.expectsMediaDataInRealTime = false
    input.mediaTimeScale = CMTimeScale(max(600, Int(fps) * 10))

    let pixelAttrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ]
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
        assetWriterInput: input,
        sourcePixelBufferAttributes: pixelAttrs
    )
    guard writer.canAdd(input) else { throw ToolError.message("cannot add video input to AVAssetWriter") }
    writer.add(input)

    guard writer.startWriting() else {
        throw ToolError.message("AVAssetWriter failed to start: \(writer.error?.localizedDescription ?? "unknown")")
    }
    writer.startSession(atSourceTime: .zero)
    guard let pool = adaptor.pixelBufferPool else {
        throw ToolError.message("pixelBufferPool unavailable")
    }

    let timescale: CMTimeScale = 12000 // exact integer ticks for both 60 Hz (200) and 120 Hz (100)
    let frameTicks = CMTimeValue(timescale / fps)

    for (idx, url) in entries.enumerated() {
        while !input.isReadyForMoreMediaData {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        let img = (idx == 0) ? firstImg : try loadCGImage(at: url)
        let pb = try makePixelBuffer(from: img, width: width, height: height, pool: pool)
        let pts: CMTime
        if let custom = customPtsMs {
            pts = CMTime(value: CMTimeValue((custom[idx] * Double(timescale) / 1000.0).rounded()), timescale: timescale)
        } else {
            pts = CMTime(value: CMTimeValue(idx) * frameTicks, timescale: timescale)
        }
        if !adaptor.append(pb, withPresentationTime: pts) {
            throw ToolError.message("failed to append frame \(idx): \(writer.error?.localizedDescription ?? "unknown")")
        }
    }

    let endTime: CMTime
    if let custom = customPtsMs, let lastMs = custom.last {
        endTime = CMTime(value: CMTimeValue(((lastMs + 1000.0 / Double(fps)) * Double(timescale) / 1000.0).rounded()), timescale: timescale)
    } else {
        endTime = CMTime(value: CMTimeValue(entries.count) * frameTicks, timescale: timescale)
    }
    writer.endSession(atSourceTime: endTime)
    input.markAsFinished()
    await writer.finishWriting()
    if writer.status != .completed {
        throw ToolError.message("AVAssetWriter did not complete: \(writer.error?.localizedDescription ?? "status=\(writer.status.rawValue)")")
    }

    let attrs = try fm.attributesOfItem(atPath: outURL.path)
    let sizeBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    let result: [String: Any] = [
        "ok": true,
        "path": outURL.path,
        "size_bytes": sizeBytes,
        "width": width,
        "height": height,
        "fps_target": Int(fps),
        "frame_count": entries.count,
        "duration_ms": (CMTimeGetSeconds(endTime) * 1000.0 * 100.0).rounded() / 100.0,
    ]
    let json = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
    print(String(data: json, encoding: .utf8)!)
}

func runProbe(args: [String]) async throws {
    var inPath: String? = nil
    var i = 0
    while i < args.count {
        if args[i] == "--in", i + 1 < args.count {
            inPath = args[i + 1]; i += 2
        } else {
            throw ToolError.message("unknown argument: \(args[i])")
        }
    }
    guard let path = inPath else {
        throw ToolError.message("usage: encode-clip probe --in CLIP.mp4")
    }
    let url = URL(fileURLWithPath: path)
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    let sizeBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
    let asset = AVURLAsset(url: url)
    let duration = try await asset.load(.duration)
    let playable = try await asset.load(.isPlayable)
    let tracks = try await asset.loadTracks(withMediaType: .video)
    guard let track = tracks.first else {
        throw ToolError.message("no video track found in \(path)")
    }
    let naturalSize = try await track.load(.naturalSize)
    let nominalFps = try await track.load(.nominalFrameRate)
    let durationSec = CMTimeGetSeconds(duration)
    let estFrames = Int((durationSec * Double(nominalFps)).rounded())
    let payload: [String: Any] = [
        "ok": true,
        "path": url.path,
        "size_bytes": sizeBytes,
        "playable": playable,
        "width": Int(naturalSize.width.rounded()),
        "height": Int(naturalSize.height.rounded()),
        "nominal_fps": (Double(nominalFps) * 100.0).rounded() / 100.0,
        "duration_ms": (durationSec * 1000.0 * 100.0).rounded() / 100.0,
        "estimated_frames": estFrames,
    ]
    let json = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    print(String(data: json, encoding: .utf8)!)
}

@main
struct EncodeClipCLI {
    static func main() async {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            guard let cmd = args.first else {
                throw ToolError.message("usage: encode-clip <encode|probe> ...")
            }
            let rest = Array(args.dropFirst())
            switch cmd {
            case "encode":
                try await runEncode(args: rest)
            case "probe":
                try await runProbe(args: rest)
            default:
                throw ToolError.message("unknown subcommand: \(cmd)")
            }
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }
}
