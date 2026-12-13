public import Foundation
import CmuxNextCompat

/// Holds events that arrive before the handshake finishes, then releases
/// them after the `.connected` marker; and, after the daemon ended the
/// subscription, those of the new one until the `overflow` marker goes out.
/// Runs on the reader thread.
final class EventGate: Sendable {
    private struct State {
        var open = false
        var held: [DaemonEventEnvelope] = []
    }

    private let state = Mutex(State())

    func deliver(_ event: DaemonEventEnvelope, _ yield: (DaemonEventEnvelope) -> Void) {
        let passthrough = state.withLock { state -> Bool in
            if state.open { return true }
            state.held.append(event)
            return false
        }
        if passthrough { yield(event) }
    }

    /// Holds the events delivered from now on until the next ``open(first:_:)`` (a resubscribe after
    /// the daemon ended the subscription: its `overflow` marker goes first, then what came meanwhile).
    /// Returns false, changing nothing, while the gate still waits for its handshake.
    func hold() -> Bool {
        state.withLock { state in
            guard state.open else { return false }
            state.open = false
            return true
        }
    }

    /// Yields `first`, then the held events, then opens. Holding the lock
    /// while yielding keeps a concurrent `deliver` from jumping the queue.
    func open(first: DaemonEventEnvelope, _ yield: (DaemonEventEnvelope) -> Void) {
        state.withLock { state in
            yield(first)
            for event in state.held { yield(event) }
            state.held.removeAll()
            state.open = true
        }
    }
}

/// One subscribe-stream event with its position in the connection's total
/// order. Sequences grow across reconnects: the transport serial sits in the
/// high bits, the per-transport event index in the low 40.
public struct DaemonEventEnvelope: Sendable, Hashable {
    /// The emitting connection instance, absent for legacy or manually constructed envelopes.
    public let sourceID: UUID?
    /// The emitting control connection's serial, scoped to its ``DaemonConnection`` instance.
    ///
    /// This is source metadata, not a route or permission grant. Compare it
    /// only with a serial captured from the same connection instance.
    public var connectionSerial: UInt64 { sequence >> 40 }
    public let sequence: UInt64
    public let event: DaemonEvent

    /// Preserves an event's original ordering and source identity.
    /// - Parameters:
    ///   - sequence: The connection serial and event index encoded by the transport.
    ///   - event: The decoded native event.
    ///   - sourceID: The emitting connection instance; nil for legacy or synthetic events.
    public init(sequence: UInt64, event: DaemonEvent, sourceID: UUID? = nil) {
        self.sourceID = sourceID
        self.sequence = sequence
        self.event = event
    }

    static let lastIndex: UInt64 = (1 << 40) - 1

    static func sequence(serial: UInt64, index: UInt64) -> UInt64 {
        (serial << 40) | min(index, lastIndex)
    }
}
