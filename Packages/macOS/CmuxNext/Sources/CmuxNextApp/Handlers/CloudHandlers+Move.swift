import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemon
import Foundation

extension CloudHandlers {
    static func isAgent(_ invocation: ActionInvocation) -> Bool { invocation.origin == .mcp || invocation.callerAgentSession != nil }
    static func bindMove(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        services.agentTabs.uploader = { [weak services] tab in services.flatMap { AgentPeerUploads.uploader(tab: tab, services: $0) ?? AgentChatUploads.uploader(tab: tab, services: $0) } }
        services.agentTabs.uploadStager = { [weak services] tab in services.flatMap { AgentPeerUploads.stager(tab: tab, services: $0) ?? AgentChatUploads.stager(tab: tab, services: $0) } }
        services.agentTabs.localPaths = { [weak services] tab in services.map { AgentPeerUploads.target(tab: tab, services: $0) == nil && $0.agentTabs.gitLink?(tab)?.isLocal == true } ?? false }
        services.agentTabs.machineTargets = { [weak services] key in
            guard let services else { return [] }
            services.devices.warmDevicesIfNeeded()
            guard let chat = CloudMoveTargets.chat(for: key, services: services) else { return [] }
            return CloudMoveTargetRules().targets(chat).map { AgentPaneMoveTarget(id: $0.id, label: $0.label, status: $0.status ?? "", kind: $0.kind) }
        }
        services.agentTabs.moveAgentToMachine = { [weak services, weak registry] key, machine in
            guard let services, let registry, let chat = CloudMoveTargets.chat(for: key, services: services), let target = CloudMoveTargetRules().target(id: machine, for: chat) else { return false }
            let invocation = ActionInvocation(target: ActionTargetRef(kind: .tab, id: key.key), arguments: ["machine": .string(target.id)], origin: .user).onMachine(key.machine)
            _ = registry.perform(ActionID(rawValue: target.action), invocation: invocation); return true
        }
        bindSSHMove(into: registry, context: context)
    }
    static func bindSSHMove(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services; var moveChoices: [ActionEnumCase] = [], pausedCloudTargets: [String: String?] = [:]
        let previousSuggestions = registry.argumentSuggestions
        registry.argumentSuggestions = { source in source == "chatMoveTargets" ? moveChoices : (previousSuggestions?(source) ?? []) }
        registry.bindEffect("agent.moveToMachine") { invocation in
            guard !isAgent(invocation) else { return .refused(SSHChatMoveStrings.personOnly) }
            guard let (tab, _) = context.daemonTab(invocation) else { return .done }
            let key = services.agentTabs.tabKey(of: tab)
            guard let acpmux = QuitAgents.environment(services), var mutableRecord = services.agentTabs.record(for: key)?.record else { return .refused(SSHChatMoveStrings.failed) }; mutableRecord.session = mutableRecord.session ?? services.agentTabs.sessions[key]
            let record = mutableRecord, target = invocation["machine"]?.stringValue
            let interactive = !registry.isCapturingRefusal && !invocation.viaControlSocket && invocation.origin == .user
            if target == nil && !interactive { return .refused(SSHChatMoveStrings.failed) }
            var pinned = invocation.onMachine(key.machine); pinned.target = ActionTargetRef(kind: .tab, id: key.key)
            let options = CloudMoveTargetRules.MoveOptions(
                afterTurn: invocation["afterTurn"]?.boolValue == true, interrupt: invocation["interrupt"]?.boolValue == true,
                carryChanges: invocation["carryChanges"]?.boolValue == true, leaveDirty: invocation["leaveDirty"]?.boolValue == true, dryRun: invocation["dryRun"]?.boolValue == true)
            // action-wait-allow: acpmux moves the chat over ssh (another process); where it went is known only once the move answers
            return .waiting(.externalProcess) {
                _ = await services.devices.readDevicesIfNeeded()
                guard let chat = CloudMoveTargets.chat(record: record, machine: key.machine, services: services) else { return ActionWorkFailure(SSHChatMoveStrings.failed) }
                let peerList = AcpmuxPeerList(socketPath: acpmux.socketPath), peerStates = CloudMoveTargets.peerStates((try? await peerList.peers()) ?? [])
                if target == nil {
                    var params: [String: any Sendable] = [:]; let peers = peerStates.map { CloudMoveTargetRules.Peer(name: $0.name, url: $0.url) }
                    if case .success(let call) = CloudMoveTargetRules().sshMove(chat, to: "auto", peers: peers), let source = call.source { params["source"] = source }
                    guard let data = try? await acpmux.catalogCall("_acpmux/move_targets", params: params), let reply = await CloudMoveTargetRules().paletteReply(data) else { return ActionWorkFailure(SSHChatMoveStrings.failed) }
                    pausedCloudTargets = reply.pausedCloudRegistryIDs
                    moveChoices = reply.selectableTargets.map { ActionEnumCase(value: $0.id, title: $0.label, subtitle: $0.isPausedCloudTarget ? SSHChatMoveStrings.pausedWakesOnMove : $0.status) }
                    return registry.ask("agent.moveToMachine", pinned, ActionArgumentAsk(argument: "machine")) ? nil : ActionWorkFailure(SSHChatMoveStrings.failed)
                }
                let destination = target ?? "", toastID = "chat.move.\(key.key)", flow = moveFlow(services: services, acpmux: acpmux, peerList: peerList)
                let run = SSHChatMoveRun(executable: acpmux.executable, environment: await SSHService.environment().merging(acpmux.childEnvironment) { $1 })
                let result = await flow.runSingle(
                    toastID: toastID, target: destination, initialChat: chat, initialPeers: peerStates, cachedCloudRegistryIDs: pausedCloudTargets, options: options, interactive: interactive,
                    refreshChatAfterWake: { _ = await services.devices.readDevicesIfNeeded(); return CloudMoveTargets.chat(record: record, machine: key.machine, services: services) },
                    runMove: { await run.run($0, to: $1, peers: $2, options: $3) })
                if result.wokePausedTarget { pausedCloudTargets.removeValue(forKey: destination.lowercased()) }
                if result.cancelled { return nil }
                guard let moved = result.movedSession else { return ActionWorkFailure(result.errorMessage ?? SSHChatMoveStrings.failed) }; if options.dryRun { return nil }
                guard (try? await services.sessionTransfer.openChat(moved, title: tab.titleText)) != nil else { if interactive { flow.closeToast(id: toastID) }; return ActionWorkFailure(SSHChatMoveStrings.tabFailed) }
                try? await services.machines.daemon(forTab: tab).connection?.closeTabs([tab.surface], endTerminals: false, reason: .sessionEnd)
                if interactive { flow.showToast(id: toastID, message: SSHChatMoveStrings.moved(destination), working: false, tone: .success) }
                return nil
            }
        }
    }
    @MainActor
    static func moveActiveChats(in tabs: [TabModel], to target: String, services: AppServices, options: CloudMoveTargetRules.MoveOptions = .init(), interactive: Bool = true) async -> SSHChatBatchMove.Report {
        guard let acpmux = QuitAgents.environment(services) else { return SSHChatBatchMove.Report(wakeError: SSHChatMoveStrings.failed) }
        let entries = CloudMoveTargets.activeChats(in: tabs, services: services), peerList = AcpmuxPeerList(socketPath: acpmux.socketPath)
        let tabsByID = Dictionary(uniqueKeysWithValues: entries.map { ($0.item.id, $0.tab) }), flow = moveFlow(services: services, acpmux: acpmux, peerList: peerList)
        let run = SSHChatMoveRun(executable: acpmux.executable, environment: await SSHService.environment().merging(acpmux.childEnvironment) { $1 })
        return await flow.runBatch(
            items: entries.map(\.item), to: target, initialPeers: CloudMoveTargets.peerStates((try? await peerList.peers()) ?? []), options: options, interactive: interactive,
            runMove: { await run.run($0, to: $1, peers: $2, options: $3) },
            onMoved: { moved in
                guard let tab = tabsByID[moved.id], (try? await services.sessionTransfer.openChat(moved.session, title: moved.title)) != nil else { return }
                try? await services.machines.daemon(forTab: tab).connection?.closeTabs([tab.surface], endTerminals: false, reason: .sessionEnd)
            })
    }
    @MainActor
    private static func moveFlow(services: AppServices, acpmux: AcpmuxEnvironment, peerList: AcpmuxPeerList) -> SSHChatMoveFlow {
        SSHChatMoveFlow(window: { services.windows.active?.window }, appOps: services.cloud.appOps,
                        readPeers: { CloudMoveTargets.peerStates((try? await peerList.peers()) ?? []) },
                        waitForReconnect: { peer in _ = try? await acpmux.catalogCall("_acpmux/peer_reconnect", params: ["name": peer, "wait": true]) })
    }
}
