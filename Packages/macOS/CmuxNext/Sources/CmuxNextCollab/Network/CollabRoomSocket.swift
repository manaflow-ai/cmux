public import CmuxNextWakeups
public import Foundation
import os

/// Reconnecting channel room WebSocket loop (`contract.md` §4).
///
/// Reconnects with jittered `Backoff` passing the latest observed sequence cursor (`after=<seq>`).
/// Stops immediately without reconnecting when live revocation (`t: "revoked"` or close code `1008`)
/// or an authorization refusal (`401`/`403`/`404`/`410`) occurs.
public nonisolated final class CollabRoomSocket: Sendable {
    /// Emitted events from the socket lifecycle.
    public enum Event: Sendable, Equatable {
        case state(CollabConnectionState)
        case frame(CollabServerFrame)
    }

    /// Close code sent by `/v1/collab` on membership revocation (`contract.md` §4).
    public static let revokedCloseCode = 1008
    /// Connection attempt deadline.
    public static let defaultConnectTimeout: Duration = .seconds(15)
    /// Minimum uptime before backoff resets after a disconnect.
    public static let defaultStableAfter: Duration = .seconds(20)

    private let connector: any CollabSocketConnector
    private let codec: CollabWireCodec
    private let backoff: Backoff
    private let connectTimeout: Duration
    private let stableAfter: Duration
    private let clock: any Clock<Duration>
    // lint:allow lock -- tracks active connection for outbound sends across concurrent read/send callers.
    private let activeConnection = OSAllocatedUnfairLock<(any CollabSocketConnection)?>(initialState: nil)

    /// Creates a channel room socket runner.
    public init(
        connector: any CollabSocketConnector,
        codec: CollabWireCodec = CollabWireCodec(),
        backoff: Backoff = Backoff(initial: .seconds(1), maximum: .seconds(30)),
        connectTimeout: Duration = CollabRoomSocket.defaultConnectTimeout,
        stableAfter: Duration = CollabRoomSocket.defaultStableAfter,
        clock: any Clock<Duration> = ContinuousClock()
    ) {
        self.connector = connector
        self.codec = codec
        self.backoff = backoff
        self.connectTimeout = connectTimeout
        self.stableAfter = stableAfter
        self.clock = clock
    }

    /// Sends a raw UTF-8 JSON frame on the currently open socket; returns false when disconnected.
    @discardableResult
    public func sendFrame(_ text: String) async throws -> Bool {
        guard let connection = activeConnection.withLock({ $0 }) else { return false }
        try await connection.send(text)
        return true
    }

    /// Closes any currently open underlying connection (useful when forcing a reconnect in tests).
    public func disconnectCurrent() {
        let connection = activeConnection.withLock { current -> (any CollabSocketConnection)? in
            let prev = current
            current = nil
            return prev
        }
        connection?.close()
    }

    /// Connects to a legacy v1 `(workspaceID, channelID)` room until cancelled or revoked.
    public func run(
        workspaceID: String,
        channelID: String,
        cursor: @escaping @Sendable () async -> Int64,
        handler: @escaping @Sendable (Event) async -> Void
    ) async {
        await run(target: .legacyChannel(workspaceID: workspaceID, channelID: channelID), cursor: cursor, handler: handler)
    }

    /// Connects to `target` (Section 9 project-thread room or legacy v1 channel room) until cancelled or revoked.
    public func run(
        target: CollabRoomTarget,
        cursor: @escaping @Sendable () async -> Int64,
        handler: @escaping @Sendable (Event) async -> Void
    ) async {
        var currentBackoff = backoff
        var attempt = 0
        // wakeup-allow: WebSocket reconnect loop; sleeps only on Backoff after failure or waits on socket frames.
        while !Task.isCancelled {
            await handler(.state(.connecting))
            var failureMessage = "connection closed"
            var closeCode: Int?
            var receivedRevokedFrame = false
            var revokedReason = "membership_revoked"
            var revokedEpoch: Int?
            var deniedStatus: Int?
            do {
                let afterSeq = await cursor()
                let connection = try await connectBounded(target: target, afterSeq: afterSeq)
                activeConnection.withLock { $0 = connection }
                let elapsed = Self.stopwatch(clock)
                var revokedSignal: (reason: String, epoch: Int)?
                do {
                    revokedSignal = try await readLoop(connection) { frame in
                        await handler(.frame(frame))
                    }
                } catch {
                    failureMessage = error.localizedDescription
                    closeCode = (error as? CollabSocketClosed)?.code
                }
                if let revokedSignal {
                    receivedRevokedFrame = true
                    revokedReason = revokedSignal.reason
                    revokedEpoch = revokedSignal.epoch
                }
                activeConnection.withLock { if $0 != nil { $0 = nil } }
                connection.close()
                if elapsed() >= stableAfter {
                    currentBackoff.reset()
                    attempt = 0
                }
            } catch let error as CollabError {
                failureMessage = error.diagnosticMessage
                if case let .server(status, _, _, _) = error { deniedStatus = status }
                if error == .featureDisabled || error == .unauthenticated {
                    await handler(.state(.idle))
                    return
                }
            } catch {
                failureMessage = error.localizedDescription
            }
            if Task.isCancelled { break }
            if receivedRevokedFrame || closeCode == Self.revokedCloseCode || Self.isTerminalDenial(status: deniedStatus) {
                let reason = receivedRevokedFrame ? revokedReason : failureMessage
                await handler(.state(.revoked(reason: reason, memberEpoch: revokedEpoch)))
                return
            }
            attempt += 1
            await handler(.state(.reconnecting(attempt: attempt, reason: failureMessage)))
            // concurrency-allow: Backoff.wait awaits the injected clock asynchronously without blocking any thread.
            do { try await currentBackoff.wait(owner: "collab.room.socket", clock: clock) } catch { break }
        }
        disconnectCurrent()
        await handler(.state(.idle))
    }

    private static func isTerminalDenial(status: Int?) -> Bool {
        guard let status else { return false }
        return status == 401 || status == 403 || status == 404 || status == 410
    }

    private func connectBounded(
        target: CollabRoomTarget,
        afterSeq: Int64
    ) async throws -> any CollabSocketConnection {
        // concurrency-allow: losing task is cancelled and any late connection is closed before returning.
        try await withThrowingTaskGroup(of: (any CollabSocketConnection).self) { group in
            group.addTask { try await self.connector.connect(target: target, afterSeq: afterSeq) }
            group.addTask {
                // wakeup-allow: bounded connect timeout per attempt.
                try await self.clock.sleep(for: self.connectTimeout)
                throw CollabError.transport("WebSocket connect timed out after \(self.connectTimeout).")
            }
            let winner: (any CollabSocketConnection)?
            do {
                winner = try await group.next()
            } catch {
                group.cancelAll()
                throw error
            }
            group.cancelAll()
            while !group.isEmpty {
                if let late = try? await group.next() { late.close() }
            }
            guard let winner else { throw CollabError.transport("WebSocket connect ended without a connection.") }
            return winner
        }
    }

    private func readLoop(
        _ connection: any CollabSocketConnection,
        onFrame: @escaping @Sendable (CollabServerFrame) async -> Void
    ) async throws -> (reason: String, epoch: Int)? {
        try await withTaskCancellationHandler {
            // wakeup-allow: blocks asynchronously awaiting the next WebSocket frame.
            while !Task.isCancelled {
                let text = try await connection.receive()
                let frame = try codec.decodeServerFrame(text)
                await onFrame(frame)
                if case let .revoked(reason, epoch) = frame {
                    return (reason: reason, epoch: epoch)
                }
            }
            return nil
        } onCancel: {
            connection.close()
        }
    }

    private static func stopwatch(_ clock: any Clock<Duration>) -> @Sendable () -> Duration {
        func open<C: Clock<Duration>>(_ clock: C) -> @Sendable () -> Duration {
            let start = clock.now
            return { start.duration(to: clock.now) }
        }
        return open(clock)
    }
}
