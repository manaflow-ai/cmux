import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextDaemon
import Foundation

/// The App's two steps of a Cloud compose's prep (``CloudComposePrepLedger``, which owns the keys, the order and what a
/// Send adopts): the folder's copy onto the reserved machine and the early agent prewarm for the Send's chat workspace.
typealias CloudComposePrep = CloudComposePrepLedger<AgentPaneCloudComposePrep>

extension CloudComposePrepLedger where Agent == AgentPaneCloudComposePrep {
    /// How long a prep waits for its machine's link before giving up (the Send then copies as before).
    static var connectWait: Duration { .seconds(90) }

    convenience init(services: AppServices) {
        self.init(.init(
            allowed: { [weak services] in
                services.map { !$0.registry.disabledFeatures.contains(.cloud) && $0.cloud.mayCallCloud && $0.cloud.isSignedIn } ?? false
            },
            copy: { [weak services] job in
                guard let services else { return nil }
                return await Self.copy(job, services: services)
            },
            warm: { [weak services] job, copied, replace in
                guard let services else { return nil }
                return await Self.warm(job, copied: copied, services: services, replace: replace)
            },
            log: { [weak services] text in services?.cloud.logger.info("cloud compose prep: \(text, privacy: .public)") }
        ))
    }

    /// The page's checked intent (``AgentPaneModel/cloudComposePrep(_:composeKey:)``).
    func prepare(_ intent: AgentPaneCloudComposePrep) {
        prepare(.init(composeKey: intent.composeKey, folder: intent.folder, uploadRoot: intent.uploadRoot, agent: intent))
    }

    /// The machine's session once its link is up, or nil after ``connectWait``.
    private static func connected(_ machine: String, services: AppServices) async -> CloudMachineSession? {
        let deadline = ContinuousClock.now + Self.connectWait
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if let session = services.machines.session(machine), session.daemon.connection != nil { return session }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return nil
    }

    /// The prep's copy, under its own key; nil when it could not run (the Send copies as before).
    private static func copy(_ job: Job, services: AppServices) async -> Copied? {
        guard let binary = services.cloud.move.cli else { return nil }
        let account = services.cloud.account, log = services.cloud.logger, folderPath = job.intent.folder
        guard let session = await Self.connected(job.machine, services: services), !Task.isCancelled, account == services.cloud.account else {
            log.info("cloud compose prep: the machine did not connect; nothing copied"); return nil
        }
        guard await CloudMoveFolder.isFolder(folderPath), let folder = CloudMoveFolder(chat: folderPath), !folder.isTooBroad else { return nil }
        var start = AgentPaneCloudStart(task: "", cwd: folderPath, key: job.copyKey)
        start.uploadRoot = job.intent.uploadRoot
        guard start.uploads(folder) else { return nil } // the pane's check, read again as the Send reads it
        struct Declined: Error {}
        do {
            let copy = try await CloudStartChat(services: services).copyFolder(
                folder, key: job.copyKey, account: account, to: session, cli: CloudMoveCLI(binary: binary, timeout: services.cloud.move.timeout),
                declined: { _ in Declined() }, failed: { $0 }) { _ in }
            return copy.0.ok ? Copied(chat: copy.1.chat, trusted: copy.1.sourceTrusted) : nil
        } catch {
            log.info("cloud compose prep: copy not made (\(String(describing: type(of: error)), privacy: .public)); the Send copies")
            return nil
        }
    }

    /// The early agent prewarm for the chat workspace the Send will open, with the start's own launch values.
    private static func warm(_ job: Job, copied: Copied, services: AppServices, replace: @MainActor () -> Void) async -> (@MainActor () -> Void)? {
        guard let session = services.machines.session(job.machine) else { return nil }
        let intent = job.intent.agent, machine = job.machine, daemon = session.daemon, log = services.cloud.logger
        var start = AgentPaneCloudStart(task: "", cwd: intent.folder, harness: intent.harness, model: intent.model, key: job.copyKey)
        (start.mode, start.effort, start.account) = (intent.mode, intent.effort, intent.account)
        let choice = await services.cloud.setup.plannerReadiness(for: start).choice
        // A chat on the machine's own Claude login starts after the Send checks that login; nothing warms for it here.
        guard choice != .claudeMachineLogin, !Task.isCancelled else { return nil }
        let claudeAuth: AgentSessionAttachClient.ClaudeAuth? = choice.connectionID == nil && choice.claudeAuth == .team ? .team : nil
        let tabKey = Self.tabKey(copyKey: job.copyKey), account = services.cloud.account
        let sameAccount: @MainActor @Sendable () -> Bool = { [services] in account == services.cloud.account }
        // The chat's agent launch reads this choice under the tab's key, as the Send's own start sets it (``CloudStartChat``).
        services.cloud.agentCredentials.use(choice: choice, chat: tabKey, machine: machine, harness: intent.harness, claudeAuth: claudeAuth)
        let read = CloudStartTrustBeside.reader(services.cloud.agentCredentials, choice: choice, machine: machine, harness: intent.harness, model: intent.model, sameAccount: sameAccount)
        let prewarm = CloudAgentPrewarm.served(cwd: copied.chat, harness: intent.harness, model: intent.model, mode: intent.mode, claudeAuth: claudeAuth, supports: { daemon.supports($0) })
        guard CloudStartTrustBeside.appliesEarly(cwd: copied.chat, prewarm: prewarm != nil, supports: { daemon.supports($0) }) else {
            log.info("cloud compose prep: the machine warms no agent before its tab; the Send warms it")
            return nil
        }
        replace()
        let early = CloudStartTrustBeside.begin(
            prewarm, workspaceKey: CloudMachineWorkspace.chatKey(tabKey: tabKey).rawValue, trusted: copied.trusted, supports: { daemon.supports($0) },
            endpoint: AgentTabRemoteHost.endpoint(on: daemon), ownerLink: CloudMachineLinks(appLink: session.appLink).ownerLink,
            permissionMode: services.agentTabs.startPermissionMode(), sameAccount: sameAccount, read: { try await read(tabKey) }
        ) { [log] in log.info("cloud compose prep: agent prewarm \($0, privacy: .public)") }
        return early.map { early in { early.cancel() } }
    }
}
