import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextLayout
import CmuxNextTabs

/// A resolved screen: its workspace, the daemon that owns it, and the
/// window content showing that workspace (nil when no window shows it).
struct ScreenRef {
    let workspace: WorkspaceModel
    let screen: ScreenModel
    let daemon: DaemonService
    let content: WorkspaceContentController?

    var index: Int { workspace.screens.firstIndex { $0 === screen } ?? 0 }
}

/// A resolved screen group.
struct ScreenGroupRef {
    let workspace: WorkspaceModel
    let group: ScreenGroupSnapshot
    let daemon: DaemonService
    let content: WorkspaceContentController?

    var members: [ScreenModel] { workspace.screens.filter { $0.group == group.id } }
}

// Strict target resolution for screen and screen group actions: an explicit
// target that does not resolve is refused, never replaced by the focus.
extension AppActionContext {
    /// The targeted screen (`screen:<id>`), else the focused window's active screen.
    func screen(_ invocation: ActionInvocation) -> ScreenRef? {
        if let target = invocation.target, target.kind == .screen {
            for daemon in services.machines.daemons {
                for workspace in daemon.store.workspaces {
                    if let screen = workspace.screens.first(where: { $0.id == target.id }) {
                        return ScreenRef(workspace: workspace, screen: screen, daemon: daemon, content: content(showing: workspace))
                    }
                }
            }
            return refuse(RefusalStrings.noScreen(target.id))
        }
        guard let content = focusedContent ?? refuse(RefusalStrings.noWindowShowsWorkspace) else { return nil }
        let active = content.layoutModel.activeScreenID?.rawValue
        guard let screen = content.workspace.screens.first(where: { $0.id == active }) ?? content.workspace.screens.first
            ?? refuse(RefusalStrings.workspaceHasNoScreen) else { return nil }
        return ScreenRef(workspace: content.workspace, screen: screen, daemon: content.daemon, content: content)
    }

    /// The screens an action on `ref` acts on, in bar order: `ref`'s with the rest of its screen bar's
    /// selection, by the tab bar's rule (``acting(_:on:_:kinds:)``). A workspace no window shows: `ref`'s alone.
    func actingScreens(_ invocation: ActionInvocation, _ ref: ScreenRef) -> [ScreenModel] {
        guard let bar = ref.content?.screenBar.model else { return [ref.screen] }
        let ids = acting(invocation, on: bar, StripTabID(ref.screen.id), kinds: [.screen])
        let screens = ids.compactMap { id in ref.workspace.screens.first { $0.id == id.rawValue } }
        return screens.contains { $0 === ref.screen } ? screens : [ref.screen]
    }

    /// Whether Pin on `screens` pins them: the tab bar's `TabStripModel.pinsAll`.
    func screensPin(_ screens: [ScreenModel], _ ref: ScreenRef) -> Bool {
        ref.content?.screenBar.model.pinsAll(screens.map { StripTabID($0.id) }) ?? !ref.screen.pinned
    }

    /// The targeted screen group (`screen-group:<id>` or a `group`
    /// argument), else the group of the focused screen.
    func screenGroup(_ invocation: ActionInvocation) -> ScreenGroupRef? {
        let explicit = [invocation.target, invocation["group"]?.targetValue].compactMap(\.self).first { $0.kind == .screenGroup }
            ?? invocation["group"]?.stringValue.map { ActionTargetRef(kind: .screenGroup, id: $0) }
        if let explicit {
            guard let found = GroupOwnership.screenGroup(ScreenGroupID(rawValue: explicit.id), machines: services.machines) else {
                return refuse(ScreenStrings.noScreenGroup(explicit.id))
            }
            return ScreenGroupRef(workspace: found.workspace, group: found.group, daemon: found.daemon, content: content(showing: found.workspace))
        }
        guard let ref = screen(invocation) else { return nil }
        guard let id = ref.screen.group, let group = ref.workspace.screenGroups.first(where: { $0.id == id })
            ?? refuse(ScreenStrings.screenNotInGroup) else { return nil }
        return ScreenGroupRef(workspace: ref.workspace, group: group, daemon: ref.daemon, content: ref.content)
    }

    /// The window content showing `workspace`, if any window shows it.
    func content(showing workspace: WorkspaceModel) -> WorkspaceContentController? {
        services.windows.controllers.lazy.compactMap(\.content).first { $0.workspace === workspace }
    }

    /// Refuses unless `daemon` serves `capability`.
    func require(_ capability: String, on daemon: DaemonService) -> Bool {
        if daemon.supports(capability) { return true }
        refuse(daemon.missingCapabilityMessage(capability))
        return false
    }
}
