import CmuxNextDaemon
import os

/// Run the login check before the build check. Only an accepted stop lets
/// the launch loop discard its connection and wait for a replacement.
nonisolated enum LocalOwnerHandoff {
    static func check(_ launcher: DaemonLauncher, bundledBuild: Task<DaemonBuildStamp?, Never>,
                      service: DaemonService, logger: Logger)
        -> @Sendable (DaemonConnection, DaemonIdentity) async -> Bool {
        weak let weakSelf = service
        let login = DaemonLoginHandoff(launcher)
        return { connection, identity in
            if login.needed(identity) {
                let accepted = await login.run(identity, on: connection) == .started
                if !accepted {
                    await weakSelf?.noteLoginHandoffFailure(identity.generation)
                    logger.error("The terminal server refused the login handoff. Keeping its terminals connected.")
                }
                return accepted
            }
            let bundled = await bundledBuild.value
            var decision = DaemonService.launchVersionCheck(identity: identity, bundled: bundled)
            if case .restart = decision {
                decision = await launcher.handOffIfStale(identity: identity, using: connection, bundled: bundled,
                                                         onHandoffEnd: { handedOff in
                    if !handedOff { await weakSelf?.noteReplacementFailed(identity.generation) }
                })
            }
            // Set before the app attaches, so the attach's handshake never offers a Restart.
            if case .handOffAfterPremigrate = decision {
                await weakSelf?.noteReplacing(identity.generation)
            }
            guard case .restart(let running, let target) = decision else {
                if case .keep(let reason) = decision, reason != "same build" {
                    logger.notice("daemon \(identity.pid) kept: \(reason, privacy: .public)")
                }
                return false
            }
            DaemonService.launchMark("daemon_version_handoff")
            logger.info("daemon handoff \(running, privacy: .public) -> \(target, privacy: .public)")
            return true
        }
    }
}
