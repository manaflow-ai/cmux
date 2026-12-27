#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextScreenshots
import CmuxNextSettings
import CmuxNextWakeups
import ImageIO
import UniformTypeIdentifiers

/// DEBUG ONLY. `debug.window_record` {dir, seconds (at most 12), window?}, and
/// `--record-launch` (``watchLaunch``) for the launch, before the control socket is up:
/// the window as the window server composited it (`compositedSnapshot`,
/// as `debug.window_snapshot`, plus its floating pass: the app's windows the window server lists
/// above it, such as the palette over an inactive app), once per display frame of its screen (a
/// FrameClient of the window's FrameScheduler, 120 Hz on ProMotion), as JPEG frames
/// `DIR/frame-NNNNN.jpg` plus `DIR/frames.json` (index, host time in
/// seconds since the first frame). Returns at once; the recording stops by
/// itself. For before/after motion proof of the Home tab against
/// MessagesLab's own recordings (its `--live-send`); no Screen Recording
/// permission is needed for an app's own window.
///
/// `frames.json` also carries, per frame, how bright it was: `luminance`, its
/// mean Rec. 709 luminance (0...1), and `peak`, the brightest of its 64 cells.
/// A flash test asserts that neither rises over the window at rest
/// (scripts/ci/frame-pacing/dark_load_flash.py). One per app (``AppServices/windowRecord``).
/// Chromium pages are painted in from Chromium's own image (``RecordedPageLayers``; `pageAgeMs`, `pagesMissing`).
@MainActor
final class DebugWindowRecord {
    private var running: Recorder?
    /// The recordings `--record-launch` is making; each drops out when it ends.
    private var launchRecorders: [Recorder] = []
    /// Every window `--record-launch` has started on, so each is recorded once.
    private var launchSeen: Set<ObjectIdentifier> = []

    /// What `--record-launch DIR [--record-launch-seconds S]` asks for (``LaunchRecordRequest``).
    typealias LaunchRequest = LaunchRecordRequest

    private static let launchRequest = LaunchRequest(arguments: ProcessInfo.processInfo.arguments)
    /// Looks for new windows once a display frame while the launch is recorded.
    private var launchWatch: FrameClient?

    /// With `--record-launch`, records every main window the launch makes
    /// (`ShellWindow`), each from its first composited frame: once a display
    /// frame of the app's clock, a window not seen yet starts its own
    /// recording at once. Each frame also carries its time since the process
    /// started (`processMs`), the launch marks' clock. Looks for 30 s.
    /// Runs from the app delegate as soon as the services exist, before the first window is made.
    func watchLaunch(services: AppServices? = nil) {
        guard let request = Self.launchRequest, launchWatch == nil else { return }
        let watch = FrameClient(owner: "debug.record_launch", isAnimation: false, on: .app) { [weak self] _ in
            guard let self else { return false }
            for window in NSApplication.shared.windows where window is ShellWindow
                && launchSeen.insert(ObjectIdentifier(window)).inserted {
                let dir = URL(fileURLWithPath: request.dir).appendingPathComponent("window-\(launchSeen.count)")
                let id = ObjectIdentifier(window)
                let recorder = Recorder(window: window, dir: dir, seconds: request.seconds, sinceLaunch: true, services: services) { [weak self] in
                    self?.launchRecorders.removeAll { ObjectIdentifier($0.window) == id }
                }
                launchRecorders.append(recorder)
                recorder.start()
            }
            return DebugTimings.millisecondsSinceProcessStart() < 30_000
        }
        launchWatch = watch
        watch.activate()
    }

    func start(_ params: [String: JSONValue], services: AppServices) async -> JSONValue {
        guard running == nil else { return .object(["error": .string("a recording is running")]) }
        guard let window = DebugWindowSnapshot.window(params, services: services) else { return .object(["error": .string("no such window")]) }
        guard let dir = params["dir"]?.stringValue.map({ ($0 as NSString).expandingTildeInPath }) else { return .object(["error": .string("dir is required")]) }
        let seconds = min(12, max(0.1, params["seconds"]?.doubleValue ?? 3))
        do { try await Task.detached(priority: .userInitiated) { try FileManager.checked.createDirectory(atPath: dir, withIntermediateDirectories: true) }.value }
        catch { return .object(["error": .string("cannot create \(dir)")]) }
        guard running == nil else { return .object(["error": .string("a recording is running")]) }
        let recorder = Recorder(window: window, dir: URL(fileURLWithPath: dir), seconds: seconds, services: services) { [weak self] in self?.running = nil }
        running = recorder; recorder.start()
        return .object(["dir": .string(dir), "seconds": .number(seconds)])
    }

    @MainActor
    private final class Recorder {
        let window: NSWindow
        /// Chromium's own images of the window's pages; nil without the app's services.
        private let pages: RecordedPageLayers?
        let dir: URL
        let seconds: Double
        let done: () -> Void
        /// Whether each frame also records its time since the process started.
        let sinceLaunch: Bool
        private var client: FrameClient?
        private var start0: CFTimeInterval?
        private var times: [Double] = []
        private var processMs: [Double] = []
        /// Launch recordings only, one entry per frame: the window's frame on screen, how many views moved, appeared or
        /// went away since the frame before (``WindowViewGeometry``) and the first few of them by name, and the view
        /// layouts and window layout passes since the frame before (``LayoutPassGuard``).
        private var windowFrames: [[Double]] = []
        private var moved: [Int] = []
        private var movedViews: [[String]] = []
        /// Per frame, the views that moved since the frame before with their old and new rects (`movedRects`, at most
        /// ``WindowViewGeometry/moves(since:limit:)``'s 24), and the window's alpha (`alpha`): launch_shift.py's
        /// shift score and alpha changes.
        private var movedRects: [[WindowViewMove]] = []
        private var alphas: [Double] = []
        private var viewLayouts: [Int] = []
        private var windowLayouts: [Int] = []
        private var geometry: WindowViewGeometry?
        private var layoutMark = (view: 0, window: 0)
        /// How the recording ended: `time` (its seconds ran out) or `closed` (the window closed first).
        private var endedBy = "time"
        private var finished = false
        /// A launch recording ends with its window: the launch closes its
        /// window once the restored windows take every workspace.
        private var closeObserver: MainActorObservation?
        private let encoder = DispatchQueue(label: "debug.window_record", qos: .userInitiated)
        /// Per-frame brightness, touched only on `encoder`.
        private let brightness: WindowFrameBrightness

        init(window: NSWindow, dir: URL, seconds: Double, sinceLaunch: Bool = false, services: AppServices? = nil, done: @escaping () -> Void) {
            self.window = window
            pages = services.map { [weak window] services in RecordedPageLayers { [weak services] in
                guard let window, let services else { return ([], 0) }
                let found = await AppWindowImage.pageLayers(in: window, services: services)
                return (found.layers, found.failed)
            } }
            self.dir = dir
            self.seconds = seconds
            self.sinceLaunch = sinceLaunch
            self.done = done
            // A launch recording also keeps each frame's 16x16 luminance grid: what changed where after the first frame.
            brightness = WindowFrameBrightness(grid: sinceLaunch)
        }

        func start() {
            let dir = self.dir
            encoder.async { Self.prepareDirectory(dir) }
            let client = FrameClient(owner: "debug.window_record", isAnimation: false, on: .forWindow(window)) { [weak self] tick in
                self?.tick(at: tick.timestamp) ?? false
            }
            self.client = client
            client.activate()
            guard sinceLaunch else { return }
            closeObserver = MainActorObservation(NSWindow.willCloseNotification, object: window) { [weak self] in
                self?.endedBy = "closed"
                self?.finish()
            }
            // Found on the app's frame: this frame of the window may be its first.
            _ = tick(at: CACurrentMediaTime())
        }

        /// One frame; false once the recording is over.
        private func tick(at now: CFTimeInterval) -> Bool {
            if sinceLaunch, start0 == nil {
                // A launch recording starts at the window's first composited frame: a restored
                // window waits off screen for its content. One that never shows stops after 30 s.
                guard DebugTimings.millisecondsSinceProcessStart() < 30_000 else { finish(); return false }
                guard window.isVisible else { return true }
            }
            let t0 = start0 ?? now
            // A plain recording's clock runs from its first tick, so it ends even if no frame is captured.
            if !sinceLaunch { start0 = t0 }
            guard now - t0 <= seconds else { finish(); return false }
            // The window's first link frame can report the frame taken at start.
            if let last = times.last, now - t0 <= last { return true }
            pages?.refresh(at: now)
            // As a still: the window server's windows above it (the palette over an inactive app), not AppKit's list.
            let floating = window.floatingWindowsSnapshot()?.image
            guard let image = window.compositedSnapshot() else { return true }
            // Chromium pages paint the window's page areas; the floating windows go over both.
            let layers = (pages?.frame(at: now) ?? []) + (floating.map { [WindowImageLayer.window($0)] } ?? [])
            let windowSize = window.frame.size
            // A launch recording's time zero is its first captured frame (its 30 s limit above ends it if none comes).
            start0 = t0
            let index = times.count
            times.append(now - t0)
            if sinceLaunch {
                processMs.append(DebugTimings.millisecondsSinceProcessStart())
                recordLayout()
            }
            let url = dir.appendingPathComponent(String(format: "frame-%05d.jpg", index))
            let brightness = brightness
            encoder.async {
                // Off the main thread, beside the encode: this is a frame of a
                // recording other scenarios read for motion proof, so the
                // display-link tick must not grow by a resample per frame. The
                // queue is serial, so the two arrays stay in frame order and
                // `finish`, queued last, sees all of them; the page and floating layers' composite runs here.
                let frame = WindowImageLayer.composite(base: image, windowSize: windowSize, layers: layers) ?? image
                brightness.measure(frame)
                guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
                CGImageDestinationAddImage(dest, frame, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
                CGImageDestinationFinalize(dest)
            }
            return true
        }

        /// This frame's geometry and layout work against the frame before (the first frame: 0 moved, 0 layouts).
        private func recordLayout() {
            let frame = window.frame
            windowFrames.append([frame.minX, frame.minY, frame.width, frame.height].map { $0.rounded() })
            let now = WindowViewGeometry(window: window)
            let change: (total: Int, lines: [String]) = geometry.map { now.changes(since: $0) } ?? (0, [])
            let moves = geometry.map { now.moves(since: $0) } ?? []
            geometry = now
            moved.append(change.total)
            movedViews.append(change.lines)
            movedRects.append(moves.map { WindowViewMove(name: $0.name, from: $0.from, to: $0.to) })
            alphas.append((Double(window.alphaValue) * 1000).rounded() / 1000)
            let guardian = LayoutPassGuard.shared
            let first = viewLayouts.isEmpty
            viewLayouts.append(first ? 0 : guardian.viewLayoutCalls &- layoutMark.view)
            windowLayouts.append(first ? 0 : guardian.windowLayoutPasses &- layoutMark.window)
            layoutMark = (guardian.viewLayoutCalls, guardian.windowLayoutPasses)
        }

        /// The client goes idle when `tick` returns false.
        private func finish() {
            guard !finished else { return }
            finished = true
            closeObserver = nil
            let index = dir.appendingPathComponent("frames.json")
            let times = self.times
            let processMs = self.processMs
            let brightness = brightness
            let launch: [String: any Sendable] = sinceLaunch ? ["window": windowFrames, "moved": moved, "movedViews": movedViews,
                                                                "viewLayouts": viewLayouts, "windowLayouts": windowLayouts,
                                                                "alpha": alphas, "endedBy": endedBy,
                                                                // The launch marks so far: launch_shift.py's tti.
                                                                "launchMarks": DebugTimings.launchMarkTimes()] : [:]
            let movedRects: [[[String: any Sendable]]] = sinceLaunch ? self.movedRects.map { $0.map { ["name": $0.name, "from": $0.from, "to": $0.to] } } : []
            let pageAges = pages?.ages ?? [], pagesMissing = pages?.missing ?? []
            encoder.async { Self.writeFramesIndex(to: index, times: times, processMs: processMs, brightness: brightness, launch: launch, movedRects: movedRects, pageAges: pageAges, pagesMissing: pagesMissing) }
            done()
        }
        private nonisolated static func prepareDirectory(_ dir: URL) { try? FileManager.checked.createDirectory(at: dir, withIntermediateDirectories: true) }
        private nonisolated static func writeFramesIndex(to index: URL, times: [Double], processMs: [Double], brightness: WindowFrameBrightness, launch: [String: any Sendable], movedRects: [[[String: any Sendable]]], pageAges: [Double?], pagesMissing: [Int]) {
            let series = brightness.series
            var frames: [String: Any] = ["times": times, "luminance": series.means, "peak": series.peaks]
            if !processMs.isEmpty { frames["processMs"] = processMs }
            for (key, value) in RecordedPageLayers.json(ages: pageAges, missing: pagesMissing) { frames[key] = value }
            if !series.cells.isEmpty { frames["cells"] = series.cells }
            for (key, value) in launch { frames[key] = value }
            if !movedRects.isEmpty { frames["movedRects"] = movedRects.map { frame in frame.map { $0 as [String: Any] } } }
            if let data = try? JSONSerialization.data(withJSONObject: frames) { try? data.blockingWrite(to: index) }
        }
    }
}
#endif
