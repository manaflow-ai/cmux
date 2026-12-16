#if os(iOS) && DEBUG
import AVFoundation
import CmuxStreamingVideo
import CoreGraphics
import Foundation
import UIKit

/// DEBUG: the large recording the streaming runs play (`-cmux-mobile-video-stream-demo`): 40 s at
/// 960x540, grain over each frame so it keeps its 6 Mbit/s (about 30 MB), and its time drawn large
/// in each frame, so a recording of a seek shows where it landed. Its index is at the end of the
/// file, as a Mac's screen recording's is: the player reads the end first, a range read.
public enum StreamingVideoDemoFiles {
    public static let seconds = 40

    public static func largeRecordingURL() async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-mobile-stream-demo-40s.mp4")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let part = url.deletingLastPathComponent().appendingPathComponent(".stream-demo-\(UUID().uuidString).mp4")
        try await Task.detached(priority: .userInitiated) { try await write(to: part) }.value
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: part, to: url)
        return url
    }

    /// The artifact or Chief demo's video content: the large recording streamed through the demo
    /// link when the policy streams it, else read whole through the same link first (the before).
    public static func content() async throws -> ArtifactContent {
        let url = try await largeRecordingURL()
        let source = StreamingVideoDemo.ThrottledFileSource(url: url)
        if StreamingVideoPolicy.streams(byteCount: source.byteCount) {
            return .file(StreamingVideo.register(source, chunkBytes: 1 << 20))
        }
        try await StreamingVideoDemo.wholeRead(byteCount: source.byteCount)
        return .file(url)
    }

    private static func write(to url: URL) async throws {
        let width = 960, height = 540, fps = 30
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000, AVVideoMaxKeyFrameIntervalKey: fps],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        // Grain: a few frames of noise made once (BGRA rows) and cycled, so no two neighbouring
        // frames match and the encoder spends its bit rate.
        var generator = SystemRandomNumberGenerator()
        let grains: [[UInt8]] = (0..<6).map { _ in
            var bytes = [UInt8](repeating: 255, count: width * height * 4)
            for index in stride(from: 0, to: bytes.count, by: 4) {
                let noise = UInt8.random(in: 0...90, using: &generator)
                bytes[index] = noise
                bytes[index + 1] = noise
                bytes[index + 2] = noise
            }
            return bytes
        }
        let font = UIFont.monospacedDigitSystemFont(ofSize: 120, weight: .bold)
        for frame in 0..<(seconds * fps) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let buffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let row = CVPixelBufferGetBytesPerRow(buffer)
                grains[frame % grains.count].withUnsafeBytes { grain in
                    for y in 0..<height {
                        memcpy(base + y * row, grain.baseAddress! + y * width * 4, width * 4)
                    }
                }
                let second = frame / fps
                if let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: row,
                                           space: CGColorSpaceCreateDeviceRGB(),
                                           bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                    UIGraphicsPushContext(context)
                    context.translateBy(x: 0, y: CGFloat(height))
                    context.scaleBy(x: 1, y: -1)
                    // Each second its own hue over the grain, so a seek's landing shows in a still too.
                    UIColor(hue: CGFloat((second * 37) % 100) / 100, saturation: 0.7, brightness: 0.6, alpha: 0.75).setFill()
                    UIRectFill(CGRect(x: 0, y: 0, width: width, height: height))
                    let tenths = frame * 10 / fps
                    let text = String(format: "%02d:%02d.%d", tenths / 600, (tenths / 10) % 60, tenths % 10) as NSString
                    text.draw(at: CGPoint(x: 140, y: 190), withAttributes: [.font: font, .foregroundColor: UIColor.white])
                    let bar = CGRect(x: 0, y: CGFloat(height) - 24, width: CGFloat(width) * CGFloat(frame) / CGFloat(seconds * fps), height: 24)
                    UIColor.white.setFill()
                    UIRectFill(bar)
                    UIGraphicsPopContext()
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }
}
#endif
