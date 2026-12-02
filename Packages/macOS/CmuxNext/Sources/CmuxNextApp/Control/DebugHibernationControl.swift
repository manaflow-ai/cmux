import CmuxNextCompat
import CmuxNextControl

#if DEBUG || CMUX_BENCH_HOOKS
/// `debug.hibernation.pressure` (DEBUG builds): feeds a memory pressure level to browser tab
/// hibernation as the dispatch source would, so the fleet bench
/// (scripts/measure/tab-hibernation.sh) measures pressure without `sudo memory_pressure`.
/// It stays until the app's real level changes (only changes are handed out) or a call sends `normal`; spares ask the real level.
@MainActor
enum DebugHibernationControl {
    static func methods(_ services: AppServices) -> [ControlMethod] {
        [
            .mainActor("debug.hibernation.pressure") { [weak services] call in
                guard let raw = call.params["level"]?.stringValue, let level = MemoryPressureLevel(rawValue: raw) else {
                    return .value(.object(["error": .string("level must be normal, warning or critical")]))
                }
                guard let hibernation = services?.cache.hibernation else { return .value(.null) }
                hibernation.pressureDidChange(level)
                return .value(.object(["pressure": .string(hibernation.pressure.rawValue)]))
            },
            .mainActor("debug.workspace_prewarm") { [weak services] _ in // what each window's warm-up holds and why (workspace-prewarm-DESIGN.md)
                .value(.object(["windows": .array(services?.windows.controllers.map { $0.prewarm.report(window: $0.state.id, shown: $0.state.workspaceID) } ?? []),
                                "attached_ahead": .array(services?.cache.attachAhead.keys.map { .string($0) } ?? [])]))
            },
        ]
    }
}
#endif
