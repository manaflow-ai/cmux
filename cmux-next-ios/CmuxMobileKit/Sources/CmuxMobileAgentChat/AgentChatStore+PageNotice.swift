#if os(iOS)
public import CmuxMobileDesign
import Foundation
import SwiftUI

/// The chat's notices go to its screen's top toast, never into the bottom stack (Aziz, 2026-12-04:
/// "no reconnecting or mini-notifications should appear here in the composer bar, move everything
/// to the top overlaying toast"). The composer keeps its height whatever is said.
extension AgentChatStore {
    /// What the chat's top toast says, or nil: a send the Mac refused or that did not go
    /// (``clientError``, at once: the person is waiting on it; its draft is back in the composer,
    /// so Send retries it, and a dismissal clears it), else the connection's quiet line
    /// (``connectionLine``): "Connecting to {Mac}…" with Retry (``reconnect``) after the link's grace
    /// (``LinkNoticeGrace/delay``), as a terminal's line has; "Updating…" with nothing to tap.
    public var pageNotice: PageNotice? {
        if let error = clientError {
            return PageNotice(.page(error, symbol: "exclamationmark.circle", id: "agentChat.clientError"),
                              dismiss: { [weak self] in self?.clientError = nil })
        }
        guard let line = connectionLine else { return nil }
        if summary.status == .disconnected, let retry = reconnect {
            return PageNotice(.page(line, spinner: true, id: "agentChat.connectionLine", action: (title: nil, id: "agentChat.retry")),
                              action: { retry() })
        }
        return PageNotice(.page(line, spinner: true, id: "agentChat.connectionLine"))
    }
}

/// The pushed chat's notice (``AgentChatStore/pageNotice``) as the connection banner's toast under
/// its bar. Its own view, so a notice that comes or goes redraws only it.
struct AgentChatPageNotice: View {
    let store: AgentChatStore

    var body: some View {
        ConnectionToast(store.pageNotice)
    }
}
#endif
