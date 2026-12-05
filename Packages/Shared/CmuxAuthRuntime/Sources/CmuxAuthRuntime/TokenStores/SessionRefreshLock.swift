public import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One refresher per session store, across processes: an exclusive `flock` on a lock file next to the
/// store, plus an in-process queue so this process's own callers take turns too. Every process that
/// reads the same store (an app instance, a second instance overlapping it during an update, a helper
/// CLI) passes the same file, so at most one of them exchanges the refresh token at a time and the
/// others read the token it stored.
///
/// The lock is advisory and dies with its holder (the kernel drops a `flock` when the process exits), so a
/// crashed refresher never blocks the others. A holder that hangs is waited for at most `timeout`; past it
/// the exchange runs unlocked rather than leaving the session unrefreshed.
///
/// ```swift
/// let lock = SessionRefreshLock(url: credentialsDirectory.appendingPathComponent("refresh.lock"))
/// let value = await lock.withLock { await refresh() }
/// ```
public actor SessionRefreshLock {
    private let url: URL
    private let timeout: Duration
    private let retryInterval: Duration
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let log = AuthDebugLog()

    /// - Parameters:
    ///   - url: The lock file; created (0600, in a 0700 folder) on first use.
    ///   - timeout: How long to wait for another process's lock before running unlocked.
    ///   - retryInterval: How often a contended lock is tried again while waiting.
    public init(url: URL, timeout: Duration = .seconds(30), retryInterval: Duration = .milliseconds(25)) {
        self.url = url
        self.timeout = timeout
        self.retryInterval = retryInterval
    }

    /// Runs `body` while this process holds the lock (and no other caller in this process does).
    public func withLock<T: Sendable>(_ body: @Sendable () async -> T) async -> T {
        await enter()
        let descriptor = await lockFile()
        let value = await body()
        unlockFile(descriptor)
        leave()
        return value
    }

    private func enter() async {
        guard held else {
            held = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func leave() {
        guard !waiters.isEmpty else {
            held = false
            return
        }
        waiters.removeFirst().resume()
    }

    /// The open, locked file descriptor; -1 when the file could not be opened or the wait timed out.
    private func lockFile() async -> Int32 {
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            log.log("refresh.lock: could not open the lock file errno=\(errno); refreshing unlocked")
            return -1
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, clock.now < deadline else {
                log.log("refresh.lock: not acquired errno=\(errno); refreshing unlocked")
                close(descriptor)
                return -1
            }
            try? await Task.sleep(for: retryInterval)
        }
        return descriptor
    }

    private func unlockFile(_ descriptor: Int32) {
        guard descriptor >= 0 else { return }
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
