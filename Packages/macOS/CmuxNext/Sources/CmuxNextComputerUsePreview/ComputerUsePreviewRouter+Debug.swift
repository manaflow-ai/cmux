#if DEBUG || CMUX_BENCH_HOOKS
public import CmuxNextDesign

extension ComputerUsePreviewRouter {
    /// Toggle for `debug.computer_use.floating_preview {shown}` (DEBUG and bench builds): shows or hides
    /// the floating preview panel through the same `setShown` the menu bar's Show/Hide Floating Preview row
    /// calls, so a ui-proof look can open it without a live Computer Use session. Returns nil while
    /// `computerUse.floatingPreview` is off, else whether the panel shows now. A method on the router so
    /// asking for it builds the panel's owner.
    public func floatingPreviewDebugToggle(menu: any FloatingPreviewMenuHost) -> @MainActor @Sendable (Bool) -> Bool? {
        { [weak menu] shown in
            guard let preview = menu?.floatingPreview else { return nil }
            preview.setShown(shown)
            return preview.shown()
        }
    }
}
#endif
