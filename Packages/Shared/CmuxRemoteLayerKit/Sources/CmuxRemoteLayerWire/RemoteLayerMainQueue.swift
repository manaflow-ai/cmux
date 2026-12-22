import Darwin
import Dispatch

/// A ``RemoteLayerChannel`` whose messages and close reach main-actor code: both sides of a pane (cmux's pane, a
/// helper's window) handle the protocol on the main actor. The channel is made here with the main queue, so every
/// callback this adapter runs is on the main thread.
@MainActor
public final class RemoteLayerMainChannel {
    /// The channel itself, for a sender off the main thread (its `send` takes a lock).
    public nonisolated let channel: RemoteLayerChannel

    /// Takes ownership of `fd` and starts reading; `onMessage` and `onClose` (once) run on the main actor. `peek`
    /// sees each message first, off the main thread (``RemoteLayerChannel``).
    public init(fd: Int32, label: String,
                peek: (@Sendable (RemoteLayerMessage) -> Void)? = nil,
                onMessage: @escaping @MainActor (RemoteLayerMessage) -> Void,
                onClose: @escaping @MainActor (RemoteLayerChannel.CloseReason) -> Void) {
        channel = RemoteLayerChannel(fd: fd, queue: .main, label: label, peek: peek, onMessage: { message in
            // main-proof: the channel delivers on the queue it was made with, the main queue (just above)
            MainActor.assumeIsolated { onMessage(message) }
        }, onClose: { reason in
            // main-proof: the channel delivers on the queue it was made with, the main queue (just above)
            MainActor.assumeIsolated { onClose(reason) }
        })
    }

    /// Queues `message`; false once the channel closed.
    @discardableResult
    public func send(_ message: RemoteLayerMessage) -> Bool { channel.send(message) }

    /// Closes the channel (``RemoteLayerChannel/CloseReason/closedHere``).
    public func close() { channel.close() }

    /// Closes it once every message sent is on its way (``RemoteLayerChannel/closeWhenSent()``).
    public func closeWhenSent() { channel.closeWhenSent() }

    public var isClosed: Bool { channel.isClosed }

    /// The pid of the process on the other end, as the kernel reports it (``RemoteLayerChannel/peerPID``).
    public var peerPID: pid_t? { channel.peerPID }
}

/// A read source on a descriptor (a listening socket) whose events reach main-actor code. The source is made here
/// with the main queue, so its handler runs on the main thread.
@MainActor
public final class RemoteLayerMainReadSource {
    private let source: any DispatchSourceRead

    /// Starts watching `fd` (not owned: the caller closes it after ``cancel()``); `ready` runs on the main actor each
    /// time it can be read.
    public init(fd: Int32, ready: @escaping @MainActor () -> Void) {
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler {
            // main-proof: the source was made with the main queue (just above)
            MainActor.assumeIsolated { ready() }
        }
        source.activate()
    }

    public func cancel() { source.cancel() }
}
