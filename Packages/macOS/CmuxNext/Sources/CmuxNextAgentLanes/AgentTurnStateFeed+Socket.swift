import CmuxNextCompat
import CmuxNextWakeups
import Foundation
import os

/// What a check of the acpmux socket's path found: the socket, or no socket and the nearest folder on its path
/// that exists (the daemon's home, else the folder it will be made in), to watch for it.
public nonisolated enum AgentSocketCheck: Sendable, Equatable {
    case present
    case absent(directory: String)

    /// Reads `socket`'s path on the disk. A disk read can block: the feed calls it on its own queue, never on
    /// the main thread.
    public static func read(_ socket: String) -> AgentSocketCheck {
        guard !FileManager.checked.fileExists(atPath: socket) else { return .present }
        var directory = (socket as NSString).deletingLastPathComponent
        while !FileManager.checked.fileExists(atPath: directory), directory != "/" {
            directory = (directory as NSString).deletingLastPathComponent
        }
        return .absent(directory: directory)
    }
}

extension AgentTurnStateFeed {
    /// Checks the socket's path on ``socketChecks`` and goes on with the answer on the main thread. The queue is
    /// serial and the main queue keeps the order of what it is given, so the answers arrive in the order the
    /// checks were asked: an earlier check that comes back late never undoes a later one.
    func checkSocket() {
        let socket = socket, check = socketCheck
        socketChecks.async { [weak self] in
            let found = check(socket)
            MainDelivery().run { self?.socketChecked(found) }
        }
    }

    /// A check's answer: the watch opens on the socket, else waits for it in the folder. A watch that is
    /// open already (an answer to a folder change that came before it opened) takes no answer.
    private func socketChecked(_ found: AgentSocketCheck) {
        guard subscription == nil else { return }
        switch found {
        case .present: openWatch()
        case .absent(let directory): watchForSocket(in: directory)
        }
    }

    /// Waits for the socket to appear: watches `directory`, the nearest folder on its path that exists, and
    /// checks again on each change there (on ``socketChecks``, off the main thread). An event, not a poll.
    func watchForSocket(in directory: String) {
        guard directory != watchedDirectory else { return }
        logger.info("agent turn states: waiting for the socket in \(directory, privacy: .public)")
        directoryWatch?.cancel()
        directoryWatch = nil
        let fd = open(directory, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: socketChecks)
        let socket = socket, check = socketCheck
        // Runs on `socketChecks`, in order with the other checks.
        source.setEventHandler { @Sendable [weak self] in
            let found = check(socket)
            MainDelivery().run { self?.socketChecked(found) }
        }
        source.setCancelHandler { @Sendable in close(fd) } // on `socketChecks`, never the main actor's
        directoryWatch = source
        watchedDirectory = directory
        source.resume()
    }
}
