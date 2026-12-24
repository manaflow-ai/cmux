#if os(iOS)
import CmuxMobileChief
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "chief-refresh")

/// Chief's new messages while the app is in the background: a push or a background refresh task
/// woke it for a few seconds (`ChiefBackgroundSync`).
extension LiveCoordinator {
    public enum ChiefRefresh: Equatable, Sendable {
        /// The Mac's newest messages are on this phone; `news` when there were any new ones.
        case current(news: Bool)
        /// Chief's Mac was not reached in time (offline, no network, signed out).
        case unreachable
    }

    /// Brings back only the link of Chief's Mac, reads what Chief said meanwhile into the open
    /// conversation and onto disk, and parks the link again. The other links stay parked, and the
    /// rest of ``foreground()`` (presence, discovery) stays off. The app coming to the front in the
    /// middle keeps what this started and is not parked under it.
    public func refreshChief(within budget: Duration) async -> ChiefRefresh {
        let started = instants.now()
        func left() -> Duration { max(.zero, budget - (instants.now() - started)) }
        let chief = ChiefSession.shared
        let before = chief.newestKnownSeq
        let woken = isBackgrounded ? chiefHome().flatMap { sessions[$0] } : nil
        if let woken {
            let since = parkedAt[woken.macID] ?? backgroundedAt
            woken.link.send(since.map { .resumed(after: instants.now() - $0) } ?? .resume)
        }
        defer {
            // Still away: the link rests again, and the return knows it was alive until now.
            if let woken, isBackgrounded, sessions[woken.macID] === woken {
                woken.link.send(.background)
                parkedAt[woken.macID] = instants.now()
            }
        }
        // Chief runs on the link that is up now, not on the one a resume is replacing.
        guard await waitUntil(within: left(), { [weak self] in self?.chiefIsServed == true }) else {
            log.info("chief refresh: its Mac was not reached")
            return .unreachable
        }
        guard let report = await chief.readNewMessages(within: left(), wait: { [weak self] budget, condition in
            await self?.waitUntil(within: budget, condition) ?? false
        }) else {
            log.info("chief refresh: the messages were not read in time")
            return .unreachable
        }
        let news = (report.range?.newestSeq ?? 0) > before
        log.info("chief refresh: read \(report.pages, privacy: .public) page(s), news \(news, privacy: .public)")
        return .current(news: news)
    }

    /// Chief is connected over the served link of its Mac.
    var chiefIsServed: Bool {
        // Read first: these are what Observation follows here.
        let connected = ChiefSession.shared.isConnected
        guard let owner = (chiefMacID ?? chiefHome()).flatMap({ sessions[$0] }) else { return false }
        _ = owner.served.count
        guard owner.link.phase.isConnected, connected, chiefMacID != nil, chiefLive, !chiefStarting, let link = owner.servedLink else { return false }
        return chiefLink == ObjectIdentifier(link as AnyObject)
    }
}
#endif
