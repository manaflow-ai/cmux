#if os(iOS)
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "workspaces")

/// The Mac's host refused this phone's `daemon` channel (its workspace list) on a link that is up.
///
/// Before, a refusal was one more failed bind: the list went last-known and dimmed, the header kept saying
/// "Connected" (the link was fine), the bounded rebind ran its six tries and then waited for Retry, and Retry
/// only opened the same refused channel again. On Aziz's Mac that went on for days: hundreds of
/// `code="unpaired"` refusals and some `code="unavailable"` while the toolbar said the Mac was online and every
/// row stayed dimmed. Now:
/// - `unpaired` (``MacWorkspacesRefusal/needsPairing``): said at once, no tries (only pairing again fixes it), and
///   Retry pairs this iPhone again on the link (`retry(macID:)`), as after a pairing that failed.
/// - `unavailable` (``MacWorkspacesRefusal/notAnswering``): cmux on the Mac is stopped or restarting and comes
///   back by itself, so the list binds again with backoff (``refusalRetryDelay(attempt:)``) for as long as the link
///   is this Mac's, also after the bounded rebind gave up and after the link comes back.
/// Either way the header, the toolbar and the list say which it is in place of "Connected" or "Online".
extension LiveCoordinator {
    /// Waits between binds of a list refused as unavailable: 1 s, 2 s, 4 s, 8 s, 15 s, then every 30 s. No last
    /// try: the Mac's own cmux coming back is the end of it.
    nonisolated static func refusalRetryDelay(attempt: Int) -> Duration {
        let steps: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)]
        return attempt < steps.count ? steps[attempt] : .seconds(30)
    }

    /// A bind of `link`'s list failed with `error`: true when it was a refusal this handles (its words, and for
    /// `unavailable` the binds again), so the caller says nothing more.
    func workspacesRefused(_ session: MacSession, _ link: any MacLink, _ error: any Error) -> Bool {
        guard let error = error as? LinkError, let refusal = MacWorkspacesRefusal(code: error.code),
              sessions[session.macID] === session, session.currentLink === link else { return false }
        let macID = session.macID
        let fresh = store.macWorkspacesRefusal[macID] != refusal
        store.setWorkspacesRefusal(refusal, macID: macID)
        if fresh { log.error("workspaces: the Mac refused the list (\(error.code, privacy: .public)): \(error.message, privacy: .public)") }
        switch refusal {
        case .needsPairing:
            // Nothing a try can change: the bounded rebind ends, and the list says so now (no quiet hold).
            endWorkspacesRebind(session)
            endWorkspacesRefusalRetry(session)
            session.workspacesTimeout?.cancel()
            session.workspacesTimeout = nil
            failWorkspaces(session, refusal.statusLine, atOnce: true)
        case .notAnswering:
            // A rebind under way keeps its tries (and its deadline); this loop binds after it, and after it gives up.
            if session.workspacesRebind == nil {
                // The host answered: no deadline waits on this bind any more.
                session.workspacesTimeout?.cancel()
                session.workspacesTimeout = nil
                failWorkspaces(session, refusal.statusLine)
            }
            keepBindingRefusedWorkspaces(session, link)
        }
        updateLinkStatus()
        return true
    }

    /// The list bound on `session`'s link: a refusal said for it is over.
    func workspacesRefusalEnded(_ session: MacSession) {
        endWorkspacesRefusalRetry(session)
        guard store.macWorkspacesRefusal[session.macID] != nil else { return }
        store.setWorkspacesRefusal(nil, macID: session.macID)
        updateLinkStatus()
    }

    func endWorkspacesRefusalRetry(_ session: MacSession) {
        session.workspacesRefusalRetry?.cancel()
        session.workspacesRefusalRetry = nil
    }

    /// Binds `link`'s list again with backoff while the Mac's host refuses it as unavailable. One loop per session;
    /// it ends when the list is live, the refusal changed, `link` is no longer this Mac's, or the Mac was removed.
    /// While the link is down, or a bounded rebind or another bind is under way, a turn waits for the next.
    private func keepBindingRefusedWorkspaces(_ session: MacSession, _ link: any MacLink) {
        guard session.workspacesRefusalRetry == nil else { return }
        let macID = session.macID
        // task-owner: stored in `session.workspacesRefusalRetry`; ended by `workspacesRefusalEnded`, a pairing
        // refusal, or its own checks (a new link, the Mac's removal, a live list)
        session.workspacesRefusalRetry = Task { [weak self, weak session, clock] in
            var attempt = 0
            while true {
                do { try await clock.sleep(for: Self.refusalRetryDelay(attempt: attempt)) } catch { return }
                guard !Task.isCancelled, let self, let session, self.sessions[macID] === session,
                      session.currentLink === link else { return }
                guard self.store.macWorkspacesRefusal[macID] == .notAnswering,
                      self.store.macData[macID]?.source != .live else {
                    session.workspacesRefusalRetry = nil
                    return
                }
                attempt += 1
                // Down, or another bind owns the list now: the next turn looks again.
                guard session.link.phase.isConnected, session.servedLink === link, session.workspacesRebind == nil else { continue }
                log.info("workspaces: binding again while cmux on the Mac isn't answering (try \(attempt, privacy: .public))")
                self.bindWorkspaces(session, link)
            }
        }
    }
}
#endif
