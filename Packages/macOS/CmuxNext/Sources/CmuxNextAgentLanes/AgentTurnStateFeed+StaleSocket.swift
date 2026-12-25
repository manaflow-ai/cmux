import CmuxNextWakeups
import Darwin
import Foundation
import os

/// Stale Unix socket detection and directory watching for ``AgentTurnStateFeed``.
///
/// A crashed or stopped daemon can leave its socket inode on disk (`fileExists == true`), causing
/// `connect(2)` to fail immediately with `ECONNREFUSED`. Retrying on the 30 s backoff timer forever
/// wakes the app and logs open/close pairs indefinitely; once the same socket inode refuses
/// ``maxRefusedAttempts`` connects (covering a daemon's brief `bind` -> `listen` window), the feed
/// parks on a kqueue directory watch and only reconnects when the socket inode is replaced.
extension AgentTurnStateFeed {
    struct SocketIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
        let ctimeSec: Int
        let ctimeNsec: Int
    }

    static func socketIdentity(at path: String) -> SocketIdentity? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return SocketIdentity(device: info.st_dev, inode: info.st_ino,
                              ctimeSec: info.st_ctimespec.tv_sec, ctimeNsec: info.st_ctimespec.tv_nsec)
    }

    /// Checks whether `socket` exists and is not the already-parked stale inode; arms `watchForSocket()`
    /// and returns false when absent or unchanged-stale.
    func prepareConnectOnSocket() -> Bool {
        guard let identity = Self.socketIdentity(at: socket) else {
            clearStaleSocketState()
            watchForSocket()
            return false
        }
        if identity == parkedStaleSocket {
            watchForSocket()
            return false
        }
        if parkedStaleSocket != nil {
            clearStaleSocketState()
            backoff.reset()
        }
        return true
    }

    /// Returns true when the feed parked on `watchForSocket()` (no reconnect timer needed).
    func parkIfSocketUnavailable(connectError: Int32?) -> Bool {
        guard let connectError else {
            clearStaleSocketState()
            return false
        }
        guard connectError != ENOENT, let identity = Self.socketIdentity(at: socket) else {
            clearStaleSocketState()
            watchForSocket()
            return true
        }
        guard connectError == ECONNREFUSED else { return false }
        if identity == refusedSocket {
            refusedAttempts += 1
        } else {
            refusedSocket = identity
            refusedAttempts = 1
        }
        guard refusedAttempts >= maxRefusedAttempts else { return false }
        parkedStaleSocket = identity
        logger.info("agent turn states: stale socket \(self.socket, privacy: .public); waiting for replacement")
        watchForSocket()
        return true
    }

    func clearStaleSocketState() {
        refusedSocket = nil
        refusedAttempts = 0
        parkedStaleSocket = nil
    }

    /// Waits for the socket to appear (or for a stale socket inode to be unlinked and rebound):
    /// watches the nearest directory on its path that exists and connects on changes there.
    func watchForSocket() {
        var directory = (socket as NSString).deletingLastPathComponent
        while !FileManager.default.fileExists(atPath: directory), directory != "/" {
            directory = (directory as NSString).deletingLastPathComponent
        }
        guard directory != watchedDirectory else { return }
        logger.info("agent turn states: waiting for the socket in \(directory, privacy: .public)")
        directoryWatch?.cancel()
        directoryWatch = nil
        let fd = open(directory, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            MainDelivery().run { self?.connect() }
        }
        source.setCancelHandler { close(fd) }
        directoryWatch = source
        watchedDirectory = directory
        source.resume()
    }
}
