import CmuxNextCompat
import Darwin
public import Foundation
import os

nonisolated private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "engine")

/// How the engine process ended.
public nonisolated enum EngineExit: Sendable, Equatable, CustomStringConvertible {
    /// It exited with this status.
    case exited(Int32)
    /// A signal ended it.
    case signaled(Int32)

    /// The engine's own refusals: another engine owns the state folder (78), or a managed policy
    /// forbids it (77). Starting it again gives the same answer, so the app does not restart it.
    public var isRefusal: Bool { self == .exited(78) || self == .exited(77) }

    public var description: String {
        switch self {
        case .exited(let status): "exit \(status)"
        case .signaled(let signal): "signal \(signal)"
        }
    }
}

/// Why the engine could not be launched.
public nonisolated enum EngineLaunchFailure: Error, Sendable, Equatable, CustomStringConvertible {
    /// A system call failed before or at the spawn.
    case spawn(String)
    /// The engine ended before it said it was ready; the log has the details.
    case exitedBeforeReady(EngineExit?, logPath: String)
    /// The engine said nothing for the whole start deadline.
    case notReady(logPath: String)
    /// The engine refused to run (``EngineExit/isRefusal``).
    case refused(EngineExit, logPath: String)
    /// The engine failed to start too many times in a row; it is not started again until asked.
    case gaveUp(logPath: String)
    /// The engine was stopped while it started.
    case stopped

    public var description: String {
        switch self {
        case .spawn(let why): "engine spawn failed: \(why)"
        case .exitedBeforeReady(let exit, let log): "engine ended before ready (\(exit?.description ?? "no status")); log \(log)"
        case .notReady(let log): "engine not ready by the deadline; log \(log)"
        case .refused(let exit, let log): "engine refused to run (\(exit)); log \(log)"
        case .gaveUp(let log): "engine failed too many times; log \(log)"
        case .stopped: "engine stopped while starting"
        }
    }
}

/// One spawned engine process: its id, its process group (the same id), and the read end of its
/// control descriptor.
nonisolated struct EngineProcess: Sendable {
    let pid: pid_t
    let control: FileHandle
}

/// The system calls that start and end an engine process. Everything here returns at once or
/// waits for a kernel event; nothing polls.
nonisolated enum EngineSpawn {
    /// A loopback port nobody listens on now: bind 127.0.0.1:0 and read the port the kernel gave.
    /// The socket is closed before the engine binds it; another process taking it in between makes
    /// the engine exit, and the restart picks a new port.
    static func freeLoopbackPort() throws(EngineLaunchFailure) -> UInt16 {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw .spawn("socket: \(String(cString: strerror(errno)))") }
        defer { Darwin.close(socket) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { throw .spawn("bind: \(String(cString: strerror(errno)))") }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
        }
        guard named == 0 else { throw .spawn("getsockname: \(String(cString: strerror(errno)))") }
        let port = UInt16(bigEndian: address.sin_port)
        guard port != 0 else { throw .spawn("no free loopback port") }
        return port
    }

    /// Makes `directory` (and its parents) readable only by this user.
    static func makePrivateDirectory(_ directory: URL) throws(EngineLaunchFailure) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw .spawn("state folder \(directory.path): \(error.localizedDescription)")
        }
    }

    /// Spawns `node server/bin.mjs --bootstrap-fd 3` in its own process group.
    ///
    /// Descriptors in the child: 0 is /dev/null, 1 and 2 append to `logPath`, 3 holds the
    /// bootstrap line and then end of file, 5 is the write end of the control pipe. Every other
    /// descriptor of the app is closed in the child (`POSIX_SPAWN_CLOEXEC_DEFAULT`). The bootstrap
    /// line goes through a ``PipeFeed`` (never a write on the caller's thread) and its pipe closes
    /// after it, so the engine reads the line, then end of file.
    ///
    /// - Returns: The process and the read end of its control pipe.
    static func spawn(location: EngineLocation, bootstrapLine: Data, environment: [String: String],
                      logPath: URL) throws(EngineLaunchFailure) -> EngineProcess {
        var bootstrapPipe: [Int32] = [-1, -1]
        var controlPipe: [Int32] = [-1, -1]
        defer {
            for descriptor in bootstrapPipe + controlPipe where descriptor >= 0 { Darwin.close(descriptor) }
        }
        guard pipe(&bootstrapPipe) == 0, pipe(&controlPipe) == 0 else {
            throw .spawn("pipe: \(String(cString: strerror(errno)))")
        }
        // Every end moves to a number of 10 or more, close-on-exec: no end can be 3 or 5 (a dup2
        // to one would overwrite another end first), and the app's other children (spawned
        // without CLOEXEC_DEFAULT) never hold one. A held bootstrap write end keeps the engine
        // from end of file; a held control write end hides the engine's exit from the app.
        for index in 0..<2 {
            bootstrapPipe[index] = try raised(bootstrapPipe[index])
            controlPipe[index] = try raised(controlPipe[index])
        }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0, posix_spawnattr_init(&attributes) == 0 else {
            throw .spawn("posix_spawn init")
        }
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        let bootstrapDescriptor = EngineBootstrap.Keys.bootstrapDescriptor
        let controlDescriptor = EngineBootstrap.Keys.controlDescriptor
        // The pipe ends go to 3 and 5, then stdin opens /dev/null, stdout opens the log and
        // stderr copies stdout.
        let configured = posix_spawn_file_actions_adddup2(&actions, bootstrapPipe[0], bootstrapDescriptor) == 0
            && posix_spawn_file_actions_adddup2(&actions, controlPipe[1], controlDescriptor) == 0
            && "/dev/null".withCString { posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, $0, O_RDONLY, 0) } == 0
            && logPath.path.withCString {
                posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, $0, O_WRONLY | O_APPEND | O_CREAT, 0o600)
            } == 0
            && posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO) == 0
        guard configured else { throw .spawn("posix_spawn file actions") }
        // Its own process group, so `stop` ends the engine and the tools it started together.
        guard posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else {
            throw .spawn("posix_spawn attributes")
        }

        let executable = location.node.path
        let arguments = [executable, location.serverEntry.path, "--bootstrap-fd", String(bootstrapDescriptor)]
        var pid: pid_t = 0
        let status: Int32
        do {
            status = try withCStringArray(arguments) { argv in
                try withCStringArray(environment.map { "\($0.key)=\($0.value)" }) { envp in
                    executable.withCString { path in
                        // concurrency-allow: called from the EngineSidecar actor, never the main thread
                        blockingPosixSpawn(&pid, path, &actions, &attributes, argv, envp)
                    }
                }
            }
        } catch {
            throw .spawn("argument allocation")
        }
        guard status == 0 else { throw .spawn("posix_spawn \(executable): \(String(cString: strerror(status)))") }
        logger.info("engine spawned pid=\(pid, privacy: .public)")

        // The child holds its own copies now; the app keeps only the bootstrap write end (fed,
        // then closed) and the control read end.
        Darwin.close(bootstrapPipe[0]); bootstrapPipe[0] = -1
        Darwin.close(controlPipe[1]); controlPipe[1] = -1
        let feed = PipeFeed(FileHandle(fileDescriptor: bootstrapPipe[1], closeOnDealloc: true))
        bootstrapPipe[1] = -1
        feed.write(bootstrapLine)
        feed.close()
        let control = FileHandle(fileDescriptor: controlPipe[0], closeOnDealloc: true)
        controlPipe[0] = -1
        return EngineProcess(pid: pid, control: control)
    }

    /// `descriptor` moved to a close-on-exec number of 10 or more; the old number is closed.
    private static func raised(_ descriptor: Int32) throws(EngineLaunchFailure) -> Int32 {
        let moved = fcntl(descriptor, F_DUPFD_CLOEXEC, 10)
        // On failure the old number stays open and in the caller's array, which closes it.
        guard moved >= 0 else { throw .spawn("fcntl: \(String(cString: strerror(errno)))") }
        Darwin.close(descriptor)
        return moved
    }

    /// Sends `signal` to the engine's process group, then to the engine itself (a group the
    /// engine left still ends the engine).
    static func signal(_ signal: Int32, pid: pid_t) {
        guard pid > 0 else { return }
        _ = killpg(pid, signal)
        _ = kill(pid, signal)
    }

    /// Waits for `pid` to end and reaps it, without blocking a thread while it runs: a process
    /// source's exit event, then `waitpid`. The source is armed before the second non-blocking
    /// check, so an exit between the first check and the arming is still seen.
    @concurrent static func exit(of pid: pid_t) async -> EngineExit? {
        if let done = collect(pid, blocking: false) { return done.exit }
        return await withCheckedContinuation { (continuation: CheckedContinuation<EngineExit?, Never>) in
            let queue = DispatchQueue(label: "com.cmuxterm.next.engine-reap.\(pid)")
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            let done = Mutex(false)
            let finish: @Sendable (EngineExit?) -> Void = { exit in
                guard done.withLock({ done in defer { done = true }; return !done }) else { return }
                source.cancel()
                continuation.resume(returning: exit)
            }
            source.setEventHandler {
                // The exit event can come before the status is collectable; this wait then ends as
                // soon as it is.
                finish(collect(pid, blocking: true)?.exit)
            }
            source.resume()
            queue.async { if let done = collect(pid, blocking: false) { finish(done.exit) } }
        }
    }

    private struct Collected { let exit: EngineExit? }

    /// One `waitpid`: nil while the process runs; its exit once reaped (nil exit: not our child).
    private static func collect(_ pid: pid_t, blocking: Bool) -> Collected? {
        var status: Int32 = 0
        while true { // wakeup-allow: repeats only on EINTR, never waits by itself
            // concurrency-allow: blocking only after the process source's exit event, on the reap queue
            let result = waitpid(pid, &status, blocking ? 0 : WNOHANG)
            if result == pid { return Collected(exit: decode(status)) }
            if result == 0 { return nil }
            let failure = errno
            if failure == EINTR { continue }
            if failure != ECHILD { logger.error("engine reap failed errno=\(failure, privacy: .public)") }
            return Collected(exit: nil)
        }
    }

    private static func decode(_ status: Int32) -> EngineExit {
        let signal = status & 0x7f
        return signal == 0 ? .exited((status >> 8) & 0xff) : .signaled(signal)
    }

    private struct AllocationFailed: Error {}

    private static func withCStringArray<Value>(
        _ strings: [String], operation: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> Value
    ) throws -> Value {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        defer { pointers.forEach { free($0) } }
        guard pointers.allSatisfy({ $0 != nil }) else { throw AllocationFailed() }
        pointers.append(nil)
        return try pointers.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { throw AllocationFailed() }
            return try operation(base)
        }
    }
}
