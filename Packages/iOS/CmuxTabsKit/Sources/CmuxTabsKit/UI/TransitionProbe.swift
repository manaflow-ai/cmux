#if os(iOS) && DEBUG
import Darwin
import Metal
import ObjectiveC
import QuartzCore
import UIKit

/// The transition logs' clock inputs (`CMUX_TABS_FRAME_LOG=1`, DEBUG): when the last touch lifted
/// (read before the app dispatches it, so a button's action already sees it), and the main
/// thread's run-loop turns (a turn longer than a frame inside a transition is a frame the main
/// thread could not make). `TransitionInputs` holds the data; this installs the two observers.
@MainActor
enum TransitionProbe {
    private(set) static var inputs = TransitionInputs()
    private static var installed = false
    private static var turnStart: Double?

    /// Installs the touch and run-loop observers once.
    static func install() {
        guard !installed else { return }
        installed = true
        if let original = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.sendEvent(_:))),
           let probed = class_getInstanceMethod(UIApplication.self, #selector(UIApplication.cmuxTabsProbe_sendEvent(_:))) {
            method_exchangeImplementations(original, probed)
        }
        // A turn: from the run loop waking (or starting its next pass) to its going to sleep (or
        // its next pass), after Core Animation's commit (which runs before waiting, order 2,000,000).
        let activities: CFRunLoopActivity = [.afterWaiting, .beforeTimers, .beforeWaiting, .exit]
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities.rawValue, true, Int(Int32.max)) { _, activity in
            let now = CACurrentMediaTime()
            MainActor.assumeIsolated { TransitionProbe.runLoop(activity, at: now) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        // An uncaught exception's name and reason, for a bench whose app crashed: the crash
        // report keeps the throw's stack but not its reason (`Documents/tabs-exception.txt`). An
        // earlier launch's goes first.
        if let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(exceptionFile))
        }
        NSSetUncaughtExceptionHandler { exception in
            let text = "\(exception.name.rawValue): \(exception.reason ?? "")\n"
                + exception.callStackSymbols.prefix(24).joined(separator: "\n") + "\n"
            guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            try? Data(text.utf8).write(to: dir.appendingPathComponent(TransitionProbe.exceptionFile))
        }
    }

    /// Where the uncaught exception handler writes, beside the frame log.
    nonisolated static let exceptionFile = "tabs-exception.txt"

    fileprivate static func touches(_ event: UIEvent) {
        guard event.type == .touches, let touches = event.allTouches else { return }
        for touch in touches where touch.phase == .ended || touch.phase == .cancelled {
            inputs.touchLifted(at: touch.timestamp)
        }
    }

    /// Where the zoom was (`TabZoomDriver`'s phase and target) when a touch came: the touch log's.
    static var zoomPhase = ""

    /// After dispatch: each touch that went down or lifted, with the view it was given (the window's
    /// hit test) and the zoom's phase, one line each in `Documents/tabs-touches.jsonl`. The bench
    /// reads them to tell a tap the grid took from one a page under it took. `arrived`: when the
    /// event reached the app (`t` is the touch's own time), and `dispatchMs` the dispatch's length.
    fileprivate static func dispatched(_ event: UIEvent, arrived: Double) {
        guard event.type == .touches, let touches = event.allTouches else { return }
        for touch in touches where touch.phase == .began || touch.phase == .ended {
            var chain: [String] = []
            var view = touch.view
            while let v = view, chain.count < 8 {
                chain.append(String(describing: type(of: v)))
                view = v.superview
            }
            let point = touch.location(in: touch.window)
            let row: [String: Any] = ["touch": touch.phase == .began ? "down" : "up", "t": (touch.timestamp * 1000).rounded() / 1000,
                                      "arrived": (arrived * 1000).rounded() / 1000,
                                      "dispatchMs": ((CACurrentMediaTime() - arrived) * 10000).rounded() / 10,
                                      "x": Int(point.x), "y": Int(point.y), "view": chain, "zoom": zoomPhase,
                                      "recognizers": (touch.gestureRecognizers ?? []).filter { $0.state != .possible && $0.state != .failed }
                                          .map { String(describing: type(of: $0)) }]
            append(row, to: "tabs-touches.jsonl")
        }
    }

    private static func append(_ row: [String: Any], to name: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
              let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent(name)
        let bytes = data + Data("\n".utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: bytes)
            try? handle.close()
        } else {
            try? bytes.write(to: url)
        }
    }

    private static func runLoop(_ activity: CFRunLoopActivity, at now: Double) {
        switch activity {
        case .afterWaiting:
            turnStart = now
        case .beforeTimers:
            if let start = turnStart { inputs.turn(from: start, to: now) }
            turnStart = now
        case .beforeWaiting, .exit:
            if let start = turnStart { inputs.turn(from: start, to: now) }
            turnStart = nil
        default:
            break
        }
    }

    /// The input of a transition starting now: the touch that lifted last, unclaimed.
    static func claimInput() -> Double? { inputs.claim(now: CACurrentMediaTime()) }

    /// Long turns (seconds) between `from` and now, each longer than `frame`.
    static func longTurns(from: Double, frame: Double) -> [Double] {
        inputs.longTurns(from: from, to: CACurrentMediaTime(), over: frame)
    }

    /// Appends one summary line to `Documents/tabs-zoom-frames.jsonl` and stdout.
    static func write(_ summary: ZoomFrameLog.Summary, extra: [String: Any] = [:]) {
        guard let data = try? JSONEncoder().encode(summary),
              var row = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        row.merge(extra) { _, new in new }
        // The wall clock as the row ends, for lining it up with a screen recording of the run
        // (`ui-video.mp4`, whose start the run logs on the same clock).
        row["wallEnd"] = (Date().timeIntervalSince1970 * 1000).rounded() / 1000
        row["mediaEnd"] = (CACurrentMediaTime() * 1000).rounded() / 1000
        // The machine's load as the row ends (a simulator app reads its Mac's): a frame missed on a
        // Mac running hundreds of threads besides is read beside it.
        var load = [0.0, 0.0, 0.0]
        if getloadavg(&load, 3) == 3 { row["hostLoad"] = (load[0] * 10).rounded() / 10 }
        row["hostCores"] = ProcessInfo.processInfo.activeProcessorCount
        // On the touch log's clock: the transition began about `durationMs` before this.
        row["writtenAt"] = (CACurrentMediaTime() * 1000).rounded() / 1000
        guard let merged = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
              let line = String(data: merged, encoding: .utf8) else { return }
        print("TABZOOM_FRAMES \(line)")
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("tabs-zoom-frames.jsonl")
        let bytes = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: bytes)
            try? handle.close()
        } else {
            try? bytes.write(to: url)
        }
    }
}

extension UIApplication {
    /// Swapped with `sendEvent(_:)` by `TransitionProbe.install()`: notes a lifting touch's
    /// time, then dispatches the event.
    @objc dynamic func cmuxTabsProbe_sendEvent(_ event: UIEvent) {
        let arrived = CACurrentMediaTime()
        MainActor.assumeIsolated { TransitionProbe.touches(event) }
        cmuxTabsProbe_sendEvent(event)
        MainActor.assumeIsolated { TransitionProbe.dispatched(event, arrived: arrived) }
    }
}

/// The display's frames, counted off the main thread: a display link on a thread of its own, so
/// a frame the render server showed is counted even while the main thread is busy (a zoom on the
/// render server, `PageStage`, moves on every one of them). Each tick keeps its vsync and the time
/// its frame is shown.
final class RenderFrameClock: NSObject, @unchecked Sendable {
    struct Tick: Sendable {
        var vsync: Double
        var target: Double
    }

    private let lock = NSLock()
    private var ticks: [Tick] = []
    private var thread: Thread?
    private var link: CADisplayLink?
    private var stopped = false
    /// Runs on the clock's thread at each tick (`PresentProbe`), set before `start`.
    var onTick: (@Sendable () -> Void)?

    func start() {
        let t = Thread { [weak self] in
            guard let self else { return }
            let l = CADisplayLink(target: self, selector: #selector(self.tick(_:)))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            l.add(to: .current, forMode: .common)
            self.lock.lock()
            self.link = l
            let done = self.stopped
            self.lock.unlock()
            if done { l.invalidate(); return }
            while true {
                self.lock.lock()
                let done = self.stopped
                self.lock.unlock()
                if done { break }
                _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
            }
            l.invalidate()
        }
        t.qualityOfService = .userInteractive
        t.name = "tabs.render-frame-clock"
        thread = t
        t.start()
    }

    @objc private func tick(_ link: CADisplayLink) {
        lock.lock()
        if ticks.count < 2048 { ticks.append(Tick(vsync: link.timestamp, target: link.targetTimestamp)) }
        lock.unlock()
        onTick?()
    }

    /// Stops the clock and returns its ticks.
    func stop() -> [Tick] {
        lock.lock()
        stopped = true
        let out = ticks
        lock.unlock()
        return out
    }

    func cancel() { _ = stop() }
}

/// The render server's own frames, for a bench (`CMUX_TABS_PRESENT_PROBE=1`). A one-point Metal layer
/// in the window's bottom-left corner presents a drawable on each tick of a clock of its own while a
/// zoom runs. A drawable is shown only in a frame the render server composites, so the times they
/// are shown are the display's frames, and a frame the render server dropped shows as a gap: the
/// vsyncs `RenderFrameClock` counts cannot show it. The corner is outside the display's rounded
/// mask. The layer changes the screen on every frame of a zoom, so a run with it says nothing from
/// its screen recording.
final class PresentProbe: @unchecked Sendable {
    static let enabled = ProcessInfo.processInfo.environment["CMUX_TABS_PRESENT_PROBE"] == "1"
    @MainActor private static var installed: PresentProbe?

    private let layer: CAMetalLayer
    private let queue: MTLCommandQueue
    private let lock = NSLock()
    private var shown: [Double] = []
    private var unstamped = 0
    private var clock: RenderFrameClock?

    private init(layer: CAMetalLayer, queue: MTLCommandQueue) {
        self.layer = layer
        self.queue = queue
    }

    /// The probe, its layer added to `window` once; nil unless the bench asked for it.
    @MainActor static func probe(in window: UIWindow?) -> PresentProbe? {
        guard enabled else { return nil }
        if let installed { return installed }
        guard let window, let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return nil }
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.contentsScale = 1
        layer.drawableSize = CGSize(width: 1, height: 1)
        layer.frame = CGRect(x: 0, y: window.bounds.height - 1, width: 1, height: 1)
        layer.zPosition = 10_000
        window.layer.addSublayer(layer)
        let probe = PresentProbe(layer: layer, queue: queue)
        installed = probe
        return probe
    }

    /// Presents a drawable on every display frame until `stop`.
    func start() {
        lock.lock()
        shown = []
        unstamped = 0
        lock.unlock()
        let c = RenderFrameClock()
        c.onTick = { [weak self] in self?.present() }
        c.start()
        clock = c
    }

    private func present() {
        guard let drawable = layer.nextDrawable(), let buffer = queue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        buffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
        drawable.addPresentedHandler { [weak self] d in
            let at = d.presentedTime
            let now = CACurrentMediaTime()
            guard let self else { return }
            self.lock.lock()
            if self.shown.count < 4096 {
                if at > 0 { self.shown.append(at) } else { self.shown.append(now); self.unstamped += 1 }
            }
            self.lock.unlock()
        }
        buffer.present(drawable)
        buffer.commit()
    }

    /// Stops presenting; the times its drawables were shown (sorted), and how many of them had no
    /// presentation time and carry the handler's instead.
    func stop() -> (shown: [Double], unstamped: Int) {
        clock?.cancel()
        clock = nil
        lock.lock()
        defer { lock.unlock() }
        return (shown.sorted(), unstamped)
    }
}

/// Frame times of a grid reflow after a close (a card's ✕ or a swipe), on its own display link:
/// from the close's input, through the first frame the grid moves in, to the reflow's end.
@MainActor
final class GridReflowLog: NSObject {
    static let shared = GridReflowLog()
    override private init() { super.init() }
    private var log = ZoomFrameLog()
    private var link: CADisplayLink?
    private var settleAt: Double?
    private var nominal = 1.0 / 60
    private var maxFPS = 0
    private var pendingMove = false

    /// A close started (`kind`: `close` or `swipeClose`); its input is the touch that lifted.
    func begin(kind: String) {
        guard TabZoomDriver.logsFrames else { return }
        if log.isRunning { finish(phase: "aborted") }
        log.begin(at: CACurrentMediaTime(), toOverview: true, kind: kind, input: TransitionProbe.claimInput())
        settleAt = nil
        pendingMove = false
        let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    /// The grid starts to move now (the reflow's first frame, or the swiped card's flight); it
    /// settles `duration` seconds later.
    func moving(for duration: Double) {
        guard log.isRunning else { return }
        if settleAt == nil { pendingMove = true }
        settleAt = max(settleAt ?? 0, CACurrentMediaTime() + duration)
    }

    @objc private func tick(_ link: CADisplayLink) {
        let frame = link.targetTimestamp - link.timestamp
        nominal = frame
        maxFPS = Int((1 / max(0.001, frame)).rounded())
        log.frame(at: link.targetTimestamp, nominal: frame)
        if pendingMove {
            log.moved()
            pendingMove = false
        }
        if let settleAt, link.targetTimestamp >= settleAt { finish(phase: "grid") }
        // A close that never moved anything (refused, or no card to reflow) ends after 2 s.
        else if settleAt == nil, link.targetTimestamp - log.windowStart > 2 { finish(phase: "aborted") }
    }

    private func finish(phase: String) {
        link?.invalidate()
        link = nil
        let turns = TransitionProbe.longTurns(from: log.windowStart, frame: nominal)
        if let summary = log.end(maxFPS: maxFPS, longTurns: turns, endPhase: phase) { TransitionProbe.write(summary) }
    }
}
#endif
