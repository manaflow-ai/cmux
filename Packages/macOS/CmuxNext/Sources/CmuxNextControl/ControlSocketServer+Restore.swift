import CmuxNextCompat
import CmuxNextWakeups
import Darwin
import Foundation
import os

/// Taking the path back: the socket file a watch found missing or replaced, and the owner lock file.
extension ControlSocketServer {
    /// Whether `info` (what is at the path) is this server's socket file, or (`orLeftAlone`) another live server's
    /// socket it already left there, which the path watch does not probe again on every event.
    func isCurrentEntry(_ info: stat, orLeftAlone: Bool = true) -> Bool {
        state.withLock { state in
            guard state.listener != nil else { return true }
            if let own = state.socketIdentity, own.dev == info.st_dev, own.ino == info.st_ino { return true }
            if orLeftAlone, let other = state.leftAlone, other.dev == info.st_dev, other.ino == info.st_ino { return true }
            return false
        }
    }

    /// Binds a new listener at the path ``ControlSocketPathWatch`` found
    /// missing, or holding a socket file that is not this server's, and
    /// returns whether the path is settled. A socket put over the path that
    /// nothing accepts on (and, while this server holds the owner lock, no
    /// other server of this build owns) is removed first: before, the server
    /// kept listening on a file no longer at its path and every connect met
    /// the dead one. A socket that accepts, a file that is not a socket, or
    /// another user's entry is left there (logged once). The bind's
    /// `RENAME_EXCL` loses to anyone who created the path meanwhile. Runs on
    /// `acceptQueue`, the queue of the old listener's accept handler, so the
    /// swap never races an accept pausing on descriptor exhaustion.
    func restoreSocket() -> Bool {
        guard let restoring = state.withLock({ $0.listenerHandle }) else { return true }
        let path = configuration.path
        var info = stat()
        if lstat(path, &info) == 0 {
            if isCurrentEntry(info, orLeftAlone: false) { return true }
            // Without the owner lock (it could not be made), a refused socket may be a live server's full backlog.
            let ownsLock = state.withLock { $0.ownerLock != nil }
            guard Self.isDeadSocket(path, info), ownsLock || !Self.isOwnerLockHeld(for: path) else {
                let known = state.withLock { state -> Bool in
                    defer { state.leftAlone = (info.st_dev, info.st_ino) }
                    return state.leftAlone.map { $0.dev == info.st_dev && $0.ino == info.st_ino } ?? false
                }
                if !known {
                    controlSocketLog.error("control socket \(path, privacy: .public): another entry holds the path and is not a dead socket; left alone")
                }
                return true
            }
            // Only the entry probed: a live socket renamed onto the path meanwhile stays.
            var now = stat()
            guard lstat(path, &now) == 0, now.st_dev == info.st_dev, now.st_ino == info.st_ino else { return false }
            controlSocketLog.error("control socket \(path, privacy: .public): a dead socket was put over the path; binding it again")
            unlink(path)
        } else if errno == ENOENT {
            controlSocketLog.error("control socket \(path, privacy: .public): the socket file is gone; binding it again")
        }
        _ = renewOwnerLock()  // a cleaner that removed the socket may have removed its lock too
        guard let made = try? makeListener() else { return false }
        let (source, identity, handle) = made
        let watch = makeAcceptWatch(handle)
        let old: (old: any DispatchSourceRead, watch: (any DispatchSourceRead)?)? = state.withLock { state in
            guard state.listenerHandle === restoring, let old = state.listener else { return nil }
            if state.acceptSuspended { old.resume() }  // a suspended source never runs its cancel handler
            if state.acceptWatchSuspended { state.acceptWatch?.resume() }
            state.acceptSuspended = false
            state.acceptBackoff.reset()
            // Resumed before they are published: stop() may cancel them from another
            // thread, and an inactive source must never be cancelled or released.
            source.resume()
            watch.resume()
            let oldWatch = state.acceptWatch
            state.listener = source
            state.listenerHandle = handle
            state.acceptWatch = watch
            state.acceptWatchSuspended = false
            state.socketIdentity = identity
            state.leftAlone = nil
            state.retryDue = nil
            state.recoveryQueued = false
            return (old, oldWatch)
        }
        guard let old else {
            source.resume()  // never resumed above; cancel needs an active source to close the fd
            watch.resume()
            source.cancel()
            watch.cancel()
            Self.unlinkIfOwn(configuration.path, identity)
            return true
        }
        acceptRetry.cancel()
        WakeupLedger.shared.record("ControlSocketServer.restore", reason: "socket file restored")
        old.old.cancel()
        old.watch?.cancel()
        return true
    }

    /// Whether `info` (what is at the owner lock's path) is the file this server's lock is on.
    func isOwnLockFile(_ info: stat) -> Bool {
        state.withLock { state in
            guard state.listener != nil, let lock = state.ownerLock else { return true }
            var held = stat()
            return fstat(lock, &held) != 0 || (held.st_dev == info.st_dev && held.st_ino == info.st_ino)
        }
    }

    /// Takes the owner lock again when its file is gone or another file is at its path (a /tmp cleaner removes it
    /// with the socket): the old lock is on an unlinked file no second server opens, so it no longer keeps one off
    /// the path. Runs on `acceptQueue`. False when a new lock file could not be made (the watch backs off).
    func renewOwnerLock() -> Bool {
        guard let current = state.withLock({ $0.listener == nil ? nil : $0.ownerLock }) else { return true }
        let lockPath = Self.ownerLockPath(for: configuration.path)
        var held = stat(), named = stat()
        if fstat(current, &held) == 0, lstat(lockPath, &named) == 0, held.st_dev == named.st_dev, held.st_ino == named.st_ino {
            return true
        }
        let fresh: Int32?
        do {
            fresh = try Self.takeOwnerLock(for: configuration.path)
        } catch {
            // Another server holds the new lock file. The watch tries again with backoff: this server still serves.
            controlSocketLog.fault("control socket \(self.configuration.path, privacy: .public): another server holds the owner lock of the path this one serves")
            return false
        }
        guard let fresh else { return false }
        let swapped = state.withLock { state -> Bool in
            guard state.listener != nil, state.ownerLock == current else { return false }
            state.ownerLock = fresh
            return true
        }
        guard swapped else {
            Self.releaseOwnerLock(fresh, for: configuration.path)
            return true
        }
        close(current)
        controlSocketLog.notice("control socket \(self.configuration.path, privacy: .public): the owner lock file was gone; taken again")
        return true
    }
}
