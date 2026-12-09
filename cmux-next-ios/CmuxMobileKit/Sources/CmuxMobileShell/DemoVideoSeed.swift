#if os(iOS) && DEBUG
import AVFoundation
import Photos
import UIKit

/// DEBUG: sample videos in the simulator's photo library, for the Chief video runs
/// (`-cmux-mobile-demo chief-videos`, ChiefVideoUITests). A fresh simulator's library holds a few
/// photos and no video, and a UI test cannot add one: the app asks for Photos access (the test
/// answers the system alert, Full or Limited), then writes its samples once (by name) and saves them
/// to the library. Each second of a sample is its own scene (a color, a count of dots, a number), so an agent
/// that reads the video's frames can say what is in them.
enum DemoVideoSeed {
    struct Sample: Sendable {
        let name: String
        let seconds: Int
        let width: Int
        let height: Int
        /// Grain over each frame: a flat picture compresses to almost nothing, grain keeps the file
        /// at its bit rate (the run that needs a large file).
        let grain: Bool
        let bitRate: Int
    }

    /// Newest first in the drawer: the portrait clip, then the grainy landscape one.
    static let samples = [
        Sample(name: "CMUX-SCENES.mov", seconds: 6, width: 1080, height: 1920, grain: false, bitRate: 4_000_000),
        Sample(name: "CMUX-GRAIN.mov", seconds: 8, width: 1920, height: 1080, grain: true, bitRate: 16_000_000),
    ]

    /// Asks for access, then saves each sample the library does not hold yet. The answer to the
    /// access alert, for the run's log.
    static func seed() async -> PHAuthorizationStatus {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else { return status }
        let held = await Task.detached { heldNames() }.value
        for (index, sample) in samples.enumerated() where !held.contains(sample.name) {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("demo-videos", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(sample.name)
            try? FileManager.default.removeItem(at: url)
            do {
                try await Task.detached(priority: .userInitiated) { try await write(sample, to: url) }.value
                // Later samples are older, so the first one is the drawer's first cell.
                let date = Date().addingTimeInterval(-Double(index) * 60)
                try await PHPhotoLibrary.shared().performChanges {
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = sample.name
                    request.addResource(with: .video, fileURL: url, options: options)
                    request.creationDate = date
                }
            } catch {
                NSLog("DemoVideoSeed: %@ not saved: %@", sample.name, String(describing: error))
            }
            try? FileManager.default.removeItem(at: url)
        }
        return status
    }

    /// The names of the videos the app can see in the library.
    private static func heldNames() -> Set<String> {
        let videos = PHAsset.fetchAssets(with: .video, options: nil)
        var names: Set<String> = []
        videos.enumerateObjects { asset, _, _ in
            PHAssetResource.assetResources(for: asset).forEach { names.insert($0.originalFilename) }
        }
        return names
    }

    /// Renders `sample` as H.264 in a QuickTime movie, 30 frames a second.
    static func write(_ sample: Sample, to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: sample.width,
            AVVideoHeightKey: sample.height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: sample.bitRate],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: sample.width,
            kCVPixelBufferHeightKey as String: sample.height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        let fps = 30
        let total = sample.seconds * fps
        let feed = Feed(input: input, adaptor: adaptor)
        // The writer asks for frames as it can take them.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "dev.cmux.demo-video-seed")) {
                guard !feed.finished else { return }
                while feed.input.isReadyForMoreMediaData {
                    guard feed.frame < total else {
                        feed.finished = true
                        feed.input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    var buffer: CVPixelBuffer?
                    if let pool = feed.adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) }
                    guard let buffer else {
                        feed.finished = true
                        continuation.resume(throwing: CocoaError(.fileWriteUnknown))
                        return
                    }
                    draw(sample, frame: feed.frame, fps: fps, into: buffer)
                    feed.adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(feed.frame), timescale: CMTimeScale(fps)))
                    feed.frame += 1
                }
            }
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    /// The writer's input and where it is, used on the writer's queue only.
    private final class Feed: @unchecked Sendable {
        let input: AVAssetWriterInput
        let adaptor: AVAssetWriterInputPixelBufferAdaptor
        var frame = 0
        var finished = false

        init(input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor) {
            self.input = input
            self.adaptor = adaptor
        }
    }

    /// One frame: the second's scene (a color, as many white dots as its number, the number and a
    /// caption) and a running clock, over grain when the sample asks for it.
    private static func draw(_ sample: Sample, frame: Int, fps: Int, into buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let row = CVPixelBufferGetBytesPerRow(buffer)
        guard let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8, bytesPerRow: row,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        let second = frame / fps
        let scenes: [(name: String, color: UIColor)] = [
            ("red", .systemRed), ("green", .systemGreen), ("blue", .systemBlue), ("orange", .systemOrange),
            ("purple", .systemPurple), ("yellow", .systemYellow), ("teal", .systemTeal), ("pink", .systemPink),
        ]
        let scene = scenes[second % scenes.count]
        context.setFillColor(scene.color.withAlphaComponent(0.85).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if sample.grain {
            // Random bytes over a quarter of the rows keep the encoder at its bit rate.
            var generator = SystemRandomNumberGenerator()
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            for y in stride(from: 0, to: height, by: 4) {
                for x in stride(from: 0, to: row, by: 8) {
                    bytes[y * row + x] = UInt8.random(in: 0...255, using: &generator)
                }
            }
        }
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }
        // UIKit draws top-down; the context is bottom-up.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        let short = CGFloat(min(width, height))
        let count = second % scenes.count + 1
        context.setFillColor(UIColor.white.cgColor)
        for index in 0..<count {
            let size = short / 9
            let x = CGFloat(width) / 2 + (CGFloat(index) - CGFloat(count - 1) / 2) * size * 1.2 - size / 2
            let y = CGFloat(height) * 0.55
            context.fillEllipse(in: CGRect(x: x, y: y, width: size, height: size))
        }
        let title = NSAttributedString(string: "\(second + 1)", attributes: [
            .font: UIFont.systemFont(ofSize: short * 0.3, weight: .heavy), .foregroundColor: UIColor.white,
        ])
        title.draw(at: CGPoint(x: CGFloat(width) / 2 - title.size().width / 2, y: CGFloat(height) * 0.18))
        let caption = NSAttributedString(string: "Scene \(second + 1): \(scene.name), \(count) dot\(count == 1 ? "" : "s")", attributes: [
            .font: UIFont.systemFont(ofSize: short * 0.055, weight: .semibold), .foregroundColor: UIColor.white,
        ])
        caption.draw(at: CGPoint(x: CGFloat(width) / 2 - caption.size().width / 2, y: CGFloat(height) * 0.75))
        let clock = NSAttributedString(string: String(format: "%d.%02d s", frame / fps, (frame % fps) * 100 / fps), attributes: [
            .font: UIFont.monospacedDigitSystemFont(ofSize: short * 0.04, weight: .regular), .foregroundColor: UIColor.white,
        ])
        clock.draw(at: CGPoint(x: short * 0.05, y: short * 0.05))
    }
}
#endif
