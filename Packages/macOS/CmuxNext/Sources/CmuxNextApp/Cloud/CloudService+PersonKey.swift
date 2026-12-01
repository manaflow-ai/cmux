import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextRemote
import Foundation

/// cx-0q7o slices 2d (cx-psxg) and 2e (cx-kvmz): remote approvals for a Cloud machine. The app
/// restarts the machine's acpmux with a new person key of its own through the Cloud service, then
/// checks over a fresh nonce of its own that the new daemon run holds that key (`person-holds`).
/// Only then does the pane sign relayed allows for that run. The key goes only into that one
/// request's body stream (never argv, env, a file, a log or a retry); the Cloud service gives it
/// to the machine only as the stdin of `acp daemon start --person-key-fd 0` and keeps no copy
/// (#13742 D16 update 4: the service and the VM provider are trusted for key delivery).
///
/// Two routes, one verifier: a machine on the `/api/vm` link uses the web Cloud service
/// (`/api/vm/{id}/acpmux/...`); a machine on the Cloud app server link uses the cmux-next API
/// Worker directly with the person's session (`/v1/cloud/machines/{machine}/acpmux/...`), never
/// `apps-run`, the local daemon or a Cloud op.
extension CloudService {
    /// The keyed start and the person_holds check of one route.
    struct ApprovalsRoute {
        let keyedStart: (_ machine: String, _ keyLineLength: Int, _ writeKey: (OutputStream) -> Bool) async throws -> String
        let personHolds: (_ machine: String, _ nonce: String) async throws -> (instance: String, proof: String)
        let failure: (CloudAPIError) -> AgentPaneRemoteApprovals.Failure
    }

    /// Restarts `session`'s acpmux with a new key; nil on success, else what failed.
    func restartWithApprovals(_ session: CloudMachineSession) async -> AgentPaneRemoteApprovals.Failure? {
        guard auth.isSignedIn, !session.isPermanentlyDisconnected else { return .notSingleOwner }
        return await restartWithApprovals(machine: session.machineID, route: workerApprovalsRoute(),
                                          stillCurrent: approvalScopeFence(session: session))
    }
    /// A machine with no session yet (a warm spare): fenced by the account and its teardown epoch.
    func restartWithApprovals(machine: String) async -> AgentPaneRemoteApprovals.Failure? {
        guard auth.isSignedIn else { return .notSingleOwner }
        return await restartWithApprovals(machine: machine, route: workerApprovalsRoute(), stillCurrent: approvalScopeFence(session: nil))
    }

    /// True while the account, its teardown epoch and (when given) the session that started a keyed
    /// start are all still the current ones. Keyed start and person_holds both await the provider: a
    /// sign-out, team switch, policy change or removed session may happen while either is in flight.
    private func approvalScopeFence(session: CloudMachineSession?) -> () -> Bool {
        let startedAccount = account
        let startedEpoch = approvalScopeEpoch
        let hadSession = session != nil
        return { [weak self, weak session] in
            guard let self else { return false }
            if hadSession { guard let session, !session.isPermanentlyDisconnected else { return false } }
            return self.auth.isSignedIn && self.account == startedAccount && self.approvalScopeEpoch == startedEpoch
        }
    }

    /// Prepares a Cloud machine's acpmux for a new chat when the remote daemon has said that a
    /// keyed restart is safe, or when an older daemon's status shows it is idle. The shared
    /// preparation actor serializes starts per machine; a busy or failed machine quietly falls
    /// back to the unkeyed chat start so the user's Allow flow can show its normal restart notice; `proceed` and cancellation are checked right before the restart.
    func restartWithApprovalsIfIdle(_ session: CloudMachineSession, _ preparation: AgentPaneRemoteApprovals.Preparation, proceed: @escaping @MainActor @Sendable () -> Bool = { true }) async -> Bool {
        if spareReadiness.isKeyed(session.machineID, scope: account, instance: AcpmuxRemotePersonKeys.shared.instance(machine: session.machineID)) { return true } // keyed ahead in this app run (a warm spare, CloudSpareReadiness): no status read, no restart
        return await RemoteApprovalPreparations.shared.prepare(machine: session.machineID, daemonSaidSafe: preparation == .daemonSaidSafe,
                                                        held: AcpmuxRemotePersonKeys.shared.instance(machine: session.machineID) != nil, joinBudget: RemoteApprovalPreparations.startWait,
                                                        idle: { [machineAPI] in await RemoteApprovalPreparations.bounded(RemoteApprovalPreparations.startWait) { await RemoteAgentDaemonStatus.read(cloudMachine: session.machineID, api: machineAPI)?.idleForKeyedRestart } == true },
                                                        restart: { [self] in guard !Task.isCancelled, await proceed() else { return false }; return await restartWithApprovals(session) == nil })
    }

    /// The shared verifier: new key, keyed start, a fresh nonce, the proof checked against the key, bind.
    /// The final binding is guarded by the account/session that started this request.
    func restartWithApprovals(machine: String, route: ApprovalsRoute,
                              stillCurrent: @escaping () -> Bool) async -> AgentPaneRemoteApprovals.Failure? {
        AcpmuxRemotePersonKeys.shared.drop(machine: machine)
        guard let key = AcpmuxSecretKey() else { return .noRandomness }
        do {
            let instance = try await route.keyedStart(machine, AcpmuxSecretKey.lineLength) { key.writeLine(to: $0) }
            guard let nonce = AcpmuxSecretKey.newNonce() else { return .noRandomness }
            // The answer only a run that holds this key can give; the service relays it and
            // cannot make it.
            let held = try await route.personHolds(machine, nonce)
            guard held.instance == instance, key.holds(proof: held.proof, instance: instance, nonce: nonce) else {
                return .keyNotHeld
            }
            guard Self.bindVerifiedApprovalKey(machine: machine, instance: instance, key: key,
                                               stillCurrent: stillCurrent) else { return .notSingleOwner }
            logger.info("remote approvals on for Cloud machine \(machine, privacy: .public)")
            return nil
        } catch let error as CloudAPIError {
            return route.failure(error)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Keeping the last account check and the bind in one actor turn prevents an awaited
    /// owner check from reintroducing a signer that account teardown already revoked.
    @discardableResult
    static func bindVerifiedApprovalKey(machine: String, instance: String, key: AcpmuxSecretKey,
                                        stillCurrent: () -> Bool) -> Bool {
        guard stillCurrent() else { return false }
        AcpmuxRemotePersonKeys.shared.bind(machine: machine, instance: instance, key: key)
        return true
    }

    /// The API Worker with the person's Stack session; the team is the install token's team claim
    /// (the team whose CloudDO holds the app server's machines).
    private func workerApprovalsRoute() -> ApprovalsRoute {
        let auth = auth, identity = installIdentity
        let owner = CloudOwnerAPIClient(
            baseURL: FeedService.apiBaseURL(auth: auth),
            accessToken: { try await auth.tokens().access },
            teamID: { (try? await identity.installToken()).flatMap(MacInstallIdentity.team(ofToken:)) }, buildSpace: auth.configuration.buildSpace, machineIO: auth.machineIO
        )
        return ApprovalsRoute(
            keyedStart: { machine, length, write in try await owner.acpmuxKeyedStart(machine, keyLineLength: length, writeKey: write) },
            personHolds: { machine, nonce in try await owner.acpmuxPersonHolds(machine, nonce: nonce) },
            failure: Self.workerApprovalsFailure
        )
    }

    /// The pane's reason for a refused or failed keyed start (the API Worker's codes, backend cloud-acpmux.ts).
    nonisolated static func workerApprovalsFailure(_ error: CloudAPIError) -> AgentPaneRemoteApprovals.Failure {
        guard case let .http(_, code, _, _, _) = error else { return .failed(CloudStrings.apiErrorText(error)) }
        switch code {
        case "cloud.acpmux.unsupported": return .daemonTooOld
        case "cloud.machine.not_running": return .machineNotRunning
        case "cloud.acpmux.not_single_owner", "cloud.acpmux.team_vm": return .notSingleOwner
        case "cloud.acpmux.start_failed": return .daemonTookNoKey(nil)
        case "cloud.acpmux.holds_failed": return .keyNotHeld
        default: return .failed(CloudStrings.apiErrorText(error))
        }
    }
}
