// SPDX-License-Identifier: GPL-3.0-or-later
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import os
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox

/// The live preview's window streams, the engine's `preview` host callback (cmux_computer_use.h):
/// one ScreenCaptureKit stream per window the engine names, scaled to its long side, at most its
/// frame rate, without the pointer. Each new frame goes back to the engine as JPEG; a stream whose
/// window closed is reported. Nothing else lives here: which windows stream, for which agent and
/// surface, and when, is the engine's (cmux-computer-use preview.rs).
final class PreviewStreams: @unchecked Sendable { // crash-allow: `streams` is touched only under `lock`
    /// What the engine asks for: the exact set of windows, their long side and frame rate.
    struct Request: Equatable {
        var windows: [String]
        var longSide: Int
        var fps: Int
        var generation: UInt64

        init?(json: Data) {
            guard let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any],
                  let windows = object["windows"] as? [String] else { return nil }
            self.windows = windows
            longSide = max(64, min((object["long_side"] as? Int) ?? 960, 4096))
            fps = max(1, min((object["fps"] as? Int) ?? 12, 60))
            generation = (object["generation"] as? NSNumber).map(\.uint64Value) ?? 0
        }
    }

    private let frame: @Sendable (String, UInt64, Data) -> Void
    private let closed: @Sendable (String, UInt64) -> Void
    private let lock = NSLock()
    private var streams: [String: WindowStream] = [:]
    private var generation: UInt64 = 0

    /// - Parameters:
    ///   - frame: A new JPEG frame of a window and its stream generation (any thread).
    ///   - closed: A window's stream ended because the window went away (any thread).
    init(frame: @escaping @Sendable (String, UInt64, Data) -> Void,
         closed: @escaping @Sendable (String, UInt64) -> Void) {
        self.frame = frame
        self.closed = closed
    }

    /// Streams exactly the request's windows from now on. Returns at once.
    func set(_ json: Data) {
        guard let request = Request(json: json) else { return }
        let (stop, start) = lock.withLock { () -> ([WindowStream], [WindowStream]) in
            // Stream requests can be delivered out of order because the
            // engine does not call the host while holding its state lock.
            // Never let an older request resurrect a stream we replaced.
            guard request.generation >= generation else { return ([], []) }
            let replaces = request.generation != generation
            generation = request.generation
            let wanted = Set(request.windows)
            let stop = streams.filter { !wanted.contains($0.key) || replaces || $0.value.generation != request.generation }.map(\.value)
            for gone in stop { streams.removeValue(forKey: gone.window) }
            var start: [WindowStream] = []
            for window in request.windows where streams[window] == nil {
                let stream = WindowStream(window: window, generation: request.generation,
                                          longSide: request.longSide, fps: request.fps,
                                          frame: frame, ended: { [weak self] stream in self?.ended(stream) })
                streams[window] = stream
                start.append(stream)
            }
            return (stop, start)
        }
        for stream in stop { stream.stop() }
        for stream in start { stream.start() }
    }

    /// A stream ended on its own (its window closed, or ScreenCaptureKit stopped it).
    private func ended(_ stream: WindowStream) {
        let current = lock.withLock { () -> Bool in
            guard streams[stream.window] === stream else { return false }
            streams.removeValue(forKey: stream.window)
            return true
        }
        if current { closed(stream.window, stream.generation) }
    }

    func stopAll() {
        let all = lock.withLock { () -> [WindowStream] in
            defer { streams.removeAll() }
            return Array(streams.values)
        }
        for stream in all { stream.stop() }
    }
}

/// One window's ScreenCaptureKit stream: frames only when the window changes, each as JPEG of the
/// window's content alone (cropped to it, and the stream follows the window's size when it changes).
/// Only a frame with new content (`.complete`) goes out; `.idle` repeats the last one.
final class WindowStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable { // crash-allow: `stream`/`stopped` are touched only under `lock`
    let window: String
    let generation: UInt64
    private let longSide: Int
    private let fps: Int
    private let frame: @Sendable (String, UInt64, Data) -> Void
    private let ended: @Sendable (WindowStream) -> Void
    private let lock = NSLock()
    private var stream: SCStream?
    private var stopped = false
    /// The output size the stream has (pixels), to follow a resize.
    private var size: (width: Int, height: Int) = (0, 0)
    /// A reconfiguration is in flight: no second one until it lands.
    private var refitting = false
    /// The newest window size (points) and display scale seen while a reconfiguration ran: checked
    /// again once it lands, so a resize during it is never dropped.
    private var latest: (points: CGSize, scale: Double)?
    private let queue = DispatchQueue(label: "remote-cu-preview-frames", qos: .utility)
    private static let logger = Logger(subsystem: "com.cmuxterm.remote", category: "computer-use-preview")

    init(window: String, generation: UInt64, longSide: Int, fps: Int,
         frame: @escaping @Sendable (String, UInt64, Data) -> Void,
         ended: @escaping @Sendable (WindowStream) -> Void) {
        self.window = window
        self.generation = generation
        self.longSide = longSide
        self.fps = fps
        self.frame = frame
        self.ended = ended
    }

    func start() {
        guard let id = UInt32(window) else { return ended(self) }
        // task-owner: one stream start; `stop()` before it finishes stops the stream it made.
        Task.detached(priority: .utility) { [self] in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let target = content.windows.first(where: { $0.windowID == id }) else { return ended(self) }
                let filter = SCContentFilter(desktopIndependentWindow: target)
                let scale = Double(filter.pointPixelScale)
                let size = Self.outputSize(points: target.frame.size, pointPixelScale: scale, longSide: longSide)
                let stream = SCStream(filter: filter, configuration: configuration(size), delegate: self)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
                let keep = lock.withLock { () -> Bool in
                    guard !stopped else { return false }
                    self.stream = stream
                    self.size = size
                    return true
                }
                guard keep else { return }
                try await stream.startCapture()
            } catch {
                Self.logger.error("preview stream of window \(self.window, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                ended(self)
            }
        }
    }

    /// The stream's settings at `size` pixels.
    private func configuration(_ size: (width: Int, height: Int)) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = size.width
        configuration.height = size.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.ignoreShadowsSingleWindow = true
        // Only the window: child windows (an app's popovers and tips, as Calculator's Mode Menu
        // tip) are included by default, and they widen the captured content past the window,
        // which then shrinks into the window-sized frame with empty space around it and the
        // agent's cursor (a fraction of the window) lands off.
        if #available(macOS 14.2, *) { configuration.includeChildWindows = false }
        configuration.queueDepth = 3
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        return configuration
    }

    /// The window is now `points` big on a display of `scale` pixels per point: when that needs
    /// another output size (it was resized, or moved to another display, after the stream started),
    /// the stream takes it, so the next frames fill the frame again. A size that comes while a
    /// reconfiguration runs is kept and checked once it lands.
    private func refit(points: CGSize, scale: Double) {
        let update = lock.withLock { () -> (SCStream, (width: Int, height: Int))? in
            guard !stopped, let stream else { return nil }
            guard !refitting else {
                latest = (points, scale)
                return nil
            }
            let wanted = Self.outputSize(points: points, pointPixelScale: scale, longSide: longSide)
            guard Self.needsRefit(current: size, wanted: wanted) else { return nil }
            refitting = true
            return (stream, wanted)
        }
        guard let (stream, wanted) = update else { return }
        let configuration = configuration(wanted)
        // task-owner: one reconfiguration; `refitting` lets no second one start until it lands.
        Task.detached(priority: .utility) { [self] in
            let done = (try? await stream.updateConfiguration(configuration)) != nil
            let next = lock.withLock { () -> (points: CGSize, scale: Double)? in
                if done { size = wanted }
                refitting = false
                defer { latest = nil }
                return latest
            }
            if let next { refit(points: next.points, scale: next.scale) }
        }
    }

    /// Whether an output of `current` pixels must change to `wanted`: more than 2 px off on a side
    /// (rounding of a fractional scale never restarts it).
    static func needsRefit(current: (width: Int, height: Int), wanted: (width: Int, height: Int)) -> Bool {
        abs(wanted.width - current.width) > 2 || abs(wanted.height - current.height) > 2
    }

    func stop() {
        let stream = lock.withLock { () -> SCStream? in
            stopped = true
            defer { self.stream = nil }
            return self.stream
        }
        guard let stream else { return }
        // task-owner: one stop; nothing waits for it.
        Task.detached(priority: .utility) { try? await stream.stopCapture() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = sampleBuffer.imageBuffer else { return }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image)
        guard var image else { return }
        // Only the window's content: a window resized since the stream started fills part of the
        // frame (the rest black) until the stream takes its new size.
        if let rectInfo = info[.contentRect] as? NSDictionary, let rect = CGRect(dictionaryRepresentation: rectInfo as CFDictionary) {
            let scaleFactor = (info[.scaleFactor] as? Double) ?? 1
            let contentScale = (info[.contentScale] as? Double) ?? 1
            let buffer = CGSize(width: image.width, height: image.height)
            if let crop = Self.contentPixels(contentRect: rect, scaleFactor: scaleFactor, buffer: buffer),
               crop.size != buffer, let cropped = image.cropping(to: crop) {
                image = cropped
            }
            // The window's size in points (content rect over its scale into the output), on the
            // frame's own display scale: a degenerate rect (a window going away) never refits.
            if contentScale > 0, scaleFactor > 0, rect.width >= 2, rect.height >= 2 {
                refit(points: CGSize(width: rect.width / contentScale, height: rect.height / contentScale),
                      scale: scaleFactor)
            }
        }
        guard let jpeg = Self.jpeg(image) else { return }
        frame(window, generation, jpeg)
    }

    /// The output size (pixels) for a window `points` big at `pointPixelScale`, at most `longSide`
    /// pixels on its long side.
    static func outputSize(points: CGSize, pointPixelScale: Double, longSide: Int) -> (width: Int, height: Int) {
        let width = points.width * pointPixelScale, height = points.height * pointPixelScale
        let fit = min(1, Double(longSide) / max(width, height, 1))
        return (max(2, Int((width * fit).rounded())), max(2, Int((height * fit).rounded())))
    }

    /// The window's content in a frame, in its pixels: the frame info's content rect is in the
    /// frame's points (pixels / scale factor). Nil when it holds no pixels.
    static func contentPixels(contentRect: CGRect, scaleFactor: Double, buffer: CGSize) -> CGRect? {
        let factor = scaleFactor > 0 ? scaleFactor : 1
        let rect = CGRect(x: contentRect.minX * factor, y: contentRect.minY * factor,
                          width: contentRect.width * factor, height: contentRect.height * factor)
            .integral
            .intersection(CGRect(origin: .zero, size: buffer))
        return rect.isNull || rect.width < 2 || rect.height < 2 ? nil : rect
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        let ours = lock.withLock { !stopped }
        if ours { ended(self) }
    }

    private static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
