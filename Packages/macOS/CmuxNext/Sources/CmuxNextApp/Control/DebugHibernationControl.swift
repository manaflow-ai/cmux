import CmuxNextCompat
import CmuxNextControl
import CmuxNextSettings

#if DEBUG || CMUX_BENCH_HOOKS
/// `debug.hibernation.pressure` (DEBUG and bench builds): sets the level every holder reads (the app's ``MemoryPressureOverride``), as the kernel's would be, so the fleet bench measures pressure
/// without `sudo memory_pressure`. `level` warning or critical holds until `normal` or null clears it (the kernel's again); `event` (default true) delivers it now (a clear: one kernel read), false at the next read. Answers each holder's state, reading nothing (prewarm_mounts null where its budget would read).
@MainActor enum DebugHibernationControl {
    static func methods(_ services: AppServices) -> [ControlMethod] {
        [
            .mainActor("debug.hibernation.pressure") { [weak services] call in
                let param = call.params["level"], level = param?.stringValue.flatMap(MemoryPressureLevel.init(rawValue:)), event = call.params["event"]?.boolValue != false
                guard let services, level != nil || param == JSONValue.null, let override = services.memoryPressure.debugOverride else { return .value(.object(["error": .string("level must be normal, warning, critical or null")])) }
                override.inject(level == .normal ? nil : level, event: event); if (level ?? .normal) == .normal, event { services.memoryPressure.refresh() } // a clear: one read of the kernel
                let window = services.windows.active, quiet = services.memoryPressure.level.map { $0 == .normal || $0 == override.injected } == true, name = { (level: MemoryPressureLevel?) -> JSONValue in level.map { .string($0.rawValue) } ?? .null }, count = { (value: Int) in JSONValue.number(Double(value)) }
                return .value(.object(["pressure": name(services.cache.hibernation?.pressure), "level": name(services.memoryPressure.level), "injected": name(override.injected), "reads": count(override.reads),
                    "reporter_levels_sampled": services.memoryPressureReporter.map { count($0.levelsSampled) } ?? .null, "new_tab_spares": count(services.newTabSpares.spares.count), "webkit_spare": .string(services.cache.webKit.spareTab.state),
                    "cef_spare_page": .string(services.cache.cef.sparePageState), "page_host_hosts": count(services.pageHostPool.hostCount), "cmd_n_reserved": .bool(window?.reservedContent.ready != nil),
                    "prewarm_mounts": window.flatMap { quiet ? count($0.prewarm.budget.mounts) : nil } ?? .null, "workspace_hibernation": name(services.workspaceHibernation.pressure)]))
            },
        ]
    }
}
#endif
