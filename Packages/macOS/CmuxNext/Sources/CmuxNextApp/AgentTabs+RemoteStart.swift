import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextTabs
import CmuxNextDaemon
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

    /// Tab `key` as its machine's store lists it (surface, session once started); waits for a tab
    /// being created, starts nothing; nil until the tree lists it (the start reads it again).
    func existingRemoteChat(_ key: String, machine: String? = nil) async throws -> (surface: UInt64, session: String?)? {
        let scoped = tabKey(key, machine: machine)
        if let pending = remoteCreations[scoped] { _ = try await pending.value() }
        let key = resolveRemote(key, machine: scoped.machine)
        let scopedKey = AgentTabKey(machine: scoped.machine, key: key)
        guard let (record, store) = record(for: scopedKey), let tab = store.tab(id: key), !ProvisionalTab.isProvisional(key) else {
            return nil
        }
        if let session = sessions[scopedKey] ?? record.session {
            let seed = await remoteSeeds[scopedKey]?.peek()
            onRemoteChatStarted?(record.host, session, seed?.cwd ?? tab.cwd, record.harness)
        }
        return (tab.surface.rawValue, sessions[scopedKey] ?? record.session)
    }

    /// Starts tab `key`'s chat on its machine (`agent-session-start`) once, from the page's first
    /// send, in the page's folder and agent (nil: the seed's, then a workspace folder there).
    func startRemoteChat(_ key: String, machine: String, machineName: String? = nil, cwd: String? = nil, harness: String? = nil, model: String? = nil,
                         personKey: AgentSessionAttachClient.PersonKey? = nil, ownerLink: AgentSessionAttachClient.OwnerLink? = nil,
                         teammate: AgentSessionAttachClient.Teammate? = nil, reconnect: AgentSessionAttachClient.Reconnect? = nil,
                         endpoint: @escaping AgentSessionAttachClient.EndpointProvider) async throws
        -> AgentTabRemoteStart.Started {
        let scoped = resolvedRemoteKey(AgentTabKey(machine: machine, key: key)) // a start under the provisional id outlives its dropped alias
        if let running = remoteStarts[scoped] { return try await running.value }
        // task-owner: one start per tab, stored before its first wait, so a ready and a reconnect
        // handshake that overlap share it (the daemon refuses a second start with `limit`)
        let task = Task<AgentTabRemoteStart.Started, any Error> { [weak self] in
            guard let self else { throw CancellationError() }
            return try await runRemoteStart(key, machine: machine, machineName: machineName, cwd: cwd, harness: harness, model: model, personKey: personKey,
                                            ownerLink: ownerLink, teammate: teammate, reconnect: reconnect, endpoint: endpoint)
        }
        remoteStarts[scoped] = task
        defer { for entry in remoteStarts.entries where entry.value == task { _ = remoteStarts.removeValue(forKey: entry.key) } } // wherever a rekey moved it
        return try await task.value
    }

    private func runRemoteStart(_ key: String, machine: String, machineName: String?, cwd chosen: String?, harness chosenHarness: String?, model chosenModel: String?,
                                personKey: AgentSessionAttachClient.PersonKey?, ownerLink: AgentSessionAttachClient.OwnerLink?,
                                teammate: AgentSessionAttachClient.Teammate?, reconnect: AgentSessionAttachClient.Reconnect?,
                                endpoint: @escaping AgentSessionAttachClient.EndpointProvider) async throws
        -> AgentTabRemoteStart.Started {
        let scoped = resolvedRemoteKey(AgentTabKey(machine: machine, key: key))
        if let pending = remoteCreations[scoped] { _ = try await pending.value() }
        let key = resolveRemote(key, machine: machine)
        let scopedKey = AgentTabKey(machine: machine, key: key)
        guard let (record, store) = record(for: scopedKey), let tab = store.tab(id: key), !ProvisionalTab.isProvisional(key) else {
            throw AgentRemoteStartRefusal(code: "agent_session.unknown_tab", machine: machineName ?? machine)
        }
        let surface = tab.surface.rawValue
        let seed = await remoteSeeds[scopedKey]?.peek()
        if let session = sessions[scopedKey] ?? record.session {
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
        var fallback = absolute(chosen) ?? absolute(seed?.cwd) ?? (ownerLink == nil ? remoteFolderScoped?(scopedKey) ?? remoteFolder?(key) : nil)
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
        // The owner's model credential its Cloud start chose, else Cloud first use's pick for the harness (read now; never sent to a machine that is not theirs).
        let credential: CloudAgentCredential?
        do {
            credential = ownerLink == nil ? nil : try await cloudCredentials?.launchCredential(chat: key, machine: machine, harness: harness, model: model)
        } catch let failure as CloudAgentCredentials.Failure {
            let text = credentialRefusal(failure, harness: harness)
            showCredentialNotice(text, tab: key, machine: machine, harness: harness)
            await client.close()
            throw AgentRemoteStartRefusal(code: "app.model_connection", machine: machineName ?? machine, detail: failure.namingSource(text))
        } catch {
            await client.close()
            throw error
        }
        existingView(key, machine: machine)?.clearModelConnectionNotice()
        let machineHarness = credential?.harness ?? harness
        let machineModel = credential?.model ?? model
        do {
            result = .success(try await CloudSetup.startWithClaudeFallback(
                cloudCredentials?.claudeAuth(chat: key, machine: machine, harness: harness), isSignedIn: {
                    guard let ownerLink else { return false }
                    return await AgentSessionAttachClient.isClaudeSignedIn(endpoint: endpoint, ownerLink: ownerLink)
                }
            ) { auth in
                try await client.start(cwd: fallback, harness: machineHarness, homeConfirmed: home, personKey: personKey, ownerLink: ownerLink, model: machineModel, permissionMode: startPermissionMode(),
                                       startMode: ownerLink != nil && harness == seed?.harness ? seed?.mode : nil,
                                       credentials: credential?.env, launchEndpoint: credential?.endpoint,
                                       credentialConnection: credential.map { cloudCredentials?.credentialBinding($0) ?? $0.connectionID }, claudeAuth: auth, hostedMcpServers: ownerLink != nil ? seed?.hostedMcpServers : nil)
            })
        } catch { result = .failure(error) }
        let phases = await client.startPhases
        await client.close()
        switch result {
        case .success(let session):
            // The daemon bound the session on its tab (it is the record's writer); this is the view mirror.
            if self.record(for: scopedKey) != nil { sessions[scopedKey] = session }
            frontedChats.updateMetadata(forCloudTab: scopedKey, session: session, host: record.host, surface: surface)
            if let credential {
                trackModelConnection(credential, tab: key, machine: machine, surface: surface, sessionID: session, harness: harness,
                                     ownerLink: ownerLink, reconnect: reconnect, endpoint: endpoint)
            }
            onRemoteChatStarted?(record.host, session, fallback, machineHarness)
            return .init(surface: surface, session: session, phases: phases)
        case .failure(let error as AgentSessionAttachError):
            // A start whose answer was lost already bound the tab: show that chat.
            if error.code == "agent_session.bound", let session = self.record(for: scopedKey)?.record.session {
                onRemoteChatStarted?(record.host, session, fallback, harness)
                return .init(surface: surface, session: session)
            }
            if error.code == AgentRemoteStartRefusal.connectionKeyRefusedCode,
               let provider = error.details?["provider"]?.stringValue {
                let text = String(format: String(localized: "cloud.modelConnection.keyRefused",
                    defaultValue: "Your %@ key was refused. Replace it in Settings > Models.", bundle: .module.inAppLanguage), provider)
                showCredentialNotice(text, tab: key, machine: machine, harness: harness)
                throw AgentRemoteStartRefusal(code: AgentRemoteStartRefusal.connectionKeyRefusedCode,
                                              machine: machineName ?? machine, detail: text)
            }
            if error.code == AgentSessionAttachClient.endpointCredentialsUnsupported {
                throw AgentRemoteStartRefusal(code: error.code, machine: machineName ?? machine, detail: CloudMachineRoute.tooOld)
            }
            // A link that came up as a teammate's while the start connected is refused as one.
            let code = AgentSessionAttachError.classified(error.code, teammate: await teammate?() ?? false)
            throw AgentRemoteStartRefusal.refused(error, code: code, machine: machineName ?? machine, folder: fallback, harness: harness,
                                                  name: \String.chiefHarnessName) // an agent not signed in there, by name (hq#11225)
        case .failure(let error):
            throw error
        }
    }
    func restoreModelConnection(tab: String, machine: String, surface: UInt64, sessionID: String,
                                ownerLink: @escaping AgentSessionAttachClient.OwnerLink,
                                reconnect: AgentSessionAttachClient.Reconnect?,
                                endpoint: @escaping AgentSessionAttachClient.EndpointProvider) async -> Bool {
        await cloudCredentials?.restoreModelConnection(chat: tab, machine: machine, surface: surface, sessionID: sessionID, ownerLink: ownerLink,
                                                       reconnect: reconnect, endpoint: endpoint, onDelivered: { [weak self] in
            self?.existingView(tab, machine: machine)?.clearModelConnectionNotice()
        }, onRefusal: { [weak self] failure, harness in
            guard let self else { return }
            showCredentialNotice(credentialRefusal(failure, harness: harness), tab: tab, machine: machine, harness: harness)
        }) ?? false
    }

    private func trackModelConnection(_ credential: CloudAgentCredential, tab: String, machine: String, surface: UInt64, sessionID: String,
                                      harness: String?, ownerLink: AgentSessionAttachClient.OwnerLink?,
                                      reconnect: AgentSessionAttachClient.Reconnect?,
                                      endpoint: @escaping AgentSessionAttachClient.EndpointProvider) {
        cloudCredentials?.trackModelConnection(credential, chat: tab, machine: machine, surface: surface, sessionID: sessionID, ownerLink: ownerLink,
                                               reconnect: reconnect, endpoint: endpoint) { [weak self] in
            guard let self else { return }
            let text = credentialRefusal(.refused(reason: "chatgpt.reauth_required"), harness: harness)
            showCredentialNotice(text, tab: tab, machine: machine, harness: harness)
        }
    }

    func showCredentialNotice(_ title: String, tab: String, machine: String, harness: String?) {
        guard let view = existingView(tab, machine: machine) else { return }
        view.showModelConnectionNotice(title,
            button: String(localized: "cloud.modelConnection.settings", defaultValue: "Settings", bundle: .module.inAppLanguage)) { [weak self, session = view.model.sessionId] in
                self?.cloudCredentials?.openModelConnectionSettings(machine: machine, harness: harness, session: session)
            }
    }

    func credentialRefusal(_ failure: CloudAgentCredentials.Failure, harness: String?) -> String {
        failure.modelConnectionNotice(harness: harness, bundle: .module.inAppLanguage)
    }

    /// Builds the remote pane host for `key`, supporting both live tabs mirrored from another machine's daemon
    /// and paused/disconnected fronted Cloud chats that open directly on their saved transcript (`CloudSavedChat` / `AgentPaneTailDisk`).
    static func makeRemoteHost(for key: AgentTabKey, tabs: AgentTabStore, services: AppServices) -> (any AgentPaneHostProviding)? {
        let record: AgentSessionRef, daemon: DaemonService, surface: UInt64, offlineCloud: Bool
        if let (tab, _) = services.locateTab(key.key, onMachine: key.machine), let liveRecord = tab.agentSession {
            record = liveRecord
            do {
                daemon = try services.machines.agentDaemon(forTab: tab)
            } catch {
                return AgentTabRefusedHost(refusal: AgentRemoteStartRefusal(code: AgentRemoteStartRefusal.hostMismatchCode, machine: record.hostName ?? record.host))
            }
            surface = tab.surface.rawValue
            offlineCloud = false
        } else if let offline = CloudFrontedChats.offlineChat(for: key, services: services) {
            (record, daemon, surface, offlineCloud) = (offline.record, offline.daemon, offline.surface, true)
        } else {
            return nil
        }
        let started = record.host.hasPrefix(AgentTabRemoteStart.registryPrefix)
        let machine = record.hostName ?? services.machines.machineName(daemon.machineID) ?? daemon.machineID
        let machineID = daemon.machineID
        let session = record.session ?? tabs.sessions[tabs.resolvedKey(key)]
        let cloudOfflineAllowed = offlineCloud || (services.machines.session(daemon.machineID) != nil && daemon.connection == nil && daemon.identity == nil && session != nil)
        guard !daemon.isLocal, cloudOfflineAllowed || (daemon.supports(DaemonCapability.agentSessionAttach.rawValue) && daemon.remoteEndpoint != nil) else {
            guard started else { return nil }
            return AgentTabRefusedHost(refusal: .startUnsupported(machine: machine))
        }
        let endpoint = AgentTabRemoteHost.endpoint(on: daemon)
        let reconnect = tabs.machineLink.reconnecting(machine: daemon.machineID)
        var host = AgentTabRemoteHost(surface: surface, session: session, machine: machine, hostID: record.host, endpoint: endpoint, reconnect: reconnect, servesTrust: daemon.supports(DaemonCapability.agentSessionTrust.rawValue),
                                       servesKeyedReason: daemon.supports(DaemonCapability.agentSessionStartKeyedReason.rawValue))
        host.linksHost = AgentTabStore.registryHost(of: daemon); host.chatNoted = AgentTabRemoteHost.notesChats(of: machineID)
        host.servesSide = daemon.supports(DaemonCapability.agentSessionSide.rawValue)
        host.servesFork = daemon.supports(DaemonCapability.agentSessionFork.rawValue); host.knownCapabilities = daemon.connection != nil && daemon.identity != nil
        host.servesMachineLogin = daemon.supports(DaemonCapability.agentSessionLoginMachine.rawValue)
        host.cloudMachineID = services.machines.session(daemon.machineID)?.machineID; host.hostCall = host.cloudMachineID == nil ? nil : services.machines.daemon(machine: key.machine)?.cloudChatCalls(tab: key.key); host.savedChat = host.cloudMachineID.map { CloudSavedChat.reader(machine: $0, auth: services.cloud.auth) }
        if host.cloudMachineID != nil {
            let timelines = services.cloud.sendTimelines, timedMachine = daemon.machineID, timedTab = key.key
            host.cloudSendMark = { step, phases in timelines.mark(step, machine: timedMachine, tab: timedTab, phases: phases) }
        }
        host.servesLogin = daemon.supports(DaemonCapability.agentSessionLogin.rawValue)
        (host.cloudAccount, host.personName) = host.cloudMachineID == nil ? (nil, nil) : (services.cloud.account, services.cloud.auth.user?.displayName)
        host.cloudHandoffs = host.cloudMachineID != nil && CloudHandoffTurnOpener.refusal(services) == nil
        if host.cloudMachineID != nil, services.cloudTurnRewindHost.offered {
            host.cloudTurnRewind = { [weak services] session in await services?.cloudTurnRewindHost.rows(chat: key.key, session: session) ?? [] }
        }
        host.cloudFolderAdd = host.cloudMachineID != nil && CloudUploads.addFolderIsOn(services)
        if host.cloudFolderAdd { services.cloud.accessAsks.start(services: services) }
        let links = services.machines.session(daemon.machineID).map { CloudMachineLinks(appLink: $0.appLink) }
        host.ownerLink = links?.ownerLink
        if links != nil {
            host.claudeSignedIn = { [weak services] in await services?.chatSignIn.closeChatApproval(key.key, onMachine: machineID) }
        }
        if host.cloudMachineID != nil, let ownerLink = links?.ownerLink {
            host.restoreCloudCredential = { [weak tabs, weak daemon] surface, session, allowReconnect in
                if !allowReconnect, await daemon?.connection == nil { return false }
                return await tabs?.restoreModelConnection(tab: key.key, machine: key.machine, surface: surface, sessionID: session, ownerLink: ownerLink, reconnect: allowReconnect ? reconnect : nil, endpoint: endpoint) ?? false
            }
        }
        if let cloudMachineID = host.cloudMachineID, let ownerLink = links?.ownerLink, let session = services.machines.session(daemon.machineID) {
            host.updateMachine = { [weak services, weak session] in
                guard await ownerLink() != nil, let services, let session else { return false }
                let handshake: @MainActor @Sendable () -> String? = { [weak services] in services.flatMap { CloudMachineUpdates.handshake(session, machines: $0.machines) } }
                return await CloudWait.updatedThenRelinked(handshake: handshake) { await CloudMachineUpdates.updateNow(cloudMachineID, services: services) }
            }
        }
        host.ownerCloud = RemoteAcpmuxWire.ownerCloud(links?.ownerLink, served: daemon.supports(RemoteAcpmuxWire.ownerCloudCapability))
        host.readCapabilities = AgentTabRemoteHost.liveCapabilities(of: daemon, tabKey: key.key)
        host.liveTreeLoaded = { @MainActor [weak daemon] in daemon?.store.liveTabListRevision != nil }
        if started || offlineCloud {
            host.existing = { [weak tabs] in
                guard let tabs else { throw CancellationError() }
                return try await tabs.existingRemoteChat(key.key, machine: key.machine)
            }
        }
        if session == nil {
            guard started else { return nil }
            guard daemon.supports(DaemonCapability.agentSessionStart.rawValue) else { return AgentTabRefusedHost(refusal: .startUnsupported(machine: machine)) }
            host.start = { [weak tabs] cwd, harness, model, personKey in
                guard let tabs else { throw CancellationError() }
                return try await tabs.startRemoteChat(key.key, machine: machineID, machineName: machine, cwd: cwd, harness: harness, model: model, personKey: personKey,
                                                      ownerLink: links?.ownerLink, teammate: links?.teammate, reconnect: reconnect, endpoint: endpoint)
            }
        }
        if let link = services.machines.sshSession(daemon.machineID) ?? services.machines.server(daemon.machineID)?.link {
            host.approvals = AgentPaneRemoteApprovals(machineID: link.machineID, label: link.host.label, restart: { [weak services, weak link] in
                guard let services, let link else { return .failed("") }
                return await services.ssh.restartWithApprovals(link)
            }, prepare: { [weak services, weak link] preparation in
                guard let services, let link else { return false }
                return await services.ssh.restartWithApprovalsIfIdle(link, preparation)
            })
        } else if let cloud = services.machines.session(daemon.machineID) {
            host.approvals = AgentPaneRemoteApprovals(machineID: cloud.machineID, label: cloud.machine.title, restart: { [weak services, weak cloud] in guard let services, let cloud else { return .failed("") }; return await services.cloud.restartWithApprovals(cloud) }, prepare: { [weak services, weak cloud] preparation in guard let services, let cloud else { return false }; return await services.cloud.restartWithApprovalsIfIdle(cloud, preparation) })
        }
        return host
    }
}

extension AgentRemoteStartRefusal { static let folderNeededCode = "app.folder_needed" } // folderNeeded(machine:)'s code (defaults snapshot key)
