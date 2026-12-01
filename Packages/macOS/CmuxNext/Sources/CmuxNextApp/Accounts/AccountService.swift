import AppKit
import CmuxNextAccount
import CmuxNextCompat
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextWakeups
import Foundation
import Observation
import os

/// The cmux account on this Mac: sign-in and teams (``CloudAuth``), the backend configuration, and this
/// Mac's install identity (registered at sign-in, revoked at sign-out). It owns no machines: Cloud
/// machines are gone from this app, so nothing here lists, starts or links one.
@Observable
final class AccountService {
    let configuration: CloudConfiguration
    let auth: CloudAuth
    /// This Mac's install principal: install tokens for the GitHub App lease and the feed.
    @ObservationIgnored let installIdentity: MacInstallIdentity
    @ObservationIgnored let installIDs: CloudInstallIDs
    /// The installs guest links' owner tokens come from, one per API the daemon's share room names (``shareOwnerToken(api:)``):
    /// ``installIdentity`` for its own, the others registered at their first share and revoked with it.
    @ObservationIgnored let shareInstalls: ShareInstalls
    @ObservationIgnored let paths: CloudPaths
    @ObservationIgnored private let work: BackgroundWork
    @ObservationIgnored private var observers: [Task<Void, Never>] = []
    @ObservationIgnored private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.account")
    /// Hooks run before a sign-out revokes the install (the App clears what belongs to the account).
    @ObservationIgnored var willSignOut: [@MainActor () -> Void] = []
    private(set) var isSigningOut = false
    /// Set while an administrator turned the account's online features off (`DisabledFeatures`).
    private(set) var policyDisabled = false

    /// - Parameters:
    ///   - work: The app's blocking-work lanes: the install id is read on its files lane (``CloudDeviceID``).
    ///   - daemonLink: The local daemon's API link the install calls go through, when connected.
    init(work: BackgroundWork, loginKeychain: LoginKeychain, isDebugBuild: Bool, authCaptureFixture: Bool = false,
         configuration selectedConfiguration: CloudConfiguration? = nil, daemonLink: CloudAPIDaemonLink? = nil) {
        self.work = work
        let configuration = selectedConfiguration ?? .unavailable
        self.configuration = configuration
        let auth = CloudAuth(configuration: configuration, captureFixture: authCaptureFixture,
                             consentSession: SessionConsentClient.consentSession(configuration))
        self.auth = auth
        let basePaths = CloudPaths.standard(bundleID: configuration.bundleID)
        let paths = configuration.runtimeSelection?.storageNamespace
            .map { CloudPaths(root: basePaths.root.appendingPathComponent($0, isDirectory: true)) } ?? basePaths
        self.paths = paths
        installIDs = CloudInstallIDs(machine: basePaths, backend: paths, work: work)
        let clientVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let machineIO = auth.runningPersonCalls(on: CloudMachineIO(bundleResources: Bundle.main.resourceURL, cloudRoot: paths.root,
                                                                   work: work, daemonLink: daemonLink))
        let deviceName = MacName().linkDeviceName()
        let install = { @Sendable (api: URL, folder: String) in
            MacInstallIdentity(
                store: .forApp(directory: paths.root.appendingPathComponent(folder, isDirectory: true),
                               service: "\(configuration.bundleID ?? "cmux").install-key\(configuration.runtimeSelection?.storageNamespace.map { "." + $0 } ?? "").\(api.host ?? "unknown")",
                               team: CodeSigningTeam.current(), isDebugBuild: configuration.isDebugBuild, loginKeychain: loginKeychain),
                transport: InstallHTTPTransport(baseURL: api, buildSpace: configuration.buildSpace, machineIO: machineIO),
                deviceName: deviceName, clientVersion: clientVersion, buildSpace: configuration.buildSpace)
        }
        let ownerAPI = configuration.ownerAPIBaseURL(), shareAPI = configuration.shareAPIBaseURL()
        let identity = install(ownerAPI, "install")
        installIdentity = identity
        let shareDefault = shareAPI == ownerAPI ? identity : install(shareAPI, "install-share")
        shareInstalls = ShareInstalls(root: paths.root, given: [(ownerAPI, identity), (shareAPI, shareDefault)], fallback: shareDefault,
                                      accepts: { [configuration] in configuration.acceptsShareAPI($0) }, make: install)
    }

    var isSignedIn: Bool { auth.isSignedIn }

    /// Whether a request to the cmux service may go out: not turned off by the organization, the
    /// managed team present, not a local-only backend.
    var mayCallCloud: Bool {
        if configuration.apiBaseURL.isFileURL { return false }
        if policyDisabled { return false }
        if auth.managedTeamID != nil, auth.teamID == nil { return false }
        return true
    }

    /// Starts sign-in restore and registers this Mac's install for each account that signs in.
    func start(localStore: DaemonStore) {
        guard !configuration.apiBaseURL.isFileURL else { return } // A failed bootstrap leaves the app local.
        installIDs.preload(localStore: localStore)
        auth.start()
        // task-owner: observers; cancelled in stop()
        observers.append(Task { [weak self] in
            guard let self else { return }
            await auth.awaitRestored()
            var last: String?
            for await user in ObservationStream({ self.auth.isSignedIn ? self.auth.user?.id : nil }) {
                if let user {
                    // Another account's share installs end first (its next share binds this one).
                    await self.shareInstalls.began(switched: last != nil && last != user, except: self.installIdentity)
                    last = user
                    await self.installSignedIn()
                } else {
                    await self.installIdentity.unbind()
                    for share in await self.shareInstalls.ended(except: self.installIdentity) { await share.unbind() }
                }
            }
        })
    }

    func applyPolicy(disabled: Bool) { policyDisabled = disabled }

    func stop() {
        for observer in observers { observer.cancel() }
        observers.removeAll()
    }

    /// Signs out: revokes this Mac's install while the session still exists, then ends the session.
    func signOut() async {
        guard !isSigningOut else { return }
        isSigningOut = true
        defer { isSigningOut = false }
        for hook in willSignOut { hook() }
        if let stackUser = auth.user?.id {
            let auth = auth
            await installIdentity.signOut(stackUser: stackUser, session: { try await auth.tokens().access })
            for share in await shareInstalls.ended(except: installIdentity) { await share.signOut(stackUser: stackUser, session: { try await auth.tokens().access }) }
        }
        await auth.signOut()
    }

    /// A fresh install token of the signed-in owner from `api` (the share room's API; nil: the build's default); nil signed out.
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

    /// This Mac's install id (the build's own) for a synchronous caller.
    func localDeviceID() throws -> String { try installIDs.machine.loadNow() }
    /// This Mac's install id, read off the main thread.
    func installID() async throws -> String { try await installIDs.machine.load() }

    /// Registers (or reuses) this Mac's install for the signed-in user and mints one token. A failure is
    /// logged: a caller mints again when it needs a token.
    private func installSignedIn() async {
        guard let stackUser = auth.user?.id, mayCallCloud else { return }
        let auth = auth
        do {
            try await installIdentity.signedIn(stackUser: stackUser, session: { try await auth.tokens().access })
        } catch {
            logger.error("install registration failed: \(String(describing: error), privacy: .public)")
        }
    }
}
