import CmuxNextCompat

/// One request's line went to the daemon's socket, or never will: the signal a later request of the same sender
/// waits for when it must reach the daemon after this one and must not wait for this one's reply.
///
/// New Terminal Tab (Ctrl-`) uses it. cmux-tui makes the tabs of one connection in the order of their `new-tab`
/// requests, each one however late it answers, so the order of the tabs needs the order of the requests on the wire
/// and nothing else. Before, the next `new-tab` was sent after the reply to the one before it, and a burst of keys
/// made one tab for each round trip of the daemon (create-burst, 2026-12-07).
///
/// The transport signals inside its write (``DaemonRequestExecutor/perform(_:timeout:written:)``): the request has
/// its place in the connection's order then, and a request that is written later comes after it. The sender signals
/// again when its request ended, so a request that failed before any write never keeps the next one.
public final class RequestWritten: Sendable {
    private let state = Mutex<(done: Bool, waiters: [CheckedContinuation<Void, Never>])>((false, []))

    public init() {}

    /// Lets every waiter go on; a later call does nothing. It takes one short lock of its own and resumes
    /// continuations, so the transport may call it while it holds its socket's lock.
    public func signal() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>] in
            defer { state = (true, []) }
            return state.waiters
        }
        for waiter in waiters { waiter.resume() }
    }

    /// Returns once ``signal()`` was called: at once when it was called before.
    public func settled() async {
        await withCheckedContinuation { continuation in
            let done = state.withLock { state -> Bool in
                if !state.done { state.waiters.append(continuation) }
                return state.done
            }
            if done { continuation.resume() }
        }
    }
}
