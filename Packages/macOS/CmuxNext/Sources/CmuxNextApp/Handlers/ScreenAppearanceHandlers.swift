import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextLayout

/// Screen name, color, icon, and pin actions; color, icon and pin act on the bar's selection (`actingScreens`).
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
            return ctx.services.registry.effect(on: ctx.actingScreens(invocation, ref), of: "screen.setColor", invocation) { ScreenCommands.setColor($0, raw, daemon: ref.daemon) }
        })
        for color in GroupColor.allCases {
            let id = ActionID(rawValue: "screen.color.\(color.rawValue)")
            registry.bindEffect(id, effect: { invocation in
                guard let ref = metadataTarget(invocation, ctx) else { return .done }
                return ctx.services.registry.effect(on: ctx.actingScreens(invocation, ref), of: id, invocation) { ScreenCommands.setColor($0, color.rawValue, daemon: ref.daemon) }
            })
        }
        registry.bindEffect("screen.clearColor", effect: { invocation in
            guard let ref = metadataTarget(invocation, ctx) else { return .done }
            return ctx.services.registry.effect(on: ctx.actingScreens(invocation, ref), of: "screen.clearColor", invocation) { ScreenCommands.setColor($0, nil, daemon: ref.daemon) }
        })
        registry.bind("screen.setIcon", invoke: { invocation in
            guard let ref = metadataTarget(invocation, ctx) else { return }
            let history = IconHistory.screen(ctx), screens = ctx.actingScreens(invocation, ref)
            if let icon = invocation["icon"]?.stringValue.flatMap(ScreenHandlers.nonEmpty) {
                return screens.forEach { change(history, $0, to: icon, origin: invocation.origin) }
            }
            guard let anchor = ctx.services.iconPicker.activeWindowAnchor() ?? ctx.refuse(ScreenStrings.iconArgumentRequired) else { return }
            ctx.services.iconPicker.pick(current: ref.screen.icon, target: "screen:\(ref.screen.id)", at: anchor,
                                         assets: IconAssetStore.owner(ref.daemon)) { result in
                switch result {
                case .set(let icon): screens.forEach { change(history, $0, to: icon, origin: .user) }
                case .clear: screens.forEach { change(history, $0, to: nil, origin: .user) }
                case .cancel: break
                }
            }
        })
        registry.bind("screen.clearIcon", invoke: { invocation in
            guard let ref = metadataTarget(invocation, ctx) else { return }
            ctx.actingScreens(invocation, ref).forEach { change(IconHistory.screen(ctx), $0, to: nil, origin: invocation.origin) }
        })
        registry.bindEffect("screen.togglePin", effect: { invocation in
            guard let ref = metadataTarget(invocation, ctx) else { return .done }
            let screens = ctx.actingScreens(invocation, ref), pin = ctx.screensPin(screens, ref) // Pin Screens, as Pin Tabs
            return ctx.services.registry.effect(on: screens, of: "screen.togglePin", invocation) { ScreenCommands.setPinned($0, pin, daemon: ref.daemon) }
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
