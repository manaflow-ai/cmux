import AppKit
import CmuxNextAgentPane
import CmuxNextApps
import CmuxNextCloud
import CmuxNextCloudCredentials
import CmuxNextCloudPlace
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDevices
import CmuxNextHomeEngine
import CmuxNextPhoneAccess
import Foundation
import Observation
import os
import CmuxNextHostedChief
import CmuxNextWakeups
/// Cloud orchestration: sign-in state, the configured machine list, and
/// one `CloudMachineSession` per live machine in `MachineRegistry`. The
/// list is fetched when the session restores or signs in, after every
/// machine mutation, and when the app becomes active (at most every 30 s);
/// there is no polling timer.
@Observable
final class CloudService {
    let configuration: CloudConfiguration
    let auth: CloudAuth
    @ObservationIgnored let api: CloudDaemon
    /// A machine's exec and file routes: the configured cmux API Worker.
    @ObservationIgnored let machineAPI: CloudDaemon
    /// Same person and team as the machine API, at the configured platform preview origin.
    var previewAPI: CloudDaemon? {
        configuration.platformPreviewAPIBaseURL().map { machineAPI.previewClient(baseURL: $0) }
    }
    /// The machines a `cloud deliver-secrets` runs for now: one delivery per machine at a time.
    @ObservationIgnored var deliveringSecrets: Set<String> = []
    /// The chat tabs a Bring Back Local or Move to Another Machine runs on now (``CloudBringBack``).
    @ObservationIgnored var movingBack: Set<String> = []
    @ObservationIgnored let paths: CloudPaths
    @ObservationIgnored let work: BackgroundWork
    /// Sign-out's peer tail erase (an acpmux child, no deadline): it runs after the revokes.
    @ObservationIgnored var clearPeerTails: @MainActor (BuildIdentity?, BackgroundWork) async throws -> Void = AcpmuxEnvironment.clearPeerTails(build:work:)
    /// Whether a cmux Pro offer is on screen (CloudPresenter.offerPro).
    @ObservationIgnored var proOfferOpen = false
    /// Each machine list that carries the plan (`limits.planId`) reports it: the paid-plan welcome step
    /// (AppServices+PaidPlan.swift) watches for the plan turning paid after an upgrade.
    @ObservationIgnored var planObserved: @MainActor (String?) -> Void = { _ in }
    /// This Mac's Cloud install principal (cx-wb5.64): install tokens for the
    /// credential relay; registered at sign-in, revoked at sign-out.
    @ObservationIgnored let installIdentity: MacInstallIdentity
    @ObservationIgnored let capability: CloudPreApproval // the person's pre-approval (cmux-platform#1126)
    /// The installs guest links' owner tokens come from, one per API the daemon's share room names (``shareOwnerToken(api:)``):
    /// ``installIdentity`` for its own, the others registered at their first share and revoked with it.
    @ObservationIgnored let shareInstalls: ShareInstalls
    /// `phone.cloudReplica`: this Mac's workspace list for phones while it is off.
    @ObservationIgnored let hostReplica: CloudHostReplicaFollower
    /// Chief hands: levels, the presence key and requests waiting for the owner (cx-om025).
    @ObservationIgnored let hands: HandsService
    /// The owner's model credentials for Cloud chats and their refresh (``CloudAgentCredentials``); read wired in AgentTabs+Wiring.
    @ObservationIgnored let agentCredentials: CloudAgentCredentials
    @ObservationIgnored let gateway: PersonalGateway // this Mac answers its person's Cloud machines' model calls (``PersonalGateway``)
    @ObservationIgnored let setup = CloudSetup() // Cloud first use: whether a connection serves the picker's model (CloudStartChat.wireSetup)
    @ObservationIgnored let machines: MachineRegistry
    /// The plan gate for a create, from the last machine list's limits.
    var createGate: CloudMachineCreateFlow.Gate { CloudMachineCreateFlow.gate(machines.cloudLimits, makesRoom: true) }
    /// The app's `cmux-tui` (the moves', the carrier's) and its daemon's state directory (the carrier's `CMUX_TUI_STATE_DIR`).
    @ObservationIgnored let binary: URL?
    @ObservationIgnored let tuiState: URL?
    /// Each team's last good machine list, shown at once on a cold start (``CloudLastSeenMachines``).
    @ObservationIgnored private(set) lazy var lastSeen = CloudLastSeenMachines(stateDirectory: tuiState)
    @ObservationIgnored let desktopStreams = CloudCarrierStreams() // The account's carriers (desktop dials, streams, serves); its end or Cloud turned off ends them.
    /// This Mac's `cmux link` across the session (cx-rtipa S3).
    @ObservationIgnored private let link: CloudLinkLifecycle
    @ObservationIgnored private var lastRefresh: ContinuousClock.Instant?
    @ObservationIgnored private let refreshGate = CloudRefreshGate()
    @ObservationIgnored private var observers: [Task<Void, Never>] = []
    /// The local side event subscription for `cloud.link.changed` (app link).
    @ObservationIgnored private var linkEvents: UInt64?
    @ObservationIgnored var portChanged: @MainActor (CloudPortChange) -> Void = { _ in }
    @ObservationIgnored var signedIn: @MainActor () -> Void = {} // an account just signed in: the App warms its spare (CloudStartChat.wireSetup), called only in front (CloudSpareReadiness.warmsAtSignIn)
    @ObservationIgnored private lazy var machineWire = CloudMachineWire(apiBaseURL: configuration.ownerAPIBaseURL(), auth: auth, cli: .cli(resources: Bundle.main.resourceURL, work: work), teams: { [weak self] active in guard let self else { return nil }; return await CloudMoveCLI.wireTeams(binary: self.move.cli, identity: self.installIdentity, active: active) }, onSpareReady: { [weak self] in self?.spareReadiness.prime($0) }).onPausing { [weak self] in if let session = self?.machines.session($0), session.machine.status.isLive { session.suspend() } }.onAutoSize { [weak self] in self?.place.autoSize(frame: $0, team: $1) } // AutoSize notices go to Rust's feed (CloudPlaceFlows.autoSize); hears readiness in every team Rust's wireTeams names (the active one and the install token's); primes in the install token's team (CloudSpareReadiness.Dependencies.team); a machine the platform is about to pause parks its link before any list shows it (the list's live-to-paused edge repeats it harmlessly; a pause that never lands reconnects on the next attach)
    @ObservationIgnored private(set) lazy var spareReadiness = CloudSpareReadiness(CloudStartChat.spareReadiness(self)) // the warm spare keyed and linked ahead of its claim
    /// The `credential` provider family on the local daemon (cx-wb5.63):
    /// app servers' Cloud API calls, sent with the install token.
    @ObservationIgnored private var credentialProvider: CloudCredentialProvider?
    @ObservationIgnored private var credentialEvents: UInt64?
    @ObservationIgnored let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.cloud")
    /// Composer sends timed to their chat's first token (cmux#45953), found again by the chat's tab.
    @ObservationIgnored let sendTimelines = CloudSendTimelines()
    /// The last list or connection failure, for diagnostics and refusals.
    private(set) var lastError: String?
    private(set) var planReadError: String? // the last failed plan read's reason, nil once one answers: the Chief's Computer tab shows it, not an upsell (#59902)
    private(set) var hasLoadedMachines = false
    /// Whom the loaded list is for (``listAccount`` when it landed).
    @ObservationIgnored private var loadedAccount: [String?]?
    /// The machines the loaded list named (and machines made since for that account): a session the
    /// store keeps while an omission waits on a newer read (``reconcile(_:read:connectsAtRead:)``)
    /// may be another team's, and is not one of them.
    private(set) var listedMachineIDs: Set<String> = []
    /// Whether the store holds a list the server answered for the user and team signed in now
    /// (``CloudMachineListFacts/hasLoadedCurrentMachines`` owns the rule and why a team switch matters).
    var hasLoadedCurrentMachines: Bool { listFacts.hasLoadedCurrentMachines }
    /// The sign-in and list state that decides whether a saved Cloud workspace is gone (`WindowManager.isDead`).
    var listFacts: CloudMachineListFacts {
        CloudMachineListFacts(isSignedIn: isSignedIn, isRestoring: auth.isRestoring, hasLoadedMachines: hasLoadedMachines,
                              loadedFor: loadedAccount, account: listAccount)
    }
    /// The Cloud app server's ops on the local daemon (contract 2.1).
    var appOps: CloudAppOp { CloudAppLinks.ops(local: machines.local) }
    /// The person's confirmation of a create (set by AppServices: a sheet in the active window, or the
    /// sidebar card for an agent's or a script's request while that sidebar shows); none answers false.
    @ObservationIgnored var confirmCreate: (@MainActor (CloudMachineCreateFlow.Prompt) async -> Bool)?
    /// How a create no person started goes: asks first (`cloud.agentsStartWithoutAsking` off), idle-pauses (`labs.pauseAgentMachines`); unset, neither.
    @ObservationIgnored var agentCreatePolicy: @MainActor () -> CloudMachineCreatePolicy = { CloudMachineCreatePolicy() }
    /// At the plan's cap: the card's pick for a person's create (nil: Not now), and the notice naming the machine paused to make room.
    @ObservationIgnored var chooseAtCap: (@MainActor (CloudMachineCap) async -> CloudMachineCap.Choice?)?
    @ObservationIgnored var madeRoom: (@MainActor (String) -> Void)?
    @ObservationIgnored let approvalHolds = CloudApprovalHolds()  // the holds the person's feed shows answered
    /// Machine creations in flight (sidebar can show a placeholder).
    private(set) var creating = 0
    @ObservationIgnored let changes = CloudMachineChanges()
    /// The names app server creates in flight asked for, typed or default: a default picked meanwhile skips them.
    @ObservationIgnored private var machineNamesInFlight: [String] = []
    /// New Cloud Workspace runs from the click to the open terminal: each
    /// window's progress view and sidebar row (cx-lu8f).
    let creations = CloudCreations()
    /// The chats moving to another machine now: each window's sidebar row for the move.
    let chatMoves = ChatMoves()
    /// Who drives each Chief's computer (Chief computer take-over): the lease of every Cloud machine a
    /// Chief on this Mac uses, and the last answer for each Cloud Chief's own sandbox.
    @ObservationIgnored let computerControl = ChiefComputerControlStore()
    /// Move to Cloud's CLI and machine folders.
    @ObservationIgnored var move = CloudMoveSetup()
    /// What Retry does for each chat whose move stopped.
    @ObservationIgnored let moveRetries = CloudMoveRetries(key: "cmux.cloud.moveRetries")
    /// What Retry does for each machine chat whose Bring Back Local stopped, by its tab there.
    @ObservationIgnored let bringBackRetries = CloudMoveRetries(key: "cmux.cloud.bringBackRetries")
    /// Where each chat runs, its place mode and its move's progress (``CloudPlaceFlows``).
    @ObservationIgnored let place = CloudPlaceFlows()
    /// Reads this computer's signals for Auto and runs its moves (started once, with the move actions).
    @ObservationIgnored var placeDriver: CloudPlaceDriver?
    /// The chats moved from this Mac, for Bring Back Local.
    @ObservationIgnored let movedChats = CloudMovedChats()
    /// Agents' asks to move their chats, and the cards they raise in chats.
    @ObservationIgnored let moveAsks = CloudMoveAsks()
    @ObservationIgnored let toolCards = AgentToolCards()
    /// Agents' asks to start a session on a Cloud machine (``CloudStartSessionAsks``).
    @ObservationIgnored let startSessionAsks = CloudStartSessionAsks()
    /// `cmux cloud start-session` runs, joined by a repeat of the same ask (``CloudStartSessionRuns``).
    @ObservationIgnored let startSessionRuns = CloudStartSessionRuns()
    /// Machine changes an agent or a script asked for, joined by a repeat of the same ask (``CloudChangeRuns``).
    @ObservationIgnored let machineChanges = CloudChangeRuns()
    /// The machines a start is bringing up now, which the automatic machine update leaves alone (``CloudStartGate``).
    @ObservationIgnored let startGate = CloudStartGate()
    @ObservationIgnored let signedOutCreation = CloudSignedOutCreationContinuation()
    #if DEBUG
    /// `debug.cloud_machine_fixture {backend: true}`: Cloud reads as reachable in a capture build that has no
    /// Cloud backend or client, so its actions show the signed-out state a person's build does.
    @ObservationIgnored var debugBackendFixture = false
    #endif
    /// When the loaded list landed (``hasCurrentList(within:)``).
    @ObservationIgnored private var listLoadedAt: ContinuousClock.Instant?
    /// Moved chats' file requests for this Mac, asked in their chats.
    @ObservationIgnored let accessAsks = CloudAccessAsks()
    /// Files the person drops or pastes into a moved chat, sent to its machine (``CloudUploads``).
    @ObservationIgnored let uploads = CloudUploads()
    /// Staged uploads into ssh-peer chats, beside the Cloud ones (``AgentPeerUploads``).
    @ObservationIgnored let peerUploads = AgentPaneStagedUploads<AgentPeerUploads.Target>(owner: "AgentPeerUploads.stageExpiry")

    /// The app's main-thread scheduler, passed by the composition root: every Cloud machine's event
    /// batches run on it (one main thread, one budget).
    @ObservationIgnored private let mainWork: MainWorkScheduler

    /// - Parameters:
    ///   - mainWork: The app's ``MainWorkScheduler`` (AppServices passes the one it was built with).
    ///   - work: The app's blocking-work lanes: the install id is read on its files lane (``CloudDeviceID``).
    init(machines: MachineRegistry, isDebugBuild: Bool, mainWork: MainWorkScheduler, work: BackgroundWork, loginKeychain: LoginKeychain, authCaptureFixture: Bool = false, configuration selectedConfiguration: CloudConfiguration? = nil) {
        self.machines = machines
        self.mainWork = mainWork
        self.work = work
        configuration = selectedConfiguration ?? .unavailable
        let buildSpace = configuration.buildSpace
        let deviceSpace: DeviceHubBuildSpace = buildSpace.space.map { .dev($0.headerValue) } ?? .nightly
        agentCredentials = CloudAgentCredentials(machineIdentity: buildSpace.refusal == nil ? DeviceMachine.current(in: deviceSpace).id : nil)
        auth = CloudAuth(configuration: configuration, captureFixture: authCaptureFixture, consentSession: SessionConsentClient.consentSession(configuration))
        let basePaths = CloudPaths.standard(bundleID: configuration.bundleID)
        paths = configuration.runtimeSelection?.storageNamespace.map { CloudPaths(root: basePaths.root.appendingPathComponent($0, isDirectory: true)) } ?? basePaths
        installIDs = CloudInstallIDs(machine: basePaths, backend: paths, work: work)
        let auth = auth
        api = CloudDaemon(
            configuration: configuration,
            tokens: { try await auth.tokens() },
            teamID: { await auth.teamID })
        let configuration = self.configuration, paths = self.paths, deviceName = Self.deviceName
        let clientVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String, machineIO = auth.runningPersonCalls(on: CloudMachineIO(bundleResources: Bundle.main.resourceURL, cloudRoot: paths.root, work: work))
        let install = { @Sendable (api: URL, folder: String) in
            MacInstallIdentity(
                store: .forApp(directory: paths.root.appendingPathComponent(folder, isDirectory: true),
                               service: "\(configuration.bundleID ?? "cmux").install-key\(configuration.runtimeSelection?.storageNamespace.map { "." + $0 } ?? "").\(api.host ?? "unknown")",
                               team: CodeSigningTeam.current(), isDebugBuild: configuration.isDebugBuild, loginKeychain: loginKeychain),
                transport: InstallHTTPTransport(baseURL: api, buildSpace: configuration.buildSpace, machineIO: machineIO), deviceName: deviceName, clientVersion: clientVersion, buildSpace: configuration.buildSpace)
        }
        let identity = install(configuration.ownerAPIBaseURL(), "install")
        installIdentity = identity
        let ownerAPI = configuration.ownerAPIBaseURL(), shareAPI = configuration.shareAPIBaseURL()
        let shareDefault = shareAPI == ownerAPI ? identity : install(shareAPI, "install-share")
        shareInstalls = ShareInstalls(root: paths.root, given: [(ownerAPI, identity), (shareAPI, shareDefault)], fallback: shareDefault,
                                     accepts: { [configuration] in configuration.acceptsShareAPI($0) }, make: install)
        machineAPI = CloudDaemon.workerMachines(baseURL: configuration.ownerAPIBaseURL(), accessToken: { try await auth.tokens().access },
                                                   teamID: { (try? await identity.installToken()).flatMap(MacInstallIdentity.team(ofToken:)) },
                                                   machineIO: machineIO, installToken: { try await identity.installToken() }, buildSpace: configuration.buildSpace)
        hostReplica = CloudHostReplicaFollower(origin: HomeCloudLease.origin(configuration.ownerAPIBaseURL()), clientVersion: clientVersion,
            installToken: { [installIdentity] in let token = try await installIdentity.installToken(); return (token, HomeCloudLease.expiry(ofJWT: token) ?? HomeCloudLease.fallbackExpiry(now: Date())) },
            invalidate: { [installIdentity] in await installIdentity.invalidate() })
        hands = HandsService(
            apiBaseURL: configuration.ownerAPIBaseURL(), accessToken: { [auth] in try await auth.tokens().access }, identity: installIdentity,
            presence: HandPresenceKeyStore(directory: paths.root.appendingPathComponent("install", isDirectory: true)), cli: .cli(resources: Bundle.main.resourceURL, work: work)); gateway = PersonalGateway(cli: .cli(resources: Bundle.main.resourceURL, work: work), api: configuration.ownerAPIBaseURL(), folder: paths.root)
        let build = LaunchIdentity.current().build
        let capability = CloudPreApproval(platform: configuration.relayAPIBaseURL(), headers: identity.requestHeaders, buildSpace: configuration.buildSpace, machineIO: machineIO)
        self.capability = capability
        let relay = CloudCredentialRelay.live(identity: identity, baseURL: configuration.ownerAPIBaseURL(), buildSpace: configuration.buildSpace, machineIO: machineIO, capability: capability,
            signedIn: { [auth] in await MainActor.run { auth.isSignedIn } }, allowedOps: { await CloudCredentialRelay.bundledServedOps() },
            carrierSocket: { @MainActor [weak machines] id in let s = machines?.session(id); return await CloudLinkSession.carrierAnswer(s?.appLink, machine: id, paused: s?.machine.shownStatus.isPaused == true) })
        credentialProvider = CloudCredentialProvider(relay: relay)
        // The app server link: this Mac's `cmux link`.
        link = CloudLinkLifecycle(launcher: CloudLinkLauncher.forApp(build: build), installID: { [identity] in await identity.installID() },
                                  connection: { [machines] in machines.local.connection })
        (binary, tuiState) = (try? DaemonLauncher.resolveBinary(bundle: .main, environment: ProcessInfo.processInfo.environment), DaemonLauncher.appNames(build: build).stateDirectory)
        move.cli = binary
        move.ledger = .standard
        movedChats.defaults = { [weak self] in self?.move.ledger }
        moveRetries.defaults = { [weak self] in self?.move.ledger }
        bringBackRetries.defaults = { [weak self] in self?.move.ledger }
        moveAsks.defaults = { [weak self] in self?.move.ledger }
        CloudMovedChats.app = movedChats
        link.isAvailable = { [weak self] in self.map { $0.mayCallCloud && !$0.policyDisabled && $0.auth.isSignedIn } ?? false }
        link.isSignedIn = { [weak self] in self?.auth.isSignedIn ?? false }
        startSessionAsks.toolCards = toolCards
    }

    static var deviceName: String { MacName().linkDeviceName() }

    /// This Mac's install id (the build's own, never the selected backend's) for a synchronous caller
    /// (``CloudDeviceID/loadNow()``): read once, on the files lane when Cloud starts; async callers use ``installID()``.
    func localDeviceID() throws -> String { try installIDs.machine.loadNow() }
    /// This Mac's install id, read off the main thread (``CloudDeviceID/load()``).
    func installID() async throws -> String { try await installIDs.machine.load() }

    /// Whether the signed-in caller owns `machineID`, as the platform answers it: a Worker machine's
    /// owner link on the app server link.
    func callerOwnsVM(_ machineID: String) async throws -> Bool {
        guard let link = machines.session(machineID)?.appLink else { return false }
        return await link.ownerLink != nil
    }
    @ObservationIgnored let installIDs: CloudInstallIDs
    var isSignedIn: Bool { auth.isSignedIn }
    var carrierTeam: String? { isSignedIn ? GitHubAppLease.backendTeam(stackProjectID: auth.configuration.stackProjectID, userID: auth.user?.id, stackTeamID: auth.teamID, managed: auth.managedTeamID != nil) : nil } // the Cloud service's team id (team_…, a record's `team`), what a carrier's CMUX_CLOUD_TEAM must be; not CloudAuth.teamID

    /// Why Cloud cannot run in this build, or nil.
    var unavailableReason: String? {
        if policyDisabled { return RefusalStrings.turnedOffByOrganization }
        // RestrictToManagedTeam (P17-3): no request goes out without the managed team.
        if auth.managedTeamID != nil, auth.teamID == nil { return RefusalStrings.turnedOffByOrganization }
        // The app server path needs no web backend (cx-t2rz).
        #if DEBUG
        if debugBackendFixture { return nil } // reachable even with no selected backend (DebugCloudMachineFixture)
        #endif
        if configuration.apiBaseURL.isFileURL { return CloudStrings.localBackend }
        if binary == nil { return CloudStrings.noClient }
        return nil
    }

    /// Whether a Cloud API request may go out: not turned off by the
    /// organization, the managed team present (P17-3), not a local-only
    /// backend. (A missing cmux-tui client blocks machines, not the API.)
    var mayCallCloud: Bool {
        if configuration.apiBaseURL.isFileURL { return false }
        if policyDisabled { return false }
        if auth.managedTeamID != nil, auth.teamID == nil { return false }
        return true
    }

    func start() {
        guard !configuration.apiBaseURL.isFileURL else { return } // A failed bootstrap leaves the app local.
        installIDs.preload(localStore: machines.local.store)
        auth.start(); changes.start(); changes.startPush(machineAPI.stateWatch(baseURL: configuration.relayAPIBaseURL(), connection: { [machines] in machines.local.connection })) { [weak self] record in if let self, let session = machines.session(record.id) { apply(record, to: session, read: beginRecordRead(machineID: record.id)) } }
        startCredentialProvider()
        agentCredentials.withdrawGuestBindings = { [weak self] bindings in
            guard let self, !policyDisabled, let owner = auth.platformUserID else { return true }
            return await CloudAgentCredentials.withdrawModelConnections(bindings, on: machines.cloud.compactMap { machine in
                machine.daemon.liveIdentity == nil ? nil : CloudAgentCredentials.withdrawalOwnerLink(for: machine.machine, user: owner, appLink: machine.appLink).map { ($0, AgentTabRemoteHost.endpoint(on: machine.daemon)) }
            })
        }
        // task-owner: observers; reconcile on reconnect and when a live link confirms ownership.
        observers.append(Task { [weak self] in
            for await _ in ObservationStream({ [weak self] in
                let daemons = self.map { [$0.machines.local] + $0.machines.cloud.filter(\.appLink.ownership.callerOwnsVM).map(\.daemon) } ?? []
                return daemons.reduce(into: [String: Int]()) { $0[$1.machineID] = $1.liveIdentity == nil ? nil : $1.store.connectionEpoch }
            }) { self?.agentCredentials.credentialConnectionsChanged() }
        })
        if linkEvents == nil {
            // `cloud.link.changed` arrives on the local daemon as an app server event.
            let machines = machines, changes = changes
            linkEvents = machines.local.store.sideEvents.subscribe { event in
                guard let change = CloudLinkChange(event) else { changes.machineState(event); return }
                machines.session(change.key.machine)?.linkChanged(change)
            }
            // task-owner: observers; cancelled in stop()
            observers.append(Task {
                // A reconnected local connection is a new daemon client: subscribe it again.
                for await state in ObservationStream({ machines.local.store.connectionState }) {
                    guard case .connected = state else { changes.daemonDisconnected(); continue }; changes.rewatch(); guard !machines.cloud.isEmpty else { continue }
                    await CloudAppLinks.resubscribe(local: machines.local)
                }
            })
        }
        observers.append(Task { [weak self] in
            guard let self else { return }
            await auth.awaitRestored()
            var scope: String?? // The account and team: a change fences the old link, machine wire and carriers before any await.
            for await accountScope in ObservationStream({ self.auth.isSignedIn ? "\(self.auth.user?.id ?? "")\u{0}\(self.auth.teamID ?? "")" : nil }) {
                if let previous = scope ?? nil, previous != accountScope { self.desktopStreams.endAll(); self.spareReadiness.reset() }; let signedInNow = CloudSpareReadiness.warmsAtSignIn(previous: scope, now: accountScope); scope = accountScope // a spare's link made ahead too
                if accountScope != nil {
                    self.machineWire.stop()
                    // mayCallCloud also fences a managed team that is missing: no socket without its team scope.
                    if self.mayCallCloud { self.machineWire.start { [weak self] change in self?.portChanged(change) } }
                    AgentPaneTailCache.shared.resume()
                    // Another account's machines, connections and share installs end first (its next share binds this one).
                    let switched = await self.link.sessionBegan(user: self.auth.user?.id, team: self.auth.teamID)
                    if switched { self.dropAllMachines() }
                    await self.shareInstalls.began(switched: switched, except: self.installIdentity)
                    // The install first: the app server path's first list sends its token through the credential relay.
                    self.capability.drop() // another account's or team's pre-approval never rides on this one's calls
                    await self.installSignedIn()
                    if signedInNow, NSApplication.shared.isActive { self.signedIn() } // the spare keyed and linked from the sign-in on, not from the first start: an activation before it warmed nothing
                    if self.mayCallCloud { await self.capability.prefetch(self.installIdentity) }
                    self.hands.start(); self.gateway.start()
                    await self.ensureLink()
                    await self.refresh()
                } else {
                    // Signing out invalidates the wire's bearer: stop it first so no event races a new account.
                    self.machineWire.stop()
                    self.dropAllMachines()
                    self.capability.drop()
                    await self.link.endLink(final: true)
                    await self.installIdentity.unbind()
                    for share in await self.shareInstalls.ended(except: self.installIdentity) { await share.unbind() }
                    self.hands.stop(); self.gateway.stop()
                }
            }
        })
        observers.append(Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: NSApplication.didBecomeActiveNotification) {
                guard let self, let last = self.lastRefresh, last.duration(to: .now) > .seconds(30) else { continue }
                await self.refresh()
            }
        })
        // After sleep the list is stale even with cmux in front: the idle auto-pause may have parked
        // machines while the lid was closed. acpmux is told of the wake too, for its Auto chats.
        observers.append(Task { [weak self] in
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didWakeNotification) {
                self?.placeDriver?.slept(false)
                await AcpmuxEnvironment.relaySystemWake(build: LaunchIdentity.current().build) { await self?.refresh(ifOlderThan: .seconds(30)) }
            }
        })
        // Auto starts its moves as the system is about to sleep.
        observers.append(Task { [weak self] in
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.willSleepNotification) {
                self?.placeDriver?.slept(true)
            }
        })
        // A sign-out or a team switch (the user signed in may stay) ends start-session asks and
        // runs: none goes on in the account signed in after.
        observers.append(Task { [weak self] in
            guard let self else { return }
            var last = account
            for await account in ObservationStream({ self.account }) where account != last {
                signedOutCreation.scopeDidChange(from: last, to: account)
                last = account
                startSessionRuns.forgetAll()
                startSessionAsks.endAll()
            }
        })
    }

    /// Set while an administrator turned Cloud off (`DisabledFeatures`).
    private(set) var policyDisabled = false

    /// Turning Cloud off disconnects every machine and keeps its workspaces
    /// (their terminals show "Turned off by your organization"); the VMs
    /// keep running. Turning it on again reconnects from a fresh list.
    func applyPolicy(disabled: Bool) {
        guard disabled != policyDisabled else { return }
        policyDisabled = disabled
        // The credential relay refuses (no carrier socket) while policy turns Cloud off.
        credentialProvider?.setTurnedOff(disabled)
        if disabled {
            // Policy disable fences Cloud event delivery synchronously; machines disconnect below.
            machineWire.stop()
            changes.stop()
            signedOutCreation.cancel()
            desktopStreams.endAll(); spareReadiness.reset() // and a spare's link made ahead (`carrier serve`)
            for session in machines.cloud {
                session.daemon.policyBlock.set(true)
                session.disconnect()
            }
            // This Mac's link stops too (the session stays).
            link.policyTurnedOff()
        } else {
            if auth.isSignedIn, mayCallCloud { machineWire.start { [weak self] change in self?.portChanged(change) } }
            changes.start()
            dropAllMachines()
            // task-owner: one list fetch after the policy lifted
            Task { [weak self] in
                guard let self, auth.isSignedIn else { return }
                await installSignedIn()
                await refresh()
            }
        }
    }

    func stop() {
        // Stop the socket before cancelling the remaining Cloud observers.
        machineWire.stop()
        refreshGate.cancel()
        signedOutCreation.cancel()
        for observer in observers { observer.cancel() }
        observers.removeAll(); changes.stop()
        if let linkEvents { machines.local.store.sideEvents.unsubscribe(linkEvents) }
        linkEvents = nil
        if let credentialEvents { machines.local.store.sideEvents.unsubscribe(credentialEvents) }
        credentialEvents = nil
        credentialProvider?.stop()
        for session in machines.cloud { session.disconnect() }
    }

    /// The quit coordinator awaits this before AppKit may terminate the process: the personal gateway ends (a crash closes its stdin, which ends it too).
    func prepareForTermination() async { gateway.stop() }

    /// Serves the `credential` family on the local daemon: answers its
    /// calls on the connection that sent them, and registers again after
    /// every handshake of the verified app connection (a reconnected
    /// connection is a new provider; its calls in flight ended with it).
    private func startCredentialProvider() {
        guard let provider = credentialProvider, credentialEvents == nil else { return }
        let local = machines.local
        credentialEvents = local.store.sideEvents.subscribe { [weak local] event in
            guard let connection = local?.connection else { return }
            provider.handle(event) { result in _ = try await connection.request(result) }
        }
        // task-owner: observers; cancelled in stop(), which also cancels the registration it started
        observers.append(Task { await CloudCredentialRegistration.follow(local.store, connection: { [weak local] in local?.connection }, provider: provider) })
    }

    // MARK: Machine list

    /// Bumped by each ``refresh()``, by ``dropAllMachines()`` and by a create
    /// or delete here: a list that comes back after a newer refresh started,
    /// after the account's machines were dropped (sign-out, another account),
    /// or after this app added or removed a machine, is stale.
    @ObservationIgnored private var listGeneration = 0
    /// Each plan read's turn: an older read that lands late does not replace a newer one.
    @ObservationIgnored private var planGeneration = 0
    /// Orders every read of machine records (a list, Machine Status's one record) by when it was asked.
    @ObservationIgnored private var recordReads = 0
    /// Per machine, the read whose record it holds: an older read's answer that lands later changes nothing.
    @ObservationIgnored private var recordReadApplied: [String: Int] = [:]
    /// Only one-record reads protect their own machine from an older list's removal.
    @ObservationIgnored private(set) var recordReadsOutstanding: [Int: String] = [:]
    /// Omitted machines awaiting a newer status read; retired as soon as that read finishes.
    @ObservationIgnored private var deferredRecordRemovals: [String: Int] = [:]
    /// Omitted machines whose record is being read before they go (``confirmRecord(_:)``): a list
    /// omission alone never removes a machine.
    @ObservationIgnored private(set) var omissionChecks: [String: Task<Void, Never>] = [:]
    /// Reads one machine's record; nil reads it with ``machineRecord(_:)`` (a test answers here).
    @ObservationIgnored var recordReader: (@MainActor (String) async throws -> CloudMachine)?
    /// The id ``CloudHandlers/machine(_:_:)`` last missed: a bound Cloud run clears it before its body and
    /// takes it right after the body throws (``CloudHandlers/bind(_:_:_:reason:_:)``), so it never outlives a run.
    @ObservationIgnored var machineMiss: String?

    /// Lists the app server's machines and reconciles sessions: new live machines connect,
    /// gone machines disconnect, records update in place. A stale list (see
    /// `listGeneration`), or one fetched for another user or team than the
    /// one signed in when it lands, changes nothing: it can neither bring back
    /// a signed-out account's machines, nor undo a create or delete it did not
    /// see, nor mark the store loaded with an older answer than the latest.
    /// True only when this call's batch landed for the same account: a failed or skipped call is false,
    /// whatever the store held before it.
    @discardableResult
    func refresh() async -> Bool {
        guard auth.isSignedIn, unavailableReason == nil else { return false }
        let account = listAccount
        let refreshed = await refreshGate.run { [weak self] in
            guard let self else { return false }
            return await self.performRefresh()
        }
        return refreshed && auth.isSignedIn && unavailableReason == nil && account == listAccount && hasLoadedCurrentMachines
    }

    /// The gate starts each batch in current auth/policy state, including follow-ups.
    private func performRefresh() async -> Bool {
        guard auth.isSignedIn, unavailableReason == nil, !Task.isCancelled else { return false }
        changes.start()
        lastRefresh = .now
        listGeneration += 1
        let generation = listGeneration
        let read = beginRecordRead()
        defer { finishRecordRead(read) }
        let account = listAccount
        let connectsAtRead = Dictionary(machines.cloud.map { ($0.machineID, $0.connects) }, uniquingKeysWith: { first, _ in first })
        do {
            let list = try await appServerMachines()
            guard listGeneration == generation, auth.isSignedIn, listAccount == account, unavailableReason == nil, !Task.isCancelled else { return false }
            lastError = nil
            reconcile(list, read: read, connectsAtRead: connectsAtRead)
            readPlan(account: account)
            changes.listed(machines.cloud.map(\.machine)) { [weak self] in _ = await self?.refresh() }
            hasLoadedMachines = true
            loadedAccount = account
            // A machine this list left out stays listed while the app still holds it: its own record decides
            // (``confirmRecord(_:)``), so the sidebar and every send or start agree on which machines exist.
            // A row the list marks destroyed is never listed, held or not.
            let destroyed = Set(list.filter { $0.status == .destroyed }.map(\.id))
            listedMachineIDs = Set(list.filter { $0.status != .destroyed }.map(\.id))
                .union(listedMachineIDs.filter { machines.session($0) != nil && !destroyed.contains($0) })
            listLoadedAt = .now
            return true
        } catch {
            guard listGeneration == generation, auth.isSignedIn, listAccount == account, unavailableReason == nil, !Task.isCancelled else { return false }
            lastError = CloudStrings.errorText(error)
            logger.error("machine list failed: \(CloudAppOpFailure.logText(error), privacy: .public)")
            // The plan is its own read: a list that fails (the API not answering at launch) must not
            // leave a paying account behind a paywall until the next list.
            readPlan(account: account)
            return false
        }
    }

    /// The team's plan (`cloud.plan.get`) as the limits every plan gate reads (the Chief's Computer
    /// tab, the create gate, the phone's Cloud links), read with each list, whether the list answered
    /// or not. The list no longer carries them; a plan that cannot be read keeps the last one, so a
    /// blip shows no paywall. Only the latest read for the account signed in now lands.
    private func readPlan(account: [String?]) {
        planGeneration += 1
        let generation = planGeneration
        // task-owner: fire-and-forget plan read; result lands only for the latest generation and signed-in account, nothing to cancel
        Task { [weak self] in
            guard let self else { return }
            let answer: JSONValue
            do { answer = try await appOps("cloud.plan.get", .object([:]), nil, .script) } catch {
                logger.error("plan read failed: \(String(describing: error), privacy: .public)")
                if planGeneration == generation, listAccount == account, auth.isSignedIn { planReadError = CloudStrings.errorText(error) }
                return
            }
            guard planGeneration == generation, listAccount == account, auth.isSignedIn else { return }
            planReadError = nil; planRead(answer)
        }
    }

    /// Lands one `cloud.plan.get` answer: the limits the gates read, then ``planObserved``, so a plan
    /// that turned paid after an upgrade shows its welcome card. An answer without a plan reports none.
    func planRead(_ answer: JSONValue) {
        let limits = CloudMachineLimits(nextPlan: answer)
        machines.cloudLimits = limits
        logger.info("plan: \(limits?.planId ?? "unreadable", privacy: .public) pays=\(limits?.paysForCloud == true, privacy: .public)")
        if let limits { planObserved(limits.planId) }
    }

    /// ``refresh()`` unless the list was read within `age`; true when the store then holds a list
    /// the server answered within `age` for the account signed in now.
    @discardableResult
    func refresh(ifOlderThan age: Duration) async -> Bool {
        if let last = lastRefresh, last.duration(to: .now) < age { return hasCurrentList(within: age) }
        return await refresh()
    }

    /// Whom a machine list is for: the signed-in user and the team the API
    /// client sends (``CloudAuth/teamID``).
    private var listAccount: [String?] { [auth.user?.id, auth.teamID] }

    /// The user and team signed in now (observable: ``CloudAuth``). Start-session asks and runs
    /// belong to the one they were asked in.
    var account: [String?] { listAccount }

    /// Whether the store holds a list the server answered, within `age`, for the user and team
    /// signed in now: a failed or superseded refresh, or another team's list, is not one.
    func hasCurrentList(within age: Duration) -> Bool {
        CloudListFreshness.isCurrent(loadedAt: hasLoadedMachines ? listLoadedAt : nil, loadedFor: loadedAccount, account: listAccount, now: .now, within: age)
    }

    /// Takes a read ticket before sending. A one-record request names its machine; a list does not.
    func beginRecordRead(machineID: String? = nil) -> Int {
        recordReads += 1
        // Lists need ordering only; they must never acquire an outstanding status entry.
        if let machineID { recordReadsOutstanding[recordReads] = machineID }
        changes.readIssued(recordReads)
        return recordReads
    }

    /// Retires a completed or superseded status read; an ordering-only list ticket is a no-op.
    func finishRecordRead(_ read: Int) {
        guard recordReadsOutstanding.removeValue(forKey: read) != nil else { return }
        processDeferredRecordRemovals()
    }

    /// `connectsAtRead` fences a list against a connection begun after that list was requested.
    func reconcile(_ list: [CloudMachine], read: Int, connectsAtRead: [String: Int] = [:]) {
        // A list that arrives after Cloud was turned off connects nothing.
        guard !policyDisabled else { return }
        let visible = list.filter { $0.status != .destroyed }
        for machine in visible {
            if let session = machines.session(machine.id) {
                apply(machine, to: session, read: read, connectsAtRead: connectsAtRead[machine.id])
            } else {
                // Do not resurrect a machine removed by a newer detail/list response.
                guard read > recordReadApplied[machine.id, default: 0] else { continue }
                // The machine's record now comes from this list: older reads land behind it.
                recordReadApplied[machine.id] = read
                addSession(changes.applyingPending(to: setup.machineEnvironment(machine, account: account, defaults: move.ledger), read: read))
            }
        }
        let ids = Set(visible.map(\.id))
        for session in machines.cloud where !ids.contains(session.machineID) {
            deferredRecordRemovals[session.machineID] = max(read, deferredRecordRemovals[session.machineID, default: 0])
        }
        processDeferredRecordRemovals()
    }

    private func processDeferredRecordRemovals() {
        guard !policyDisabled else { return }
        for (machineID, read) in deferredRecordRemovals {
            // A later successful read saw this machine, superseding the omission.
            if recordReadApplied[machineID, default: 0] >= read {
                deferredRecordRemovals[machineID] = nil
                continue
            }
            // A status request for another machine cannot delay this removal.
            guard !recordReadsOutstanding.contains(where: { $0.key > read && $0.value == machineID }) else { continue }
            deferredRecordRemovals[machineID] = nil
            // No read-order bump here: an omission removes nothing itself, and a bump above an omission check
            // already in flight would make that check's not_found land as stale and keep a gone machine.
            // A list omission is not proof the machine is gone: a list read during a relaunch or a
            // backend blip can leave out a running machine (06:09Z, 2026-11-29: the app forgot a running
            // machine and refused a send to it). Its own record decides: not_found or destroyed removes
            // it, a live record keeps it, an unread record keeps it until the next list asks again.
            // An omission while this machine's check runs adds nothing: that check's answer decides, and the
            // next list that leaves it out asks again.
            guard omissionChecks[machineID] == nil, machines.session(machineID) != nil else { continue }
            // task-owner: one record read per omitted machine, cancelled with the account (dropAllMachines).
            // main-hop-allow: one network record read per omitted machine (not per frame); its only main work is
            // the one model apply ``confirmRecord(_:)`` makes, the same as a refresh's reconcile.
            omissionChecks[machineID] = Task { @MainActor [weak self] in
                guard let self else { return }
                let check = await confirmRecord(machineID)
                guard !Task.isCancelled else { return }
                omissionChecks[machineID] = nil
                // An omitted machine stays only while its record says it runs, starts or sleeps: a failed,
                // deleting or unknown record (a retired provider row) goes, as the list's omission said.
                if check == .live, let status = machines.session(machineID)?.machine.status, !Self.keptWhenOmitted(status) {
                    removeConfirmedMachine(machineID, destructionConfirmed: false)
                }
                if case .unread(let reason) = check {
                    logger.error("omitted machine kept, its record unread: \(reason, privacy: .public)")
                }
            }
        }
    }

    /// The record states an omitted machine is kept in: running, paused, or on its way to one.
    nonisolated static func keptWhenOmitted(_ status: CloudMachine.Status) -> Bool {
        [.running, .paused, .pausing, .starting, .provisioning].contains(status)
    }

    /// The session for `machineID`, confirmed by the machine's own record when the app does not hold or
    /// list it: the app's machines are whatever its last list showed, and just after a relaunch that list
    /// may not have loaded, or may have left out a machine that runs (2026-11-29: the app refused a send
    /// to a running machine as "No Cloud machine has the id" seven seconds after it relaunched). So this
    /// waits for the first list, then reads the record (``confirmRecord(_:)``); nil only when the platform
    /// says the machine is gone or its record cannot be read. Every path that would refuse a named machine
    /// (a send, a start, a move, a bring back, an effect handler) asks this first. `listed`: the session must
    /// also be on this account's list (``listedMachineIDs``), as a send's and a start's are.
    func confirmedSession(_ machineID: String, listed: Bool = false) async -> CloudMachineSession? {
        if case .held(let session) = await confirmedLookup(machineID, listed: listed) { return session }
        return nil
    }

    /// What ``confirmedSession(_:listed:)`` found: the session, or why there is none (the platform says the
    /// machine is gone, or its record could not be read), so a refusal never calls an unread machine deleted.
    enum ConfirmedLookup {
        case held(CloudMachineSession)
        case gone
        case unread(String)
    }

    func confirmedLookup(_ machineID: String, listed: Bool = false) async -> ConfirmedLookup {
        let held = { [weak self] () -> CloudMachineSession? in
            guard let self, let session = machines.session(machineID), !listed || listedMachineIDs.contains(machineID) else { return nil }
            return session
        }
        if let session = held() { return .held(session) }
        await CloudWait.firstList(loaded: { [weak self] in self?.hasLoadedCurrentMachines ?? true },
                                  signedIn: { [weak self] in self?.isSignedIn ?? false }, read: { [weak self] in _ = await self?.refresh() })
        if let session = held() { return .held(session) }
        switch await confirmRecord(machineID) {
        case .live: return held().map(ConfirmedLookup.held) ?? .gone
        case .gone: return .gone
        case .unread(let reason): return .unread(reason)
        }
    }

    /// What one machine's own record said (``confirmRecord(_:)``).
    enum RecordCheck: Equatable {
        /// The machine is live and the app has its session.
        case live
        /// The platform answered not_found or destroyed: the app holds no session for it.
        case gone
        /// The record could not be read; `reason` says why.
        case unread(String)
    }

    /// Reads `machineID`'s record where it was made (`cloud.machine.get`) and applies it as a newer read
    /// than any list asked before: a live record adds or updates its session, and only not_found or
    /// destroyed removes it. The one confirmation a list omission (``reconcile(_:read:connectsAtRead:)``)
    /// and an action naming a machine the app does not hold (``CloudHandlers/machine(_:_:)``) wait on.
    func confirmRecord(_ machineID: String) async -> RecordCheck {
        guard !policyDisabled else { return .unread(unavailableReason ?? CloudStrings.noMachine) }
        let account = listAccount
        let read = beginRecordRead(machineID: machineID)
        defer { finishRecordRead(read) }
        var record: CloudMachine?
        do {
            record = try await (recordReader ?? { [weak self] id in
                guard let self else { throw CancellationError() }
                return try await self.machineRecord(id)
            })(machineID)
        } catch let failure as CloudAppOpFailure where failure.code == "cmux.cloud.not_found" {
            record = nil // not this account's machine either way
        } catch {
            return .unread(CloudStrings.errorText(error))
        }
        // A read that outlived its account (a sign-out, a team switch) changes nothing.
        guard !Task.isCancelled, !policyDisabled, account == listAccount else { return .unread(CloudStrings.signInFirst) }
        guard let record, record.status != .destroyed else {
            // A newer read that saw the machine (a list asked after this read) keeps it.
            if read > recordReadApplied[machineID, default: 0] {
                recordReadApplied[machineID] = read
                removeConfirmedMachine(machineID, destructionConfirmed: true)
            }
            return machines.session(machineID) == nil ? .gone : .live
        }
        if let session = machines.session(machineID) {
            apply(record, to: session, read: read)
            listedMachineIDs.insert(machineID)
        } else if read > recordReadApplied[machineID, default: 0] {
            listedMachineIDs.insert(machineID)
            recordReadApplied[machineID] = read
            addSession(changes.applyingPending(to: setup.machineEnvironment(record, account: account, defaults: move.ledger), read: read))
        }
        return machines.session(machineID) == nil ? .unread(unavailableReason ?? CloudStrings.noMachine) : .live
    }

    /// Remove the app session after an authoritative omission or destroyed detail; an omission may be a
    /// filtered retired-provider row while the VM survives.
    private func removeConfirmedMachine(_ machineID: String, destructionConfirmed _: Bool) {
        deferredRecordRemovals[machineID] = nil
        listedMachineIDs.remove(machineID)
        guard machines.session(machineID) != nil else { return }
        changes.removed(machineID)
        creations.machineRemoved(machineID)
        machines.remove(machineID)?.disconnect()
    }

    /// A fresh record for `session` (a list refresh, or Machine Status reading one machine): a
    /// machine that stopped being live suspends its link, and one that turned live connects.
    /// `read` (``beginRecordRead(machineID:)``): a record from a read asked before the one the session
    /// holds changes nothing, so answers that land out of order run no stale transition.
    func apply(_ machine: CloudMachine, to session: CloudMachineSession, read: Int, connectsAtRead: Int? = nil) {
        // Apply the newer record before releasing any removal it was protecting.
        defer { finishRecordRead(read) }
        guard !policyDisabled, machine.id == session.machineID,
              read > recordReadApplied[machine.id, default: 0], machines.session(machine.id) === session else { return }
        recordReadApplied[machine.id] = read
        if machine.status == .destroyed {
            session.machine = machine
            removeConfirmedMachine(machine.id, destructionConfirmed: true)
            return
        }
        // Read ordering admits the record; mutation tracking supplies presentation until the
        // matching operation settles, so an in-flight status read cannot reopen action gates.
        session.listed(changes.applyingPending(to: setup.machineEnvironment(machine, account: account, defaults: move.ledger), read: read), connectsAtRead: connectsAtRead ?? session.connects)
    }

    @discardableResult
    private func addSession(_ machine: CloudMachine) -> CloudMachineSession? {
        guard !policyDisabled else { return nil }
        // The carrier: one `cmux carrier serve` for the session; the record's creator is a platform user id (`user_…`).
        let serve = spareReadiness.link(for: machine.id, team: machine.team) ?? CloudCarrierDial.Connector(machine: machine.id, service: .mux, cli: binary, auth: auth, platform: configuration.relayAPIBaseURL(),
                                               team: machine.team, stateDirectory: tuiState, streams: desktopStreams).map { CloudCarrierServe(connector: $0, paths: paths) } // a claimed spare's link made ahead, if one waits
        let resolver = CloudCarrierResolver(serve: serve) { @MainActor [weak self, id = machine.id] in
            CloudCallerOwnership(creator: self?.machines.session(id)?.machine.createdBy, caller: self?.auth.platformUserID)
        }
        let local = machines.local
        let session = CloudMachineSession(machine: machine, appLink: CloudLinkSession(key: CloudLinkKey(machine: machine.id), resolver: resolver),
                                          localIdentity: { [weak local] in local?.identity }, mainWork: mainWork)
        session.daemon.workTracker = machines.local.workTracker
        session.daemon.onPaneNotReady = machines.local.onPaneNotReady
        session.daemon.paneNotReadyText = machines.local.paneNotReadyText
        // An attach to a paused machine resumes it through Resume Machine's own path.
        session.resumer = { [weak self] id, origin in try await self?.resumeMachine(id, origin: origin == .user ? .user : .script) }
        // An attach reads a record that may be stale (paused behind the app) again first.
        session.refresher = { [weak self] force in
            if force { _ = await self?.refresh() } else { _ = await self?.refresh(ifOlderThan: .seconds(30)) }
        }
        machines.add(session)
        session.connect()
        return session
    }

    private func dropAllMachines() {
        // Account teardown must also fence a mutation that finishes after sign-out.
        // The next permitted refresh re-enables tracking for the current account.
        changes.stop()
        // A list in flight belongs to the machines dropped here.
        listGeneration += 1
        for creation in creations.all { creations.end(creation) }
        for session in machines.cloud { machines.remove(session.machineID)?.disconnect() }
        recordReadApplied = [:]
        recordReadsOutstanding = [:]
        deferredRecordRemovals = [:]
        for check in omissionChecks.values { check.cancel() }
        omissionChecks = [:]
        listedMachineIDs = []
        machines.cloudLimits = nil; planReadError = nil
        hasLoadedMachines = false
        listLoadedAt = nil
    }

    // MARK: Mutations

    /// Creates a machine and connects to it. Returns its session.
    /// `creation` moves to its `creating` stage when the request is sent.
    /// `startedByPerson`: the person's own gesture in this app (`ownCreate`: one no agent, script or socket run started, sent as the person); any other
    /// create goes out at once on a paid plan (a person's create at the cap gets the cap card, ``CloudMachineCap``; ``agentCreatePolicy`` or the legacy opt-in `cloud.askBeforeAgentCreate` asks first) (``CloudMachineCreateFlow``); `askedBy` names the agent chat that asked.
    /// `request`: `cloud new-machine`'s size and idle pause, sent with the create. A server that did
    /// not store the idle pause gets it through `PUT /api/vm/{id}/idle-pause` right after.
    /// `proceed` checks that the same account still owns the request before a create or a pause
    /// at the cap, and after the server answers before the machine joins this Mac's list.
    func createMachine(name: String?, creation: CloudMachineCreation? = nil, startedByPerson: Bool, ownCreate: Bool = false, capCard: Bool = true, askedBy: String? = nil,
                       request: CloudMachineRequest = CloudMachineRequest(),
                       onAppServerSent: (@MainActor @Sendable (String, CloudCreateRoute) async throws -> Void)? = nil,
                       proceed: () throws -> Void = {}) async throws -> CloudMachineSession {
        if let reason = unavailableReason { throw ActionFailure(message: reason) }
        guard auth.isSignedIn else { throw ActionFailure(message: CloudStrings.signInFirst) }
        var name = name ?? request.name
        // App-server create receives every requested option through the typed op boundary. The
        // backend owns capability validation and returns its declared refusal; never drop an option
        // or replace it with a silent default in the client.
        // The cmux-next backend stores no name and no slug for an unnamed machine, so it would be titled by
        // its raw id: give it a readable one, unique among this account's machines and creations in flight.
        if let pinned = creation?.pinnedMachineName {
            name = pinned
        } else if name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            name = CloudMachine.defaultName(
                taken: machines.cloud.map(\.machine.title) + creations.all.compactMap(\.pinnedMachineName) + machineNamesInFlight,
                base: CloudStrings.defaultMachineName, numbered: CloudStrings.defaultMachineName(numbered:))
        }
        creation?.pinnedMachineName = name
        // Held until this create ends, typed names included, so a default picked meanwhile is another one.
        let reserved = name
        if let name { machineNamesInFlight.append(name) }
        defer { if let reserved, let index = machineNamesInFlight.firstIndex(of: reserved) { machineNamesInFlight.remove(at: index) } }
        creating += 1
        defer { creating -= 1 }
        let onSent: @MainActor @Sendable () async -> Void = { [weak creation] in creation?.note(.creating) }
        let policy = agentCreatePolicy(), asksFirst = !startedByPerson && policy.asksFirst; var spare = "spare=unread" // why it took or skipped a spare (Rust's note)
        let idlePause = request.idlePauseMinutes(startedByPerson: startedByPerson, pauseAgentMachines: policy.pauseAgentMachines)
        var machine = try await CloudMachineCap.creating(person: startedByPerson && capCard, cap: { [weak self] error in
            guard case CloudMachineCreateFlow.Failure.upgradeRequired(let reason) = error else { return CloudMachineCap.refusal(error) }
            return self.map { CloudMachineCap.plan(freePlan: reason == .freePlan, pauseFrees: reason == .pool, machines: $0.machines.cloud.map(\.machine), user: $0.auth.user?.id) }
        }, choose: { [weak self] cap in
            guard (try? proceed()) != nil else { return nil }
            return await self?.chooseAtCap?(cap)
        }, pause: { [weak self] in
            try proceed()
            try await self?.pauseMachine($0)
        }) { again in
            try proceed()
            var request = request // after a Pause, a new key: the first one's stored answer is the refusal
            if again { request.idempotencyKey = UUID().uuidString }
            return try await appServerCreate(name: name, startedByPerson: startedByPerson, ownCreate: ownCreate && startedByPerson, asksFirst: asksFirst, askedBy: askedBy, environment: request.environment, creation: creation, request: request, onSent: onSent, persistSent: onAppServerSent, onAnswer: { spare = CloudStartCore().spareNote(answer: $0) })
        }
        let answeredAt = ContinuousClock.now; logger.notice("created machine \(machine.id, privacy: .public) \(spare, privacy: .public)")
        try proceed()
        machine = setup.machineEnvironment(machine, account: account, defaults: move.ledger)
        // The machine exists either way: a failed write leaves its idle pause as the server says,
        // and the answer's `persistent` reads false, so the caller can run `cloud set-idle-pause`.
        if let idlePause, machine.idlePauseMinutes != idlePause {
            do {
                try await setIdlePause(machine.id, minutes: idlePause)
                machine.idlePauseMinutes = idlePause
                // A refresh may have listed the machine meanwhile: its session holds the record, and a
                // list read before the PUT must not put the old value back.
                machines.session(machine.id)?.machine.idlePauseMinutes = idlePause
                listGeneration += 1
            } catch {
                logger.error("idle pause for \(machine.id, privacy: .public) not stored: \(String(describing: error), privacy: .public)")
            }
            // The write waited: the account is checked again before the machine joins the list.
            try proceed()
        }
        if let existing = machines.session(machine.id) { existing.sizePick = machine.sizePick ?? existing.sizePick; existing.machine.environmentId = machine.environmentId ?? existing.machine.environmentId; return existing }
        guard let session = addSession(machine) else { throw ActionFailure(message: CloudStrings.noClient) }
        listedMachineIDs.insert(machine.id); session.answeredAt = answeredAt // the record the create's (or spare claim's) answer just gave
        // A list in flight was asked before this machine existed.
        listGeneration += 1
        return session
    }

    /// Deletes after the action registry's confirmation; the next list settles the transition.
    func deleteMachine(_ machineID: String) async throws {
        // Keep credentials and broker registration until a list confirms removal; the request or provider can fail.
        try await changes.run(.deleting, machineID: machineID, of: { machines.session(machineID) },
                              onRollback: { [weak self] id in self?.machines.session(machineID)?.mutationFailed(id) }) {
            _ = try await appServerApprovedCall("cloud.machine.delete", args: .object(["machine": .string(machineID)]), confirm: { true })
        }
        // A list in flight was asked while this machine still existed.
        listGeneration += 1
        creations.machineRemoved(machineID)
        if let session = machines.session(machineID) { session.retainForDeleteTransition() }; changes.began { [weak self] in _ = await self?.refresh() }
        logger.info("deleted machine \(machineID, privacy: .public)")
    }

    func pauseMachine(_ machineID: String) async throws {
        try await changes.run(.pausing, machineID: machineID, of: { machines.session(machineID) },
                              onRollback: { [weak self] id in self?.machines.session(machineID)?.mutationFailed(id) }) {
            try await CloudMachinePower.run("cloud.machine.pause", machine: machineID, ops: appOps); machines.session(machineID)?.suspend(pausing: true)
        }
        changes.began(machineID: machineID) { [weak self] in _ = await self?.refresh() }; if !changes.isPushed(machineID) { await refresh() }; logger.info("paused machine \(machineID, privacy: .public)")
    }

    func resumeMachine(_ machineID: String, origin: AppsRunRequest.Origin = .user) async throws {
        try await changes.run(.starting, machineID: machineID, origin: origin, of: { machines.session(machineID) },
                              onRollback: { [weak self] id in self?.machines.session(machineID)?.mutationFailed(id) }) {
            try await CloudMachinePower.run("cloud.machine.start", machine: machineID, origin: origin, ops: appOps)
        }
        changes.began(machineID: machineID) { [weak self] in _ = await self?.refresh() }; if !changes.isPushed(machineID) { await refresh() }; logger.info("\(origin == .script ? "passively resumed" : "resumed", privacy: .public) machine \(machineID, privacy: .public)")
    }

    /// The machine's idle auto-pause (`cloud.machine.idle_policy.set`): minutes
    /// of idle before cmux Cloud pauses it; 0 is Off.
    func setIdlePause(_ machineID: String, minutes: Int) async throws {
        _ = try await appOps("cloud.machine.idle_policy.set", .object([
            "machine": .string(machineID), "idle_seconds": .number(Double(minutes) * 60),
        ]), UUID().uuidString, .user)
        machines.session(machineID)?.machine.idlePauseMinutes = minutes
        logger.info("set idle pause \(machineID, privacy: .public) to \(minutes) min")
    }

    func renameMachine(_ machineID: String, to name: String) async throws {
        _ = try await appOps("cloud.machine.rename", .object([
            "machine": .string(machineID), "name": .string(name.isEmpty ? machineID : name),
        ]), UUID().uuidString, .user)
        machines.session(machineID)?.machine.displayName = name.isEmpty ? nil : name
    }

    /// Runs when a sign-out starts, while the account's tokens still work
    /// (the device hub signs this Mac out of its sessions at once).
    var willSignOut: [@MainActor () -> Void] = [{ AgentPaneTailCache.shared.clear() }]

    private(set) var isSigningOut = false

    func signOut() async {
        guard !isSigningOut else { return }
        isSigningOut = true
        defer { isSigningOut = false }
        signedOutCreation.cancel()
        // Start-session asks and runs end now, not after the link and install cleanup below.
        startSessionRuns.forgetAll()
        startSessionAsks.endAll()
        for hook in willSignOut { hook() }
        // No ensure starts from here until the session's final endLink (the
        // signed-out branch above, after auth.signOut).
        link.beginEnding()
        dropAllMachines()
        lastSeen.forget() // the next person on this Mac never sees this account's machines
        await link.endLink(final: false)
        // Revoke the install while the Stack session still exists.
        if let stackUser = auth.user?.id {
            let auth = auth
            await installIdentity.signOut(stackUser: stackUser, session: { try await auth.tokens().access })
            for share in await shareInstalls.ended(except: installIdentity) { await share.signOut(stackUser: stackUser, session: { try await auth.tokens().access }) }
        }
        do { try await clearPeerTails(LaunchIdentity.current().build, work) } catch { logger.error("clear peer tails on sign-out: \(String(describing: error), privacy: .public)") }
        // An ensure that slipped in during the revoke: stop that link too.
        await link.stopLink()
        await auth.signOut()
    }

    /// Starts this Mac's `cmux link` (``CloudLinkLifecycle/ensureLink()``).
    func ensureLink() async { await link.ensureLink() }

    /// ``CloudLinkLifecycle/ensureLinkReport()``, for the DEBUG socket method.
    func ensureLinkReport() async -> JSONValue { await link.ensureLinkReport() }

    /// Registers (or reuses) this Mac's install for the signed-in user and
    /// mints one token. A failure is logged: the relay mints again when it
    /// needs a token.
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

    /// A guest link's owner token from `api` (the daemon's room's, cmux#31372; nil: the build's default), registering that install first when
    /// sign-in did not (a DEV build on the local backend never calls the Cloud API). Nil signed out, switched, or with Cloud off or no team.
    func shareOwnerToken(api: URL?) async -> String? {
        guard let stackUser = await auth.restoredUserID(), !policyDisabled, auth.managedTeamID == nil || auth.teamID != nil else { return nil }
        let auth = auth, share = await shareInstalls.identity(for: api)
        do {
            try await share.signedIn(stackUser: stackUser, session: { try await auth.tokens().access })
            let token = try await share.installToken()
            return auth.user?.id == stackUser ? token : nil // an account switch meanwhile: not the old account's token
        } catch {
            logger.error("share owner token failed: \(String(describing: error), privacy: .public)")
            return nil
        }
    }
}
