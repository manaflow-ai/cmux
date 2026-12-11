#if DEBUG || CMUX_BENCH_HOOKS
public import CmuxNextControl
public import CmuxNextSettings

extension ComputerUsePreviewRouter {
    /// `debug.computer_use.floating_preview {shown}` (DEBUG and bench builds): shows (default) or hides the
    /// floating preview panel through the same `setShown` the menu bar's Show/Hide Floating Preview row
    /// calls, so a ui-proof look can open it without a live Computer Use session. The panel shows only while
    /// `computerUse.floatingPreview` is on (`settings.set` it first). Replies `shown`: null while that setting
    /// is off, else whether the panel shows now. A method on the router so asking for it builds the panel's owner.
    public func floatingPreviewDebugMethod(menu: MenuBarExtra) -> ControlMethod {
        .mainActor("debug.computer_use.floating_preview") { [weak menu] call in
            guard let preview = menu?.floatingPreview else { return .value(["shown": .null]) }
            preview.setShown(call.params["shown"]?.boolValue ?? true)
            return .value(["shown": preview.shown().map { .bool($0) } ?? .null])
        }
    }
}
#endif
