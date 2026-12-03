import CmuxNextCompat
public import CmuxNextSettings

/// `children.launches`: the child processes this app started, by what they run (`cmux cloud api`), since launch or
/// the last `{"reset": true}` (``ChildLaunches``). Release too, counts only (`reset` the one write): two reads 10 s apart are a
/// NIGHTLY's idle spawn count; scripts/cmux-next/perf-gate.py's `idle` scenario gates `cmux cloud api` at 0.
public struct ChildLaunchesControl {
    public init() {}

    public static let methodName = "children.launches"

    public static func method() -> ControlMethod {
        .async(methodName) { call in
            .object(ChildLaunches.shared.snapshot(reset: call.params["reset"]?.boolValue == true).mapValues { .number(Double($0)) })
        }
    }
}
