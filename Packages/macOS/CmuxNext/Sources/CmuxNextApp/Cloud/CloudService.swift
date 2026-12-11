import AppKit
import CmuxNextAgentPane
import CmuxNextApps
import CmuxNextCloud
import CmuxNextCloudCredentials
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDevices
import CmuxNextHomeEngine
import CmuxNextHostedChief
import CmuxNextPhoneAccess
import CmuxNextWakeups
import Foundation
import Observation
import os

/// Cloud account orchestration: sign-in state, install identity, credential relay (`cloud.plan.get`,
/// `cmux billing usage`, `cloud.allotment.get`, `cloud.environment.*`), Hosted Chief hands/computer
/// control, phone replica, and share owner tokens.
@Observable
final class CloudService {
    let configuration: CloudConfiguration
    let auth: CloudAuth
    /// Worker API client used by Sandboxed runs (`waitRun`) and Hosted Chief computer routes.
    @ObservationIgnored let machineAPI: CloudDaemon
    /// The machines a `cloud deliver-secrets` runs for now: one delivery per machine at a time.
    @ObservationIgnored var deliveringSecrets: Set<String> = []
    @ObservationIgnored let paths: CloudPaths
    @ObservationIgnored let work: BackgroundWork
    /// Scheduler shared by Cloud machine daemon sessions.
    @ObservationIgnored let mainWork: MainWorkScheduler
    /// Sign-out's peer tail erase (an acpmux child, no deadline): it runs after the revokes.
    @ObservationIgnored var clearPeerTails: @MainActor (BuildIdentity?, BackgroundWork) async throws -> Void = AcpmuxEnvironment.clearPeerTails(build:work:)
    /// Reports each `cloud.plan.get` plan id so the paid-plan welcome step observes upgrades.
    @ObservationIgnored var planObserved: @MainActor (String?) -> Void = { _ in }
    /// This Mac's Cloud install principal (cx-wb5.64): install tokens for the credential relay;
    /// registered at sign-in, revoked at sign-out.
    @ObservationIgnored let installIdentity: MacInstallIdentity
    /// Guest link owner tokens per share room API.
    @ObservationIgnored let shareInstalls: ShareInstalls
    /// `phone.cloudReplica`: this Mac's workspace list for phones while it is off.
    @ObservationIgnored let hostReplica: CloudHostReplicaFollower
    /// Cloud model setup readiness and Settings > Cloud > Cloud models connector (`cloud.setup.state`, `cloud.setUp`, `cloud.connect`).
    @ObservationIgnored let setup = CloudSetup()
    /// Chief hands: levels, presence key and requests waiting for the owner.
    @ObservationIgnored let hands: HandsService
    @ObservationIgnored let machines: MachineRegistry
    /// Bundled `cmux-tui` binary and daemon state directory.
    @ObservationIgnored let binary: URL?
    @ObservationIgnored let tuiState: URL?
    @ObservationIgnored private var observers: [Task<Void, Never>] = []
    @ObservationIgnored private var credentialProvider: CloudCredentialProvider?
    @ObservationIgnored private var credentialEvents: UInt64?
    @ObservationIgnored let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud")
    private(set) var planReadError: String?
    /// The Cloud app server's ops on the local daemon (`cloud.plan.get`, `cloud.environment.*`, etc.).
    var appOps: CloudAppOp { CloudAppLinks.ops(local: machines.local) }
    @ObservationIgnored let approvalHolds = CloudApprovalHolds()
    /// Who drives each Hosted Chief's computer sandbox.
    @ObservationIgnored let computerControl = ChiefComputerControlStore()
    @ObservationIgnored let toolCards = AgentToolCards()
    /// Staged uploads into ssh-peer chats (`AgentPeerUploads`).
    @ObservationIgnored let peerUploads = AgentPaneStagedUploads<AgentPeerUploads.Target>(owner: "AgentPeerUploads.stageExpiry")
    @ObservationIgnored let installIDs: CloudInstallIDs
    /// Machine mutation overlays and agent/script change runs.
    @ObservationIgnored let changes = CloudMachineChanges()
    @ObservationIgnored let machineChanges = CloudChangeRuns()
    /// The small move ledger surface still used by Cloud fronted chats and environment provenance.
    @ObservationIgnored let move = CloudServiceMove()
    /// Confirms machine ids omitted from the app's cached list by reading their own records.
    @ObservationIgnored lazy var confirm = CloudMachineConfirm(self)
    @ObservationIgnored private(set) var lastError: String?
    @ObservationIgnored private(set) var hasLoadedMachines = false
    @ObservationIgnored private(set) var loadedAccount: [String?]?
    @ObservationIgnored var listedMachineIDs: Set<String> = []
    @ObservationIgnored private(set) var listLoadedAt: ContinuousClock.Instant?
    @ObservationIgnored private(set) var lastRefresh: ContinuousClock.Instant?
    @ObservationIgnored lazy var refreshGate = CloudRefreshGate()
    @ObservationIgnored private var listGeneration = 0
    @ObservationIgnored private var recordReads = 0
    @ObservationIgnored var recordReadApplied: [String: Int] = [:]
    @ObservationIgnored private(set) var recordReadsOutstanding: [Int: String] = [:]
    @ObservationIgnored private var deferredRecordRemovals: [String: Int] = [:]
    @ObservationIgnored private(set) var lastListFailure: CloudAppOpFailure?
    @ObservationIgnored private var planGeneration = 0
    #if DEBUG
    @ObservationIgnored var debugBackendFixture = false
    #endif

    init(machines: MachineRegistry, isDebugBuild: Bool, mainWork: MainWorkScheduler, work: BackgroundWork,
         loginKeychain: LoginKeychain, authCaptureFixture: Bool = false, configuration selectedConfiguration: CloudConfiguration? = nil) {
        self.machines = machines
        self.mainWork = mainWork
        self.work = work
        configuration = selectedConfiguration ?? .unavailable
        auth = CloudAuth(configuration: configuration, captureFixture: authCaptureFixture,
                         consentSession: SessionConsentClient.consentSession(configuration))
        let basePaths = CloudPaths.standard(bundleID: configuration.bundleID)
        paths = configuration.runtimeSelection?.storageNamespace.map { CloudPaths(root: basePaths.root.appendingPathComponent($0, isDirectory: true)) } ?? basePaths
        installIDs = CloudInstallIDs(machine: basePaths, backend: paths, work: work)
        let auth = auth, configuration = self.configuration, paths = self.paths, deviceName = Self.deviceName
        let clientVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let machineIO = auth.runningPersonCalls(on: CloudMachineIO(bundleResources: Bundle.main.resourceURL, cloudRoot: paths.root,
                                                                   work: work, daemonLink: machines.local.cloudAPILink))
        let install = { @Sendable (api: URL, folder: String) in
            MacInstallIdentity(
                store: .forApp(directory: paths.root.appendingPathComponent(folder, isDirectory: true),
                               service: "\(configuration.bundleID ?? "cmux").install-key\(configuration.runtimeSelection?.storageNamespace.map { "." + $0 } ?? "").\(api.host ?? "unknown")",
                               team: CodeSigningTeam.current(), isDebugBuild: configuration.isDebugBuild, loginKeychain: loginKeychain),
                transport: InstallHTTPTransport(baseURL: api, buildSpace: configuration.buildSpace, machineIO: machineIO),
                deviceName: deviceName, clientVersion: clientVersion, buildSpace: configuration.buildSpace)
        }
        let identity = install(configuration.ownerAPIBaseURL(), "install")
        installIdentity = identity
        let ownerAPI = configuration.ownerAPIBaseURL(), shareAPI = configuration.shareAPIBaseURL()
        let shareDefault = shareAPI == ownerAPI ? identity : install(shareAPI, "install-share")
        shareInstalls = ShareInstalls(root: paths.root, given: [(ownerAPI, identity), (shareAPI, shareDefault)], fallback: shareDefault,
                                      accepts: { [configuration] in configuration.acceptsShareAPI($0) }, make: install)
        machineAPI = CloudDaemon.workerMachines(baseURL: configuration.ownerAPIBaseURL(), accessToken: { try await auth.tokens().access },
                                                teamID: { (try? await identity.installToken()).flatMap(MacInstallIdentity.team(ofToken:)) },
                                                machineIO: machineIO, installToken: { try await identity.installToken() },
                                                buildSpace: configuration.buildSpace)
        hostReplica = CloudHostReplicaFollower(origin: HomeCloudLease.origin(configuration.ownerAPIBaseURL()), clientVersion: clientVersion,
            installToken: { [installIdentity] in
                let token = try await installIdentity.installToken()
                return (token, HomeCloudLease.expiry(ofJWT: token) ?? HomeCloudLease.fallbackExpiry(now: Date()))
            },
            invalidate: { [installIdentity] in await installIdentity.invalidate() })
        hands = HandsService(
            apiBaseURL: configuration.ownerAPIBaseURL(), accessToken: { [auth] in try await auth.tokens().access },
            identity: installIdentity, presence: HandPresenceKeyStore(directory: paths.root.appendingPathComponent("install", isDirectory: true)),
            cli: .cli(resources: Bundle.main.resourceURL, work: work))
        let relay = CloudCredentialRelay.live(identity: identity, baseURL: configuration.ownerAPIBaseURL(),
                                              buildSpace: configuration.buildSpace, machineIO: machineIO,
                                              signedIn: { [auth] in await MainActor.run { auth.isSignedIn } },
                                              allowedOps: { await CloudCredentialRelay.bundledServedOps() })
        credentialProvider = CloudCredentialProvider(relay: relay)
        let build = LaunchIdentity.current().build
        (binary, tuiState) = (try? DaemonLauncher.resolveBinary(bundle: .main, environment: ProcessInfo.processInfo.environment),
                              DaemonLauncher.appNames(build: build).stateDirectory)
    }

    static var deviceName: String { MacName().linkDeviceName() }

    func localDeviceID() throws -> String { try installIDs.machine.loadNow() }
    func installID() async throws -> String { try await installIDs.machine.load() }

    var isSignedIn: Bool { auth.isSignedIn }
    var account: [String?] { [auth.user?.id, auth.teamID] }
    var carrierTeam: String? {
        isSignedIn ? GitHubAppLease.backendTeam(stackProjectID: auth.configuration.stackProjectID, userID: auth.user?.id,
                                                stackTeamID: auth.teamID, managed: auth.managedTeamID != nil) : nil
    }

    var unavailableReason: String? {
        if policyDisabled { return RefusalStrings.turnedOffByOrganization }
        if auth.managedTeamID != nil, auth.teamID == nil { return RefusalStrings.turnedOffByOrganization }
        #if DEBUG
        if debugBackendFixture { return nil }
        #endif
        if configuration.apiBaseURL.isFileURL { return CloudStrings.localBackend }
        if binary == nil { return CloudStrings.noClient }
        return nil
    }

    var mayCallCloud: Bool {
        if configuration.apiBaseURL.isFileURL { return false }
        if policyDisabled { return false }
        if auth.managedTeamID != nil, auth.teamID == nil { return false }
        return true
    }

    func start() {
        guard !configuration.apiBaseURL.isFileURL else { return }
        installIDs.preload(localStore: machines.local.store)
        auth.start()
        startCredentialProvider()
        observers.append(Task { [weak self] in
            guard let self else { return }
            await auth.awaitRestored()
            var lastScope: String?
            for await accountScope in ObservationStream({ self.auth.isSignedIn ? "\(self.auth.user?.id ?? "")\u{0}\(self.auth.teamID ?? "")" : nil }) {
                let switched = lastScope != nil && lastScope != accountScope
                lastScope = accountScope
                if accountScope != nil {
                    AgentPaneTailCache.shared.resume()
                    await self.shareInstalls.began(switched: switched, except: self.installIdentity)
                    await self.installSignedIn()
                    self.hands.start()
                    self.readPlan(account: self.account)
                } else {
                    self.machines.cloudLimits = nil
                    self.planReadError = nil
                    await self.installIdentity.unbind()
                    for share in await self.shareInstalls.ended(except: self.installIdentity) { await share.unbind() }
                    self.hands.stop()
                }
            }
        })
        observers.append(Task { [weak self] in
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) {
                await AcpmuxEnvironment.relaySystemWake(build: LaunchIdentity.current().build) {
                    if let self, self.auth.isSignedIn { self.readPlan(account: self.account) }
                }
            }
        })
    }

    private(set) var policyDisabled = false
    private var policyTask: Task<Void, Never>?; private var planTask: Task<Void, Never>?

    func applyPolicy(disabled: Bool) {
        guard disabled != policyDisabled else { return }
        policyDisabled = disabled; credentialProvider?.setTurnedOff(disabled)
        policyTask?.cancel(); policyTask = nil
        if !disabled, auth.isSignedIn {
            policyTask = Task { [weak self] in
                guard let self, auth.isSignedIn else { return }
                await installSignedIn(); readPlan(account: account)
            }
        }
    }

    func stop() {
        policyTask?.cancel(); planTask?.cancel(); policyTask = nil; planTask = nil
        for observer in observers { observer.cancel() }; observers.removeAll()
        if let credentialEvents { machines.local.store.sideEvents.unsubscribe(credentialEvents) }; credentialEvents = nil
        credentialProvider?.stop()
    }

    private func startCredentialProvider() {
        guard let provider = credentialProvider, credentialEvents == nil else { return }
        let local = machines.local
        credentialEvents = local.store.sideEvents.subscribe { [weak local] event in
            guard let connection = local?.connection else { return }
            provider.handle(event) { result in _ = try await connection.request(result) }
        }
        observers.append(Task { await CloudCredentialRegistration.follow(local.store, connection: { [weak local] in local?.connection }, provider: provider) })
    }

    func readPlan(account: [String?]? = nil) {
        let account = account ?? self.account
        planGeneration += 1; let generation = planGeneration
        planTask?.cancel(); planTask = Task { [weak self] in
            guard let self else { return }
            let answer: JSONValue
            do { answer = try await appOps("cloud.plan.get", .object([:]), nil, .script) } catch {
                logger.error("plan read failed: \(String(describing: error), privacy: .public)")
                if planGeneration == generation, self.account == account, auth.isSignedIn { planReadError = CloudStrings.errorText(error) }
                return
            }
            guard planGeneration == generation, self.account == account, auth.isSignedIn else { return }
            planReadError = nil
            planRead(answer)
        }
    }

    func planRead(_ answer: JSONValue) {
        let limits = CloudMachineLimits(nextPlan: answer)
        machines.cloudLimits = limits
        logger.info("plan: \(limits?.planId ?? "unreadable", privacy: .public) state=\(answer["plan_state"]?.stringValue ?? "absent", privacy: .public) pays=\(limits?.paysForCloud == true, privacy: .public)")
        if let limits { planObserved(limits.planId) }
    }

    /// Runs an approval-gated Cloud app op (`cloud.environment.build`, `cloud.environment.delete`) with the person's confirmation.
    func appServerApprovedCall(_ op: String, args: JSONValue, key: String? = nil, confirm: @MainActor () async -> Bool) async throws -> JSONValue {
        let team = MacInstallIdentity.team(ofToken: try await installIdentity.installToken()) ?? ""
        let idempotencyKey = key ?? UUID().uuidString
        do {
            return try await appOps(op, args, idempotencyKey, .user)
        } catch let failure as CloudAppOpFailure where failure.code == "approval.pending" {
            guard let request = failure.approvalRequest else { throw failure }
            guard await confirm() else { throw CancellationError() }
            let approvals = CloudApprovalAnswer(call: sessionCall()) { [approvalHolds] in await approvalHolds.isAnswered($0, team: $1) }
            if let reply = try await approvals.approve(request: request, op: op, params: try Self.encodeArgs(args), team: team) { return reply }
            return try await appOps(op, args, idempotencyKey, .user)
        }
    }
    private nonisolated static func encodeArgs(_ args: JSONValue) throws -> Data { try JSONEncoder().encode(args) }

    func sessionCall(team: String? = nil) -> CloudApprovalAnswer.Call {
        let base = FeedService.apiBaseURL(auth: auth), auth = auth, io = auth.machineIO, space = configuration.buildSpace
        return { path, body in
            let bearer = try await auth.tokens().access
            let reply = try await InstallHTTPTransport(baseURL: base, buildSpace: space, machineIO: io)
                .send(path, json: body, bearer: bearer, headers: team.flatMap { $0.isEmpty ? nil : ["x-cmux-team": $0] } ?? [:], attempt: 30)
            return reply.body
        }
    }

    var willSignOut: [@MainActor () -> Void] = [{ AgentPaneTailCache.shared.clear() }]
    private(set) var isSigningOut = false

    func signOut() async {
        guard !isSigningOut else { return }
        isSigningOut = true
        defer { isSigningOut = false }
        for hook in willSignOut { hook() }
        machines.cloudLimits = nil
        if let stackUser = auth.user?.id {
            let auth = auth
            await installIdentity.signOut(stackUser: stackUser, session: { try await auth.tokens().access })
            for share in await shareInstalls.ended(except: installIdentity) { await share.signOut(stackUser: stackUser, session: { try await auth.tokens().access }) }
        }
        do { try await clearPeerTails(LaunchIdentity.current().build, work) } catch { logger.error("clear peer tails on sign-out: \(String(describing: error), privacy: .public)") }
        await auth.signOut()
    }

    private func installSignedIn() async {
        guard let stackUser = auth.user?.id, mayCallCloud else { return }
        let auth = auth
        do {
            try await installIdentity.signedIn(stackUser: stackUser, session: { try await auth.tokens().access })
            hostReplica.installReady()
        } catch {
            logger.error("install registration failed: \(String(describing: error), privacy: .public)")
        }
    }

    func shareOwnerToken(api: URL?) async -> String? {
        guard let stackUser = await auth.restoredUserID(), !policyDisabled, auth.managedTeamID == nil || auth.teamID != nil else { return nil }
        let auth = auth, share = await shareInstalls.identity(for: api)
        do {
            try await share.signedIn(stackUser: stackUser, session: { try await auth.tokens().access })
            let token = try await share.installToken()
            return auth.user?.id == stackUser ? token : nil
        } catch {
            logger.error("share owner token failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }
}
