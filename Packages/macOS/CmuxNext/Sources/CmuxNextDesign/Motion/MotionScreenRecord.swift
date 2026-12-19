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
