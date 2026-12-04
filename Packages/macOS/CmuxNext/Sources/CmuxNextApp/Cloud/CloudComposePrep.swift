import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextDaemon
import Foundation

/// A Cloud compose's reserved machine, made ready for the compose's Send before the person presses it (Austin,
/// 2026-12-04: "we can prewarm and pre project the cloud machine when the user selects the folder or repo and cloud so
/// that before they send off the prompt we have something warm").
///
/// Picking Cloud reserves a machine for the compose (`cloud.reserve`); the reserve already links, dials and keys it
/// and warms an agent in its home folder (``CloudSpareReadiness``), which serves a chat with no folder. A folder's chat
/// still copied its folder and started its agent cold after the Send (3.4 to 4.3 s for the agent alone, cmux#45953).
/// Once the page says what its Send would start with (`cloud.prepareCompose`, ``AgentPaneCloudComposePrep``, checked
/// by the pane), this copies the folder to the reserved machine and sends the early agent prewarm for the chat
/// workspace the Send will open, so the Send's copy is the finished one and its `session/new` takes the warm agent.
///
/// The prep never stands in for the Send: the start still plans, binds the reservation under its own key and opens its
/// chat. Only two keys are the prep's (``Adopted``): the copy's, so the Send finds the folder already copied (a key of
/// its own, never the Send's: a ledger entry under the Send's key would read as a retry's pinned machine and skip the
/// reservation's bind), and the chat tab's, which the warmed agent is keyed by. A Send of another folder or on another
/// machine adopts nothing and runs as before; a prep that fails or is late costs the Send nothing but its own wait for
/// a copy already under way.
@MainActor
final class CloudComposePrep {
    /// What a Send adopts from a prep that matches it.
    struct Adopted: Equatable {
        /// The copy's key (`cmux link start-chat copy --key`): a finished copy under it is the Send's, not copied again.
        let copyKey: String
        /// The chat tab's key, which the warmed agent's workspace is keyed by (``tabKey(copyKey:)``).
        let tabKey: String
    }

    private struct Prep {
        let intent: AgentPaneCloudComposePrep
        let machine: String
        let copyKey: String
        var work: Task<Void, Never>?
        /// The agent the prewarm warmed (harness, model, mode); another pick prewarms again on the same copy.
        var warmed: String?
        var copied: (chat: String, trusted: Bool)?
        var early: CloudStartTrustBeside.EarlyStart?
    }

    private weak var services: AppServices?
    /// The machine each compose's reserve answered.
    private var machines: [String: String] = [:]
    /// The latest intent per compose, kept until its machine is known.
    private var intents: [String: AgentPaneCloudComposePrep] = [:]
    private var preps: [String: Prep] = [:]
    /// How long a prep waits for its machine's link before giving up (the Send then copies as before).
    static let connectWait: Duration = .seconds(90)

    init(services: AppServices) {
        self.services = services
    }

    /// The chat tab key a start uses for `copyKey`: cmux-tui's `Keys.tab` shape (`link/start_chat_cli.rs`), so the
    /// chat workspace (``CloudMachineWorkspace/chatKey(tabKey:)``) is named the way every start names one.
    nonisolated static func tabKey(copyKey: String) -> String { "cloud-start-chat-\(copyKey)" }

    /// The reserve for `composeKey` answered with `machine`.
    func reserved(_ composeKey: String, machine: String) {
        machines[composeKey] = machine
        if let intent = intents[composeKey] { begin(intent, machine: machine) }
    }

    /// What the compose's Send would start with now (``AgentPaneModel/cloudComposePrep(_:composeKey:)``).
    func prepare(_ intent: AgentPaneCloudComposePrep) {
        guard let services, Self.allowed(services) else { return }
        intents[intent.composeKey] = intent
        if let machine = machines[intent.composeKey] { begin(intent, machine: machine) }
    }

    /// The compose let its machine go (the page's release): its prep ends; what it copied stays with the machine,
    /// which the platform takes back.
    func release(_ composeKey: String) {
        machines[composeKey] = nil
        intents[composeKey] = nil
        end(composeKey)
    }

    /// The prep a Send with reservation `composeKey` takes when it starts `folder` (the upload root and chat folder the
    /// pane checked) on `machine`: nil when there is none for them. The Send awaits a copy still under way here, so it
    /// never starts a second copy beside it.
    func adopt(_ composeKey: String, uploadRoot: String, chat: String, machine: String) async -> Adopted? {
        guard let prep = preps[composeKey], prep.machine == machine, prep.intent.uploadRoot == uploadRoot,
              prep.intent.folder == chat else { return nil }
        if let work = prep.work { await work.value }
        services?.cloud.logger.info("cloud compose prep: the Send takes the prep's copy\(self.preps[composeKey]?.warmed == nil ? "" : " and warm agent", privacy: .public)")
        return .init(copyKey: prep.copyKey, tabKey: Self.tabKey(copyKey: prep.copyKey))
    }

    private static func allowed(_ services: AppServices) -> Bool {
        !services.registry.disabledFeatures.contains(.cloud) && services.cloud.mayCallCloud && services.cloud.isSignedIn
    }

    private func end(_ composeKey: String) {
        guard let prep = preps.removeValue(forKey: composeKey) else { return }
        prep.work?.cancel()
        prep.early?.cancel()
    }

    private func agentText(_ intent: AgentPaneCloudComposePrep) -> String {
        [intent.harness, intent.model, intent.mode].map { $0 ?? "" }.joined(separator: "\u{1f}")
    }

    /// Copies `intent`'s folder to `machine` and warms its agent there. The same folder on the same machine keeps its copy:
    /// only another agent pick prewarms again.
    private func begin(_ intent: AgentPaneCloudComposePrep, machine: String) {
        let key = intent.composeKey
        if let prep = preps[key], prep.machine == machine, prep.intent.uploadRoot == intent.uploadRoot, prep.intent.folder == intent.folder {
            guard agentText(prep.intent) != agentText(intent) else { return }
            let before = prep.work
            preps[key] = Prep(intent: intent, machine: machine, copyKey: prep.copyKey, work: nil, warmed: prep.warmed, copied: prep.copied, early: prep.early)
            // task-owner: preps[key].work; cancelled by release/end
            preps[key]?.work = Task { [weak self] in
                await before?.value
                await self?.warm(key)
            }
            return
        }
        end(key)
        let copyKey = UUID().uuidString.lowercased()
        preps[key] = Prep(intent: intent, machine: machine, copyKey: copyKey)
        // task-owner: preps[key].work; cancelled by release/end, awaited by a Send's adopt
        preps[key]?.work = Task { [weak self] in
            guard let self else { return }
            let began = ContinuousClock.now
            guard await self.copy(key) else { return }
            self.services?.cloud.logger.info("cloud compose prep: copied in \(CloudStartSteps.milliseconds(began.duration(to: .now)), privacy: .public) ms")
            await self.warm(key)
        }
    }

    /// The machine's session once its link is up, or nil after ``connectWait``.
    private func connected(_ machine: String, services: AppServices) async -> CloudMachineSession? {
        let deadline = ContinuousClock.now + Self.connectWait
        while !Task.isCancelled, ContinuousClock.now < deadline {
            if let session = services.machines.session(machine), session.daemon.connection != nil { return session }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return nil
    }

    /// The prep's copy, under its own key; false when it could not run (the Send copies as before).
    private func copy(_ key: String) async -> Bool {
        guard let services, let prep = preps[key], let binary = services.cloud.move.cli else { return false }
        let account = services.cloud.account, log = services.cloud.logger
        guard let session = await connected(prep.machine, services: services), !Task.isCancelled, preps[key]?.copyKey == prep.copyKey,
              account == services.cloud.account else { log.info("cloud compose prep: the machine did not connect; nothing copied"); return false }
        guard await CloudMoveFolder.isFolder(prep.intent.folder), let folder = CloudMoveFolder(chat: prep.intent.folder), !folder.isTooBroad else { return false }
        var start = AgentPaneCloudStart(task: "", cwd: prep.intent.folder, key: prep.copyKey)
        start.uploadRoot = prep.intent.uploadRoot
        guard start.uploads(folder) else { return false } // the pane's check, read again as the Send reads it
        struct Declined: Error {}
        do {
            let copy = try await CloudStartChat(services: services).copyFolder(
                folder, key: prep.copyKey, account: account, to: session, cli: CloudMoveCLI(binary: binary, timeout: services.cloud.move.timeout),
                declined: { _ in Declined() }, failed: { $0 }) { _ in }
            guard copy.0.ok, preps[key]?.copyKey == prep.copyKey else { return false }
            preps[key]?.copied = (copy.1.chat, copy.1.sourceTrusted)
            return true
        } catch {
            log.info("cloud compose prep: copy not made (\(String(describing: type(of: error)), privacy: .public)); the Send copies")
            return false
        }
    }

    /// The early agent prewarm for the chat workspace the Send will open, with the start's own launch values.
    private func warm(_ key: String) async {
        guard let services, !Task.isCancelled, let prep = preps[key], let copied = prep.copied, let session = services.machines.session(prep.machine) else { return }
        let intent = prep.intent, machine = prep.machine, daemon = session.daemon, log = services.cloud.logger
        var start = AgentPaneCloudStart(task: "", cwd: intent.folder, harness: intent.harness, model: intent.model, key: prep.copyKey)
        (start.mode, start.effort, start.account) = (intent.mode, intent.effort, intent.account)
        let readiness = await services.cloud.setup.plannerReadiness(for: start)
        let choice = readiness.choice
        // A chat on the machine's own Claude login starts after the Send checks that login; nothing warms for it here.
        guard choice != .claudeMachineLogin, !Task.isCancelled, preps[key]?.copyKey == prep.copyKey else { return }
        let claudeAuth: AgentSessionAttachClient.ClaudeAuth? = choice.connectionID == nil && choice.claudeAuth == .team ? .team : nil
        let tabKey = Self.tabKey(copyKey: prep.copyKey), account = services.cloud.account
        let sameAccount: @MainActor @Sendable () -> Bool = { [services] in account == services.cloud.account }
        // The chat's agent launch reads this choice under the tab's key, as the Send's own start sets it (``CloudStartChat``).
        services.cloud.agentCredentials.use(choice: choice, chat: tabKey, machine: machine, harness: intent.harness, claudeAuth: claudeAuth)
        let read = CloudStartTrustBeside.reader(services.cloud.agentCredentials, choice: choice, machine: machine, harness: intent.harness, model: intent.model, sameAccount: sameAccount)
        let prewarm = CloudAgentPrewarm.served(cwd: copied.chat, harness: intent.harness, model: intent.model, mode: intent.mode, claudeAuth: claudeAuth, supports: { daemon.supports($0) })
        guard CloudStartTrustBeside.appliesEarly(cwd: copied.chat, prewarm: prewarm != nil, supports: { daemon.supports($0) }) else {
            log.info("cloud compose prep: the machine warms no agent before its tab; the Send warms it")
            return
        }
        preps[key]?.early?.cancel()
        preps[key]?.early = CloudStartTrustBeside.begin(
            prewarm, workspaceKey: CloudMachineWorkspace.chatKey(tabKey: tabKey).rawValue, trusted: copied.trusted, supports: { daemon.supports($0) },
            endpoint: AgentTabRemoteHost.endpoint(on: daemon), ownerLink: CloudMachineLinks(appLink: session.appLink).ownerLink,
            permissionMode: services.agentTabs.startPermissionMode(), sameAccount: sameAccount, read: { try await read(tabKey) }
        ) { [log] in log.info("cloud compose prep: agent prewarm \($0, privacy: .public)") }
        preps[key]?.warmed = agentText(intent)
    }
}
