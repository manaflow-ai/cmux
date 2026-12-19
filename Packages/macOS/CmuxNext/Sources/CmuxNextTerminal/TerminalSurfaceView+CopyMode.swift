public import AppKit

// Copy mode's public entrypoints; ``TerminalCopyMode`` owns the session.

extension TerminalSurfaceView {
    /// Keyboard copy mode (``TerminalCopyMode``); created on first use.
    var copyMode: TerminalCopyMode {
        if let existing = copyModeStorage { return existing }
        let created = TerminalCopyMode(view: self)
        copyModeStorage = created
        return created
    }

    func syncCopyModeCursorIfActive() {
        copyModeStorage?.syncCursor()
    }

    public var isCopyModeActive: Bool { copyModeStorage?.isActive ?? false }

    /// Enters or leaves copy mode. False when the surface cannot enter it.
    @discardableResult
    public func toggleCopyMode() -> Bool { copyMode.toggle() }
}
