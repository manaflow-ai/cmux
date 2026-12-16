#if DEBUG
import Foundation

/// The volatility bench's diagnosis switches (`CMUX_MOBILE_BENCH_KNOBS`, comma separated): each
/// leaves one part of the Workspaces page out, so a run says what that part costs per update.
/// DEBUG only; never set outside the bench.
public enum BenchKnobs {
    public static let on: Set<String> = Set(
        (ProcessInfo.processInfo.environment["CMUX_MOBILE_BENCH_KNOBS"] ?? "")
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    )
    public static func has(_ name: String) -> Bool { on.contains(name) }
}
#endif
