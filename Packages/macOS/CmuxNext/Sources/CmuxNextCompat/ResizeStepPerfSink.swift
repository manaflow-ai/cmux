/// Resize step kind reported to the flight recorder and motion signposts without coupling
/// `CmuxNextDesign` to `CmuxNextSignposts`.
public nonisolated enum ResizeStepPerfKind: UInt8, Sendable {
    case none
    case window
    case divider
    case spring
}

/// Performance flight recorder and motion signpost seam for `ResizeStepTimes` / `ResizeStepLog`.
@MainActor
public protocol ResizeStepPerfSink: AnyObject {
    var isRecorded: Bool { get }
    func recordTick(time: UInt64, id: UInt64, gesture: UInt32, periodMs: Double, pointerX: Double, pointerY: Double)
    func recordStep(time: UInt64, kind: ResizeStepPerfKind, id: UInt64, gesture: UInt32, inputAgeMs: Double, pointerX: Double, pointerY: Double)
    func beginStepSignpost(kind: ResizeStepPerfKind, step: UInt64, gesture: UInt32) -> Any?
    func endStepSignpost(_ token: Any)
    func gestureBegan(_ gesture: UInt32, kind: ResizeStepPerfKind, mode: String)
    func gestureEnded(_ gesture: UInt32, kind: ResizeStepPerfKind, steps: Int)
    func recordPage(time: UInt64, kind: ResizeStepPerfKind, pageID: UInt64, gesture: UInt32, width: Double, height: Double)
    func recordPhase(time: UInt64, kind: ResizeStepPerfKind, id: UInt64, gesture: UInt32, ms: Double, value: Double, label: String)
}
