#if DEBUG || CMUX_BENCH_HOOKS
import Foundation

/// The `debug.perf` summary of a window of records (``PerfStore``): step times by kind, each gesture with its skipped
/// frames (``PerfSkippedFrames``), the busy spans, and the first gesture after an activation against the rest. The full
/// analysis of a jsonl (every gesture of a launch, per-gesture tables) is cmuxterm-hq `tools/perf-recorder/perf_pull.py`,
/// which reads the same records the same way.
nonisolated struct PerfSummary {
    /// One step: its kind, gesture, start, its pointer event's age, its parts and when it reached the screen.
    struct Step {
        var kind: PerfStepKind
        var gesture: UInt32
        var start: UInt64
        var inputMilliseconds: Double
        var phases: [String: Double] = [:]
        /// When its transaction committed (`step_ca_commit`, else `step_commit`), and when its resize fence let go.
        var commitAt: UInt64?
        var fenceReleasedAt: UInt64?
        var fenceExpired = false

        /// The step's time to its commit: `step_ca_commit`, else `step_commit`, else `step_cut`.
        var total: Double? { phases["step_ca_commit"] ?? phases["step_commit"] ?? phases["step_cut"] }
    }

    struct Gesture {
        var id: UInt32
        var kind: PerfStepKind
        var first: Bool
        var sinceActivation: Double
        /// When the activation came during the gesture: ms after its first step (0: before it).
        var activatedAfter: Double = 0
        var mode: String
        var start: UInt64
        var end: UInt64?
    }

    private var steps: [UInt64: Step] = [:]
    private var gestures: [UInt32: Gesture] = [:]
    private var ticks: [UInt32: [PerfEvent]] = [:]
    private var busy: [(event: PerfEvent, stage: String)] = []
    private var marks = 0
    private var pages = 0
    private let now: UInt64

    init(events: [PerfEvent], labels: [String], now: UInt64) {
        self.now = now
        func label(_ event: PerfEvent) -> String { Int(event.name) < labels.count ? labels[Int(event.name)] : "" }
        for event in events {
            switch event.kind {
            case .gesture:
                if event.flags & PerfEvent.gestureEnded != 0 {
                    gestures[event.gesture]?.end = event.time
                } else {
                    // A gesture's last begin record wins: one written again when its activation came late.
                    gestures[event.gesture] = Gesture(id: event.gesture, kind: event.stepKind,
                                                      first: event.flags & PerfEvent.firstSinceActivation != 0,
                                                      sinceActivation: event.a, activatedAfter: event.b, mode: label(event),
                                                      start: event.time)
                }
            case .step:
                steps[event.id] = Step(kind: event.stepKind, gesture: event.gesture, start: event.time, inputMilliseconds: event.a)
            case .phase:
                guard var step = steps[event.id] else { continue }
                let phase = label(event)
                step.phases[phase, default: 0] += event.a
                switch phase {
                case "step_ca_commit": step.commitAt = event.time
                case "step_commit", "step_cut": if step.commitAt == nil { step.commitAt = event.time }
                case "fence_released":
                    step.fenceReleasedAt = event.time
                    if event.b > 0 { step.fenceExpired = true }
                default: break
                }
                steps[event.id] = step
            case .tick:
                ticks[event.gesture, default: []].append(event)
            case .busy:
                busy.append((event, label(event)))
            case .mark:
                marks += 1
            case .page:
                pages += 1
            }
        }
    }

    func json() -> [String: Any] {
        let all = Array(steps.values)
        var byKind: [String: Any] = [:]
        for kind in PerfStepKind.allCases where kind != .none {
            let totals = all.filter { $0.kind == kind }.compactMap(\.total)
            if !totals.isEmpty { byKind[kind.label] = Self.stats(totals) }
        }
        let rows = gestures.values.sorted { $0.start < $1.start }.map(gestureRow)
        let first = rows.filter { ($0["first"] as? Bool) == true }
        let rest = rows.filter { ($0["first"] as? Bool) != true }
        return ["steps": byKind, "gestures": rows, "busy": busyJSON(), "marks": marks, "page_resizes": pages,
                "first_vs_rest": ["first": compare(first), "rest": compare(rest)]]
    }

    private func gestureRow(_ gesture: Gesture) -> [String: Any] {
        let mine = steps.values.filter { $0.gesture == gesture.id }.sorted { $0.start < $1.start }
        let totals = mine.compactMap(\.total)
        let end = gesture.end ?? (mine.last?.commitAt ?? gesture.start)
        let spans = busy.filter { $0.event.time >= gesture.start && $0.event.time <= end }
        // A spring does not follow the pointer: a mouse moved during a split would read as skipped frames.
        let skipped = PerfSkippedFrames(ticks: gesture.kind == .spring ? [] : ticks[gesture.id] ?? [], steps: mine)
        var phases: [String: Double] = [:]
        for step in mine { for (name, ms) in step.phases { phases[name, default: 0] += ms } }
        var row: [String: Any] = [
            "g": Int(gesture.id), "kind": gesture.kind.label, "first": gesture.first, "mode": gesture.mode,
            "since_activation_ms": PerfLine.round3(gesture.sinceActivation),
            "activated_after_ms": PerfLine.round3(gesture.activatedAfter),
            "ago_ms": PerfLine.round3(Double(now &- min(now, gesture.start)) / 1_000_000),
            "steps": mine.count, "fences_expired": mine.filter(\.fenceExpired).count,
            "busy_over_8ms": spans.count, "busy_max_ms": PerfLine.round3(spans.map(\.event.a).max() ?? 0),
            "first_step_ms": PerfLine.round3(mine.first?.total ?? 0),
            "phase_mean_ms": phases.mapValues { PerfLine.round3($0 / Double(max(1, mine.count))) },
        ]
        if !totals.isEmpty { row["step_ms"] = Self.stats(totals) }
        let inputs = mine.map(\.inputMilliseconds).filter { $0 >= 0 }
        if !inputs.isEmpty { row["input_ms"] = Self.stats(inputs) }
        row["frames"] = skipped.json()
        return row
    }

    /// The gestures of one side of the comparison, pooled: step times and the parts of a step, skipped frames, busy.
    private func compare(_ rows: [[String: Any]]) -> [String: Any] {
        let ids = Set(rows.compactMap { ($0["g"] as? Int).map { UInt32(truncatingIfNeeded: $0) } })
        let mine = steps.values.filter { ids.contains($0.gesture) }
        var phases: [String: [Double]] = [:]
        for step in mine { for (name, ms) in step.phases { phases[name, default: []].append(ms) } }
        let frames = rows.compactMap { $0["frames"] as? [String: Any] }
        let pointer = frames.compactMap { $0["pointer_frames"] as? Int }.reduce(0, +)
        let skipped = frames.compactMap { $0["skipped"] as? Int }.reduce(0, +)
        var out: [String: Any] = [
            "gestures": rows.count, "steps": mine.count, "pointer_frames": pointer, "skipped": skipped,
            "skipped_per_1000": pointer > 0 ? PerfLine.round3(1_000 * Double(skipped) / Double(pointer)) as Any : NSNull(),
            "busy_over_8ms": rows.compactMap { $0["busy_over_8ms"] as? Int }.reduce(0, +),
            "fences_expired": mine.filter(\.fenceExpired).count,
            "phases": phases.mapValues(Self.stats),
        ]
        let totals = mine.compactMap(\.total)
        if !totals.isEmpty { out["step_ms"] = Self.stats(totals) }
        return out
    }

    private func busyJSON() -> [String: Any] {
        var byStage: [String: [Double]] = [:]
        for span in busy { byStage[span.stage, default: []].append(span.event.a) }
        let top = busy.sorted { $0.event.a > $1.event.a }.prefix(10).map { span -> [String: Any] in
            ["ms": PerfLine.round3(span.event.a), "stage": span.stage, "g": Int(span.event.gesture),
             "stepped": span.event.flags & PerfEvent.stepped != 0,
             "ago_ms": PerfLine.round3(Double(now &- min(now, span.event.time)) / 1_000_000)]
        }
        let all = busy.map(\.event.a)
        return ["count": busy.count, "over_16ms": all.filter { $0 > 16 }.count, "over_50ms": all.filter { $0 > 50 }.count,
                "max_ms": PerfLine.round3(all.max() ?? 0), "by_stage": byStage.mapValues(Self.stats), "top": Array(top)]
    }

    /// count, p50, p95, max (the step log's percentile: the value at index (n-1)p of the sorted list).
    static func stats(_ values: [Double]) -> [String: Any] {
        let sorted = values.sorted()
        func pct(_ p: Double) -> Double { sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))] }
        return ["n": sorted.count, "p50": PerfLine.round3(pct(0.5)), "p95": PerfLine.round3(pct(0.95)),
                "max": PerfLine.round3(sorted.last ?? 0)]
    }
}
#endif
