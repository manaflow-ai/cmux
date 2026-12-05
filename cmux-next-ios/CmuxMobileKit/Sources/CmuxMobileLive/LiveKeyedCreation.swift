import CmuxMobileModel
import CmuxMobileTransport
import Foundation

/// A new workspace's creates on the Mac, keyed so they can be sent again: `create-workspace` and
/// its first `new-conversation-tab` carry `origin` and `mutation_id` (and the workspace its own
/// `key`), so the Mac's daemon answers a second send with what the first made (its mutation
/// ledger, `replayed: true`), never a second workspace or tab. A reply lost with its link (the
/// relay dropped, the channel closed, the answer came after the deadline) is sent again once the
/// link and the Mac's list are back, within ``creationWait``; a Mac that was busy (its registry
/// locked, hostd's queue full) is asked again after a pause. Only the Mac's own refusal ends a
/// create at once (Aziz, 2026-12-04: "Couldn't create a workspace on Aziz's MacBook Pro
/// (NIGHTLY)" over a relay that kept going quiet).
extension LiveWorkspaceCreationBackend {
    /// The ledger origin of the phone's keyed creates (any short name the daemon takes).
    nonisolated static let creationOrigin = "ios-new-workspace"

    /// How long a new workspace waits for its Mac in all: for a link that is not up yet, one that
    /// dropped under a create and comes back (a relay re-dial takes seconds), or a busy Mac.
    nonisolated static let creationWait: Duration = .seconds(60)

    /// What a keyed send ended as when it never got the Mac's answer.
    enum KeyedSendFailure: Error, Equatable {
        /// The link didn't come back within the wait.
        case lostConnection
        /// The Mac stayed busy through every try.
        case busy(String)
    }

    /// The `create-workspace` params of a keyed create: the workspace's key is the creation's,
    /// and the ledger names the create by it.
    nonisolated static func keyedCreateParams(name: String, key: String) -> [String: any Sendable] {
        ["name": name, "key": key, "origin": creationOrigin, "mutation_id": key]
    }

    /// `params` as the client's request takes them: built off the main actor from Sendable
    /// values, so each send has its own copy to hand to the client.
    nonisolated static func wire(_ params: [String: any Sendable]) -> [String: Any] {
        params.mapValues { $0 as Any }
    }

    /// The ledger id of the keyed first tab of the workspace `key`.
    nonisolated static func tabMutationID(key: String) -> String { "\(key)-tab" }

    /// Whether `error` is the Mac saying it was busy, not refusing: hostd's full queue
    /// (`busy`) or the daemon's registry lock (SQLite's busy timeout ran out: `registry_busy`, or
    /// its message on a daemon older than that code). Neither applied the request, so asking
    /// again is safe keyed or not.
    nonisolated static func isBusy(_ error: DaemonReplyError) -> Bool {
        if error.code == "busy" || error.code == "registry_busy" { return true }
        let message = error.message.lowercased()
        return message.contains("database is locked") || message.contains("database is busy")
    }

    /// Whether `error` is an older Mac's lane refusing the creation's keys (cmux-mobile-host
    /// names the fields it doesn't take): nothing reached the daemon, so the create goes again
    /// without them.
    nonisolated static func refusesKeys(_ error: DaemonReplyError) -> Bool {
        error.code == "forbidden" && error.message.contains("does not take")
    }

    /// Whether `error` says the request's channel is gone (closed, or ended under it), so the
    /// next send waits for a new one; a reply that only came late leaves the channel standing.
    nonisolated static func channelEnded(_ error: any Error) -> Bool {
        guard let link = error as? LinkError else { return true }
        return link.code != DaemonClient.replyTimeout
    }

    /// The person's words for a create that never got its answer; `retrySafe`: sending it again
    /// can't make a second workspace.
    nonisolated static func failure(_ send: KeyedSendFailure, retrySafe: Bool) -> WorkspaceCreationError {
        switch send {
        case .lostConnection:
            WorkspaceCreationError("The connection to the Mac dropped before it answered. Try again.", isForPerson: true,
                                   kind: .lostConnection, retrySafe: retrySafe)
        case .busy:
            WorkspaceCreationError("The Mac was busy and didn't make it. Try again.", isForPerson: true,
                                   kind: .macBusy, retrySafe: retrySafe)
        }
    }

    /// A bound daemon client for `macID`: the current one, or the next one once the link and the
    /// Mac's list are back, until `deadline`. `lost` is a client whose channel failed: a
    /// different one is waited for while the list is still bound to it.
    func boundClient(on macID: String, replacing lost: DaemonClient? = nil,
                     until deadline: ContinuousClock.Instant) async -> DaemonClient? {
        let ready: @MainActor () -> Bool = { [weak self] in
            guard let self, self.canCreate(on: macID), let client = self.sync.daemon else { return false }
            return lost.map { client !== $0 } ?? true
        }
        if ready() { return sync.daemon }
        let budget = deadline - ContinuousClock.now
        guard budget > .zero else { return nil }
        guard await ObservationWait(ready, budget: budget).value else { return nil }
        return sync.daemon
    }

    /// Sends one command, again after a pause when the Mac was busy, and (`resend`, a keyed
    /// command) again on the channel that comes back when its answer was lost, until `deadline`;
    /// the Mac's reply. A refusal from the Mac is thrown as it came (`DaemonReplyError`). `client`
    /// is the channel the next send goes on, left at the one that answered.
    func send(_ cmd: String, params: [String: any Sendable], macID: String, client: inout DaemonClient, resend: Bool,
              until deadline: ContinuousClock.Instant) async throws -> [String: Any] {
        var pause = Duration.milliseconds(500)
        while true {
            do {
                return try WorkspaceSync.check(await client.request(cmd, params: Self.wire(params), deadline: creationReplyDeadline))
            } catch let error as DaemonReplyError where Self.isBusy(error) {
                creationLog.notice("\(cmd, privacy: .public): the Mac was busy (\(error.message, privacy: .public)); asking again")
                guard ContinuousClock.now + pause < deadline else { throw KeyedSendFailure.busy(error.message) }
                try await Task.sleep(for: pause)
                pause = min(pause * 2, .seconds(4))
            } catch let refusal as DaemonReplyError {
                // The Mac's answer: its refusal ends the create.
                throw refusal
            } catch let cancelled as CancellationError {
                throw cancelled
            } catch {
                // Not the Mac's answer: the link (a closed channel, a reply after its deadline).
                creationLog.notice("\(cmd, privacy: .public): no answer (\(String(describing: error), privacy: .public))")
                guard resend, ContinuousClock.now < deadline else { throw KeyedSendFailure.lostConnection }
                // A channel that ended is waited out for the next one. An answer that only came late
                // leaves its channel standing: once the link is up again (the relay went quiet and
                // came back on the same channel), the same channel takes the resend.
                let ended = Self.channelEnded(error)
                let stillBound = sync.daemon === client && canCreate(on: macID) && !ended
                guard let next = stillBound ? client
                        : await boundClient(on: macID, replacing: ended ? client : nil, until: deadline) else {
                    throw KeyedSendFailure.lostConnection
                }
                creationLog.notice("\(cmd, privacy: .public): sending it again, keyed")
                client = next
            }
        }
    }

    /// A new workspace named `name` whose first tab is the agent chat `agentSession`, keyed by
    /// `creationKey` (``NewWorkspaceRequest/creationKey``): its key and its tab, sent again over a
    /// link that came back. A tab the Mac refuses takes the workspace back; a create that never
    /// got its answers is settled when the link is back (``settleLater(_:key:macID:)``).
    func createKeyedChatWorkspace(name: String, creationKey: String, agentSession: [String: String], macID: String,
                                  client first: DaemonClient,
                                  deadline: ContinuousClock.Instant) async throws -> (key: String, surface: Int?) {
        var client = first
        // A Retry claims a create left unsettled: it finishes it (same keys) instead.
        unsettledCreations[creationKey] = nil
        var key = creationKeys[creationKey] ?? creationKey
        var keyed = true
        // The workspace the Mac may hold once a create was sent: settled if the answers are lost.
        var sent: String?
        // An older Mac's unkeyed workspace, once its create answered.
        var unkeyedMade: String?
        do {
            var data: [String: Any]
            sent = key
            do {
                data = try await send("create-workspace", params: Self.keyedCreateParams(name: name, key: key), macID: macID,
                                      client: &client, resend: true, until: deadline)
            } catch let refusal as DaemonReplyError where Self.refusesKeys(refusal) {
                // An older Mac's lane takes no keys: as before, sent once, never settled here.
                keyed = false
                sent = nil
                data = try await send("create-workspace", params: ["name": name], macID: macID, client: &client,
                                      resend: false, until: deadline)
            }
            data = data["data"] as? [String: Any] ?? data
            if keyed, data["replayed"] as? Bool == true,
               let tree = try? await sync.listNow(), !tree.workspaces.contains(where: { $0.id == key }) {
                // The first try's workspace was made and has closed since (settled, or closed on
                // the Mac): a new one is no second workspace.
                key = UUID().uuidString.lowercased()
                creationKeys[creationKey] = key
                sent = key
                data = try await send("create-workspace", params: Self.keyedCreateParams(name: name, key: key), macID: macID,
                                      client: &client, resend: true, until: deadline)
                data = data["data"] as? [String: Any] ?? data
            }
            guard let id = data["workspace"] as? Int, let made = data["key"] as? String else {
                throw WorkspaceCreationError("The Mac didn't say which workspace it created")
            }
            if keyed { sent = made } else { unkeyedMade = made }
            var tabParams: [String: any Sendable] = ["workspace": id, "agent_session": agentSession]
            if keyed {
                tabParams["origin"] = Self.creationOrigin
                tabParams["mutation_id"] = Self.tabMutationID(key: made)
            }
            let tab: [String: Any]
            do {
                tab = try await send("new-conversation-tab", params: tabParams, macID: macID, client: &client,
                                     resend: keyed, until: deadline)
            } catch let refusal as DaemonReplyError {
                // The Mac refused the tab: an empty workspace is never left behind.
                sent = nil
                _ = try? await client.request("close-workspace", params: ["key": made])
                throw refusal
            }
            // The creation's key stays until its workspace is listed (``finishCreation(_:)``): a
            // Retry after a lost list sends the key that made it, never one whose workspace closed.
            return (made, (tab["data"] as? [String: Any])?["surface"] as? Int)
        } catch let failed as KeyedSendFailure {
            let retrySafe: Bool
            if keyed {
                // The Mac may hold the workspace with no tab (its answer lost, or a tab the busy
                // Mac never made): Retry finishes it with the same keys; else it goes once the
                // link is back.
                if let sent { settleLater(creationKey, key: sent, macID: macID) }
                retrySafe = true
            } else if case .busy = failed {
                // An older Mac, unkeyed: a busy answer applied nothing, and a workspace its create
                // made with no tab is closed now, so a Retry makes the only one.
                if let unkeyedMade {
                    retrySafe = await closeEmpty(unkeyedMade, on: client)
                } else {
                    retrySafe = true
                }
            } else {
                // Unkeyed and its answer lost: the Mac may hold it, and a Retry would make another.
                retrySafe = false
            }
            throw Self.failure(failed, retrySafe: retrySafe)
        }
    }

    /// Closes the workspace `key` that a create left with no tab; whether the Mac said it did.
    func closeEmpty(_ key: String, on client: DaemonClient) async -> Bool {
        guard let reply = try? await client.request("close-workspace", params: ["key": key]) else { return false }
        return (try? WorkspaceSync.check(reply)) != nil
    }

    /// A creation whose workspace the Mac listed: a Retry has nothing left to finish.
    func finishCreation(_ creationKey: String) {
        creationKeys[creationKey] = nil
        startedChats[creationKey] = nil
    }

    /// The new workspace `key` as the Mac lists it, listing again (on the link that comes back)
    /// until `deadline`; nil when two lists leave it out.
    func listedWorkspace(_ key: String, macID: String, deadline: ContinuousClock.Instant) async throws -> Workspace? {
        var (misses, failures) = (0, 0)
        while true {
            do {
                if let workspace = try await sync.listNow().workspaces.first(where: { $0.id == key }) { return workspace }
                misses += 1
                if misses == 2 { return nil }
            } catch let cancelled as CancellationError {
                throw cancelled
            } catch {
                // The list didn't come (the link): the workspace stands; asked again on the link
                // that is up, a few times.
                failures += 1
                guard failures < 3, await boundClient(on: macID, until: deadline) != nil else {
                    throw Self.failure(.lostConnection, retrySafe: true)
                }
            }
        }
    }

    /// A create whose answers were lost with the link: the Mac may hold its workspace with no
    /// tab. Once the link is back, unless a Retry claimed it (``createKeyedChatWorkspace``), that
    /// empty workspace is closed, so no row the person didn't get is left on the Mac.
    func settleLater(_ creationKey: String, key: String, macID: String) {
        unsettledCreations[creationKey] = key
        Task { @MainActor [weak self] in
            let deadline = ContinuousClock.now + LiveWorkspaceCreationBackend.settleWait
            guard let self, await self.boundClient(on: macID, until: deadline) != nil,
                  self.unsettledCreations[creationKey] == key,
                  let tree = try? await self.sync.listNow(), self.unsettledCreations[creationKey] == key else { return }
            self.unsettledCreations[creationKey] = nil
            // Only a workspace with nothing in it: one that has a tab is the person's now.
            guard let left = tree.workspaces.first(where: { $0.id == key }), left.tabs.isEmpty,
                  let client = self.sync.daemon else { return }
            creationLog.notice("closing the empty workspace a lost create left on the Mac")
            _ = try? await client.request("close-workspace", params: ["key": key])
        }
    }

    /// How long a lost create's workspace is waited on to be settled.
    nonisolated static let settleWait: Duration = .seconds(600)
}
