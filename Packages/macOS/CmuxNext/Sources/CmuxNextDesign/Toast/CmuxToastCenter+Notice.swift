public import AppKit

extension CmuxToastCenter {
    /// Shows `message` for 3 seconds in `window`, else the key window; no window: nothing shows (the
    /// change itself already happened). A host's one-line toast forward calls this.
    /// `cause`: who raised it; nil: the center's ``causeOfUntagged`` (a background notice goes to the log only).
    public func showNotice(_ message: String, id: String, in window: NSWindow?, cause: CmuxToast.Cause? = nil) {
        guard let window = window ?? NSApp.keyWindow else { return }
        show(CmuxToast(id: id, message: message, duration: .seconds(3), cause: cause), in: window)
    }

    /// Shows a warning raised by a launch or another background step that names what to fix: `message`, `detail`
    /// under it, and one button that runs `action`. The button makes it a real action, so it shows although the
    /// person did not raise it (``CmuxToast/Cause/background``). No window: nothing shows (the caller logs it).
    public func showWarning(_ message: String, detail: String, actionTitle: String, id: String, in window: NSWindow?,
                            action: @escaping () -> Void) {
        guard let window = window ?? NSApp.keyWindow else { return }
        show(CmuxToast(id: id, message: message, detail: detail, action: CmuxToast.Action(title: actionTitle),
                       duration: .seconds(12), cause: .background), in: window).onAction = action
    }
}
