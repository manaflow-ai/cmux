public import AppKit

extension CmuxToastCenter {
    /// Shows `message` for `duration` (3 seconds) in `window`, else the key window; no window: nothing shows (the
    /// change itself already happened). A host's one-line toast forward calls this.
    /// `cause`: who raised it; nil: the center's ``causeOfUntagged`` (a background notice goes to the log only).
    public func showNotice(_ message: String, id: String, in window: NSWindow?, cause: CmuxToast.Cause? = nil,
                           duration: Duration = .seconds(3)) {
        guard let window = window ?? NSApp.keyWindow else { return }
        show(CmuxToast(id: id, message: message, duration: duration, cause: cause), in: window)
    }

    /// Shows `message` with one button `title` that runs `action`, for `duration`, in `window`, else the key window;
    /// no window: nothing shows. A host's one-line toast forward calls this. A toast never takes the keyboard.
    public func showAction(_ message: String, title: String, id: String, in window: NSWindow?, duration: Duration,
                           cause: CmuxToast.Cause? = nil, action: @escaping @MainActor () -> Void) {
        guard let window = window ?? NSApp.keyWindow else { return }
        show(CmuxToast(id: id, message: message, action: .init(title: title), duration: duration, cause: cause), in: window).onAction = action
    }
}
