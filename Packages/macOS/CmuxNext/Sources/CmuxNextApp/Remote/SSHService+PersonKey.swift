import CmuxNextAgentPane
import CmuxNextRemote
import Foundation

/// cx-0q7o slice 2c (D2, D3): remote approvals for an SSH machine (and a paired server on the
/// `ssh` route). The app restarts the machine's acpmux with a new person key of its own, over its
/// own ssh exec, and then checks over a fresh nonce that the new daemon run holds that key
/// (`_acpmux/person_holds`). Only then does the pane sign relayed allows for that run. The key
/// goes only to the stdin of `acp daemon start --person-key-fd 0` (never argv, env, a file or a
/// log); the remote cmux-tui session daemon never holds it.
extension SSHService {
    /// Restarts `session`'s acpmux with a new key; nil on success, else what failed. Without a click (`byPerson`), never on a Mac that runs the cmux app.
    func restartWithApprovals(_ session: SSHMachineSession, byPerson: Bool = false) async -> AgentPaneRemoteApprovals.Failure? {
        let host = session.host, machine = session.machineID
        let environment = await Self.environment()
        guard let key = AcpmuxSecretKey() else { return .noRandomness }
        do {
            // A running daemon holds another key or none: hand its agents off and stop it first, as an update restart (they and pending retries carry over; prompts get new nonces).
            let started = try await host.restartAgentDaemonKeyed(byPerson: byPerson, environment: environment) { descriptor in key.writeLine(to: descriptor) }
            AcpmuxRemotePersonKeys.shared.drop(machine: machine)
            guard let instance = started.instance else { return .daemonTookNoKey(started.error) }
            // The answer only a run that holds this key can give; whatever else answers on the
            // socket path cannot (a `person_prove` reply alone would prove nothing). A dropped ssh
            // call is asked once more, with a new nonce (cx-hd3rw): else the new run would hold a key
            // this app never bound.
            var proved = false
            for attempt in 1...2 where !proved {
                guard let nonce = AcpmuxSecretKey.newNonce() else { return .noRandomness }
                let (reply, error) = await host.personHolds(nonce: nonce, environment: environment)
                if Task.isCancelled { return .failed("cancelled") }
                // No answer at all: the call itself failed; ask again once.
                guard let reply else { if attempt == 2 { return .failed(error) }; continue }
                guard let proof = reply.proof, reply.instance == instance,
                      key.holds(proof: proof, instance: instance, nonce: nonce) else { return .keyNotHeld }
                proved = true
            }
            AcpmuxRemotePersonKeys.shared.bind(machine: machine, instance: instance, key: key)
            RemoteKeyedRuns().remember(instance, machine: machine)
            logger.info("remote approvals on for \(host.destination.description, privacy: .public)")
            return nil
        } catch {
            if error as? RemoteInstallError != .appRunsThere { AcpmuxRemotePersonKeys.shared.drop(machine: machine) } // else the run and its key stay
            return .failed(error.localizedDescription)
        }
    }

    /// cx-oa6ah: the keyed restart before a new chat starts on `session`, only when nothing on
    /// that machine's acpmux can be lost: none runs, or it is ready, keeps agent hosts across a
    /// restart, and runs no live agent and no proxied peer session. That machine's cmux-tui
    /// decides it (`.daemonSaidSafe`, cx-0w0jj); for an older cmux-tui the app reads the status
    /// itself (`.checkStatus`). With live agents (`.agentsRunning`) they are handed over, as after an
    /// install, unless the run holds another client's key. Anything else (an ssh error, a reply it
    /// cannot read) leaves the daemon as it is (fail closed). Its Allow then shows the restart notice,
    /// and only the person's click restarts it. One preparation per machine at a time. True once
    /// this app's key is bound to the daemon that will run the chat.
    func restartWithApprovalsIfIdle(_ session: SSHMachineSession, _ preparation: AgentPaneRemoteApprovals.Preparation) async -> Bool {
        logger.info("keyed restart before a chat on \(session.host.destination.description, privacy: .public): \(String(describing: preparation), privacy: .public)")
        switch preparation {
        case .daemonSaidSafe:
            return await RemoteApprovalPreparations.shared.run(machine: session.machineID, keepBusy: false) { [self] in
                await restartWithApprovals(session) == nil
            }
        case .agentsRunning:
            return await RemoteApprovalPreparations.shared.run(machine: session.machineID, keepBusy: true) { [self] in
                let status = await RemoteAgentDaemonStatus.read(session.host, environment: await Self.environment())
                guard status?.mayHandOffForNewChat(ownInstance: RemoteKeyedRuns().instance(machine: session.machineID)) == true else { return false }
                return await restartWithApprovals(session) == nil
            }
        case .checkStatus:
            if AcpmuxRemotePersonKeys.shared.instance(machine: session.machineID) != nil { return true }
            return await RemoteApprovalPreparations.shared.run(machine: session.machineID, keepBusy: true) { [self] in
                guard await idleAgentDaemon(session) else { return false }
                return await restartWithApprovals(session) == nil
            }
        }
    }

    /// cx-brq9m: after an install the keyed restart hands the acpmux over to the new binary when
    /// nothing is lost (``RemoteAgentDaemonStatus/handoffBlocker``); true when the new one runs.
    @discardableResult
    func handOffAgentDaemonAfterInstall(_ session: SSHMachineSession) async -> Bool {
        let name = session.host.destination.description
        guard let status = await RemoteAgentDaemonStatus.read(session.host, environment: await Self.environment()) else {
            logger.info("agent daemon on \(name, privacy: .public) left as it is after the install: status unreadable")
            return false
        }
        if !status.running { return true }
        if let blocker = status.handoffBlocker {
            logger.info("agent daemon on \(name, privacy: .public) left as it is after the install: \(blocker, privacy: .public)")
            return false
        }
        let handed = await RemoteApprovalPreparations.shared.run(machine: session.machineID, keepBusy: false) { [self] in
            await restartWithApprovals(session) == nil
        }
        logger.info("agent daemon on \(name, privacy: .public) handed over after the install: \(handed, privacy: .public)")
        return handed
    }

    /// cx-3r9mt: on connect, an older remote build gets this app's, daemons handed over; any other answer or a failure leaves the machine as it was.
    func updateIfOlder(_ session: SSHMachineSession) async {
        guard !policyDisabled, let binary, case .installed? = await session.link.probedReport(await Self.environment())?.binary,
              let commit = await BundledCmuxTUI.commit(binary: binary) else { return }
        let tried = session.machineID + "|" + commit
        guard autoUpdated.mayTry(tried), !installing.contains(session.machineID) else { return }
        let update = await automaticUpdate(session, binary: binary)
        if update != .unreadable { session.updateOffered = update == .offer }
        guard let identity = autoUpdated.identityToInstall(update, for: tried) else { return }
        do { try await install(session, automatic: identity) } catch {
            autoUpdated.retry(tried, after: .seconds(120))
            logger.error("automatic update of \(session.host.destination.description, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// cx-3r9mt: the update the machine may get by itself, with this app's own person key known.
    func automaticUpdate(_ session: SSHMachineSession, binary: URL) async -> RemoteAutomaticUpdate {
        let update = await session.host.automaticUpdate(binary: binary, ownInstance: AcpmuxRemotePersonKeys.shared.instance(machine: session.machineID), environment: await Self.environment())
        logger.info("update check for \(session.host.destination.description, privacy: .public): \(String(describing: update), privacy: .public)")
        return update
    }

    /// The same update for a machine whose older cmux-tui cannot start the link (it refuses a session another daemon
    /// there holds): the machine never connects, so ``updateIfOlder(_:)`` never runs. It has no connection to keep, so
    /// the install, or why there is none, shows. False: nothing to update, or it is left to the person.
    func updateToConnect(_ session: SSHMachineSession) async -> Bool {
        guard !policyDisabled, let binary, !installing.contains(session.machineID) else { return false }
        // task-owner: one update check, turned away while this one planned: the link redials and may connect by itself
        defer { if session.linkStatus == .connected { Task { await updateIfOlder(session) } } }
        switch await automaticUpdate(session, binary: binary) {
        case .none, .unreadable: return false
        case .leftToThatMac: return await session.link.refuseInstallToConnect(RemoteStrings.installFailure(RemoteInstallError.appRunsThere, at: session.host.remoteBinary))
        case .offer: session.updateOffered = true; return false
        case .install(let identity):
            // A failed install shows its own reason; one refused before it began shows none.
            do { return try await install(session, automatic: identity, toConnect: true) } catch {
                if case .installFailed = await session.link.status { return true } else { return false }
            }
        }
    }

    /// The fallback for a cmux-tui without `agent-session-start-keyed-reason-v1` (remove with
    /// `.checkStatus`; see ``restartWithApprovalsIfIdle``).
    private func idleAgentDaemon(_ session: SSHMachineSession) async -> Bool {
        await RemoteAgentDaemonStatus.read(session.host, environment: await Self.environment())?.idleForKeyedRestart == true
    }
}
