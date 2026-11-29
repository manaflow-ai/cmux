import AppKit
import Darwin
import Foundation

/// MEASUREMENT BRANCH ONLY (feat-cmux-next-step-cost-bench, never merged): what a gesture's first step (#0) and the
/// wait before it pay that later steps do not, on the live-resize log (``ResizeStepLog``).
///
/// - `cpu_probe` at each step's begin: a fixed integer loop's time (`ms`) and the core the main thread ran it on
///   (`cpu=`): the same loop slower after an idle says the core's clock or a core switch, not the app's work.
/// - `live_start` at the window's live-resize start (`LayoutRootView.viewWillStartLiveResize`): the age of the event
///   that started it (`ms`, from its `NSEvent.timestamp`) and its type; `live_start.<view>` the time a view's start
///   took (`LayoutRootView`, `CEFHostView`, summed per class); `since_live_start` at the next step's begin: from the
///   live-resize start to that step.
@MainActor
public enum StepStartProbe {
    private static var liveStartAt: UInt64?
    private static var startCosts: [String: Double] = [:]

    static func stepBegan(_ kind: ResizeStepTimes.StepKind) {
        guard ResizeStepLog.isStreaming else { return }
        var cpu: Int = 0
        _ = pthread_cpu_number_np(&cpu)
        let begun = DispatchTime.now().uptimeNanoseconds
        var x: UInt64 = 0x9E37_79B9_7F4A_7C15
        for i in 0..<20_000 { x = (x ^ UInt64(i)) &* 0x0000_0100_0000_01B3; x ^= x >> 29 }
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- begun) / 1_000_000
        var after: Int = 0
        _ = pthread_cpu_number_np(&after)
        ResizeStepLog.write(kind, "cpu_probe", ms, detail: " cpu=\(cpu) cpu_after=\(after) x=\(x & 0xf)")
        if let start = liveStartAt {
            liveStartAt = nil
            ResizeStepLog.write(kind, "since_live_start", Double(begun &- start) / 1_000_000)
            for (name, cost) in startCosts.sorted(by: { $0.key < $1.key }) { ResizeStepLog.write(kind, "live_start.\(name)", cost) }
            startCosts = [:]
        }
    }

    /// The window's live resize starts (the layout root's `viewWillStartLiveResize`, before its own work).
    public static func liveResizeStarting() {
        guard ResizeStepLog.isStreaming else { return }
        liveStartAt = DispatchTime.now().uptimeNanoseconds
        startCosts = [:]
        let event = NSApp.currentEvent
        let age = event.map { (ProcessInfo.processInfo.systemUptime - $0.timestamp) * 1_000 } ?? -1
        ResizeStepLog.write(.window, "live_start", age, detail: " event=\(event.map { String($0.type.rawValue) } ?? "none") buttons=\(NSEvent.pressedMouseButtons)")
    }

    /// A view's own live-resize start took `ms` (summed per name until the next step).
    public static func startCost(_ name: String, since start: UInt64) {
        guard ResizeStepLog.isStreaming else { return }
        startCosts[name, default: 0] += Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
    }
}
