import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout

/// Screen name, color, icon, and pin actions.
enum ScreenAppearanceHandlers {
    static func bind(into registry: ActionRegistry, context ctx: AppActionContext) {
        registry.bindEffect("screen.rename", effect: { invocation in
            guard let ref = ctx.screen(invocation) else { return .done }
            if let name = invocation["name"]?.stringValue {
                return ScreenCommands.rename(ref.screen, to: name, daemon: ref.daemon)
            }
            // Inline in the screen bar when it shows the screen, else a Cmd-Shift-P step.
            if ref.content?.screenBar.beginRename(ref.screen) == true { return .done }
            ctx.services.registry.ask("screen.rename", invocation, ActionArgumentAsk(argument: "name", initialText: ref.screen.name ?? ""))
            return .done
        })
        registry.bindEffect("screen.clearName", effect: { invocation in
            guard let ref = ctx.screen(invocation) else { return .done }
            return ScreenCommands.rename(ref.screen, to: "", daemon: ref.daemon)
        })
        registry.bindEffect("screen.setColor", effect: { invocation in
            guard let ref = metadataTarget(invocation, ctx) else { return .done }
            guard let raw = invocation["color"]?.stringValue, GroupColor(rawValue: raw) != nil else {
                return .refused(RefusalStrings.colorArgumentRequired)
            }
            return ScreenCommands.setColor(ref.screen, raw, daemon: ref.daemon)
        })
        for color in GroupColor.allCases {
            registry.bindEffect(ActionID(rawValue: "screen.color.\(color.rawValue)"), effect: { invocation in
                guard let ref = metadataTarget(invocation, ctx) else { return .done }
                return ScreenCommands.setColor(ref.screen, color.rawValue, daemon: ref.daemon)
            })
        }
        registry.bindEffect("screen.clearColor", effect: { invocation in
            guard let ref = metadataTarget(invocation, ctx) else { return .done }
            return ScreenCommands.setColor(ref.screen, nil, daemon: ref.daemon)
        })
        registry.bind("screen.setIcon", invoke: { invocation in
            guard let ref = metadataTarget(invocation, ctx) else { return }
            let history = IconHistory.screen(ctx), screen = ref.screen
            if let icon = invocation["icon"]?.stringValue.flatMap(ScreenHandlers.nonEmpty) {
                return change(history, screen, to: icon, origin: invocation.origin)
            }
            guard let anchor = ctx.services.iconPicker.activeWindowAnchor() ?? ctx.refuse(ScreenStrings.iconArgumentRequired) else { return }
            ctx.services.iconPicker.pick(current: ref.screen.icon, target: "screen:\(ref.screen.id)", at: anchor,
                                         assets: IconAssetStore.owner(ref.daemon)) { result in
                switch result {
                case .set(let icon): change(history, screen, to: icon, origin: .user)
                case .clear: change(history, screen, to: nil, origin: .user)
                case .cancel: break
                }
            }
        })
        registry.bind("screen.clearIcon", invoke: { invocation in
            guard let ref = metadataTarget(invocation, ctx) else { return }
            change(IconHistory.screen(ctx), ref.screen, to: nil, origin: invocation.origin)
        })
        registry.bindEffect("screen.togglePin", effect: { invocation in
            guard let ref = metadataTarget(invocation, ctx) else { return .done }
            return ScreenCommands.setPinned(ref.screen, !ref.screen.pinned, daemon: ref.daemon)
        })
        // The menu row names the toggle's result (Leo 2026-11-29: "there also needs to be the option to unpin").
        ActionTargetTitles.set("screen.togglePin", in: registry) { ctx.screen($0).map { $0.screen.pinned ? PinStrings.unpinScreen : PinStrings.pinScreen } }
    }

    /// Sets (nil removes) a screen's icon; a user's change offers an undo toast.
    private static func change(_ history: IconHistory, _ screen: ScreenModel, to icon: String?, origin: ActionOrigin) {
        // The target already passed the screen-metadata check, so the change cannot throw.
        try? history.change(screen.id, from: screen.icon, to: icon, origin: origin)
    }

    /// The targeted screen on a daemon with `screen-metadata-v1`.
    private static func metadataTarget(_ invocation: ActionInvocation, _ ctx: AppActionContext) -> ScreenRef? {
        guard let ref = ctx.screen(invocation), ctx.require(DaemonCapability.screenMetadata.rawValue, on: ref.daemon) else { return nil }
        return ref
    }
}
