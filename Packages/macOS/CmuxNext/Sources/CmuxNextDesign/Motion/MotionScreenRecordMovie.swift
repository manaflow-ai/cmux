import CmuxNextCompat
import AVFoundation
import CoreMedia
import CoreGraphics
import Foundation
import ScreenCaptureKit

/// The movie writer of a `debug.motion record_*` recording (``ScreenRecording``), apart from the capture, so its file
/// format (a fragmented QuickTime movie: a recording cut off before `finishWriting` still plays) has its own test
/// (MotionScreenRecordMovieTests).
nonisolated extension ScreenRecording {
    /// A movie writer for frames of `width` x `height` at `url`, writing, its session started at time zero, with its
    /// one video input (real time) and that input's pixel buffer adaptor: HEVC at `bitsPerSecond`, or ProRes 4444.
    /// `timescale`: the track's (a recording on a fixed clock, `fps`), else AVFoundation's.
    static func movieWriter(url: URL, width: Int, height: Int, prores: Bool, bitsPerSecond: Int,
                            timescale: Int32? = nil) throws
        -> (writer: AVAssetWriter, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor) {
        var settings: [String: Any] = [AVVideoWidthKey: width, AVVideoHeightKey: height]
        if prores {
            settings[AVVideoCodecKey] = AVVideoCodecType.proRes4444
        } else {
            settings[AVVideoCodecKey] = AVVideoCodecType.hevc
            settings[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: bitsPerSecond, AVVideoExpectedSourceFrameRateKey: 120,
                AVVideoMaxKeyFrameIntervalKey: 120, AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any]
        }
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: url, fileType: .mov) } catch {
            throw Failure(description: "movie writer: \(error)")
        }
        // A fragmented movie: the header first, then a fragment each half second, so a movie that is never stopped
        // (a kit that fetched it mid-film, a quit, a crash) plays up to its last fragment. Unfragmented, its index is
        // written only by finishWriting, and a cut-off movie has none: no moov atom, no frame a reader can open (20
        // gallery films, cmux-ad m29 item 3).
        writer.movieFragmentInterval = CMTime(value: 1, timescale: 2)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        if let timescale { input.mediaTimeScale = CMTimeScale(timescale) }
        guard writer.canAdd(input) else { throw Failure(description: "movie writer refused the input (\(width)x\(height))") }
        writer.add(input)
        // The adaptor must exist before startWriting: AVFoundation raises an Objective-C exception for an adaptor
        // made on an input that already started, and the process aborts (cmux18 and cmux24, 2026-11-02 02:15Z).
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.startWriting() else {
            throw Failure(description: "movie writer did not start: \(String(describing: writer.error))")
        }
        writer.startSession(atSourceTime: .zero)
        return (writer, input, adaptor)
    }

    func configuration() -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = options.width
        configuration.height = options.height
        if options.display != nil { configuration.sourceRect = options.sourceRect }
        // 240 (the default) is faster than any display: ScreenCaptureKit then gives every composited frame.
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: options.fps)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = false
        configuration.queueDepth = 8
        configuration.captureResolution = .best
        configuration.scalesToFit = false
        configuration.backgroundColor = CGColor.clear
        configuration.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) { configuration.includeChildWindows = true }
        return configuration
    }

    func makeFilter(content: SCShareableContent, windowNumber: CGWindowID, excluded: Set<CGWindowID>) throws -> SCContentFilter {
        guard let displayID = options.display else {
            guard let target = content.windows.first(where: { $0.windowID == windowNumber }) else {
                throw Failure(description: "ScreenCaptureKit lists no window \(windowNumber) of this process")
            }
            return SCContentFilter(desktopIndependentWindow: target)
        }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw Failure(description: "ScreenCaptureKit lists no display \(displayID) for this process (\(content.displays.count) listed)")
        }
        // SECURITY: never film a window only the person may see (CaptureExcludedWindows: password reveal, consent ask).
        if options.wholeApp, let app = content.applications.first(where: { $0.processID == getpid() }) {
            return SCContentFilter(display: display, including: [app],
                                   exceptingWindows: content.windows.filter { excluded.contains($0.windowID) })
        }
        let own = content.windows.filter { ($0.isOnScreen ? $0.frame.intersects(display.frame) : true) && !excluded.contains($0.windowID) }
        if !own.isEmpty { return SCContentFilter(display: display, including: own) }
        guard let target = content.windows.first(where: { $0.windowID == windowNumber }) else {
            throw Failure(description: "ScreenCaptureKit lists no window \(windowNumber) of this process")
        }
        return SCContentFilter(display: display, including: [target])
    }

    /// Per-frame security gate on `queue`: drops frames while a newly excluded window is unapplied or queued before the updated filter took effect.
    func allowFrameWithCurrentExclusions(at frameTime: Double) -> Bool {
        let current = CaptureExcludedWindows().windowIDs
        let (applied, appliedAt) = state.withLock { ($0.appliedExcluded, $0.exclusionAppliedAt) }
        if current != applied { refreshExclusionsIfNeeded() }
        return current.isSubset(of: applied) && frameTime >= appliedAt
    }

    func refreshExclusionsIfNeeded() {
        let windowNumber: CGWindowID? = state.withLock { s in
            guard !s.ending, !s.refreshInFlight, s.targetWindow != 0 else { return nil }
            guard CaptureExcludedWindows().windowIDs != s.appliedExcluded else { return nil }
            s.refreshInFlight = true
            return s.targetWindow
        }
        guard let windowNumber else { return }
        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let targetExcluded = CaptureExcludedWindows().windowIDs
            defer {
                let changedWhileInFlight = self.state.withLock { s -> Bool in
                    s.refreshInFlight = false
                    return !s.ending && CaptureExcludedWindows().windowIDs != targetExcluded
                }
                if changedWhileInFlight { self.refreshExclusionsIfNeeded() }
            }
            guard !self.state.withLock({ $0.ending }), let handed = self.streamSlot.withLock({ $0 }) else { return }
            guard #available(macOS 14.4, *) else { return }
            do {
                let content: Handed<SCShareableContent> = try await self.deadline("list this process's windows") { done in
                    SCShareableContent.getCurrentProcessShareableContent { c, e in
                        done(c.map { .success(Handed($0)) } ?? .failure(e ?? Failure(description: "no shareable content")))
                    }
                }
                let filter = Handed(try self.makeFilter(content: content.value, windowNumber: windowNumber, excluded: targetExcluded))
                let _: Bool = try await self.deadline("update the capture filter") { done in
                    handed.value.updateContentFilter(filter.value) { error in done(error.map { .failure($0) } ?? .success(true)) }
                }
                let appliedAt = Double(mach_absolute_time()) * Self.secondsPerTick
                self.state.withLock { s in
                    if !targetExcluded.isSubset(of: s.appliedExcluded) { s.exclusionAppliedAt = appliedAt }
                    s.appliedExcluded = targetExcluded
                }
            } catch {
                self.state.withLock { $0.writeError = "filter: \(error)" }
            }
        }
    }

}
