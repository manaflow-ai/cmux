import AppKit
import CmuxNextActions
import CmuxNextDaemonService
import CmuxNextSettings
import CmuxNextWakeups

extension AppServices: NotificationSoundHost {
    var soundPreferences: NotificationPreferences { notifications.preferences }
    func applySoundPreferences(_ sounds: NotificationSoundPreferences) { notifications.preferences.sounds = sounds }
    func writeSoundSetting(_ path: [String], _ value: CmuxNextSettings.JSONValue?, by writer: SettingWriter) async -> ActionWorkFailure? { await AppActionContext(services: self).writeSettingNow(path, value, by: writer) }
    func soundWorkspace(_ invocation: ActionInvocation) throws -> String {
        let workspace = try AppActionContext(services: self).workspace(invocation).model
        guard let daemon = machines.daemons(for: .find).first(where: { $0.store.workspace(id: workspace.id) === workspace }) else {
            throw ActionFailure.invalidTarget(RefusalStrings.noWorkspaceToActOn)
        }
        let rules = notifications.preferences.sounds.workspaces
        return NotificationWorkspaceKey.ruleKey(machine: daemon.machineID, workspace: workspace.id, localMachine: machines.local.machineID,
                                                hasRule: { rules[$0] != nil }, localHolds: { [machines] in machines.local.store.workspace(id: $0) != nil })
    }
    func soundGroup(_ invocation: ActionInvocation) throws -> NotificationSoundScope.Group { try AppActionContext(services: self).soundGroup(invocation) }
    func soundGroups(ofWorkspace id: String) -> [NotificationSoundScope.Group] { AppActionContext(services: self).soundGroups(ofWorkspace: id) }
    var soundAgentKinds: [String] { AppActionContext(services: self).soundAgentKinds }
    var soundAnchorWindow: NSWindow? { windows.active?.window }
    var soundWork: BackgroundWork { work }
    func soundRefusal(_ error: any Error) -> String { RefusalStrings.describe(error) }
}
