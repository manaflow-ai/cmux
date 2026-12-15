// keyprobe: the time from a key press to a changed pixel in a window, the photodiode of
// scripts/cmux-next/app-pane-latency.py (Leo, 2026-12-15: "we can just zoom on the r&d").
//
// It captures one window with ScreenCaptureKit at the display's rate (a small BGRA copy of each
// composited frame, scaled on the GPU), posts a key, and times each press to the first frame whose
// changed region crossed halfway to its new level, by the frame's own display time (the window
// server's composite time, mach clock, the clock the key's post time is read on). A first press
// finds the region: the cells that changed between the frame before it and after it (Doom's
// -latencyprobe flips the whole picture black and white; an app pane shows it scaled somewhere in
// cmux's window). Presses are spaced by a random 150 to 300 ms, so they land at every phase of the
// refresh.
//
//   keyprobe --capture-pid PID [--title SUBSTRING] (--post-pid PID | --post-hid) [--count 60]
//            [--keycode 49] [--click-center] [--record OUT.mov] [--settle-ms 1500]
//
// --post-pid posts each event to that process (CGEventPostToPid: how cmux's app pane host drives a
// window in the background); --post-hid posts at the HID level, to the front app, like a keyboard.
// --click-center first clicks the captured window's center (an app pane takes keys after a click).
// Needs Screen Recording (capture) and Accessibility or Post Event (posting) for whatever runs it;
// without them it says which and exits 3. Prints one JSON object on stdout.
import AppKit
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

struct Options {
    var capturePid: pid_t = 0
    var title: String?
    var postPid: pid_t?
    var postHid = false
    var count = 60
    var keycode: CGKeyCode = 49
    var clickCenter = false
    var record: String?
    var settleMs = 1500
    var calibrate = 1
}

func fail(_ code: Int32, _ error: String, _ detail: String = "") -> Never {
    let object: [String: Any] = ["error": error, "detail": detail]
    if let data = try? JSONSerialization.data(withJSONObject: object), let text = String(data: data, encoding: .utf8) {
        print(text)
    }
    exit(code)
}

func parse() -> Options {
    var o = Options()
    var args = CommandLine.arguments.dropFirst()
    func value(_ name: String) -> String {
        guard let v = args.popFirst() else { fail(2, "usage", "\(name) takes a value") }
        return v
    }
    while let arg = args.popFirst() {
        switch arg {
        case "--capture-pid": o.capturePid = pid_t(value(arg)) ?? 0
        case "--title": o.title = value(arg)
        case "--post-pid": o.postPid = pid_t(value(arg))
        case "--post-hid": o.postHid = true
        case "--count": o.count = Int(value(arg)) ?? 60
        case "--keycode": o.keycode = CGKeyCode(value(arg)) ?? 49
        case "--click-center": o.clickCenter = true
        case "--record": o.record = value(arg)
        case "--settle-ms": o.settleMs = Int(value(arg)) ?? 1500
        case "--calibrate": o.calibrate = max(1, Int(value(arg)) ?? 1)
        // #84516's Doom probe: F13 flips a 32x32 marker while the game keeps drawing, so the region is the cells
        // that flip on every one of several presses (the moving picture changes others only some of the time).
        case "--marker": o.keycode = 105; o.calibrate = 4
        default: fail(2, "usage", "unknown argument \(arg)")
        }
    }
    guard o.capturePid > 0, o.postHid || o.postPid != nil else {
        fail(2, "usage", "--capture-pid PID and one of --post-pid PID, --post-hid")
    }
    return o
}

let timebase: mach_timebase_info_data_t = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return info
}()

func machSeconds(_ ticks: UInt64) -> Double {
    Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e9
}

func nowSeconds() -> Double { machSeconds(mach_absolute_time()) }

/// One frame, as a coarse luma grid (`cols` x `rows`) and its display time (mach seconds).
struct Grid {
    var time: Double
    var cells: [UInt8]
}

final class Capture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    // @unchecked: `frames` and `stopped` are guarded by `lock`.
    let cols = 64, rows = 40
    private let lock = NSLock()
    private var frames: [Grid] = []
    private(set) var stopped: String?
    let queue = DispatchQueue(label: "keyprobe.capture", qos: .userInteractive)

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        let display = (info[.displayTime] as? UInt64).map(machSeconds) ?? nowSeconds()
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var cells = [UInt8](repeating: 0, count: cols * rows)
        for r in 0..<rows {
            let y = min(height - 1, (r * height + height / 2) / rows)
            for c in 0..<cols {
                let x = min(width - 1, (c * width + width / 2) / cols)
                let p = bytes + y * stride + x * 4  // BGRA
                let luma = (29 * Int(p[0]) + 150 * Int(p[1]) + 77 * Int(p[2])) >> 8
                cells[r * cols + c] = UInt8(luma)
            }
        }
        lock.lock()
        frames.append(Grid(time: display, cells: cells))
        if frames.count > 4000 { frames.removeFirst(2000) }
        lock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.lock()
        stopped = "\(error)"
        lock.unlock()
    }

    func latest() -> Grid? {
        lock.lock()
        defer { lock.unlock() }
        return frames.last
    }

    /// Frames shown after `time`.
    func frames(after time: Double) -> [Grid] {
        lock.lock()
        defer { lock.unlock() }
        return frames.filter { $0.time > time }
    }
}

// A recording shows its menu bar item, an AppKit window: start and stop it on the main thread
// (off it, NSStatusBarWindow raises).
@available(macOS 15.0, *)
@MainActor func startFilm(_ film: SCStream, _ output: SCRecordingOutput) async throws {
    try film.addRecordingOutput(output)
    try await film.startCapture()
}

@MainActor func stopFilm(_ film: SCStream) async { try? await film.stopCapture() }

func post(_ options: Options, _ event: CGEvent?) {
    guard let event else { return }
    if let pid = options.postPid, !options.postHid { event.postToPid(pid) } else { event.post(tap: .cghidEventTap) }
}

func pressKey(_ options: Options, source: CGEventSource?) {
    post(options, CGEvent(keyboardEventSource: source, virtualKey: options.keycode, keyDown: true))
    post(options, CGEvent(keyboardEventSource: source, virtualKey: options.keycode, keyDown: false))
}

func percentile(_ sorted: [Double], _ p: Double) -> Double? {
    guard !sorted.isEmpty else { return nil }
    let rank = min(sorted.count - 1, max(0, Int((p * Double(sorted.count)).rounded(.up)) - 1))
    return sorted[rank]
}

func round2(_ v: Double?) -> Any { v.map { ($0 * 100).rounded() / 100 } ?? NSNull() }

func sleepMs(_ ms: Int) { usleep(useconds_t(ms * 1000)) }

func run(_ o: Options) async {
    if !CGPreflightScreenCaptureAccess() { fail(3, "screen_recording", "this process has no Screen Recording grant") }
    if !AXIsProcessTrusted() && !CGPreflightPostEventAccess() {
        fail(3, "post_event", "this process has neither Accessibility nor Post Event: posted keys would be dropped")
    }
    let content: SCShareableContent
    do {
        content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    } catch {
        fail(3, "screen_recording", "\(error)")
    }
    let windows = content.windows.filter { window in
        window.owningApplication?.processID == o.capturePid && window.windowLayer == 0
            && (o.title.map { window.title?.contains($0) ?? false } ?? true)
    }
    guard let window = windows.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
        fail(4, "no_window", "no on-screen window of pid \(o.capturePid)\(o.title.map { " titled *\($0)*" } ?? "")")
    }
    let config = SCStreamConfiguration()
    let scale = min(1.0, 640.0 / max(1, window.frame.width))
    config.width = max(64, Int(window.frame.width * scale))
    config.height = max(40, Int(window.frame.height * scale))
    config.minimumFrameInterval = CMTime(value: 1, timescale: 240)
    config.pixelFormat = kCVPixelFormatType_32BGRA
    config.showsCursor = false
    config.queueDepth = 4
    let capture = Capture()
    let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: config, delegate: capture)
    do {
        try stream.addStreamOutput(capture, type: .screen, sampleHandlerQueue: capture.queue)
    } catch {
        fail(3, "capture", "\(error)")
    }
    var recording: AnyObject?
    if let path = o.record, #available(macOS 15.0, *) {
        let recordConfig = SCRecordingOutputConfiguration()
        recordConfig.outputURL = URL(fileURLWithPath: path)
        recordConfig.outputFileType = .mov
        let output = SCRecordingOutput(configuration: recordConfig, delegate: RecordingDelegate.shared)
        // The film is full size: a second stream at the window's pixels, so the probe's own copy stays small.
        let filmConfig = SCStreamConfiguration()
        filmConfig.width = Int(window.frame.width * 2)
        filmConfig.height = Int(window.frame.height * 2)
        filmConfig.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        filmConfig.showsCursor = false
        let film = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: filmConfig, delegate: nil)
        do {
            try await startFilm(film, output)
            recording = film
        } catch {
            FileHandle.standardError.write(Data("keyprobe: no film: \(error)\n".utf8))
        }
    }
    do {
        try await stream.startCapture()
    } catch {
        fail(3, "screen_recording", "\(error)")
    }
    let source = CGEventSource(stateID: .hidSystemState)
    // A first frame (a still window sends one at start).
    let firstDeadline = nowSeconds() + 3
    while capture.latest() == nil && nowSeconds() < firstDeadline { sleepMs(10) }
    guard capture.latest() != nil else { fail(4, "no_frames", capture.stopped ?? "the window sent no frame in 3 s") }
    if o.clickCenter {
        let f = window.frame
        let center = CGPoint(x: f.midX, y: f.midY)
        post(o, CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: center, mouseButton: .left))
        post(o, CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: center, mouseButton: .left))
        sleepMs(500)
    }
    sleepMs(o.settleMs)
    // Calibration: the cells one press changes, and their two levels.
    guard let before = capture.latest() else { fail(4, "no_frames") }
    let t0 = nowSeconds()
    pressKey(o, source: source)
    var changed: [Int] = []
    let calDeadline = t0 + 3
    while nowSeconds() < calDeadline {
        if let now = capture.latest(), now.time > t0 {
            let diff = (0..<now.cells.count).filter { abs(Int(now.cells[$0]) - Int(before.cells[$0])) > 48 }
            if diff.count >= max(4, now.cells.count / 200) { changed = diff; break }
        }
        sleepMs(5)
    }
    guard !changed.isEmpty else {
        fail(5, "no_response", "a key press changed nothing in the window within 3 s (is the probe app focused, its input armed?)")
    }
    sleepMs(o.settleMs)
    guard let after = capture.latest() else { fail(4, "no_frames") }
    var roi = changed.filter { abs(Int(after.cells[$0]) - Int(before.cells[$0])) > 48 }
    // More presses: keep the cells that flip back and forth with each one.
    var previous = after
    for _ in 1..<max(1, o.calibrate) where !roi.isEmpty {
        pressKey(o, source: source)
        sleepMs(o.settleMs)
        guard let next = capture.latest() else { fail(4, "no_frames") }
        roi = roi.filter { abs(Int(next.cells[$0]) - Int(previous.cells[$0])) > 48 }
        previous = next
    }
    // An odd count of extra presses leaves the region at `before`'s level, so the last two levels are the pair.
    let flipped = (max(1, o.calibrate) - 1) % 2 == 1
    guard !roi.isEmpty else { fail(5, "unstable", "the changed region did not hold its new level") }
    func level(_ grid: Grid) -> Double { Double(roi.reduce(0) { $0 + Int(grid.cells[$1]) }) / Double(roi.count) }
    let levels = flipped ? (level(after), level(previous)) : (level(before), level(after))
    var current = levels.1
    var samples: [Double] = []
    var misses = 0
    for _ in 0..<o.count {
        sleepMs(Int.random(in: 150...300))
        let target = current == levels.0 ? levels.1 : levels.0
        let mid = (levels.0 + levels.1) / 2
        let start = nowSeconds()
        pressKey(o, source: source)
        var hit: Double?
        let deadline = start + 1.0
        while hit == nil && nowSeconds() < deadline {
            for grid in capture.frames(after: start) {
                let v = level(grid)
                if (target > mid && v > mid) || (target < mid && v < mid) { hit = grid.time; break }
            }
            if hit == nil { sleepMs(1) }
        }
        if let hit { samples.append((hit - start) * 1000) } else { misses += 1 }
        current = target
        // Let a missed flip land before the next press reads the level.
        if hit == nil { sleepMs(500) }
    }
    try? await stream.stopCapture()
    if let film = recording as? SCStream { await stopFilm(film) }
    let sorted = samples.sorted()
    let object: [String: Any] = [
        "count": samples.count, "misses": misses,
        "p50_ms": round2(percentile(sorted, 0.5)), "p95_ms": round2(percentile(sorted, 0.95)),
        "p99_ms": round2(percentile(sorted, 0.99)), "min_ms": round2(sorted.first), "max_ms": round2(sorted.last),
        "mean_ms": round2(samples.isEmpty ? nil : samples.reduce(0, +) / Double(samples.count)),
        "samples_ms": samples.map { ($0 * 100).rounded() / 100 },
        "roi_cells": roi.count, "calibrate": o.calibrate, "keycode": Int(o.keycode), "levels": [round2(levels.0), round2(levels.1)],
        "window": ["id": Int(window.windowID), "title": window.title ?? "", "pid": Int(o.capturePid),
                   "width": Int(window.frame.width), "height": Int(window.frame.height)],
        "post": o.postHid ? "hid" : "pid", "film": o.record ?? NSNull(),
    ]
    let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
    exit(samples.isEmpty ? 5 : 0)
}

@available(macOS 15.0, *)
final class RecordingDelegate: NSObject, SCRecordingOutputDelegate, @unchecked Sendable {
    static let shared = RecordingDelegate()
}

let options = parse()
// The window server connection: without it ScreenCaptureKit's first call asserts (CGS_REQUIRE_INIT) in a
// command-line process started from a launcher.
_ = NSApplication.shared
Task { await run(options) }
dispatchMain()
