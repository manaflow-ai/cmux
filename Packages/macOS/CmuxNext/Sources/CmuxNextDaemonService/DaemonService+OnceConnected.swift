public import CmuxNextActions
public import CmuxNextDaemon
import CmuxNextCompat

extension DaemonError {
    /// The failures that only an explicit reconnect retries for a link-following service: an
    /// incompatible daemon answers the same until someone updates it.
    nonisolated static func needsExplicitReconnect(_ failure: DaemonError?) -> Bool {
        switch failure {
        case .unsupportedProtocol?, .appTooOld?, .missingCapabilities?: true
        default: false
        }
    }
}

extension DaemonService {
    /// Existing shells keep their socket during carrier recovery. A new
    /// creation must not queue on that socket and steal focus when it returns.
    public var creationConnection: DaemonConnection? { carrierRedialing() ? nil : connection }

    /// Whether commands reach the daemon now: a connection whose link is up. `connection`
    /// alone stays set while a dropped link retries (a Cloud VM paused after it connected),
    /// and is nil only until the first connect, so it misses a drop. It reads the store's flag, never the
    /// state's identity payload: a per-machine check on every pass copied a whole identity (47 ms/s in Settings).
    public var isLive: Bool { connection != nil && store.isConnected }

    /// Returns once ``isLive`` holds (at once when it does), driven by observation, never by polling.
    public func untilLive() async {
        for await live in ObservationStream({ self.isLive }) where live { return }
    }

    /// Waits for a live snapshot and a connection that can actually accept requests. The observed
    /// lifecycle can trail the connection actor, so arm its changes before checking the actor.
    public func waitForReadySnapshot() async throws {
        let (_, changes) = ObservationStream.current {
            _ = self.connection
            _ = self.store.connectionState
            _ = self.store.isLoaded
        }
        if isLive, store.isLoaded, await connection?.isReady == true { return }
        for await _ in changes {
            try Task.checkCancellation()
            if isLive, store.isLoaded, await connection?.isReady == true { return }
        }
        throw CancellationError()
    }

    /// ``failure(_:_:)``, after waiting for this daemon to be live when `waits`. A person's close
    /// of a workspace of a machine that is not connected (a paused Cloud VM) waits for the machine
    /// to connect again instead of failing "not connected" and listing the row again. The wait
    /// ends when `present` turns false (the machine left the app: signed out, removed), and the
    /// command then fails "not connected". Driven by observation, never by polling; a cancelled
    /// wait runs the command at once (it then fails).
    public func failureOnceConnected(_ label: String, waits: Bool, while present: @escaping @MainActor @Sendable () -> Bool,
                                     _ body: DaemonCommandBody) async -> ActionWorkFailure? {
        if waits { for await done in ObservationStream({ self.isLive || !present() }) where done { break } }
        return await failure(label, body)
    }
}
