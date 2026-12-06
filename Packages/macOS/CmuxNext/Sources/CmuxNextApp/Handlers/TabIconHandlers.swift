import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextTabs
import CmuxNextLayout

/// `tab.setIcon` and `tab.clearIcon` (ICON-PICKER-ALL-EMOJI-AND-SF-SYMBOLS): the
/// one path behind the tab context menu, the palette, `cmux tab set-icon` and MCP.
/// An `icon` argument sets it; no argument opens the shared icon picker at the
/// tab's chip. The icon lives on the daemon's tab record (`tab.update {icon}`), so
/// every client shows it and it survives restarts.
enum TabIconHandlers {
    static func bind(into registry: ActionRegistry, context ctx: AppActionContext) {
        registry.bind("tab.setIcon", invoke: { invocation in
            guard let target = target(invocation, ctx) else { return }
            if let icon = invocation["icon"]?.stringValue?.trimmingCharacters(in: .whitespaces), !icon.isEmpty {
                guard WorkspaceIconValue.isValid(icon, assets: true) else { return ctx.refuse(WorkspaceVerbStrings.invalidIcon) }
                return change(target, to: icon, origin: invocation.origin, ctx)
            }
            guard let anchor = anchor(target, ctx) ?? ctx.refuse(ScreenStrings.iconArgumentRequired) else { return }
            // A pick in the picker is the person's own gesture, also when automation opened it.
            ctx.services.iconPicker.pick(current: target.tab.userIcon, target: "tab:\(target.resource.rawValue)", at: anchor,
                                         assets: IconAssetStore.owner(target.daemon)) { result in
                switch result {
                case .set(let icon) where WorkspaceIconValue.isValid(icon, assets: true): change(target, to: icon, origin: .user, ctx)
                case .clear: change(target, to: nil, origin: .user, ctx)
                case .set, .cancel: break
                }
            }
        })
        registry.bind("tab.clearIcon", invoke: { invocation in
            guard let target = target(invocation, ctx) else { return }
            change(target, to: nil, origin: invocation.origin, ctx)
        })
        // The tab's own color (tab-color-v1), drawn as a colored screen's glass tint: shown on this turn, settled by the record.
        registry.bindColorFamily("tab", colors: GroupColor.allCases.map(\.rawValue), invalid: { RefusalStrings.colorArgumentRequired },
                                 target: { target($0, ctx).flatMap { ctx.require(DaemonCapability.tabColor.rawValue, on: $0.daemon) ? $0 : nil } }) { tab, color, _ in
            tab.daemon.intentEffect("tab.update", .setTabColor(surface: tab.tab.surface, color: color)) { [resource = tab.resource] in
                try await $0.state.updateTabRecord(resource, color: color.map(FieldUpdate.set) ?? .clear)
            }
        }
    }

    /// A tab whose daemon stores tab records (state resources).
    struct Target {
        let tab: TabModel
        let pane: PaneModel
        let resource: ResourceID
        let daemon: DaemonService
    }

    /// The targeted tab (shown or not), else the focused pane's selected tab.
    static func target(_ invocation: ActionInvocation, _ ctx: AppActionContext) -> Target? {
        guard let (tab, pane) = ctx.daemonTab(invocation) else { return nil }
        let daemon = ctx.services.daemon(for: pane)
        guard daemon.store.servesStateResources, let resource = tab.resourceID else {
            return ctx.refuse(daemon.missingCapabilityMessage(DaemonCapability.stateResources.rawValue))
        }
        return Target(tab: tab, pane: pane, resource: resource, daemon: daemon)
    }

    /// Changes the tab's icon (nil removes it); a user's change is an undo step (IconHistory).
    static func change(_ target: Target, to icon: String?, origin: ActionOrigin, _ ctx: AppActionContext) {
        // The icon the tab shows now (the picker may have been open while it changed).
        let previous = ctx.services.locateTab(model: target.tab)?.0.userIcon ?? target.tab.userIcon
        try? history(ctx, machineID: target.daemon.machineID).change(target.tab.id, from: previous, to: icon, origin: origin)
    }

    /// Icon updates by tab id, so an undo after the tab moved still finds it; the undo step goes on
    /// the undo stack of the window that shows the tab (not the picker panel that is key while it closes).
    static func history(_ ctx: AppActionContext, machineID: String) -> IconHistory {
        let shownIn = UndoToastWindow()
        return IconHistory(messages: .tab, apply: { id, update in
            guard let (tab, pane) = ctx.services.locateTab(id, onMachine: machineID), let resource = tab.resourceID else { return false }
            let daemon = ctx.services.daemon(for: pane)
            guard daemon.store.servesStateResources else { return false }
            daemon.send("tab.update") { try await $0.state.updateTabRecord(resource, icon: update) }
            shownIn.window = ctx.services.paneController(for: pane)?.view.window
            return true
        }, offerUndo: { message, undo in
            let windows = ctx.services.windows
            guard let window = shownIn.window ?? windows.active?.window ?? NSApp.mainWindow else { return }
            IconHistory.registerUndo(message, in: window, undo)
        })
    }

    /// The tab's chip in the window that shows it, else the top middle of the active window.
    static func anchor(_ target: Target, _ ctx: AppActionContext) -> IconPickerService.Anchor? {
        if let controller = ctx.services.paneController(for: target.pane) {
            let strip = controller.view.stripView
            if let chip = TabChipAnchor.rect(of: StripTabID(target.tab.id), in: strip) {
                return IconPickerService.Anchor(view: strip, rect: chip)
            }
        }
        return ctx.services.iconPicker.activeWindowAnchor()
    }
}

/// The window of the tab whose icon changed last (weak: a closed window shows no toast there).
@MainActor
final class UndoToastWindow {
    weak var window: NSWindow?

    // Each icon change releases this inside the action's task-local scope; teardown must not
    // need a main-actor hop (cx-bpcj, cx-t7hu).
    nonisolated deinit {}
}
