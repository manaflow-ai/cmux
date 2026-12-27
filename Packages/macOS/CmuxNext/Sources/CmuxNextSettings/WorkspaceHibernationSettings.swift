// The paths, defaults and range are generated from schemas/settings/source/workspace-hibernation.json
// (Schema/SettingsSchema+WorkspaceHibernation.generated.swift); this file only parses.
public import CmuxNextCompat
public import CmuxNextPageContract

public typealias WorkspaceFreeingRunningCommandsSetting = CmuxNextCompat.WorkspaceFreeingRunningCommandsSetting
public typealias WorkspaceHibernationSettings = CmuxNextCompat.WorkspaceHibernationSettings

nonisolated extension WorkspaceHibernationSettings {
    static func parse(_ root: JSONValue, diagnostics: inout [SettingsDiagnostic]) -> Self {
        var result = Self()
        if var reader = ConfigFieldReader(root, at: ["workspaces", "hibernation"], diagnostics: &diagnostics) {
            result.enabled = reader.bool("enabled") ?? enabledDefault
            result.idleMinutes = reader.number("idleMinutes", range: idleMinutesRange) ?? idleMinutesDefault
            result.hiddenSpaceMinutes = reader.number("hiddenSpaceMinutes", range: hiddenSpaceMinutesRange) ?? hiddenSpaceMinutesDefault
            diagnostics += reader.diagnostics
        }
        // `workspaces.freeing.*` (plans/cmux-next/sidebar-recents-and-freeing-DESIGN.md): the tier under hibernation.
        if var reader = ConfigFieldReader(root, at: ["workspaces", "freeing"], diagnostics: &diagnostics) {
            result.freeingEnabled = reader.bool("enabled") ?? freeingEnabledDefault
            result.freeingIdleMinutes = reader.number("idleMinutes", range: freeingIdleMinutesRange) ?? freeingIdleMinutesDefault
            result.freeingAgents = reader.bool("agents") ?? freeingAgentsDefault
            result.freeingRunningCommands = reader.choice("runningCommands", WorkspaceFreeingRunningCommandsSetting.self)
                ?? freeingRunningCommandsDefault
            diagnostics += reader.diagnostics
        }
        return result
    }
}
