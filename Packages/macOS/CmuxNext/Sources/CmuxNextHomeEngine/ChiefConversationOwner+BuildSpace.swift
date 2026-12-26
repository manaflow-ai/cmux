import CmuxNextCompat
import CmuxNextDaemon
import Foundation
import os

extension ChiefConversationOwner {
    typealias RestartProbe = @MainActor () async -> IdleOwnerRestart.Outcome

    nonisolated static func sameProcess(_ a: DaemonIdentity, _ b: DaemonIdentity) -> Bool {
        a.pid == b.pid && a.generation == b.generation
    }

    /// Repeated handshakes from one process need no disk read. A new owner may
    /// have started outside the app, with no build settings or install key.
    static func monitorRestarts(home: ChiefHome, initial: DaemonIdentity, restart: RestartProbe?,
                                wakes: AsyncStream<DaemonIdentity>,
                                check: @MainActor (DaemonIdentity) async -> RestartProbe?) async {
        var observed = initial
        var pending = restart
        for await wake in wakes {
            guard !Task.isCancelled else { return }
            if !sameProcess(observed, wake) {
                observed = wake
                pending = nil
                if mayRestartForInstallKey(home: home) {
                    pending = await check(observed)
                }
            } else if let waiting = pending, await waiting() != .waiting {
                // The last busy client can leave during a disconnect.
                // A new handshake also retries a pending idle check.
                pending = nil
            }
        }
    }

    /// The cloud build space the Chief owner was started with (`CMUX_BUILD_SPACE`, "" for nightly and stable), kept
    /// beside its state: `tui/build-space`. The owner's process environment is its own, so this file is how a later
    /// launch of the same build learns which space a running owner calls the cloud in.
    nonisolated static func buildSpaceRecord(home: ChiefHome) -> URL {
        home.daemonStateDirectory.appendingPathComponent("build-space", isDirectory: false)
    }

    /// The Debug Settings file selected by the app for a private owner. Only
    /// its location matters here. The owner reads the current value live.
    nonisolated static func debugFileRecord(home: ChiefHome) -> URL {
        home.daemonStateDirectory.appendingPathComponent("chief-debug-file", isDirectory: false)
    }

    /// This launch's space from the environment the owner is started with ("" for none).
    nonisolated static func buildSpace(of environment: [String: String]) -> String {
        environment[DaemonLauncher.buildSpaceKey] ?? ""
    }

    /// Bind the selected file to the actual owner. A CLI-launched replacement
    /// can have the same home and build, even a reused pid, but a different generation.
    nonisolated static func debugBinding(pid: Int32, generation: DaemonGeneration, file: URL?) -> String {
        guard let file else { return "" }
        return "\(pid):\(generation.rawValue)\n\(file.path)"
    }

    /// Called after a confirmed spawn, never from the environment provider.
    @concurrent nonisolated static func recordBuildSpace(home: ChiefHome, environment: [String: String],
                                                         pid: Int32, generation: DaemonGeneration,
                                                         debugTunablesFile: URL? = nil) async {
        let record = buildSpaceRecord(home: home)
        try? FileManager.checked.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(buildSpace(of: environment).utf8).blockingWrite(to: record, options: .atomic)
        guard mayRestartForInstallKey(home: home) else { return }
        let binding = debugBinding(pid: pid, generation: generation, file: debugTunablesFile)
        try? Data(binding.utf8).blockingWrite(to: debugFileRecord(home: home), options: .atomic)
    }

    /// Whether the running owner calls the cloud in another space than this launch's: its record says another
    /// space, or it has none (an owner an older build started, before the space was passed) while this launch has
    /// one. Only for a home that is this build's alone (``mayRestartForInstallKey(home:)``): NIGHTLY's shared home
    /// holds no dev space, and an owner shared on purpose (`CMUX_NEXT_CHIEF_HOME`) is never restarted from here.
    @concurrent nonisolated static func ownerInOtherSpace(home: ChiefHome, environment: [String: String],
                                                           pid: Int32, generation: DaemonGeneration,
                                                           debugTunablesFile: URL? = nil) async -> Bool {
        guard mayRestartForInstallKey(home: home) else { return false }
        let expected = buildSpace(of: environment)
        let recorded = (try? Data(blockingContentsOf: buildSpaceRecord(home: home))).flatMap { String(data: $0, encoding: .utf8) }
        if (recorded ?? "") != expected { return true }
        guard let data = try? Data(blockingContentsOf: debugFileRecord(home: home)) else {
            return debugTunablesFile != nil
        }
        let expectedFile = debugBinding(pid: pid, generation: generation, file: debugTunablesFile)
        return data != Data(expectedFile.utf8)
    }

    /// A dev build's Chief owner must call the cloud in this build's space only (AGENTS.md "Dev builds are
    /// separate"). When the running owner works in another space (an older build of this tag started it without
    /// `CMUX_BUILD_SPACE`), hand it off once, while it is idle (`OwnerIdleProbe`), so the next `ensure` starts it
    /// with this build's space. Its conversations stay on disk, as in every owner handoff. Nil when no handoff is
    /// needed. A different Debug Settings file needs the same idle handoff.
    static func restartIfOtherSpace(home: ChiefHome, environment: [String: String], debugTunablesFile: URL?,
                                    launcher: DaemonLauncher, connection: DaemonConnection, identity: DaemonIdentity,
                                    logger: Logger) async -> IdleOwnerRestart? {
        guard await ownerInOtherSpace(home: home, environment: environment, pid: identity.pid, generation: identity.generation,
                                      debugTunablesFile: debugTunablesFile) else { return nil }
        let restart = IdleOwnerRestart(probe: OwnerIdleProbe(connection)) {
            guard !Task.isCancelled, let current = await connection.identity,
                  Self.sameProcess(current, identity) else { return false }
            let started = await launcher.handOffForBuildSpace(identity: identity, using: connection)
            logger.info("chief owner \(identity.pid) has different build settings, restart: \(started ? "started" : "refused", privacy: .public)")
            return started
        }
        if await restart.attempt() == .waiting {
            logger.info("chief owner \(identity.pid) has different build settings and is busy, it restarts once it is idle")
        }
        return restart
    }
}
