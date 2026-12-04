#if DEBUG || CMUX_BENCH_HOOKS
import CmuxNextSettings
import CmuxNextSignposts
import Foundation

extension ControlMethod {
    /// `debug.perf` (DEBUG and bench builds): the flight recorder's answer (`PerfRecorder`): the launch's jsonl path,
    /// the ring's counts, the summary of the records kept (step times by kind, each gesture's skipped frames and busy
    /// spans, the first gesture after an activation against the rest) and the newest records, plus the Chromium resize
    /// fence counters `fences` reads (`debug.cef`'s tracker, its `fence*` fields).
    ///
    /// Params: `since_ms` (only records newer than that), `kinds` (only those in `events`: gesture, step, phase, tick,
    /// busy, mark, page), `summary_only`. Off the main thread (`nonisolated`; the report's decode runs on the
    /// global executor): it waits for the recorder's queue, never the main thread's, and reads `fences` with one
    /// main-actor call.
    public nonisolated static func debugPerf(fences: @escaping @MainActor @Sendable () -> [String: Double]) -> ControlMethod {
        .async("debug.perf") { call in
            let kinds = call.params["kinds"]?.arrayValue?.compactMap(\.stringValue)
            let data = await PerfRecorder.shared.report(sinceMilliseconds: call.params["since_ms"]?.doubleValue,
                                                        kinds: kinds.map(Set.init), summaryOnly: call.params["summary_only"]?.boolValue == true)
            guard case .object(var answer) = (try? JSONDecoder().decode(JSONValue.self, from: data)) ?? .null else { return .null }
            answer["cef_fences"] = .object(await fences().filter { $0.key.hasPrefix("fence") }.mapValues { .number($0) })
            return .object(answer)
        }.readingNoSnapshot()
    }
}
#endif
