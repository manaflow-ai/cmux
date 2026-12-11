#if DEBUG || CMUX_BENCH_HOOKS
import Foundation

/// How a ``PerfEvent`` reads in the jsonl and in `debug.perf`: one object per record, `t` (uptime ns) and `k` (its
/// kind) first, then its fields by name. cmuxterm-hq `tools/perf-recorder/perf_pull.py` reads these names.
///
/// | k | fields |
/// | --- | --- |
/// | gesture | `g`, `sk`, `first` (0/1), `since_act_ms` (-1: none), `act_after_ms` (the activation came that long after the first step; 0: before it), `mode`; an end: `end`=1, `steps` |
/// | step | `step`, `g`, `sk`, `input_ms` (the pointer event's age, -1: unknown), `x`, `y` |
/// | phase | `step`, `g`, `sk`, `p` (the phase), `ms`, `v` (the phase's value) |
/// | tick | `g`, `cb` (uptime ns the tick ran), `period_ms`, `x`, `y` |
/// | busy | `g`, `ms`, `stage`, `display_ms`, `event_ms`, `wake_ms`, `stepped` (0/1) |
/// | mark | `m`, `win` |
/// | page | `page`, `w`, `h`, `g` |
nonisolated struct PerfLine: Sendable {
    /// The `k` of a kind.
    static func kindName(_ kind: PerfEvent.Kind) -> String {
        switch kind {
        case .gesture: "gesture"
        case .step: "step"
        case .phase: "phase"
        case .tick: "tick"
        case .busy: "busy"
        case .mark: "mark"
        case .page: "page"
        }
    }

    /// The record's fields, in order (labels resolved).
    static func fields(_ event: PerfEvent, labels: [String]) -> [(String, Any)] {
        let label = Int(event.name) < labels.count ? labels[Int(event.name)] : ""
        let g = Int(event.gesture)
        switch event.kind {
        case .gesture:
            if event.flags & PerfEvent.gestureEnded != 0 {
                return [("g", g), ("sk", event.stepKind.label), ("end", 1), ("steps", Int(event.a))]
            }
            return [("g", g), ("sk", event.stepKind.label), ("first", event.flags & PerfEvent.firstSinceActivation != 0 ? 1 : 0),
                    ("since_act_ms", round3(event.a)), ("act_after_ms", round3(event.b)), ("mode", label)]
        case .step:
            return [("step", Int(event.id)), ("g", g), ("sk", event.stepKind.label), ("input_ms", round3(event.a)),
                    ("x", round3(event.b)), ("y", round3(event.c))]
        case .phase:
            return [("step", Int(event.id)), ("g", g), ("sk", event.stepKind.label), ("p", label), ("ms", round3(event.a)),
                    ("v", round3(event.b))]
        case .tick:
            // Six decimals: a reader's frame grid from a rounded period would drift a frame over a long gesture.
            return [("g", g), ("cb", event.id), ("period_ms", round6(event.a)), ("x", round3(event.b)), ("y", round3(event.c))]
        case .busy:
            return [("g", g), ("ms", round3(event.a)), ("stage", label), ("display_ms", round3(event.b)),
                    ("event_ms", round3(event.c)), ("wake_ms", round3(event.d)),
                    ("stepped", event.flags & PerfEvent.stepped != 0 ? 1 : 0)]
        case .mark:
            return [("m", label), ("win", Int(event.id))]
        case .page:
            return [("page", Int(event.id)), ("w", round3(event.a)), ("h", round3(event.b)), ("g", g)]
        }
    }

    /// Appends the record's jsonl text (no newline) to `text`.
    static func append(_ event: PerfEvent, labels: [String], to text: inout String) {
        text += "{\"t\":\(event.time),\"k\":\"\(kindName(event.kind))\""
        for (key, value) in fields(event, labels: labels) {
            text += ",\"\(key)\":"
            if let string = value as? String {
                text += quoted(string)
            } else {
                text += "\(value)"
            }
        }
        text += "}"
    }

    /// The record as a `debug.perf` object, with `ago_ms` (how long before the answer it was taken).
    static func object(_ event: PerfEvent, labels: [String], now: UInt64) -> [String: Any] {
        var object: [String: Any] = ["t": event.time, "k": kindName(event.kind),
                                     "ago_ms": round3(Double(now &- min(now, event.time)) / 1_000_000)]
        for (key, value) in fields(event, labels: labels) { object[key] = value }
        return object
    }

    /// A JSON string literal of `string`.
    static func quoted(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    /// Three decimals, so the file stays small and a NaN or infinity never reaches JSON.
    static func round3(_ value: Double) -> Double {
        guard value.isFinite else { return -1 }
        return (value * 1_000).rounded() / 1_000
    }

    /// Six decimals (a display period: 16.666667 ms), a NaN or infinity as -1.
    static func round6(_ value: Double) -> Double {
        guard value.isFinite else { return -1 }
        return (value * 1_000_000).rounded() / 1_000_000
    }
}
#endif
