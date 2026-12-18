#if os(iOS)
public import CmuxMobileDesign
import Foundation

/// The terminal page's notices go to its screen's top toast, never into the dock (Aziz, 2026-12-04:
/// "no reconnecting or mini-notifications should appear here in the composer bar, move everything
/// to the top overlaying toast"). The key row and the composer keep their height whatever is said.
extension TerminalModel {
    /// What the page's top toast says, the most pressing first, or nil:
    /// - a send that did not go, or keys that were dropped (``composerNotice``), at once: the person
    ///   is waiting on it; a dismissal clears it, as their next edit does;
    /// - a send with attachments that failed (``attachmentError``), at once;
    /// - the connection's line (``connectionLine``): "Process exited" with Restart Shell Here at
    ///   once, else only after the link's grace (``LinkNoticeGrace/delay``, ``linkGrace``), with Retry while the
    ///   phone can reach for the Mac again (``reconnect``). A dismissal hides it until it changes.
    public var pageNotice: PageNotice? {
        if let notice = composerNotice {
            return PageNotice(.page(notice, symbol: ToastSymbol.warning, id: "terminal.composer.notSent"),
                              dismiss: { [weak self] in self?.composerNotice = nil })
        }
        if let error = attachmentError {
            return PageNotice(.page(error, symbol: ToastSymbol.warning, id: "terminal.composer.attachmentError"),
                              dismiss: { [weak self] in self?.clearAttachmentError() })
        }
        guard let line = connectionLine else { return nil }
        if processExited {
            guard let restart = restartShell else {
                return PageNotice(.page(line, symbol: "stop.circle", id: "terminal.connectionLine"))
            }
            return PageNotice(.page(line, symbol: "stop.circle", id: "terminal.connectionLine",
                                    action: (title: Self.restartShellTitle, id: "terminal.restartShell")),
                              action: { Task { await restart() } })
        }
        if closedOnMac {
            return PageNotice(.page(line, symbol: "stop.circle", id: "terminal.connectionLine"))
        }
        let symbol = connectionState.isReaching ? nil : ToastSymbol.warning
        guard let retry = reconnect else {
            return PageNotice(.page(line, symbol: symbol, spinner: connectionState.isReaching, id: "terminal.connectionLine"))
        }
        return PageNotice(.page(line, symbol: symbol, spinner: connectionState.isReaching, id: "terminal.connectionLine",
                                action: (title: nil, id: "terminal.retry")),
                          action: { Task { await retry() } })
    }
}
#endif
