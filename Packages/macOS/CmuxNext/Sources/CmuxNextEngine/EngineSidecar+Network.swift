import Darwin
import os

nonisolated private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "engine-network")

/// Network access on the engine process (``EngineNetworkAccess`` owns the setting).
extension EngineSidecar {
    /// Stops the running engine and starts it again (a changed network access setting takes
    /// effect at launch). Returns the new run's endpoint.
    ///
    /// - Throws: ``EngineLaunchFailure``.
    public func restart() async throws -> EngineEndpoint {
        await stop()
        return try await start()
    }

    /// What the current run listens on beyond loopback: the port it was asked for (nil: loopback
    /// only) and its latest listener report, waiting for the first report of a run that has none
    /// yet (bounded by ``Limits/networkReportDeadline``). Starts the engine when it is not running.
    func networkListeners() async throws -> (requestedPort: UInt16?, listeners: EngineNetworkListeners?) {
        _ = try await start()
        guard let run else { return (nil, nil) }
        guard let port = run.networkListenPort else { return (nil, nil) }
        let first = await run.firstListeners.value
        let latest = self.run?.generation == run.generation ? (latestListeners ?? first) : nil
        return (port, latest)
    }

    /// Asks a run with network access to read this Mac's addresses again (SIGHUP to the engine
    /// only, never its group): after a network change, so a new Wi-Fi network or address is
    /// listened on without a restart. A loopback-only run has no SIGHUP handler, so it is never sent one.
    func refreshNetworkListeners() {
        guard let run, run.readyAt != nil, run.networkListenPort != nil else { return }
        _ = kill(run.pid, SIGHUP)
    }

    /// The port the current run (ready or starting) listens on beyond loopback; nil when it
    /// listens on loopback only or no engine runs.
    var runningNetworkListenPort: UInt16? { run?.networkListenPort }

    /// A managed policy refused an engine with network access (exit 77): turn the setting off, so
    /// the next start listens on loopback only and the page can load to show the setting. Revokes nothing.
    func networkAccessRefusedByPolicy() {
        var settings = EngineNetworkSettings.load(stateDirectory: stateDirectory)
        guard settings.enabled else { return }
        settings.enabled = false
        do {
            try settings.save(stateDirectory: stateDirectory)
            logger.error("managed policy refused network access; turned it off for the next start")
        } catch {
            logger.error("managed policy refused network access; could not turn it off: \(error.localizedDescription, privacy: .public)")
        }
    }

    func recordListeners(_ listeners: EngineNetworkListeners, generation: Int) {
        guard let run, run.generation == generation else { return }
        latestListeners = listeners
        run.firstListeners.resolve(listeners)
    }
}
