// Platform bridge only: ScreenCaptureKit owns capture, timestamps and movie encoding.
// Python owns route selection, lifetime and publication. Requires macOS 15+.
import AppKit
import AVFoundation
import CoreMedia
import ScreenCaptureKit

@available(macOS 15.0, *)
final class MovieOutput: NSObject, SCRecordingOutputDelegate {
    let finished = DispatchSemaphore(value: 0)
    var failure: Error?

    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        print("READY")
        fflush(stdout)
    }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        failure = error
        finished.signal()
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        finished.signal()
    }
}

@available(macOS 15.0, *)
final class FrameTimestampRecorder: NSObject, SCStreamOutput {
    private let lock = NSLock()
    private var rawSeconds: [Double] = []

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isValid && pts.isNumeric else { return }
        let sec = CMTimeGetSeconds(pts)
        guard sec.isFinite else { return }
        lock.lock()
        rawSeconds.append(sec)
        lock.unlock()
    }

    func writeJSON(to url: URL, fpsTarget: Int32) throws {
        lock.lock()
        let samples = rawSeconds
        lock.unlock()
        let base = samples.first ?? 0.0
        var ptsMs: [Double] = []
        var deltaMs: [Double] = []
        ptsMs.reserveCapacity(samples.count)
        if samples.count > 1 { deltaMs.reserveCapacity(samples.count - 1) }
        for (i, s) in samples.enumerated() {
            let rel = max(0.0, (s - base) * 1000.0)
            ptsMs.append((rel * 1000.0).rounded() / 1000.0)
            if i > 0 {
                let d = max(0.0, (s - samples[i - 1]) * 1000.0)
                deltaMs.append((d * 1000.0).rounded() / 1000.0)
            }
        }
        let durationMs = ptsMs.last ?? 0.0
        let payload: [String: Any] = [
            "fps_target": Int(fpsTarget),
            "frame_count": samples.count,
            "duration_ms": durationMs,
            "pts_ms": ptsMs,
            "delta_ms": deltaMs,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url)
    }
}

@main
struct WindowMovie {
    static func main() async {
        do {
            guard #available(macOS 15.0, *) else { throw CaptureError.message("macOS 15 is required") }
            // The window server connection first: on macOS 27 a CoreGraphics call before it aborts
            // (CGS_REQUIRE_INIT).
            _ = NSApplication.shared
            // A capture job must already have permission; never open a prompt on a shared runner.
            guard CGPreflightScreenCaptureAccess() else { throw CaptureError.message("no Screen Recording grant") }
            // --menus: the app's open native menus too. A popup menu is its own window, never a child of the main
            // window, so a recording of that window alone leaves it out (What's New `customizations-menu`).
            // --fps N: the most frames a second (default 120, Leo 2026-12-14: "id like to have 120hz vids/gifs").
            // --timestamps PATH.json: write per-frame ScreenCaptureKit presentation timestamps for frame-budget proof.
            var rest = Array(CommandLine.arguments.dropFirst())
            let menus = rest.contains("--menus")
            rest.removeAll { $0 == "--menus" }
            var fps: Int32 = 120
            if let at = rest.firstIndex(of: "--fps") {
                guard at + 1 < rest.count, let wanted = Int32(rest[at + 1]), (1...240).contains(wanted) else {
                    throw CaptureError.message("--fps takes 1 to 240")
                }
                fps = wanted
                rest.removeSubrange(at...(at + 1))
            }
            var timestampsPath: String? = nil
            if let at = rest.firstIndex(of: "--timestamps") {
                guard at + 1 < rest.count else {
                    throw CaptureError.message("--timestamps requires an output JSON path")
                }
                timestampsPath = rest[at + 1]
                rest.removeSubrange(at...(at + 1))
            }
            guard rest.count == 2, let pid = Int32(rest[0]) else {
                throw CaptureError.message("usage: record-window PID OUTPUT.(mov|mp4) [--menus] [--fps N] [--timestamps PATH.json]")
            }
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let window = content.windows.filter({ $0.owningApplication?.processID == pid && $0.windowLayer == 0 })
                .max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
                throw CaptureError.message("no app window")
            }
            let filter: SCContentFilter
            let config = SCStreamConfiguration()
            var size = window.frame.size
            if menus {
                // Every window of this app (its menus among them) on the window's display, cut to the window's
                // frame: never another app's window, so concurrent tours on one console stay out.
                guard let app = window.owningApplication,
                      let display = content.displays.max(by: { $0.frame.intersection(window.frame).area < $1.frame.intersection(window.frame).area }),
                      display.frame.intersects(window.frame) else {
                    throw CaptureError.message("no display under the app window")
                }
                filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
                config.sourceRect = window.frame.intersection(display.frame).offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                size = config.sourceRect.size
            } else {
                filter = SCContentFilter(desktopIndependentWindow: window)
                size = filter.contentRect.size
            }
            config.minimumFrameInterval = CMTime(value: 1, timescale: fps)
            // The default depth (3) drops frames at 120 Hz while the encoder holds surfaces.
            config.queueDepth = 8
            config.width = Int(size.width * CGFloat(filter.pointPixelScale)) / 2 * 2
            config.height = Int(size.height * CGFloat(filter.pointPixelScale)) / 2 * 2
            config.includeChildWindows = true
            config.showsCursor = false
            config.capturesAudio = false
            config.ignoreShadowsSingleWindow = true
            let stream = SCStream(filter: filter, configuration: config, delegate: nil)
            let outputURL = URL(fileURLWithPath: rest[1])
            let outputConfig = SCRecordingOutputConfiguration()
            outputConfig.outputURL = outputURL
            outputConfig.outputFileType = outputURL.pathExtension.lowercased() == "mp4" ? .mp4 : .mov
            outputConfig.videoCodecType = .h264
            let delegate = MovieOutput()
            let output = SCRecordingOutput(configuration: outputConfig, delegate: delegate)
            try stream.addRecordingOutput(output)
            var tsRecorder: FrameTimestampRecorder? = nil
            if timestampsPath != nil {
                let recorder = FrameTimestampRecorder()
                let tsQueue = DispatchQueue(label: "cmux.record-window.timestamps")
                try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: tsQueue)
                tsRecorder = recorder
            }
            try await stream.startCapture()
            // EOF as well as a newline stops capture when the Python parent exits.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                    _ = poll(&input, 1, 300_000)
                    continuation.resume()
                }
            }
            try await stream.stopCapture()
            let result = await withCheckedContinuation { (continuation: CheckedContinuation<DispatchTimeoutResult, Never>) in
                DispatchQueue.global().async {
                    continuation.resume(returning: delegate.finished.wait(timeout: .now() + 15))
                }
            }
            guard result == .success else { throw CaptureError.message("movie finalization timed out") }
            if let error = delegate.failure { throw error }
            if let tsPath = timestampsPath, let recorder = tsRecorder {
                try recorder.writeJSON(to: URL(fileURLWithPath: tsPath), fpsTarget: fps)
            }
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(1)
        }
    }

    enum CaptureError: Error { case message(String) }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}
