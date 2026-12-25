import CmuxNextCompat
import CmuxNextDaemon
import Foundation
import os

extension ChiefConversationOwner {
    /// The update decision uses the path and commit that identify reported.
    /// Only from a bundled binary (an external CMUX_NEXT_TUI_BIN
    /// would start as itself again), and only for an owner whose binary is no live build's own:
    ///
    /// - its file is gone (the app it ran from was deleted or moved away), or
    /// - it is this app's own bundled binary's path and the owner runs another build: an update
    ///   wrote this build over the file the owner was started from.
    ///
    /// An owner run by another install's binary that still exists is never handed off: that
    /// build may still run and share this home (NIGHTLY's, or `CMUX_NEXT_CHIEF_HOME`), and each
    /// launch would restart the other's owner in turn. An owner that does not say its path (from
    /// before `daemon-build-v1`) is kept. `bundledCommit` is read only when the paths match.
    nonisolated static func handsOffForUpdate(binaryIsBundled: Bool, ownerPath: String?, ownerCommit: String?,
                                              bundledPath: String, bundledCommit: () async -> String?,
                                              fileExists: (String) -> Bool) async -> Bool {
        guard binaryIsBundled, let ownerPath else { return false }
        guard fileExists(ownerPath) else { return true }
        let resolved = { (path: String) in URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }
        guard resolved(ownerPath) == resolved(bundledPath), let ownerCommit,
              let bundled = await bundledCommit() else { return false }
        return ownerCommit != bundled
    }

    /// ``handsOffForUpdate(binaryIsBundled:ownerPath:ownerCommit:bundledPath:bundledCommit:fileExists:)``
    /// for the owner `identity`, read off the main actor (file checks, the bundled `--version`).
    @concurrent nonisolated static func ownerReplaced(identity: DaemonIdentity, launcher: DaemonLauncher) async -> Bool {
        await handsOffForUpdate(binaryIsBundled: launcher.configuration.binaryIsBundled, ownerPath: identity.cliPath,
                                ownerCommit: identity.buildCommit, bundledPath: launcher.configuration.binary.path,
                                bundledCommit: { try? await launcher.bundledBuildCommit() },
                                fileExists: { FileManager.checked.fileExists(atPath: $0) })
    }

    /// After an update replaced the binary the Chief owner runs from: hand it off once, while it
    /// is idle (`OwnerIdleProbe`: no Chief turn, no other app, page or `cmux chief` chat), so the
    /// next `ensure` starts this build's owner on the same home and state. The handoff keeps its
    /// conversations on disk, as every owner handoff does; a busy owner keeps running until the
    /// returned restart, fed the owner's events, finds it idle. Nil when no handoff is needed.
    static func restartIfReplaced(launcher: DaemonLauncher, connection: DaemonConnection,
                                  identity: DaemonIdentity, logger: Logger,
                                  loginProbe: @escaping @Sendable (Int32) -> Bool = DaemonLoginSession.outlived(pid:)) async -> IdleOwnerRestart? {
        let login = DaemonLoginHandoff(launcher, probe: loginProbe)
        let oldLogin = login.needed(identity)
        if !oldLogin {
            guard await ownerReplaced(identity: identity, launcher: launcher) else { return nil }
        }
        let pid = identity.pid
        let restart = IdleOwnerRestart(revalidating: OwnerIdleProbe(connection)) {
            guard let current = await connection.identity, current.pid == pid,
                  current.generation == identity.generation, current.session == identity.session else { return .refused }
            if oldLogin {
                let outcome = await login.run(identity, on: connection, requireIdle: true)
                if outcome == .refused {
                    logger.error("Chief's earlier login refused the terminal handoff. Finish its work and reopen cmux.")
                }
                return outcome
            }
            return await launcher.handOffForUpdate(identity: identity, using: connection) ? .started : .refused
        }
        if await restart.attempt() == .waiting {
            logger.info("chief owner \(pid) is busy and will hand off once idle")
        }
        return restart
    }
}
