/// The app can replace its own local server without replaying launch state from
/// an ended login. Keep existing PTY hosts and reconnect through the app's ensure.
package struct DaemonLoginHandoff: Sendable {
    private let launcher: DaemonLauncher
    private let probe: @Sendable (Int32) -> Bool

    package init(_ launcher: DaemonLauncher,
                 probe: @escaping @Sendable (Int32) -> Bool = DaemonLoginSession.outlived(pid:)) {
        self.launcher = launcher
        self.probe = probe
    }

    package func needed(_ owner: DaemonIdentity) -> Bool {
        let configuration = launcher.configuration
        return configuration.binaryIsBundled && !configuration.attachOnly
            && owner.session == configuration.session && owner.pid > 1 && probe(owner.pid)
    }

    /// Fence the delayed request to the same socket admission and daemon boot.
    /// The second Chief idle check runs while local writes are held. A busy owner
    /// uses the normal event-driven retry, without consuming the handoff key.
    package func run(_ owner: DaemonIdentity, on connection: DaemonConnection,
                     requireIdle: Bool = false) async -> IdleOwnerRestart.Outcome {
        guard needed(owner), let endpoint = await connection.endpoint, endpoint.isByteClean,
              endpoint.pid.map({ $0 == owner.pid }) != false,
              endpoint.generation.map({ $0 == owner.generation }) != false,
              let admitted = await connection.ready, admitted.serves(owner) else { return .refused }
        return await connection.quietHandoff({ () async -> IdleOwnerRestart.Outcome in
            guard await connection.ready?.serial == admitted.serial else { return .refused }
            if requireIdle, !(await OwnerIdleProbe(connection).isIdle()) { return .waiting }
            guard !Task.isCancelled, await connection.endpoint == endpoint, let current = await connection.ready,
                  current.serial == admitted.serial, current.serves(owner), needed(owner),
                  launcher.handoff.begin(bundled: "login:\(owner.pid):\(owner.generation.rawValue)", pid: owner.pid)
            else { return .refused }
            let stop = ShutdownDaemonRequest(pid: owner.pid, generation: owner.generation)
            let reply = try? await DaemonConnection.perform(stop, on: admitted.transport)
            guard reply?.accepted == true else {
                launcher.handoff.cancel(pid: owner.pid)
                return .refused
            }
            return .started
        }, accepted: { $0 == .started })
    }
}
