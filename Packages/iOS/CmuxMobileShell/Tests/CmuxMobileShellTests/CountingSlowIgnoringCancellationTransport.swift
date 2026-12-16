import CMUXMobileCore
import CmuxMobileRPC
import Foundation

actor CountingSlowIgnoringCancellationTransport: CmxByteTransport {
    private var connects = 0
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false
    private var connectWaiters: [(atLeast: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func connect() async throws {
        connects += 1
        let ready = connectWaiters.filter { connects >= $0.atLeast }
        connectWaiters.removeAll { connects >= $0.atLeast }
        for waiter in ready {
            waiter.continuation.resume()
        }
        await waitUntilReleased()
        throw MobileShellConnectionError.requestTimedOut
    }

    func receive() async throws -> Data? {
        nil
    }

    func send(_ data: Data) async throws {}

    func close() async {}

    func connectCount() -> Int {
        connects
    }

    /// The session dials from a detached task, so an attempt that already
    /// timed out may not have reached `connect()` yet. Wait for it instead of
    /// reading the count early.
    ///
    /// Bounded: an attempt cancelled before it dialed never calls `connect()`,
    /// and an unbounded wait then hangs the whole package run (cmux#85801,
    /// mobile-core-package went silent for 180 s in
    /// immediatePairingRetryDoesNotStartSecondStuckConnect).
    func waitForConnects(atLeast count: Int, timeout: Duration = .seconds(5)) async {
        if connects >= count { return }
        let deadline = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.expireConnectWaiters()
        }
        await withCheckedContinuation { continuation in
            connectWaiters.append((atLeast: count, continuation: continuation))
        }
        deadline.cancel()
    }

    private func expireConnectWaiters() {
        let waiters = connectWaiters
        connectWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume()
        }
    }

    func releaseStuckConnects() {
        isReleased = true
        let continuations = releaseContinuations
        releaseContinuations.removeAll()
        for continuation in continuations {
            continuation.resume()
        }
    }

    private func waitUntilReleased() async {
        if isReleased { return }
        await withCheckedContinuation { continuation in
            releaseContinuations.append(continuation)
        }
    }
}
