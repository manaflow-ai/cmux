import CmuxNextCompat
public import CmuxNextMobile
import Foundation
import os

/// The app's daemon on a cold launch, as the iPhone host starts on it and tells the phones (T16, the cold Mac app).
///
/// Before, hostd started only once the app's daemon connected: after a reboot or a login launch with no window,
/// cmux-tui restores its workspaces for seconds (minutes for a large session), and all that while this Mac was
/// offline to every phone, then its list missed the phone's 10 s deadline. Now hostd starts at once on the socket
/// the last launch used, a phone's `daemon` channel waits in hostd while the daemon starts (`daemon_ready.rs`),
/// and the phone shows "Starting cmux on <Mac>…" instead of offline. No window opens and nothing takes focus:
/// hostd is a child process the app already runs.
public nonisolated struct IPhoneHostDaemonColdStart: Equatable, Sendable {
    /// The socket hostd starts on before the daemon answers: the last launch's (`DaemonSocketMemory`); nil once
    /// connected, with none kept (the first launch), or with the endpoint blocked by policy.
    public var socket: String?
    /// What hostd tells a phone that opens a `daemon` channel meanwhile.
    public var readiness: MobileHostDaemonReadiness
    /// The app is connected to its daemon (a start that gave up is ready for phones, which then get its
    /// refusal at once, but not connected: hostd's socket is checked once it is).
    public var connected: Bool

    /// - Parameters:
    ///   - firstConnectionPending: The app's daemon has not connected yet in this launch and its startup still
    ///     tries within its deadline (`DaemonStartupState.connecting`), and policy does not block it.
    ///   - expectedSocket: The socket the last launch used (`DaemonService.expectedSocket`).
    ///   - restoringMs: How long the daemon has restored its workspaces, while it reports that it does.
    ///   - connected: The app's daemon connection is up.
    public init(firstConnectionPending: Bool = false, expectedSocket: String? = nil, restoringMs: UInt64? = nil,
                connected: Bool = true) {
        self.connected = connected
        guard firstConnectionPending, let expectedSocket, !expectedSocket.isEmpty else {
            socket = nil
            readiness = .ready
            return
        }
        socket = expectedSocket
        readiness = restoringMs.map { .restoring(waitedMs: $0) } ?? .starting
    }
}

extension IPhoneHostService {
    /// Sends the daemon's state to hostd on every change (``IPhoneHostDaemonColdStart``), and once the daemon
    /// connected checks that hostd runs on the socket it answered on: a daemon that came up elsewhere than the
    /// last launch's socket restarts hostd on the right one.
    ///
    /// Stop condition: the task lives as long as the app; ``stop()`` cancels it (`followingDaemon`).
    func followDaemonColdStart() {
        followingDaemon?.cancel()
        // task-owner: IPhoneHostService.followingDaemon; event-driven (Observation), cancelled by stop().
        followingDaemon = Task { [weak self] in
            for await cold in ObservationStream({ [weak self] in self?.dependencies?.daemonColdStart() ?? IPhoneHostDaemonColdStart() }) {
                guard let self else { return }
                await sendDaemonReadiness()
                if cold.connected { await checkHostSocket() }
            }
        }
    }

    /// Reads the daemon's state now and sends it to hostd, counted in read order (``MobileHostSupervisor/setDaemonReadiness(_:serial:)``).
    func sendDaemonReadiness() async {
        let readiness = dependencies?.daemonColdStart().readiness ?? .ready
        daemonReadinessSerial &+= 1
        await supervisor.setDaemonReadiness(readiness, serial: daemonReadinessSerial)
    }

    /// hostd started early on `hostSocket`: once the daemon answers on another socket, start hostd again on it.
    private func checkHostSocket() async {
        guard let started = hostSocket, let dependencies, let actual = try? await dependencies.daemonSocket(),
              hostSocket == started else { return }
        hostSocket = nil
        guard actual != started, running != nil else { return }
        logger.notice("cmux-tui answered on another socket than the last launch's: restarting the iPhone host on it")
        running = nil
        reconcile()
    }
}
