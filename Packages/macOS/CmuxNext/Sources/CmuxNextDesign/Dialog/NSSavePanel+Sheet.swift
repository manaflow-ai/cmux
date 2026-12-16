public import AppKit

public extension NSSavePanel {
    /// Shows the panel as a sheet on `window` (else the key or main window,
    /// else on its own) and calls `done` with the chosen URL, or nil. Never
    /// an app-modal run loop. INTERIM: the R89 cmux file picker replaces
    /// every open and save panel (R96 decision D2).
    func beginForCmux(in window: NSWindow? = nil, done: @escaping (URL?) -> Void) {
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            done(response == .OK ? self?.url : nil)
        }
        let host = window ?? [NSApp.keyWindow, NSApp.mainWindow].compactMap(\.self).first { $0.styleMask.contains(.titled) }
        if let host {
            beginSheetModal(for: host, completionHandler: finish)
        } else {
            begin(completionHandler: finish)
        }
    }
}
