public import AppKit

extension CmuxToastCenter {
    /// Shows `message` for 3 seconds in `window`, else the key window; no window: nothing shows (the
    /// change itself already happened). A host's one-line toast forward calls this.
    /// `cause`: who raised it; nil: the center's ``causeOfUntagged`` (a background notice goes to the log only).
    public func showNotice(_ message: String, id: String, in window: NSWindow?, cause: CmuxToast.Cause? = nil) {
        guard let window = window ?? NSApp.keyWindow else { return }
        show(CmuxToast(id: id, message: message, duration: .seconds(3), cause: cause), in: window)
    }
}
