import AppKit
public import CmuxNextCompat
import CmuxNextWakeups
import CmuxRemoteLayerWire
import Foundation

extension RemoteLayerPanes {
    /// Called after the control socket and daemon handover are installed.
    public func controlReady(presence: AppPresence) {
        guard !lifecycle.started else { return }
        lifecycle.start(self, presence: presence)
        // task-owner: one scan of the person's list at launch, cancelled logically by shutdown.
        Task { [weak self] in
            guard let self else { return }
            for entry in await approvals.all() where !shuttingDown { _ = await startBackground(entry) }
        }
    }

    func startBackground(_ entry: RemoteLayerAddedHelper) async -> Bool {
        let check = await check(path: entry.path)
        guard !shuttingDown, check.sealed == true, case .added(let current)? = check.verdict,
              current.id == entry.id, current.openAtLaunch ?? check.background else { return false }
        let runtime = await runtime(for: .launch(path: entry.path, arguments: []))
        guard !shuttingDown else { return false }
        runtime.helperID = current.id
        do {
            try await runtime.startInBackground()
            return true
        } catch { return false }
    }

    /// The signed helper identity unifies its bundle, executable, aliases and copies.
    /// A changed build stays isolated until approved, even if an older copy is running.
    @concurrent nonisolated func identity(_ source: RemoteLayerHelperSource) async -> String {
        switch source {
        case .launch(let path, _):
            let check = await check(path: path)
            if case .added(let entry)? = check.verdict, check.sealed == true { return "added:" + entry.id }
            return "launch:" + RemoteLayerOwnCode.resolved(RemoteLayerHelperLauncher.executable(for: path) ?? path)
        case .attach(let socket): return "attach:" + RemoteLayerOwnCode.resolved(socket)
        }
    }

    func runtime(for source: RemoteLayerHelperSource) async -> RemoteLayerHelperRuntime {
        let key = await identity(source)
        if let existing = runtimes[key], existing.generation == 0 || existing.isRunning || existing.startTask != nil || existing.supervising {
            return existing
        }
        let launcher = RemoteLayerHelperLauncher(running: helpers, approvals: approvals, ownCode: ownCode, sourcePolicy: sourcePolicy)
        let runtime = RemoteLayerHelperRuntime(source: source, launcher: launcher)
        runtime.owner = self
        runtime.storage = storage
        runtime.quitting = shuttingDown
        lifecycle.configure(runtime)
        runtime.onSurfaceRequest = { [weak self, weak runtime] request in
            guard let self, let runtime, !shuttingDown else { return }
            requesting = (runtime, request)
            defer { requesting = nil }
            switch runtime.source {
            case .launch(let path, _): onSurfaceRequest?(.launch(path: path, arguments: request.args))
            case .attach: onSurfaceRequest?(runtime.source)
            }
        }
        runtime.onAccessRequest = { [weak self, weak runtime] request in
            guard let self, let runtime else { return }
            accessRequested(request, runtime: runtime)
        }
        runtime.onStanding = { [weak self, weak runtime] standing, facts in
            guard let self, let runtime else { return }
            for sibling in sessions.values where sibling.runtime === runtime {
                sibling.access.set(standing, facts: facts)
            }
        }
        runtimes[key] = runtime
        return runtime
    }

    func notifyHelpers(_ lifecycle: RemoteLayerMessage.Lifecycle) {
        for runtime in runtimes.values { runtime.notify(lifecycle) }
    }

    /// One shared deadline, including helpers with no surfaces.
    public func prepareForQuit() async {
        guard !shuttingDown else { return }
        shuttingDown = true
        let running = runtimes.values.filter(\.isRunning)
        for runtime in runtimes.values {
            runtime.quitting = true
            runtime.retry.cancel()
            runtime.notify(.init(event: .willQuit))
        }
        guard !running.isEmpty else { return }
        let grace = DemandTimer(owner: "remote-layer.will-quit")
        await withCheckedContinuation { continuation in
            grace.schedule(after: .seconds(2)) { [grace] in
                _ = grace
                continuation.resume()
            }
        }
        for runtime in running { runtime.stop() }
    }
}
