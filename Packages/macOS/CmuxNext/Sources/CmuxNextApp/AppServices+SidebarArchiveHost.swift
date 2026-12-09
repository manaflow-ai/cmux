import CmuxNextActions
import CmuxNextDaemonService
import CmuxNextSidebar
import CmuxNextSidebarActions

extension AppServices: SidebarArchiveHost {
    func archiveWorkspace(_ invocation: ActionInvocation) throws -> String { try AppActionContext(services: self).workspace(invocation).model.id }
    func archiveRows(_ invocation: ActionInvocation, closedBy close: ActionID?) throws -> [String] { let context = AppActionContext(services: self); return try close.map { try WorkspaceBulkClose.plan($0, invocation, context).0.filter { !$0.0.pinned }.map(\.0.id) } ?? WindowMembershipHandlers.rowTargets(invocation, context).map(\.id) }
    func archiveGroupID(_ invocation: ActionInvocation) throws -> String { try AppActionContext(services: self).group(invocation).id.rawValue }
    func archiveItem(workspace id: String) -> String? { sidebarDoc.item(workspace: id) }
    func archiveRefusal(_ error: any Error) -> String { RefusalStrings.describe(error) }
    var archiveDocument: SidebarDocStore? { sidebarDoc.store }
    var archiveSections: [SidebarSection]? { windows.controllers.isEmpty ? nil : windows.controllers.flatMap(\.sidebar.model.sections) }
    func archiveOpen(_ entry: SidebarArchivedEntry) { guard let window = windows.active ?? windows.controllers.first else { return }; if entry.kind == .workspace { SidebarNavigation.activate(.workspace(WorkspaceID(entry.id)), in: window, self) } else { window.sidebar.activateLayoutItem(LayoutItemID(entry.id)) } }
    func archiveDelete(_ entry: SidebarArchivedEntry) -> String? {
        if entry.kind == .workspace, let spaces = machines.cloudSpace, let machine = spaces.owned(by: entry.id) { return deleteCloudMachine(machine, of: entry, in: spaces) }
        return registry.reportingRefusal { _ = entry.kind == .workspace ? self.registry.perform("closeWorkspace", invocation: ActionInvocation(closingRow: entry.id)) : self.registry.perform("sidebar.item.remove", invocation: ActionInvocation(target: ActionTargetRef(kind: .sidebarItem, id: entry.id))) } }

    /// The archived workspace that owns a Cloud Space machine: Delete asks first, then deletes the machine and the row.
    private func deleteCloudMachine(_ machine: CloudSpaceMachine, of entry: SidebarArchivedEntry, in spaces: CloudSpaceMachines) -> String? {
        let window = windows.active?.window, item = archiveItem(workspace: entry.id)
        registry.track(spaces.deleteWork(machine, confirm: {
            await withCheckedContinuation { done in
                CloudPresenter.confirm(CloudStrings.spaceDeleteTitle(entry.title), CloudStrings.spaceDeleteMessage, button: CloudStrings.spaceDeleteConfirm,
                                       identifier: CloudPresenter.environmentConfirmIdentifier, in: window) { done.resume(returning: $0) }
            }
        }) { [weak self] in if let item { _ = self?.registry.perform("sidebar.item.remove", invocation: ActionInvocation(target: ActionTargetRef(kind: .sidebarItem, id: item))) } })
        return nil
    }
}
