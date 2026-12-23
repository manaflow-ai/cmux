#if os(iOS) && DEBUG
import Darwin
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
    }

    fileprivate static func touches(_ event: UIEvent) {
        guard event.type == .touches, let touches = event.allTouches else { return }
        for touch in touches where touch.phase == .ended || touch.phase == .cancelled {
            inputs.touchLifted(at: touch.timestamp)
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
              var fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        fields.merge(extra) { _, new in new }
        // The wall and media clocks as the row ends, for lining it up with a screen recording of the
        // run (`ui-video.mp4`, whose start the run logs on the wall clock).
        fields["wallEnd"] = (Date().timeIntervalSince1970 * 1000).rounded() / 1000
        fields["mediaEnd"] = (CACurrentMediaTime() * 1000).rounded() / 1000
        // The machine's load as the row ends (a simulator app reads its Mac's): a frame missed on a
        // Mac running hundreds of threads besides is read beside it.
        var load = [0.0, 0.0, 0.0]
        if getloadavg(&load, 3) == 3 { fields["hostLoad"] = (load[0] * 10).rounded() / 10 }
        fields["hostCores"] = ProcessInfo.processInfo.activeProcessorCount
        // The app's own memory as the row ends (`phys_footprint`, Activity Monitor's "Memory"), in
        // MiB: a page held past its use shows here row by row within one launch.
        var vm = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let vmResult = withUnsafeMutablePointer(to: &vm) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        if vmResult == KERN_SUCCESS { fields["appFootprintMB"] = (Double(vm.phys_footprint) / 1_048_576 * 10).rounded() / 10 }
        // On the touch log's clock: the transition began about `durationMs` before this.
        fields["writtenAt"] = (CACurrentMediaTime() * 1000).rounded() / 1000
        guard let merged = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
              let line = String(data: merged, encoding: .utf8) else { return }
        print("TABZOOM_FRAMES \(line)")
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("tabs-zoom-frames.jsonl")
        let row = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: row)
            try? handle.close()
        } else {
            try? row.write(to: url)
        }
    }
}

extension UIApplication {
    /// Swapped with `sendEvent(_:)` by `TransitionProbe.install()`: notes a lifting touch's
    /// time, then dispatches the event.
    @objc dynamic func cmuxTabsProbe_sendEvent(_ event: UIEvent) {
        MainActor.assumeIsolated { TransitionProbe.touches(event) }
        cmuxTabsProbe_sendEvent(event)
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
