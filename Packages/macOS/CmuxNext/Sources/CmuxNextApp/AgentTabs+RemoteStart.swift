import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextTabs
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation

/// New agent chats in a workspace of another machine (SSH, owner Cloud VM; cx-k21v): the tab's
/// host is that store (`registry:<id>`); the chat starts in that machine's acpmux
/// (`agent-session-start`, policy `ask`) at the first send, never on this Mac.
extension AgentTabStore {
    /// `registry:<id>` of `daemon`'s store (a new chat's host there); nil for this Mac or no id yet.
    static func registryHost(of daemon: DaemonService) -> String? {
        guard !daemon.isLocal, let id = daemon.store.registryID ?? daemon.identity?.sessionID, !id.isEmpty else { return nil }
        return AgentTabRemoteStart.registryPrefix + id.lowercased()
    }

    /// The chat tab `place` makes in `pane` of `daemon`: here the store's own conversation tab; for another computer's chat,
    /// its detached conversation there and the reference tab here (``RemoteConversations``).
    func createChat(_ place: RemoteChatPlace, _ pane: PaneID, _ daemon: DaemonService, _ record: AgentSessionRef, _ key: String,
                    _ transaction: ClientTransactionID, _ split: ConversationTabSplit?) async throws -> (created: AgentTabCreated, sequence: UInt64?) {
        guard case .machine(let machine, _) = place else { return try await create(pane, daemon, record, key, transaction, split) }
        let made = try await RemoteConversations.create(on: daemon, machine: machine, sessionName: record.hostName ?? machine.daemon.machineID, pane: pane, split: split)
        return (AgentTabCreated(key: made.key, surface: made.surface), made.sequence)
    }

    /// Tab `key` as its machine's store lists it (surface, session once started); waits for a tab
    /// being created, starts nothing; nil until the tree lists it (the start reads it again). `target`: the conversation
    /// on another computer a reference tab shows, whose surface and session there are the chat's.
    func existingRemoteChat(_ key: String, machine: String? = nil, target: RemoteConversationTarget? = nil) async throws -> (surface: UInt64, session: String?)? {
        let scoped = tabKey(key, machine: machine)
        if let pending = remoteCreations[scoped] { _ = try await pending.value() }
        let key = resolveRemote(key, machine: scoped.machine)
        let scopedKey = AgentTabKey(machine: scoped.machine, key: key)
        guard let (record, store) = record(for: scopedKey), let tab = store.tab(id: key), !ProvisionalTab.isProvisional(key) else {
            return nil
        }
        let found = try await target?.resolve()
        if let session = sessions[scopedKey] ?? record.session ?? found?.session {
            let seed = await remoteSeeds[scopedKey]?.peek()
            onRemoteChatStarted?(record.host, session, seed?.cwd ?? tab.cwd, record.harness)
        }
        return (found?.surface ?? tab.surface.rawValue, sessions[scopedKey] ?? record.session ?? found?.session)
    }

    /// Starts tab `key`'s chat on its machine (`agent-session-start`) once, from the page's first
    /// send, in the page's folder and agent (nil: the seed's, then a workspace folder there).
    func startRemoteChat(_ key: String, machine: String, machineName: String? = nil, cwd: String? = nil, harness: String? = nil, model: String? = nil,
                         personKey: AgentSessionAttachClient.PersonKey? = nil, ownerLink: AgentSessionAttachClient.OwnerLink? = nil,
                         teammate: AgentSessionAttachClient.Teammate? = nil, reconnect: AgentSessionAttachClient.Reconnect? = nil,
                         target: RemoteConversationTarget? = nil, endpoint: @escaping AgentSessionAttachClient.EndpointProvider) async throws
        -> AgentTabRemoteStart.Started {
        let scoped = resolvedRemoteKey(AgentTabKey(machine: machine, key: key)) // a start under the provisional id outlives its dropped alias
        if let running = remoteStarts[scoped] { return try await running.value }
        // task-owner: one start per tab, stored before its first wait, so a ready and a reconnect
        // handshake that overlap share it (the daemon refuses a second start with `limit`)
        let task = Task<AgentTabRemoteStart.Started, any Error> { [weak self] in
            guard let self else { throw CancellationError() }
            return try await runRemoteStart(key, machine: machine, machineName: machineName, cwd: cwd, harness: harness, model: model, personKey: personKey,
                                            ownerLink: ownerLink, teammate: teammate, reconnect: reconnect, target: target, endpoint: endpoint)
        }
        remoteStarts[scoped] = task
        defer { for entry in remoteStarts.entries where entry.value == task { _ = remoteStarts.removeValue(forKey: entry.key) } } // wherever a rekey moved it
        return try await task.value
    }

    private func runRemoteStart(_ key: String, machine: String, machineName: String?, cwd chosen: String?, harness chosenHarness: String?, model chosenModel: String?,
                                personKey: AgentSessionAttachClient.PersonKey?, ownerLink: AgentSessionAttachClient.OwnerLink?,
                                teammate: AgentSessionAttachClient.Teammate?, reconnect: AgentSessionAttachClient.Reconnect?,
                                target: RemoteConversationTarget?, endpoint: @escaping AgentSessionAttachClient.EndpointProvider) async throws
        -> AgentTabRemoteStart.Started {
        let scoped = resolvedRemoteKey(AgentTabKey(machine: machine, key: key))
        if let pending = remoteCreations[scoped] { _ = try await pending.value() }
        let key = resolveRemote(key, machine: machine)
        let scopedKey = AgentTabKey(machine: machine, key: key)
        guard let (record, store) = record(for: scopedKey), let tab = store.tab(id: key), !ProvisionalTab.isProvisional(key) else {
            throw AgentRemoteStartRefusal(code: "agent_session.unknown_tab", machine: machineName ?? machine)
        }
        let found = try await target?.resolve() // another computer's chat: its surface and session there
        let surface = found?.surface ?? tab.surface.rawValue
        let seed = await remoteSeeds[scopedKey]?.peek()
        if let session = sessions[scopedKey] ?? record.session ?? found?.session {
            onRemoteChatStarted?(record.host, session, chosen ?? seed?.cwd, chosenHarness ?? record.harness)
            return .init(surface: surface, session: session)
        }
        // A teammate's Cloud machine (the Cloud API's answer on its link): its owner starts chats
        // there, so none is sent, and the card offers New Cloud Machine (cmux#29214). The owner
        // check below is unchanged: only an owner answer ever sends a start.
        if ownerLink != nil, let teammate, await teammate() { throw AgentRemoteStartRefusal.teamMachine(machine: machineName ?? machine) }
        // Only an absolute folder of that machine (a `~` or relative one is not its path).
        let absolute = { (path: String?) in path.flatMap { $0.hasPrefix("/") ? $0 : nil } }
        // Non-Cloud hosts keep the folder fallback and refusal; a Cloud host gets no cwd and makes `~/chats/<id>` (its unread link fails as that).
        // A reference tab's workspace folder is this computer's, never the chat's: that computer's own work folder instead.
        var fallback = absolute(chosen) ?? absolute(seed?.cwd) ?? (ownerLink == nil && found == nil ? remoteFolderScoped?(scopedKey) ?? remoteFolder?(key) : nil)
        var supportsNoCwd = false
        if fallback == nil {
            let lister = AgentSessionAttachClient(surface: surface, reconnect: reconnect, endpoint: endpoint)
            do { if ownerLink != nil { supportsNoCwd = try await lister.supportsNoCwd() }; if !supportsNoCwd { fallback = try await lister.folders().work } } catch where ownerLink != nil {
                await lister.close(); throw (error as? AgentSessionAttachError).map { AgentRemoteStartRefusal(code: $0.code, machine: machineName ?? machine, detail: $0.message) } ?? error
            } catch {}
            await lister.close()
        }
        if fallback == nil && !supportsNoCwd {
            throw AgentRemoteStartRefusal.folderNeeded(machine: machineName ?? machine)
        }
        let client = AgentSessionAttachClient(surface: surface, requestTimeout: AgentTabRemoteStart.timeout, reconnect: reconnect, endpoint: endpoint)
        let result: Result<String, any Error>
        let home = fallback.map { existingView(key, machine: machine)?.model.transport.remoteHomeChosen.contains($0) == true } ?? false // the person's Use Home Folder (cx-1bhjj)
        let harness = chosenHarness ?? seed?.harness
        // A default model pick is omitted by the page. After a harness switch it must remain
        // that harness's default, rather than restoring the previous harness's seeded model.
        let model = chosenModel ?? (harness == seed?.harness ? seed?.model : nil)
        do {
            result = .success(try await client.start(cwd: fallback, harness: harness, homeConfirmed: home, personKey: personKey,
                                                     ownerLink: ownerLink, model: model, permissionMode: startPermissionMode()))
        } catch { result = .failure(error) }
        let phases = await client.startPhases
        await client.close()
        switch result {
        case .success(let session):
            if self.record(for: scopedKey) != nil { sessions[scopedKey] = session }
            onRemoteChatStarted?(record.host, session, fallback, harness)
            return .init(surface: surface, session: session, phases: phases)
        case .failure(let error as AgentSessionAttachError):
            if error.code == "agent_session.bound", let session = self.record(for: scopedKey)?.record.session {
                onRemoteChatStarted?(record.host, session, fallback, harness)
                return .init(surface: surface, session: session)
            }
            let code = AgentSessionAttachError.classified(error.code, teammate: await teammate?() ?? false)
            throw AgentRemoteStartRefusal.refused(error, code: code, machine: machineName ?? machine, folder: fallback, harness: harness,
                                                  name: \String.chiefHarnessName)
        case .failure(let error):
            throw error
        }
    }
}

/// The start of a new chat on another machine, as the remote pane host calls it.
nonisolated enum AgentTabRemoteStart {
    static let registryPrefix = MachineRegistry.registryHostPrefix
    /// Each request of the start's client but the start (`AgentSessionAttachClient.startTimeout`).
    static let timeout: Duration = .seconds(75)

    struct Started: Sendable, Equatable {
        let surface: UInt64
        let session: String
        /// The machine's own phases of the start (`timings_ms`), when its daemon sent them.
        var phases: [String: Int]?
    }
}

extension AgentRemoteStartRefusal { static let folderNeededCode = "app.folder_needed" } // folderNeeded(machine:)'s code (defaults snapshot key)
