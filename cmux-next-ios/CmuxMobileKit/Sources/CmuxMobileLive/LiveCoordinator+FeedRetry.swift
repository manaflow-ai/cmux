#if os(iOS)
import CmuxMobileDesign
import CmuxMobileFeed
import CmuxMobileTransport
import Foundation

extension LiveCoordinator {
    /// Only currently reachable Macs participate; one sleeping Mac cannot hold
    /// back another. Structured children end with the Retry task on cancellation.
    public func reconnectFeeds() async {
        await reconnectFeeds { [weak self] macID in await self?.reconnectFeed(macID: macID) }
    }

    func reconnectFeeds(recover: @escaping @MainActor @Sendable (String) async -> Void) async {
        let eligible = (store.activeTeam?.macs ?? []).filter {
            canLink(macID: $0.id) && ($0.isOnline || sessions[$0.id]?.link.phase.isConnected == true)
        }
        await withTaskGroup(of: Void.self) { group in
            for mac in eligible {
                let id = mac.id
                group.addTask {
                    await recover(id)
                }
            }
        }
    }

    /// Recover the Feed's application channel without redialing a healthy Mac link.
    /// The Retry control owns this task; the existing readiness waiter stops on
    /// readiness, cancellation or its bounded timeout and removes its waiter/timer.
    public func reconnectFeed(macID: String) async {
        guard canLink(macID: macID), !Task.isCancelled else { return }
        if let session = sessions[macID], session.link.phase.isConnected,
           session.servedLink != nil {
            // A channel can close while the underlying Mac link remains healthy.
            // Probe it before deciding that `isReady` means it can still be read.
            if session.acpmux.isReady {
                do {
                    // One row: the probe reads no list, and a whole one (25 MB on a busy Mac)
                    // never came within the timeout.
                    _ = try await session.acpmux.requestOnce("_acpmux/watch", .object(["enabled": .bool(true), "limit": .number(1)]), timeout: .seconds(5))
                    return
                } catch is CancellationError {
                    return
                } catch {}
            } else if session.chatsError == nil, session.acpmux.lastError == nil {
                // Initial serving already owns the bind. Do not race it with a second one.
                _ = await session.acpmux.waitUntilReady(timeout: .seconds(20), clock: clock)
                return
            }
            await rebindAcpmux(session)
        } else {
            retry(macID: macID)
            guard let session = sessions[macID] else { return }
            _ = await session.acpmux.waitUntilReady(timeout: .seconds(20), clock: clock)
        }
    }

    /// A read on this Mac's acpmux channel stalled or lost the channel while the link stayed up
    /// (`AcpmuxHub+Steady.swift`): open a fresh channel on the same link and bind it, as the
    /// Feed's Retry does, without asking the person. A link that is down reconnects on its own
    /// and binds the next channel then.
    func recoverAcpmuxChannel(macID: String) async {
        guard canLink(macID: macID), let session = sessions[macID],
              session.link.phase.isConnected, session.servedLink != nil else { return }
        await rebindAcpmux(session)
    }

    private func rebindAcpmux(_ session: MacSession) async {
        let macID = session.macID
        do {
            try Task.checkCancellation()
            let link = try await pairedLink(session)
            let channel = try await link.openChannel(service: "acpmux", args: AcpmuxConnection.channelArgs)
            guard !Task.isCancelled, session.currentLink === link,
                  sessions[macID] === session else {
                await channel.close(code: "eof", reason: "recovery cancelled or link replaced")
                return
            }
            await session.acpmux.bind(channel)
            guard session.currentLink === link, !Task.isCancelled else { return }
            session.chatsError = session.acpmux.isReady ? nil : session.acpmux.lastError
            if session.acpmux.isReady {
                feedStore.syncState = .live
                connectivityUploader.record(kind: "acpmux_recover", macDeviceId: macID)
            }
            phaseChanged(session)
        } catch is CancellationError {
        } catch {
            session.chatsError = LinkController.reason(error)
        }
    }
}
#endif
