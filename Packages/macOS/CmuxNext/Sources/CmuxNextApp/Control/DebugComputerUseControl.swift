import CmuxNextControl
import CmuxNextSettings

#if DEBUG || CMUX_BENCH_HOOKS
/// `debug.computer_use.floating_preview` (DEBUG builds; a release router drops every `debug.*`
/// method): shows or hides the floating Computer Use preview panel the way the menu bar's
/// Show/Hide Floating Preview row does, so a ui-proof look can open it without a live session.
///
/// Params: `shown` (default true). The panel shows only while `computerUse.floatingPreview` is
/// on (`settings.set` it first). The reply's `shown` is null while that setting is off, else
/// whether the panel shows now.
@MainActor
enum DebugComputerUseControl {
    static func methods(_ services: AppServices) -> [ControlMethod] {
        [
            .mainActor("debug.computer_use.floating_preview") { [weak services] call in
                guard let services else { return .value(.null) }
                // The panel's owner starts following with the preview router (built lazily).
                _ = services.computerUsePreviews
                guard let preview = services.menuBarExtra.floatingPreview else { return .value(["shown": .null]) }
                preview.setShown(call.params["shown"]?.boolValue ?? true)
                return .value(["shown": preview.shown().map(JSONValue.bool) ?? .null])
            },
        ]
    }
}
#endif
