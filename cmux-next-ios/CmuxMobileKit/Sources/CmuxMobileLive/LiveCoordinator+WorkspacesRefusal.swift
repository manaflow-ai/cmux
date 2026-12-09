#if os(iOS)
import CmuxMobileDesign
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
///   is this Mac's, also after the link comes back. This loop is the one owner of a refused list's binds: a refusal
///   ends the bounded rebind, whose tries are for a Mac that says nothing.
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
        // The host answered: the list was not lost to a link that dropped, so the link's return starts no bounded
        // rebind (`workspacesLinkBack`), and no rebind waits for the link to drop first.
        session.workspacesLost = false
        session.workspacesAwaitLinkDrop = false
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
            // The host answered, with a refusal: the bounded rebind (its tries are for a Mac that says nothing) and
            // the list's deadline end, and this loop is the one owner of the binds again, with no last try.
            endWorkspacesRebind(session)
            session.workspacesTimeout?.cancel()
            session.workspacesTimeout = nil
            failWorkspaces(session, refusal.statusLine)
            keepBindingRefusedWorkspaces(session, link)
        }
        updateLinkStatus()
        if session === focused { updateBanner(session) }
        return true
    }

    /// The list bound on `session`'s link: a refusal said for it is over.
    func workspacesRefusalEnded(_ session: MacSession) {
        endWorkspacesRefusalRetry(session)
        guard store.macWorkspacesRefusal[session.macID] != nil else { return }
        store.setWorkspacesRefusal(nil, macID: session.macID)
        updateLinkStatus()
        if session === focused { updateBanner(session) }
    }

    /// The top toast for a refused list on a connected link: why its rows stay dimmed, with Pair Again
    /// (`retryConnection`, then `retry(macID:)`) for a Mac that has not approved this iPhone.
    static func refusalBanner(_ refusal: MacWorkspacesRefusal, macName: String, macID: String) -> ConnectionBannerState {
        switch refusal {
        case .notAnswering:
            ConnectionBannerState.page(refusal.title(macName: macName), spinner: true, id: "workspaces.refused.notAnswering")
                .identified(macID)
        case .needsPairing:
            ConnectionBannerState.page(refusal.title(macName: macName), symbol: "lock.iphone", id: "workspaces.refused.needsPairing",
                                       action: (MacWorkspacesRefusal.pairAgain, "workspaces.refused.pairAgain"))
                .identified(macID)
        }
    }

    func endWorkspacesRefusalRetry(_ session: MacSession) {
        session.workspacesRefusalRetry?.task.cancel()
        session.workspacesRefusalRetry = nil
        session.workspacesRefusalRetryMissed = false
    }

    /// The link is back, or the app in front again: a loop that waited out a turn (the link down, the app in the
    /// background) starts its backoff over, so the next bind is 1 s away and not up to 30 s.
    func wakeWorkspacesRefusalRetry(_ session: MacSession) {
        guard session.workspacesRefusalRetryMissed, session.workspacesRefusalRetry != nil,
              session.link.phase.isConnected, !session.link.isBackgrounded, let link = session.currentLink, session.servedLink === link else { return }
        endWorkspacesRefusalRetry(session)
        keepBindingRefusedWorkspaces(session, link)
    }

    /// Binds `link`'s list again with backoff while the Mac's host refuses it as unavailable. One loop per session;
    /// it ends when the list is live, the refusal changed or ended, `link` is no longer this Mac's, or the Mac was
    /// removed, and clears its own slot on every way out (a later refusal starts a new one). A turn waits for the
    /// next while the link is down, the app is in the background, or a bind (or a rebind after a later loss) is under way.
    private func keepBindingRefusedWorkspaces(_ session: MacSession, _ link: any MacLink) {
        guard session.workspacesRefusalRetry == nil else { return }
        let macID = session.macID
        let id = UUID()
        // task-owner: stored in `session.workspacesRefusalRetry`; ended by `workspacesRefusalEnded` (a bind that
        // holds, a new link, `serve`), `endWorkspacesRefusalRetry` (a pairing refusal, the Mac's removal) or its own checks
        let task = Task { [weak self, weak session, clock] in
            /// Clears the slot only while it is still this loop's.
            @MainActor func finished() { if session?.workspacesRefusalRetry?.id == id { session?.workspacesRefusalRetry = nil } }
            var attempt = 0
            while true {
                do { try await clock.sleep(for: Self.refusalRetryDelay(attempt: attempt)) } catch { return finished() }
                guard !Task.isCancelled, let self, let session, self.sessions[macID] === session,
                      session.currentLink === link,
                      self.store.macWorkspacesRefusal[macID] == .notAnswering,
                      self.store.macData[macID]?.source != .live else { return finished() }
                attempt += 1
                // Waits for the next turn: the link is down, the app is in the background, or a bind (Retry, a link
                // served, the last turn's) or a bounded rebind still owns the list.
                guard session.link.phase.isConnected, !session.link.isBackgrounded else {
                    // Woken when the link is back or the app in front (`wakeWorkspacesRefusalRetry`).
                    session.workspacesRefusalRetryMissed = true
                    continue
                }
                guard session.servedLink === link, session.workspacesRebind == nil,
                      session.workspacesLoadsInFlight == 0 else { continue }
                session.workspacesRefusalRetryMissed = false
                log.info("workspaces: binding again while cmux on the Mac isn't answering (try \(attempt, privacy: .public))")
                self.bindWorkspaces(session, link)
            }
        }
        session.workspacesRefusalRetry = (id, task)
    }
}
#endif
