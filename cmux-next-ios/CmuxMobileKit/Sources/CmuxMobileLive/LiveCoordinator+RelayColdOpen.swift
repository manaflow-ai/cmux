#if os(iOS)
#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileNotifications
import CmuxMobileTransport
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "relay-cold-open")

extension LiveCoordinator {
    /// First paint from the relay cache (RFD 0142 R2): before `session`'s Mac answers a cold
    /// open, read the first screens the Mac left on the relay (the chat list, then the chats the
    /// phone already knows) and show them as cached, "as of" the time the relay stored them,
    /// until live state replaces them.
    ///
    /// Rust (`PhoneCatchUp.relayColdOpenCalls` / `relayColdOpen` / `relayColdOpenReplaced`) names
    /// the fetches, opens each envelope under the surface's floor and moves no cursor; Swift only
    /// GETs the bytes and renders. Behind the relay catch-up switch (`relay.deltaCatchup`, off by
    /// default); the hub takes a cold list only until its live watch is ready.
    func relayColdOpen(_ session: MacSession, on link: any MacLink) async {
        let macID = session.macID
        guard RelayCatchUp.enabled(), session.currentLink === link, sessions[macID] === session,
              !session.acpmux.isReady else { return }
        guard let keys = pairing?.push, let trust = keys.trust(),
              let mac = trust.macs[macID.lowercased()], let source = PushSignature.hexData(mac.identityKey)
        else { return }
        let phone = catchUps.cursors(for: macID)
        let viewer = RelayPushKey(keys: keys, user: trust.user)
        let chats = session.acpmux.catchUpChats().map(\.sessionID)
        await relayColdOpen(session, on: link,
                            calls: phone.relayColdOpenCalls(sourceDevice: macID, viewerDevice: identity.link, chats: chats)) { call in
            guard let reply = try await self.api.relayCacheSnapshot(pathAndQuery: call.path) else { return nil }
            return try phone.relayColdOpen(
                surface: call.surface, envelope: reply.data, asOfMs: reply.cachedAtMs,
                viewer: viewer, sourcePublic: source
            )
        }
    }

    /// Applies decoded relay first screens. The fetch is injected so the race between an async
    /// relay response and a replacement link/session stays deterministic in the live test suite.
    func relayColdOpen(
        _ session: MacSession, on link: any MacLink, calls: [RelayColdOpenCall],
        fetch: @escaping (RelayColdOpenCall) async throws -> RelayColdOpen?
    ) async {
        let macID = session.macID
        func isCurrent() -> Bool {
            session.currentLink === link && sessions[macID] === session
        }
        guard RelayCatchUp.enabled(), isCurrent(), !session.acpmux.isReady else { return }
        var asOf: Date?
        for call in calls {
            guard isCurrent() else { return }
            guard !session.acpmux.isReady else { break }
            do {
                guard let opened = try await fetch(call) else { continue }
                guard isCurrent() else { return }
                guard !session.acpmux.isReady else { break }
                var applied: Set<String> = []
                var rendered = false
                if opened.surface == "workspaces", let json = opened.answer.workspacesJson {
                    do {
                        let tree = try DaemonTree(
                            reply: Data(json.utf8), macID: macID,
                            previous: session.workspaces.tree?.workspaces ?? [])
                        guard isCurrent() else { return }
                        store.replaceWorkspaces(macID: macID, with: tree.workspaces)
                        feedStore.setOpenTabs(FeedOpenTabs(tree: tree), macID: macID)
                        rendered = true
                    } catch {
                        log.info("relay cold open: \(macID, privacy: .public) workspaces: \(String(describing: error), privacy: .public)")
                    }
                } else {
                    applied = await session.acpmux.applyCatchUp(
                        chatListJSON: opened.answer.chatListJson, chats: opened.answer.chats)
                    rendered = opened.answer.chatListJson != nil || !applied.isEmpty
                }
                guard isCurrent() else { return }
                guard !session.acpmux.isReady else { break }
                if rendered, let ms = opened.asOfMs {
                    let at = Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
                    asOf = min(asOf ?? at, at)
                }
                relayColdOpened[macID, default: [:]][opened.surface] = (opened.epoch, opened.seq)
            } catch {
                log.info("relay cold open: \(macID, privacy: .public) \(call.surface, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
        guard isCurrent(), !session.acpmux.isReady else { return }
        if let asOf { feedStore.cachedAsOf = asOf }
    }

    /// Drops the "as of" once relay or Mac catch-up for `macID` holds every cold-opened surface
    /// at or past where its first screen stood.
    func relayColdOpenReplaced(_ macID: String) {
        guard let opened = relayColdOpened[macID], feedStore.cachedAsOf != nil else { return }
        let phone = catchUps.cursors(for: macID)
        guard opened.allSatisfy({ phone.relayColdOpenReplaced(surface: $0.key, epoch: $0.value.epoch, seq: $0.value.seq) })
        else { return }
        relayColdOpened[macID] = nil
        feedStore.cachedAsOf = nil
    }
}
#endif
#endif
