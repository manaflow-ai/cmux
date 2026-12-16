import AppKit
public import CmuxNextActions
import Foundation

/// Open App in Pane… (`appPane.open`, `cmux app-pane open`): one app window shown live in a new pane tab,
/// its input going to that window's app in the background (Leo, 2026-12-14: "im just saying we could try
/// embedding apps"). Without `device` the window is This Mac's (``MacScreenLocalHost``); with one it is
/// another of the person's Macs, through the same Screen Sharing session `macScreen.open` asks the hub for.
extension MacScreenActions {
    static let appPaneAction: ActionID = "appPane.open"

    func bindAppPane(into registry: ActionRegistry) {
        registry.bindEffect(Self.appPaneAction, effect: { [weak registry] invocation in
            if let target = invocation.target, target.kind != .pane && target.kind != .tab { return .refused(Self.noPane) }
            let app = invocation["app"]?.stringValue.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
            let window = invocation["window"]?.intValue.flatMap { UInt32(exactly: $0) }
            if invocation["device"] != nil {
                // Another Mac: its windows arrive with its answer, so only an id names one before it connects.
                guard let window else { return .refused(Self.deviceNeedsWindow) }
                do {
                    try open({
                        var record = try Self.record(invocation, pages: pages, startedBy: startedBy)
                        record.window = window
                        return record
                    }, invocation, Self.isPerson(invocation))
                } catch {
                    pages.pendingStarters.removeAll()
                    return refused(error, invocation)
                }
                pages.pendingStarters.removeAll()
                return .done
            }
            if app == nil, window == nil {
                // The palette row: This Mac's windows to pick one, where the person is.
                guard let registry else { return .done }
                let target = invocation.target
                MacScreenPickerMenu.popUpThisMac(registry: registry, target: target)
                return .done
            }
            let resolved = MacScreenLocalWindows.resolve(app: app, window: window, among: MacScreenLocalWindows.offered())
            guard let id = resolved.id else { return .refused(resolved.refusal ?? MacScreenLocalWindows.message(key: nil, value: "")) }
            do { try open({ MacScreenRecord(thisMacWindow: id) }, invocation, Self.isPerson(invocation)) } catch {
                return refused(error, invocation)
            }
            return .done
        })
    }

    static var deviceNeedsWindow: String {
        L.t("appPane.error.deviceNeedsWindow",
            "On another Mac, name the window by its id (--window): its screen's More › Show App Window lists them.")
    }
}
