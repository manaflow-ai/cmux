import CmuxNextCompat
import CmuxNextControl
import CmuxNextDesignTokens
import CmuxNextHibernation
import CmuxNextSettings
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS
/// `debug.hibernation.pressure` (DEBUG and bench builds): sets the level the app's MemoryPressureEvents hold and read (its ``MemoryPressureOverride``), as the kernel's would be, so the fleet bench measures
/// pressure without `sudo memory_pressure`. `level` warning or critical holds until `normal` or null clears it (the kernel's again); `event` (default true) delivers it now (a clear: one kernel read), false at the next read.
@MainActor enum DebugHibernationControl {
    static func methods(_ services: AppServices) -> [ControlMethod] { [.mainActor("debug.hibernation.pressure") { [weak services] call in
        let param = call.params["level"], level = param?.stringValue.flatMap(MemoryPressureLevel.init(rawValue:)), event = call.params["event"], delivers = event?.boolValue ?? true
        guard let services, let override = services.memoryPressure.debugOverride else { return .value(.object(["error": .string("no memory pressure debug override in this build (it reads the kernel's level)")])) }
        guard level != nil || param == JSONValue.null, event == nil || event?.boolValue != nil else { return .value(.object(["error": .string("level must be normal, warning, critical or null, and event a bool")])) }
        override.inject(level == .normal ? nil : level, event: delivers); if (level ?? .normal) == .normal, delivers { services.memoryPressure.refresh() } // a clear: one read of the kernel
        // The answer is each holder's state, read from state only: no field asks allowsWarming, levelForWarming or refresh (a read would deliver what it found).
        let window = services.windows.active, name = { (level: MemoryPressureLevel?) -> JSONValue in level.map { .string($0.rawValue) } ?? .null }, count = { (value: Int) in JSONValue.number(Double(value)) }
        return .value(.object(["pressure": name(services.cache.hibernation?.pressure), "level": name(services.memoryPressure.level), "injected": name(override.injected), "reads": count(override.reads),
            "reporter_levels_sampled": services.memoryPressureReporter.map { count($0.levelsSampled) } ?? .null, "new_tab_spares": count(services.newTabSpares.spares.count), "webkit_spare": .string(services.cache.webKit.spareTab.state),
            "cef_spare_page": .string(services.cache.cef.sparePageState), "page_host_hosts": count(services.pageHostPool.hostCount), "cmd_n_reserved": window.map { JSONValue.bool($0.reservedContent.ready != nil) } ?? .null,
            "prewarm_mounts": count(WorkspacePrewarmBudget(pressure: services.memoryPressure.level ?? .normal, lowPower: LowPowerMode.system.isEnabled, physicalBytes: ProcessInfo.processInfo.physicalMemory).mounts), "workspace_hibernation": name(services.workspaceHibernation.pressure)]))
    }, .mainActor("debug.workspace_prewarm") { [weak services] _ in // what each window's warm-up holds and why (workspace-prewarm-DESIGN.md)
        .value(.object(["windows": .array(services?.windows.controllers.map { $0.prewarm.report(window: $0.state.id, shown: $0.state.workspaceID) } ?? []),
                        "attached_ahead": .array(services?.cache.attachAhead.keys.map { .string($0) } ?? [])]))
    }] }
}
#endif
