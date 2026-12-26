import CmuxNextCompat
import CmuxNextWakeups
import Foundation
import Observation
import os

/// Pushes the config owner's effective privacy settings and new-chat permission mode to the local daemon. Socket replacement
/// and settings observation are the only wakeups, and the spaced resend of a push a stopping daemon refused.
@MainActor
public final class ChatSettingsPush {
    private let socket: String
    private var watcher: ConfigFileWatcher?
    private var connection: AgentActivityLineConnection?
    private var desired: ChatSettings?
    private var sent: ChatSettings?
    private var loggedUnsupported = false
    /// A stopping daemon refused the push in flight.
    private var refused = false
    private var resend: Task<Void, Never>?
    private var spacing = Backoff(initial: .milliseconds(250), maximum: .seconds(30))
    private let clock: any Clock<Duration>
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "chat-settings")

    init(socketPath: String, clock: any Clock<Duration> = ContinuousClock()) {
        socket = socketPath
        self.clock = clock
    }

    /// App-lifetime observation, started at composition after the initial settings load.
    /// The observation task keeps the push alive for the app's lifetime (tests pass their own socket).
    public static func start(settings: SettingsController, socketPath: String?, clock: any Clock<Duration> = ContinuousClock()) {
        guard let socketPath else { return }
        let push = ChatSettingsPush(socketPath: socketPath, clock: clock)
        push.watchSocket()
        Task { @MainActor in
            for await value in ObservationStream({ settings.chatSettings }) {
                push.update(value)
            }
        }
    }

    // cx-t7hu: not an isolated deinit; its runtime hop traps when released inside an action's task-local scope.
    // The connection cancels from any thread, so a release off main cleans up too. The watcher is
    // not stopped here: its own deinit cancels its sources, and stop() must not run on its queue.
    nonisolated deinit {
        connection?.cancel()
    }

    private func watchSocket() {
        watcher = ConfigFileWatcher(url: URL(fileURLWithPath: socket)) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.connection?.cancel()
                self.connection = nil
                self.sent = nil
                self.refused = false
                self.resend?.cancel()
                self.spacing.reset()
                self.send()
            }
        }
        watcher?.start()
    }

    private func update(_ value: ChatSettings) {
        guard value != desired else { return }
        desired = value
        // Serialize requests: a newer value waits for the in-flight reply, so it cannot be
        // overwritten by an older connection arriving later at the daemon.
        send()
    }

    private func send() {
        guard connection == nil, let desired, desired != sent,
              FileManager.default.fileExists(atPath: socket) else { return }
        let current = AgentActivityLineConnection(path: socket)
        connection = current
        // The answer and the close arrive in one main-actor drain, in that order.
        current.start(send: desired.request, decode: Self.answer, onDrain: { [weak self] drain in
            guard let self else { return }
            for answer in drain.values { self.received(answer, from: current, value: desired) }
            guard drain.closed, self.connection === current else { return }
            self.connection = nil
            let refused = self.refused
            self.refused = false
            if self.desired != desired {
                self.send()
            } else if refused {
                self.sendAgainLater()
            }
            // A restarted daemon replaces its socket. Its vnode event retries the latest
            // settings; a settings change also triggers a new attempt. A daemon that takes
            // the listener over keeps the socket file, so only `sendAgainLater` reaches it.
        })
    }

    /// The stopping daemon may still accept connections, so the attempts are spaced.
    private func sendAgainLater() {
        resend?.cancel()
        let pause = spacing
        _ = spacing.next() // the next refusal waits longer
        resend = Task { [weak self, clock] in
            var pause = pause
            do { try await pause.wait(owner: "chat-settings", clock: clock) } catch { return }
            self?.send()
        }
    }

    /// The answer to the push, read on the connection's queue; nil for every other line.
    private nonisolated static func answer(_ line: Data) -> JSONValue? {
        guard let message = try? JSONValue.parse(line), message["id"]?.doubleValue == 2 else { return nil }
        return message
    }

    private func received(_ message: JSONValue, from current: AgentActivityLineConnection, value: ChatSettings) {
        guard connection === current else { return }
        if message["error"]?["data"]?["reason"]?.stringValue == "daemon.restarting" {
            // It closes this connection as it stops.
            refused = true
            return
        }
        let unsupported = message["error"]?["code"]?.doubleValue == -32601
        if unsupported, !loggedUnsupported {
            logger.debug("The local daemon does not support chat settings yet")
            loggedUnsupported = true
        }
        let applied = message["result"]?["applied"]?.boolValue == true
        current.cancel()
        connection = nil
        // Treat an old daemon's refusal as settled; do not spin or surface an alert.
        if applied || unsupported {
            sent = value
            spacing.reset()
        }
        if desired != value { send() }
    }
}
