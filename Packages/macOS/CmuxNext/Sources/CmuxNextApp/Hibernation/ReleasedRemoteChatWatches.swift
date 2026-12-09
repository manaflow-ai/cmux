import CmuxNextAgentPane
import Foundation
import os

/// The turn state and names of a hidden chat of another machine whose page was let go.
///
/// A chat of this Mac has its facts from this Mac's acpmux watch, page or not. A chat of another
/// machine has them only over its page's remote wire (``RemoteAcpmuxWire``, which notes each summary in
/// `AgentTurnStateStore.noteRemote`, cmux#55668, cmux#66240): its sidebar spinner, needs-input mark and
/// title follow the chat only while a wire is attached, and the last wire to detach clears its state.
/// So a released remote chat keeps a wire with no page: the route its page would take, attached as the
/// page's first `_acpmux/watch` (the newest transcript record and the chat's summary, then each change
/// pushed), its frames to the page dropped. It costs one daemon attachment, not a renderer.
///
/// The watch ends when the tab's page is built again (that page's own wire takes over) or the tab goes
/// (``reconcile(keeping:)``). A dropped link clears the state as a page's does, and the watch attaches
/// again after a growing wait (``retryDelay``), as a page reconnects.
@MainActor
final class ReleasedRemoteChatWatches {
    /// The route a page of tab `key` would take now; nil when there is none (the tab went, the chat has
    /// no session there, or its machine serves no attach). Injected by the App; tests set their own.
    var route: @MainActor (_ key: String) async -> AgentPaneRemoteRoute? = { _ in nil }
    /// The wait before attach `attempt` (1 after the first drop); tests shorten it.
    var retryDelay: (_ attempt: Int) -> Duration = { attempt in .seconds(min(300, 5 << min(attempt - 1, 6))) }

    private final class Watch {
        var wire: (any AcpmuxPaneWire)?
        var attempt = 0
        var task: Task<Void, Never>?
    }

    private var watches: [String: Watch] = [:]
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "app.hibernation")

    /// The tabs watched now (tests, the perf doctor's counts).
    var watched: Set<String> { Set(watches.keys) }

    /// Watches released remote chat `key`; a watch of it already running stays.
    func start(_ key: String) {
        guard watches[key] == nil else { return }
        let watch = Watch()
        watches[key] = watch
        attach(key, watch)
    }

    /// Ends the watch of tab `key`, if any (its wire detaches and clears what it noted).
    func stop(_ key: String) {
        guard let watch = watches.removeValue(forKey: key) else { return }
        watch.task?.cancel()
        watch.wire?.cancel(code: 1000, reason: "page shown")
    }

    /// Ends every watch `keeping` says no longer has a released page (its page was built again, or the tab went).
    func reconcile(keeping: (String) -> Bool) {
        for key in watches.keys where !keeping(key) { stop(key) }
    }

    private func attach(_ key: String, _ watch: Watch) {
        let delay = watch.attempt == 0 ? nil : retryDelay(watch.attempt)
        // task-owner: one attach of this watch at a time; ``stop(_:)`` cancels it
        watch.task = Task { [weak self, weak watch] in
            if let delay { try? await Task.sleep(for: delay) }
            guard let self, let watch, !Task.isCancelled, self.watches[key] === watch else { return }
            guard let route = await self.route(key) else {
                // No route now (the machine is down or the tab went): try again later while the watch stands.
                return self.retry(key, watch)
            }
            guard !Task.isCancelled, self.watches[key] === watch else { return }
            let wire = route.makeWire()
            watch.wire = wire
            do {
                try await wire.open(onFrame: { _ in }, onClose: { [weak self, weak watch] _, reason in
                    Task { @MainActor in
                        guard let self, let watch, self.watches[key] === watch else { return }
                        self.logger.info("released remote chat watch \(key, privacy: .public) ended reason=\(reason, privacy: .public)")
                        watch.wire = nil
                        self.retry(key, watch)
                    }
                })
            } catch {
                watch.wire = nil
                return self.retry(key, watch)
            }
            guard !Task.isCancelled, self.watches[key] === watch else { return wire.cancel(code: 1000, reason: "page shown") }
            wire.send(Self.watchFrame) { _ in }
            watch.attempt = 0
        }
    }

    private func retry(_ key: String, _ watch: Watch) {
        guard watches[key] === watch else { return }
        watch.attempt += 1
        attach(key, watch)
    }

    /// The page's first read of its chat: the wire attaches its session and notes its summary.
    static let watchFrame = #"{"jsonrpc":"2.0","id":1,"method":"_acpmux/watch","params":{}}"#
}
