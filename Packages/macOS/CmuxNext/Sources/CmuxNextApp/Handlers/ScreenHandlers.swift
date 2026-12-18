import CmuxNextActions
import Foundation
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout
import CmuxNextWindowRules

/// Screen actions (windows inside a workspace). Screens have no
/// chrome until a workspace holds two or more; then the bottom screen bar
/// shows them. Every verb runs through `ScreenCommands`, the same path the
/// bar's clicks, drags, and editor use.
enum ScreenHandlers {
    static func bind(into registry: ActionRegistry, context ctx: AppActionContext) {
        bindLifecycle(registry, ctx)
        bindNavigation(registry, ctx)
        bindMoves(registry, ctx)
        ScreenAppearanceHandlers.bind(into: registry, context: ctx)
        ScreenGroupHandlers.bind(into: registry, context: ctx)
    }

    private static func bindLifecycle(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        registry.bind("screen.new", invoke: { invocation in
            guard let content = ctx.content(invocation) else { return }
            ScreenCommands.create(in: content.workspace, daemon: content.daemon, content: content)
        })
        registry.bind("screen.newWith", invoke: { invocation in
            guard let content = ctx.content(invocation) else { return }
            let color = invocation["color"]?.stringValue
            if let color, GroupColor(rawValue: color) == nil { return ctx.refuse(RefusalStrings.colorArgumentRequired) }
            let spec = ScreenSpec(name: invocation["name"]?.stringValue.flatMap(nonEmpty), color: color,
                                  icon: invocation["icon"]?.stringValue.flatMap(nonEmpty))
            let cwd = invocation["cwd"]?.stringValue.flatMap(nonEmpty).map { ($0 as NSString).expandingTildeInPath }
            if !spec.isEmpty || cwd != nil, !ctx.require(DaemonCapability.screenMetadata.rawValue, on: content.daemon) { return }
            ScreenCommands.create(in: content.workspace, daemon: content.daemon, content: content, spec: spec, cwd: cwd)
        })
        registry.bind("screen.duplicate", invoke: { invocation in
            guard let ref = ctx.screen(invocation), ctx.require(DaemonCapability.screenMetadata.rawValue, on: ref.daemon) else { return }
            ScreenCommands.duplicate(ctx.actingScreens(invocation, ref).map { ScreenRef(workspace: ref.workspace, screen: $0, daemon: ref.daemon, content: ref.content) })
        })
        registry.bind("screen.close", invoke: { invocation in
            guard let ref = ctx.screen(invocation) else { return }
            ScreenCommands.close(ctx.actingScreens(invocation, ref), in: ref.workspace, daemon: ref.daemon, services: ctx.services)
        })
        // Which screens each takes is Rust's (cmux-window-rules `workspaces::screen_close`).
        let closeVariants: [(ActionID, WindowRules.ScreenClose)] = [("screen.closeOthers", .others), ("screen.closeToRight", .toRight),
                                                                    ("screen.closeToLeft", .toLeft)]
        for (id, verb) in closeVariants {
            registry.bind(id, invoke: { invocation in
                guard let ref = ctx.screen(invocation) else { return }
                let all = ref.workspace.screens, kept = ctx.actingScreens(invocation, ref)
                var screens = WindowRules().screenClose(verb, index: ref.index, pinned: all.map(\.pinned)).filter(all.indices.contains).map { all[$0] }
                if verb == .others, kept.count > 1, let bar = ref.content?.screenBar.model {
                    let closed = Set(bar.closedByCloseOthers(keepingAll: kept.map { StripTabID($0.id) }).map(\.rawValue))
                    screens = all.filter { closed.contains($0.id) } // Close Other Screens keeps the whole selection, as for tabs
                }
                guard !screens.isEmpty else { return ctx.refuse(ScreenStrings.noOtherScreens) }
                ScreenCommands.close(screens, in: ref.workspace, daemon: ref.daemon, services: ctx.services)
            })
        }
        // The daemon's closed history is the only one (reopen-closed.md 9).
        registry.bind("screen.reopenClosed", invoke: { _ in
            DaemonClosedHistory.reopenNext(in: ctx.services, pick: {
                DaemonClosedHistory.entries([.screen], in: ctx.services, excludingClaimed: true).first
            }, onEmpty: { ctx.refuse(ScreenStrings.noClosedScreen); return ActionWorkFailure(refusal: .unavailable, reason: ScreenStrings.noClosedScreen) })
        })
    }

    private static func bindNavigation(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        registry.bind("screen.next", invoke: { invocation in adjacent(1, invocation, ctx) })
        registry.bind("screen.previous", invoke: { invocation in adjacent(-1, invocation, ctx) })
        registry.bind("screen.select", invoke: { invocation in
            guard let content = ctx.content(invocation) else { return }
            guard let number = invocation["index"]?.intValue ?? ctx.refuse(RefusalStrings.indexRequired) else { return }
            let screens = content.layoutModel.screens
            // 9 is always the last screen, as Cmd-9 is the last tab; past the end picks none.
            guard let index = WindowRules().ordinal(number, count: screens.count, pastEnd: .refuse), screens.indices.contains(index) else {
                return ctx.refuse(RefusalStrings.screenCount(screens.count))
            }
            ScreenCommands.select(screens[index].id, in: content)
        })
        registry.bind("screen.selectLast", invoke: { invocation in
            guard let content = ctx.content(invocation) else { return }
            guard let last = content.layoutModel.screens.last ?? ctx.refuse(RefusalStrings.workspaceHasNoScreen) else { return }
            ScreenCommands.select(last.id, in: content)
        })
    }

    private static func adjacent(_ offset: Int, _ invocation: ActionInvocation, _ ctx: AppActionContext) {
        guard let content = ctx.content(invocation) else { return }
        guard content.layoutModel.screens.count > 1 else { return ctx.refuseQuietly(RefusalStrings.workspaceHasOneScreen) }
        ScreenCommands.selectAdjacent(offset, in: content)
    }

    private static func bindMoves(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        for (id, offset) in [("screen.moveLeft", -1), ("screen.moveRight", 1)] as [(ActionID, Int)] {
            registry.bind(id, invoke: { invocation in
                guard let ref = ctx.screen(invocation), ctx.require(DaemonCapability.screenMetadata.rawValue, on: ref.daemon) else { return }
                guard let target = WindowRules().screenMove(ref.index, by: offset, count: ref.workspace.screens.count) else {
                    return ctx.refuse(ScreenStrings.screenAtEdge)
                }
                ScreenCommands.move(ref.screen, to: target, daemon: ref.daemon)
            })
        }
        // Moving a screen to another workspace has no daemon operation with
        // the state resources; it shares the saved screen group gate.
        registry.bind("screen.moveToWorkspace", invoke: { invocation in
            guard let ref = ctx.screen(invocation), ctx.require(DaemonCapability.screenMetadata.rawValue, on: ref.daemon) else { return }
            guard let id = invocation["workspace"]?.targetValue?.id ?? invocation["workspace"]?.stringValue,
                  let target = ctx.services.workspace(id: id) ?? ctx.refuse(RefusalStrings.noWorkspace(invocation["workspace"]?.stringValue ?? "")) else { return }
            guard target !== ref.workspace else { return ctx.refuse(ScreenStrings.sameWorkspace) }
            ScreenCommands.move(ctx.actingScreens(invocation, ref), toWorkspace: target, daemon: ref.daemon, services: ctx.services)
        })
        for (id, newWindow) in [("screen.moveToNewWorkspace", false), ("screen.moveToNewWindow", true)] as [(ActionID, Bool)] {
            registry.bind(id, invoke: { invocation in
                guard let ref = ctx.screen(invocation), ctx.require(DaemonCapability.screenMetadata.rawValue, on: ref.daemon) else { return }
                ScreenCommands.moveToNewWorkspace(ctx.actingScreens(invocation, ref), daemon: ref.daemon, services: ctx.services, newWindow: newWindow)
            })
        }
    }

    static func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
