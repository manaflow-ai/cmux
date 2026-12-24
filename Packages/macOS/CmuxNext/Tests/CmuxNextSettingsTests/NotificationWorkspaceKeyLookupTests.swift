import CmuxNextSettings
import Testing

struct NotificationWorkspaceKeyLookupTests {
    @Test("workspaceID(forSettingsKey:machine:localMachine:) inverts settingsKey in O(1)")
    func decodesLocalRemoteAndLegacyKeys() {
        let local = "local"
        let remoteA = "ssh-alpha"
        let remoteB = "ssh-beta"

        // Local bare key
        #expect(NotificationWorkspaceKey.workspaceID(forSettingsKey: "ws-1", machine: local, localMachine: local) == "ws-1")

        // Remote qualified key round-trip
        let qualA = NotificationWorkspaceKey.settingsKey(machine: remoteA, workspace: "ws-42", localMachine: local)
        #expect(NotificationWorkspaceKey.workspaceID(forSettingsKey: qualA, machine: remoteA, localMachine: local) == "ws-42")
        #expect(NotificationWorkspaceKey.workspaceID(forSettingsKey: qualA, machine: remoteB, localMachine: local) == nil)

        // Legacy bare key on remote
        #expect(NotificationWorkspaceKey.workspaceID(forSettingsKey: "ws-legacy", machine: remoteA, localMachine: local) == "ws-legacy")

        // Malformed payload under remoteA prefix
        let prefixA = String(qualA.prefix(while: { _ in true }).split(separator: ":").dropLast().joined(separator: ":")) + ":"
        #expect(NotificationWorkspaceKey.workspaceID(forSettingsKey: prefixA + "!!!not-base64!!!", machine: remoteA, localMachine: local) == nil)
    }
}
