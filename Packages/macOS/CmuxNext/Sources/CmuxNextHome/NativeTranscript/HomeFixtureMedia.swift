#if DEBUG || CMUX_BENCH_HOOKS
import AVFoundation
import CmuxNextCompat
import CryptoKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// DEBUG ONLY. Sample attachments for the native fixture, generated on the
/// spot: a photo, a two-second video and a one-page PDF. The fixture's
/// `HomeStore` prepares and sends them through the mock owner.
nonisolated enum HomeFixtureMedia {
    /// A generated photo, a two-second video and a one-page PDF in a fresh temporary folder.
    @concurrent static func make() async throws -> [URL] {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-home-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let photo = dir.appendingPathComponent("Harbor at dusk.png")
        try writePNG(width: 1200, height: 900, to: photo, hue: 0.08)
        let video = dir.appendingPathComponent("Build replay.mp4")
        try await writeVideo(to: video, width: 640, height: 360, frames: 60)
        let pdf = dir.appendingPathComponent("Quarterly review.pdf")
        try writePDF(to: pdf)
        return [photo, video, pdf]
    }

    /// The Chief's media message of 2026-11-16 (msg 36844) and my wide picture: a 1760 x 880 PNG, two 1280 x 720
    /// MP4s and a 2256 x 454 PNG, in a fresh temporary folder.
    @concurrent static func chiefMedia() async throws -> (shot: URL, videos: [URL], wide: URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "cmux-home-media-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.checked.createDirectory(at: dir, withIntermediateDirectories: true)
        let shot = dir.appending(path: "compare-exit-frames.png", directoryHint: .notDirectory)
        try writePNG(width: 1760, height: 880, to: shot, hue: 0.02)
        let videos = [dir.appending(path: "before-slow4x.mp4", directoryHint: .notDirectory),
                      dir.appending(path: "after-slow4x.mp4", directoryHint: .notDirectory)]
        for (index, video) in videos.enumerated() { try await writeVideo(to: video, width: 1280, height: 720, frames: 30 + 15 * index) }
        let wide = dir.appending(path: "CleanShot 2026-11-16 at 8.19.10 PM@2x.png", directoryHint: .notDirectory)
        try writePNG(width: 2256, height: 454, to: wide, hue: 0.12)
        return (shot, videos, wide)
    }

    /// A file's SHA-256 (hex) and byte count, read off the main actor.
    @concurrent static func digest(_ url: URL) async -> (String, Int)? {
        guard let data = try? Data(blockingContentsOf: url) else { return nil }
        return (HexEncoding.lowercase(SHA256.hash(data: data)), data.count)
    }

    static func writePNG(width: Int, height: Int, to url: URL, hue: CGFloat) throws {
        let image = try photo(width: width, height: height, hue: hue)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// The same photo as PNG bytes, with no file.
    static func pngData(width: Int, height: Int, hue: CGFloat) throws -> Data {
        let image = try photo(width: width, height: height, hue: hue)
        let bytes = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(bytes as CFMutableData, UTType.png.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
        return bytes as Data
    }

    fileprivate nonisolated static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB)

    private static func photo(width: Int, height: Int, hue: CGFloat) throws -> CGImage {
        guard let space = srgbSpace,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CocoaError(.fileWriteUnknown) }
        let colors = [CGColor(srgbRed: 0.95, green: 0.55 + hue, blue: 0.3, alpha: 1), CGColor(srgbRed: 0.2, green: 0.25, blue: 0.5, alpha: 1)]
        if let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(height)), end: .zero, options: [])
        }
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0.9, blue: 0.6, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: CGFloat(width) * 0.6, y: CGFloat(height) * 0.45, width: CGFloat(width) * 0.16, height: CGFloat(width) * 0.16))
        ctx.setFillColor(CGColor(srgbRed: 0.08, green: 0.1, blue: 0.18, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height) * 0.3))
        guard let image = ctx.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        return image
    }

    static func writePDF(to url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { throw CocoaError(.fileWriteUnknown) }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(gray: 0.2, alpha: 1))
        ctx.fill(CGRect(x: 72, y: 680, width: 300, height: 24))
        ctx.endPDFPage()
        ctx.closePDF()
    }

    /// An H.264 video: a bar sweeping over a gradient, 30 frames per second.
    static func writeVideo(to url: URL, width: Int, height: Int, frames: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let job = VideoJob(writer: writer, input: input, adaptor: adaptor, width: width, height: height, frames: frames)
        await job.run()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}

/// Feeds frames when the writer asks for them (no polling), then finishes.
// crash-allow: DEBUG fixture only; after run() starts, the writer's own serial queue is the only thread that touches this state
nonisolated final class VideoJob: @unchecked Sendable {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let width: Int, height: Int, frames: Int
    private var next = 0
    private var finished = false
    private let queue = DispatchQueue(label: "cmux.home.fixture.video")

    init(writer: AVAssetWriter, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor,
         width: Int, height: Int, frames: Int) {
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
        self.width = width
        self.height = height
        self.frames = frames
    }

    func run() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: queue) { [self] in
                // The requester may call once more after the input is marked finished; resume once.
                guard !finished else { return }
                // A writer that failed (its encoder went away, say) takes no more frames and will
                // not ask again: stop feeding it, so no frame comes from its torn-down pool.
                while writer.status == .writing, input.isReadyForMoreMediaData, next < frames {
                    if let buffer = frame(next),
                       !adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(next), timescale: 30)) { break }
                    next += 1
                }
                if writer.status == .writing, next < frames { return }
                finished = true
                guard writer.status == .writing else { return done.resume() }
                input.markAsFinished()
                writer.finishWriting { done.resume() }
            }
        }
    }

    private func frame(_ i: Int) -> CVPixelBuffer? {
        guard let pool = adaptor.pixelBufferPool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let space = HomeFixtureMedia.srgbSpace,
              let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return buffer }
        let t = CGFloat(i) / CGFloat(max(1, frames - 1))
        ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.3 + 0.3 * t, blue: 0.45, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.8, blue: 0.3, alpha: 1))
        ctx.fill(CGRect(x: t * CGFloat(width - 80), y: CGFloat(height) * 0.35, width: 80, height: CGFloat(height) * 0.3))
        return buffer
    }
}

#endif
