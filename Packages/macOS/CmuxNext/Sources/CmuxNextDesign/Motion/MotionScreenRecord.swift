public import AppKit
import AVFoundation
import CmuxNextCompat
import CmuxNextWakeups
import CoreMedia
import CoreVideo
import ScreenCaptureKit

/// `debug.motion` `record_*` (DEBUG and `CMUX_BENCH_HOOKS` builds) and `window.record` (every build, release NIGHTLY
/// included: the ui-proof look's 120 Hz video, scripts/cmux-next/hot-verify.py): every frame the window server composites
/// for one of this app's windows, at the display's rate, as a movie, so motion is judged from what a person sees
/// (the resize-videos kit, handoff resize-videos/KIT.md). ScreenCaptureKit with `SCShareableContent.currentProcess`
/// (macOS 14.4 and later): an app may capture its own windows without the Screen Recording grant. Unlike
/// `debug.window_record`, which takes a snapshot on the main thread each frame and so slows what it records, this
/// adds no main-thread work per frame: ScreenCaptureKit and the encoder call back on a queue of their own.
///
/// After `record_`:
/// - `start` {`path` (the movie, .mov), `window` (an index into `windows`, default 0, as `trace_start`),
///   `codec` (`hevc`, the default, or `prores`: ProRes 4444), `mbps` (the HEVC bit rate, default 300),
///   `seconds` (default 30, at most 600: the recording ends by itself then), `rows` and `columns` (device-pixel
///   rows and columns of the frame kept exact for every frame; default a quarter, half and three quarters of the
///   window), `filter` (`display`, the default, or `window`)}. Replies at once; the capture starts on the next
///   turns: `read` says `capturing` once it runs, or `error`. The frame starts at the window's top-left corner and
///   runs to its screen's right and bottom edges, in device pixels, 1:1 (a window resize is never scaled).
///   `display`: the window's screen showing only this app's windows (`SCContentFilter(display:including:)` with
///   the app's on-screen windows, cropped by `sourceRect`): every composited change of those windows makes a frame.
///   `window`: `SCContentFilter(desktopIndependentWindow:)`, transparent past the window. On the minis (macOS 26/27,
///   2026-11-02, probe rounds on cmux24 and cmux22) a window filter on cmux's main window gave frames only when a
///   page child window changed, none for terminal output, a split or a workspace switch.
///   `windows`: `listed` (the default for `debug.motion`) or `app` (the default for `window.record`). `listed`
///   films the windows the app had when the capture started; `app` films every window of this app that shows on
///   that screen, made before or after the start: its menus, popovers and tooltips too
///   (`SCContentFilter(display:including:exceptingWindows:)` with this app). `fps` (default 240, 1-240): the most
///   frames a second ScreenCaptureKit gives (`minimumFrameInterval`); the display's refresh rate caps it. An `fps`
///   under 240 also puts the movie on that clock: its track's timescale is `fps` and each frame's time is rounded to
///   a tick of it (a frame on a tick already filmed is left out of the movie, `same_tick`), so a reader of the movie
///   (ffprobe's r_frame_rate) reads `fps`.
///   Only this process's own windows are ever filmed (`SCShareableContent.currentProcess`), and only on a call to
///   the control socket; macOS shows its capture indicator while it runs.
/// - `stop`: ends the capture; the files are written on the recording's queue: `read` says `written` once they are.
///   The movie is fragmented (one fragment each 0.5 s): a recording that is never stopped, or a copy taken before
///   `written`, plays up to its last fragment.
///   Beside the movie: `PATH.frames.json` (every frame ScreenCaptureKit gave as `[t, status, in movie]`: `t` its
///   display time in host seconds, CACurrentMediaTime's clock; `status` ScreenCaptureKit's frame status, `idle`
///   when nothing changed on screen; `in movie` false when the encoder was not ready) and `PATH.scan` (a JSON
///   header line, then for each complete frame its host time as a little-endian Float64 and each kept row, then
///   each kept column, as BGRA).
/// - `read`: the counts of the running recording, else of the last one.
public final class MotionScreenRecord {
    private var recording: ScreenRecording?
    private var last: ScreenRecording?
    private var lastError: String?
    /// `windows` when a start names none: `listed` (`debug.motion`) or `app` (`window.record`).
    private let defaultWindows: String

    public init(defaultWindows: String = "listed") {
        self.defaultWindows = defaultWindows
    }

    public func handle(_ action: String, _ params: [String: Any], windows: [NSWindow]) -> [String: Any] {
        switch action {
        case "start":
            return start(params, windows: windows)
        case "stop":
            guard let recording else { return ["error": "no recording"] }
            self.recording = nil
            recording.finish()
            return recording.counts()
        default:
            var counts = (recording ?? last)?.counts() ?? ["capturing": false]
            if let lastError { counts["error"] = lastError }
            return counts
        }
    }

    private func start(_ params: [String: Any], windows: [NSWindow]) -> [String: Any] {
        guard recording == nil else { return ["error": "a recording is running"] }
        if let last, last.counts()["written"] as? Bool != true {
            return ["error": "the last recording is still being written (read until written)"]
        }
        let index = params["window"] as? Int ?? 0
        guard windows.indices.contains(index) else { return ["error": "no such window"] }
        let window = windows[index]
        guard let path = (params["path"] as? String).map({ ($0 as NSString).expandingTildeInPath }) else {
            return ["error": "path is required"]
        }
        let scale = window.backingScaleFactor
        let screenFrame = (window.screen ?? NSScreen.main)?.frame ?? window.frame
        // The window's top-left corner on its screen, in points from the screen's top-left: the frame's origin.
        let left = max(0, window.frame.minX - screenFrame.minX), top = max(0, screenFrame.maxY - window.frame.maxY)
        let source = CGRect(x: left, y: top, width: max(window.frame.width, screenFrame.width - left),
                            height: max(window.frame.height, screenFrame.height - top))
        let width = Int((source.width * scale).rounded()) / 2 * 2
        let height = Int((source.height * scale).rounded()) / 2 * 2
        let display = (window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        // The display filter needs the window's screen; without one the window filter is used (and reported).
        let useDisplay = (params["filter"] as? String ?? "display") == "display" && display != nil
        guard width >= 2, height >= 2 else { return ["error": "the window has no size to record"] }
        let windowWidth = Int((window.frame.width * scale).rounded()), windowHeight = Int((window.frame.height * scale).rounded())
        func lines(_ key: String, _ extent: Int, _ limit: Int) -> [Int] {
            let asked = (params[key] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue }
            return (asked ?? [extent / 4, extent / 2, extent * 3 / 4]).map { min(max($0, 0), limit - 1) }
        }
        let fps = Int32(min(240, max(1, (params["fps"] as? NSNumber)?.intValue ?? 240)))
        let grid: Int32? = fps < 240 ? fps : nil
        let wholeApp = (params["windows"] as? String ?? defaultWindows) == "app"
        let options = ScreenRecording.Options(
            url: URL(fileURLWithPath: path), width: width, height: height, prores: params["codec"] as? String == "prores",
            bitsPerSecond: Int(min(2_000, max(1, (params["mbps"] as? NSNumber)?.doubleValue ?? 300)) * 1_000_000),
            rows: lines("rows", windowHeight, height), columns: lines("columns", windowWidth, width),
            seconds: min(600, max(0.5, (params["seconds"] as? NSNumber)?.doubleValue ?? 30)), scale: Double(scale),
            display: useDisplay ? display.map { CGDirectDisplayID($0) } : nil, sourceRect: source, fps: fps,
            grid: grid, wholeApp: wholeApp)
        // The main thread only reads the window's facts above. The folder, ScreenCaptureKit's content list, the
        // stream and the writer are made off it (`ScreenRecording.start`): starting a recording must not stall the
        // app it films (the first version spent 48-72 ms of one main-thread turn here, STATUS 4500).
        let recording = ScreenRecording(options)
        self.recording = recording
        last = recording
        lastError = nil
        let windowNumber = CGWindowID(window.windowNumber)
        Task { @MainActor [weak self] in
            do {
                try await recording.start(windowNumber: windowNumber)
            } catch {
                guard let self, self.recording === recording else { return }
                self.recording = nil
                self.lastError = "\(error)"
                recording.finish()
            }
        }
        return ["starting": true, "path": path, "width": width, "height": height, "scale": Double(scale),
                "window": window.windowNumber, "rows": options.rows, "columns": options.columns,
                "filter": useDisplay ? "display" : "window", "display": display.map { Int($0) } ?? -1,
                "fps": Int(fps), "windows": useDisplay && wholeApp ? "app" : "listed",
                "source_rect": [source.minX, source.minY, source.width, source.height]]
    }
}

/// One `record_*` recording: ScreenCaptureKit's frames go to an AVAssetWriter and a scanline file, both on
/// `queue`, off the main thread.
// Counts and the stream live in Mutexes. The writer is made on `queue` at the first frame; finish() hops onto `queue`
// to close. start() runs off the main actor (@concurrent): no ScreenCaptureKit or file call runs on the main thread.
// crash-allow: the writer, its input and the scan bytes are not Sendable but are touched on `queue` only (see above).
nonisolated final class ScreenRecording: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    nonisolated struct Options: Sendable {
        let url: URL
        let width: Int
        let height: Int
        let prores: Bool
        let bitsPerSecond: Int
        let rows: [Int]
        let columns: [Int]
        let seconds: Double
        /// The window's backing scale (device pixels per point).
        let scale: Double
        /// The display filter's screen (nil: a window filter).
        let display: CGDirectDisplayID?
        /// The part of the screen recorded, in points from its top-left (the window's top-left onward).
        let sourceRect: CGRect
        /// The most frames a second asked of ScreenCaptureKit (the display's rate caps it).
        var fps: Int32 = 240
        /// The movie's clock (its track timescale; frame times rounded to its ticks), or nil: host time to the µs.
        var grid: Int32?
        /// The display filter takes this whole app (windows made after the start too: menus), not the window list.
        var wholeApp = false
    }

    nonisolated struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    /// One frame ScreenCaptureKit gave.
    nonisolated struct Frame: Sendable {
        let time: Double
        let status: String
        let inMovie: Bool
    }

    nonisolated struct State: Sendable {
        var frames: [Frame] = []
        var complete = 0
        var idle = 0
        var notReady = 0
        var firstTime: Double?
        var capturing = false
        /// No frame is taken any more (stop asked).
        var ending = false
        /// The movie and the side files are closed.
        var written = false
        var movieStatus = ""
        var stoppedBy: String?
        /// Sample callbacks of any kind (any at all proves the stream delivers).
        var callbacks = 0
        /// Complete frames with no scan record (past ``maxScanBytes``).
        var scanDropped = 0
        /// Complete frames left out of the movie because their time rounded to a tick already filmed (`grid`).
        var sameTick = 0
        /// Why the movie writer or a side file failed, if one did.
        var writeError: String?
        /// Why ScreenCaptureKit's stop failed (it did not answer within ``callLimit``), if it did.
        var stopError: String?
    }

    /// Seconds any one ScreenCaptureKit call may take (a disconnected replayd never answers; the animation pixel
    /// harness hung 180 s on one).
    static let callLimit: Duration = .seconds(10)

    private let options: Options
    private let queue = DispatchQueue(label: "debug.motion.record", qos: .userInitiated)
    /// Made on `queue` at the first complete frame, at that frame's size (the set-up that delivers decides it).
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    /// The last movie tick filmed on `grid`'s clock (touched on `queue` only).
    private var lastTick: Int64 = -1
    /// The scan file's bytes, written whole at the end (no file handle stays open while frames come), at most
    /// ``maxScanBytes``: frames past it keep their movie frame and their frames.json entry but no scan record.
    private var scan = Data()
    static let maxScanBytes = 256 << 20
    // concurrency-allow: the counts are touched by ScreenCaptureKit's queue and the main actor; each hold copies or
    // appends a value and never waits on I/O, a call out or an await.
    private let state = Mutex(State())
    private let limit = DemandTimer(owner: "debug.motion.record.limit")
    // concurrency-allow: held only to put or take the stream; no ScreenCaptureKit call runs under it.
    private let streamSlot = Mutex<Handed<SCStream>?>(nil)

    private static let secondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom) / 1e9
    }()

    init(_ options: Options) {
        self.options = options
        super.init()
        let header: [String: Any] = ["width": options.width, "height": options.height, "rows": options.rows,
                                     "columns": options.columns, "format": "BGRA", "time": "float64-le host seconds"]
        scan = ((try? JSONSerialization.data(withJSONObject: header)) ?? Data()) + Data([0x0A])
    }

    /// Off the main actor: the folder, ScreenCaptureKit's content list, the filter, the stream and its start.
    @concurrent nonisolated func start(windowNumber: CGWindowID) async throws {
        guard #available(macOS 14.4, *) else { throw Failure(description: "own-window capture needs macOS 14.4") }
        try FileManager.checked.createDirectory(at: options.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.checked.removeItem(at: options.url)
        let content: Handed<SCShareableContent> = try await deadline("list this process's windows") { done in
            SCShareableContent.getCurrentProcessShareableContent { content, error in
                done(content.map { .success(Handed($0)) } ?? .failure(error ?? Failure(description: "no shareable content")))
            }
        }
        guard let target = content.value.windows.first(where: { $0.windowID == windowNumber }) else {
            throw Failure(description: "ScreenCaptureKit lists no window \(windowNumber) of this process")
        }
        let filter: SCContentFilter
        if let displayID = options.display {
            guard let display = content.value.displays.first(where: { $0.displayID == displayID }) else {
                throw Failure(description: "ScreenCaptureKit lists no display \(displayID) for this process (\(content.value.displays.count) listed)")
            }
            // Every window of this app, on screen now or ordered out: a floating panel (the palette) is ordered out
            // until its shortcut, and the filter is fixed at start, so an on-screen-only list never showed the
            // palette (capture 636297df, 2026-11-29: Cmd-P opened and closed it, the movie was idle throughout).
            // The display filter shows each listed window whenever it is on that display.
            // Never a window only the person may see (CaptureExcludedWindows: the join consent ask).
            let excluded = CaptureExcludedWindows().windowIDs
            let app = options.wholeApp ? content.value.applications.first(where: { $0.processID == getpid() }) : nil
            if let app {
                // The app, not a list: a menu, popover or tooltip window made after the start is filmed too (a
                // context menu is a window of this process that exists only while it is open).
                filter = SCContentFilter(display: display, including: [app],
                                         exceptingWindows: content.value.windows.filter { excluded.contains($0.windowID) })
            } else {
                let own = content.value.windows.filter { ($0.isOnScreen ? $0.frame.intersects(display.frame) : true) && !excluded.contains($0.windowID) }
                filter = SCContentFilter(display: display, including: own.isEmpty ? [target] : own)
            }
        } else {
            filter = SCContentFilter(desktopIndependentWindow: target)
        }
        let stream = SCStream(filter: filter, configuration: configuration(), delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        let _: Bool = try await deadline("start the capture") { done in
            stream.startCapture { error in done(error.map { .failure($0) } ?? .success(true)) }
        }
        // Store first, then look at `ending`: a finish() that ran in between found no stream, so this side takes it
        // back and stops it; a finish() after the store takes it itself. Exactly one side stops the stream.
        streamSlot.withLock { $0 = Handed(stream) }
        if state.withLock({ $0.ending }) {
            if let mine = streamSlot.withLock({ slot -> Handed<SCStream>? in defer { slot = nil }; return slot }) {
                _ = try? await deadline("stop the capture") { done in mine.value.stopCapture { error in done(error.map { .failure($0) } ?? .success(true)) } }
            }
            return
        }
        state.withLock { $0.capturing = true }
        limit.schedule(after: .seconds(options.seconds)) { [weak self] in self?.finish() }
    }

    private nonisolated func configuration() -> SCStreamConfiguration {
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

    /// Ends the capture once: closes the movie and the side files on `queue` now (`written` in the counts), and stops
    /// the stream off the main actor. Any thread.
    ///
    /// The files do not wait for the stream's stop: once `ending` is set, a frame that comes takes no part (each frame
    /// looks at it first, on `queue`), and a frame already on `queue` ends before `close()` there. ScreenCaptureKit's
    /// stop can take up to ``callLimit`` (film 4x2-close-0 of pane-perf --film on cmux20-bench, 2026-11-21: its files
    /// came 10 s after the stop, past the bench's wait), and the movie was complete all the same.
    nonisolated func finish() {
        guard !state.withLock({ state -> Bool in defer { state.ending = true }; return state.ending }) else { return }
        limit.cancel()
        queue.async { [self] in close() }
        let handed = streamSlot.withLock { slot -> Handed<SCStream>? in defer { slot = nil }; return slot }
        guard let stream = handed?.value else { return }
        Task.detached(priority: .userInitiated) { [self] in
            do {
                let _: Bool = try await deadline("stop the capture") { done in
                    stream.stopCapture { error in done(error.map { .failure($0) } ?? .success(true)) }
                }
            } catch {
                state.withLock { $0.stopError = "\(error)" }
            }
        }
    }

    /// On `queue`: the side files, then the movie.
    private func close() {
        do { try scan.blockingWrite(to: options.url.appendingPathExtension("scan")) } catch {
            state.withLock { $0.writeError = "scan: \(error)" }
        }
        let snapshot = state.withLock { $0 }
        let frames = snapshot.frames.map { [$0.time, $0.status, $0.inMovie] as [Any] }
        let index: [String: Any] = ["frames": frames, "rows": options.rows, "columns": options.columns,
                                    "width": options.width, "height": options.height]
        if let data = try? JSONSerialization.data(withJSONObject: index) {
            do { try data.blockingWrite(to: options.url.appendingPathExtension("frames.json")) } catch {
                state.withLock { $0.writeError = "frames.json: \(error)" }
            }
        }
        guard let writer, let input, writer.status == .writing else {
            let status = "not written: \(writer.map { "\($0.status.rawValue) \(String(describing: $0.error))" } ?? "no frame came")"
            state.withLock { $0.written = true; $0.capturing = false; $0.movieStatus = status }
            return
        }
        input.markAsFinished()
        writer.finishWriting { [self] in
            let status = self.writer?.status == .completed ? "completed" : "failed: \(String(describing: self.writer?.error))"
            state.withLock { $0.written = true; $0.capturing = false; $0.movieStatus = status }
        }
    }

    func counts() -> [String: Any] {
        let state = state.withLock { $0 }
        return ["capturing": state.capturing, "written": state.written, "movie_status": state.movieStatus,
                "path": options.url.path, "frames": state.frames.count, "complete": state.complete, "idle": state.idle,
                "encoder_not_ready": state.notReady, "first_t": state.frames.first?.time ?? 0,
                "last_t": state.frames.last?.time ?? 0, "stopped_by": state.stoppedBy ?? "", "callbacks": state.callbacks,
                "filter": options.display == nil ? "window" : "display", "fps": Int(options.fps),
                "windows": options.wholeApp ? "app" : "listed", "scan_dropped": state.scanDropped,
                "same_tick": state.sameTick,
                "write_error": state.writeError ?? "", "stop_error": state.stopError ?? ""]
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        state.withLock { $0.callbacks += 1 }
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first, let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return }
        let time = Double((info[.displayTime] as? NSNumber)?.uint64Value ?? 0) * Self.secondsPerTick
        guard status == .complete, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            state.withLock { state in
                guard !state.ending else { return }
                state.frames.append(Frame(time: time, status: Self.name(status), inMovie: false))
                if status == .idle { state.idle += 1 }
            }
            return
        }
        let start = state.withLock { state -> (first: Double, isFirst: Bool)? in
            guard !state.ending else { return nil }
            if let first = state.firstTime { return (first, false) }
            state.firstTime = time
            return (time, true)
        }
        guard let start else { return }
        if start.isFirst { openWriter(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)) }
        var appended = false
        var presentation = CMTime(seconds: time - start.first, preferredTimescale: 1_000_000)
        var sameTick = false
        if let grid = options.grid {
            let tick = Int64(((time - start.first) * Double(grid)).rounded())
            sameTick = tick <= lastTick
            presentation = CMTime(value: tick, timescale: grid)
        }
        if !sameTick, let input, let adaptor, input.isReadyForMoreMediaData {
            appended = adaptor.append(buffer, withPresentationTime: presentation)
            if appended { lastTick = presentation.value }
        }
        writeScanlines(buffer, time: time)
        state.withLock { state in
            state.frames.append(Frame(time: time, status: "complete", inMovie: appended))
            state.complete += 1
            if sameTick { state.sameTick += 1 } else if !appended { state.notReady += 1 }
        }
    }

    /// On `queue`, at the first complete frame: the movie writer at that frame's size.
    private func openWriter(width: Int, height: Int) {
        do {
            let movie = try Self.movieWriter(url: options.url, width: width, height: height, prores: options.prores,
                                             bitsPerSecond: options.bitsPerSecond, timescale: options.grid)
            writer = movie.writer
            input = movie.input
            adaptor = movie.adaptor
        } catch {
            state.withLock { $0.writeError = "\(error)" }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        state.withLock { $0.stoppedBy = String(describing: error) }
        finish()
    }

    /// The kept rows and columns of one complete frame, exact (BGRA), after its host time.
    private func writeScanlines(_ buffer: CVPixelBuffer, time: Double) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = min(CVPixelBufferGetWidth(buffer), options.width), height = min(CVPixelBufferGetHeight(buffer), options.height)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let recordSize = 8 + 4 * (options.rows.count * options.width + options.columns.count * options.height)
        guard scan.count + recordSize <= Self.maxScanBytes else {
            state.withLock { $0.scanDropped += 1 }
            return
        }
        var record = Data(capacity: 8 + 4 * (options.rows.count * options.width + options.columns.count * options.height))
        withUnsafeBytes(of: time.bitPattern.littleEndian) { record.append(contentsOf: $0) }
        for y in options.rows {
            var line = [UInt32](repeating: 0, count: max(0, options.width))
            if y < height { for x in 0..<width { line[x] = base.load(fromByteOffset: y * stride + x * 4, as: UInt32.self) } }
            line.withUnsafeBytes { record.append(contentsOf: $0) }
        }
        for x in options.columns {
            var line = [UInt32](repeating: 0, count: max(0, options.height))
            if x < width { for y in 0..<height { line[y] = base.load(fromByteOffset: y * stride + x * 4, as: UInt32.self) } }
            line.withUnsafeBytes { record.append(contentsOf: $0) }
        }
        scan.append(record)
    }

    private static func name(_ status: SCFrameStatus) -> String {
        switch status {
        case .complete: "complete"
        case .idle: "idle"
        case .blank: "blank"
        case .suspended: "suspended"
        case .started: "started"
        case .stopped: "stopped"
        @unknown default: "unknown"
        }
    }

    /// Runs `call` with a completion `done` and returns its result, or throws after ``callLimit``. The
    /// continuation resumes once: on the result or the deadline, whichever comes first; a late callback is dropped.
    private nonisolated func deadline<T: Sendable>(_ what: String, limit: Duration = callLimit,
                                       _ call: (@escaping @Sendable (Result<T, any Error>) -> Void) -> Void) async throws -> T {
        let once = Once<T>()
        let timer = DemandTimer(owner: "debug.motion.record.deadline")
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, any Error>) in
            once.set(continuation)
            call { once.resume($0) }
            timer.schedule(after: limit) {
                once.resume(.failure(Failure(description: "ScreenCaptureKit did not \(what) within \(limit)")))
            }
        }
    }

    /// A ScreenCaptureKit result handed from its callback queue to the main actor once.
    // crash-allow: ScreenCaptureKit makes the value and never touches it again; only the main actor reads it, after the hand-over.
    nonisolated struct Handed<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }

    /// Resumes a continuation once; later results are dropped.
    private nonisolated final class Once<T: Sendable>: Sendable {
        // concurrency-allow: held only to take or set the continuation; resuming it happens after the unlock.
        private let slot = Mutex<CheckedContinuation<T, any Error>?>(nil)
        func set(_ continuation: CheckedContinuation<T, any Error>) { slot.withLock { $0 = continuation } }
        func resume(_ result: Result<T, any Error>) {
            let pending = slot.withLock { slot -> CheckedContinuation<T, any Error>? in
                defer { slot = nil }
                return slot
            }
            pending?.resume(with: result)
        }
    }
}
