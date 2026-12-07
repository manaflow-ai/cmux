import AppKit

// The New Cloud Workspace creation state in a window (cx-lu8f).
extension WindowController {
    /// What the creation observation re-runs on: the shown creation, and
    /// whether its workspace is mirrored (then the window shows it).
    static func creationKey(_ state: WindowState, _ cloud: CloudService, _ machines: MachineRegistry) -> String {
        guard let id = state.cloudCreation else { return "" }
        guard let creation = cloud.creations.creation(id) else { return "gone" }
        let mirrored = creation.workspaceID.map { machines.workspace(id: $0) != nil } ?? false
        return "\(id):\(mirrored)"
    }

    /// Selects the mirrored workspace once a Cloud creation finishes; false when there is nothing to show.
    func showCreation() -> Bool {
        guard let id = state.cloudCreation else { return false }
        guard let creation = services.cloud.creations.creation(id) else {
            state.cloudCreation = nil
            return false
        }
        if let opened = creation.workspaceID, services.machines.workspace(id: opened) != nil {
            state.cloudCreation = nil
            if state.workspaceID != opened { services.windows.select(opened, in: state) }
            return false
        }
        state.cloudCreation = nil
        return false
    }
}
