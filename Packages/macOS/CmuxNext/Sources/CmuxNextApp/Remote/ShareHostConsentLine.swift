import AppKit
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextServer
import CmuxNextWakeups
import CryptoKit
import Darwin
import Foundation
import os

/// One connection to this Mac's share host (`cmux share-host serve`) on its device channel
/// (`<node home>/share-host/device.sock`, cmux-tui `cmux-share-host` `channel.rs`) for the consent
/// record of Settings > Devices: `capabilities`, `consent.get`, `consent.set`, and the person proof
/// (`person.challenge` / `person.holds` / `person.prove` / `person.enroll`). One JSON object per line
/// both ways, answered in order on the same connection.
///
/// SECURITY:
/// - The peer is read on the connected descriptor (``UnixSocketPeer``): it must run as this user, or the
///   app closes before the first byte.
/// - The person key lives in this process's memory only (``ShareHostPersonKey``). It reaches a share host
///   on one of two paths: `person.enroll` on the socket, sent only to a peer signed by this app's own Team
///   ID (the share host takes it only from the Team-signed app that contains it), or the stdin of a
///   `cmux share-host serve --person-key-fd 0` this app starts (``ShareHostServeChild``; an unsigned share
///   host takes its key only there).
/// - `person.prove`'s answer is trusted only after `person.holds` showed that the share host holds this
///   app's key: whatever listens on the socket path could answer `person: true`.
/// - A grant's bytes go out only through its ``JoinConsentGrantTicket`` on the socket queue; a stale
///   ticket sends nothing and closes the line.
@MainActor
final class ShareHostConsentLine: JoinConsentLine {
    private let socket: ShareHostDeviceSocket
    private(set) var isPerson = false
    private(set) var supportsConsent = false
    private(set) var readError: String?
    private var notPersonWhy: String?
    private var foreignPath: String?

    var notProven: JoinConsentUnread? {
        isPerson ? nil : .notProven(foreignPath: foreignPath, why: notPersonWhy ?? "not the person's")
    }

    private init(socket: ShareHostDeviceSocket) {
        self.socket = socket
    }

    /// This build's node home, under the user's home from the password entry (`getpwuid`): `~/.acpmux` for
    /// NIGHTLY (the home the launchd job's share host serves), else `~/.acpmux/builds/<build key>`
    /// (cmux-tui `BuildIdentity::acpmux_home`), so a DEV or other tagged build never binds NIGHTLY's socket
    /// or runs its hub link.
    nonisolated static var nodeHome: String? {
        guard let home = getpwuid(geteuid())?.pointee.pw_dir else { return nil }
        return nodeHome(userHome: String(cString: home), build: BuildIdentity(bundle: .main))
    }

    nonisolated static func nodeHome(userHome: String, build: BuildIdentity) -> String {
        let shared = userHome + "/.acpmux"
        return usesSharedNodeHome(build) ? shared : shared + "/builds/" + build.key
    }

    /// Whether `build` serves the shared node home `~/.acpmux` (NIGHTLY, or a process outside any bundle).
    nonisolated static func usesSharedNodeHome(_ build: BuildIdentity) -> Bool {
        build.keepsSharedRoots || build.kind == .unbundled
    }

    /// The device channel's socket: `<node home>/share-host/device.sock`.
    nonisolated static var socketPath: String? { nodeHome.map { $0 + "/share-host/device.sock" } }

    /// Opens the line. When no share host answers, or one answers that does not hold this app's person key
    /// and cannot take it on the socket, the app starts its own `cmux share-host serve` with the key
    /// (``ShareHostServeChild``, once per launch) and opens again: every build type can grant (lead decision,
    /// lane D4). The bundled `cmux` is `cli`.
    static func open(cli: URL?) async -> JoinConsentOpen {
        let first = await connect()
        switch first {
        case .line(let line as ShareHostConsentLine):
            // A share host that proved the person, or has no consent calls, stays.
            guard line.supportsConsent, !line.isPerson else { return first }
        case .line:
            return first
        case .failed(let why):
            // Only when nothing listens: a slow share host keeps its socket.
            guard case .notRunning = why else { return first }
        }
        guard let cli, let path = socketPath, let started = await ShareHostServeChild.shared.start(cli: cli, socketPath: path),
              started else { return first }
        if case .line(let line) = first { line.close() }
        return await connect()
    }


    /// Connects, reads the capabilities and proves the person when the share host holds this app's key
    /// or may take it.
    static func connect(path: String? = socketPath, deadline: Duration = .seconds(5)) async -> JoinConsentOpen {
        guard let path, FileManager.default.fileExists(atPath: path) else { return .failed(.notRunning(path: path)) }
        let opened = await ShareHostDeviceSocket.connect(path: path, deadline: deadline)
        let socket: ShareHostDeviceSocket
        switch opened {
        case .success(let value): socket = value
        case .failure(.unreachable): return .failed(.notRunning(path: path))
        case .failure(.refused(let why)): return .failed(.refused(why))
        }
        let line = ShareHostConsentLine(socket: socket)
        guard let capabilities = await socket.call("capabilities")?.result?["capabilities"] as? [String] else {
            line.close()
            return .failed(.noAnswer)
        }
        line.supportsConsent = capabilities.contains("machine-consent-v1")
        if line.supportsConsent, capabilities.contains("person-proof-v1") {
            await line.prove()
        } else if line.supportsConsent {
            line.notPersonWhy = "the share host has no person proof"
        }
        return .line(line)
    }

    /// Proves the person when the share host holds this app's key; a peer signed by this app's team that
    /// does not hold it yet gets it with `person.enroll` first.
    ///
    /// SECURITY: only to a peer that is this app's own share host: signed by this app's team, or the
    /// `share-host serve` child this app started (its pid). Any other same-user process on the socket path
    /// could relay the challenge to the real share host and become the person on its own connection.
    private func prove() async {
        let peer = socket.peer
        let teamSigned = CodeSigningTeam.current().map { peer.signed(team: $0) } ?? false
        guard teamSigned || ShareHostServeChild.shared.pid == peer.pid else {
            foreignPath = peer.executablePath
            notPersonWhy = "the share host on the socket is not this app's"
            return
        }
        let key = ShareHostPersonKey.current
        if await holds(key) {
            _ = await proveOnce(key: key)
            return
        }
        if teamSigned {
            guard await socket.call("person.enroll", ["key": key])?.result != nil else {
                notPersonWhy = "the share host did not take this app's person key: \(socket.lastError ?? "no answer")"
                return
            }
            if await holds(key) { _ = await proveOnce(key: key) }
            return
        }
        notPersonWhy = "the share host does not hold this app's person key"
    }

    /// `person.holds`: the share host's HMAC over its instance and a fresh nonce matches this app's key.
    private func holds(_ key: String) async -> Bool {
        let nonce = ShareHostPersonKey.nonce()
        guard let answer = await socket.call("person.holds", ["nonce": nonce])?.result,
              let instance = answer["instance"] as? String, let proof = answer["proof"] as? String,
              let expected = ShareHostPersonKey.holdsProof(key: key, instance: instance, nonce: nonce) else { return false }
        return ShareHostPersonKey.same(proof, expected)
    }

    private func proveOnce(key: String) async -> Bool {
        guard let challenge = await socket.call("person.challenge")?.result,
              let nonce = challenge["nonce"] as? String, let connection = challenge["connection"] as? String,
              let proof = ShareHostPersonKey.proof(key: key, nonce: nonce, connection: connection) else {
            notPersonWhy = "the share host sent no person challenge"
            return false
        }
        isPerson = (await socket.call("person.prove", ["proof": proof])?.result?["person"] as? Bool) ?? false
        if !isPerson { notPersonWhy = "the share host refused the proof: \(socket.lastError ?? "no answer")" }
        return isPerson
    }

    func read() async -> JoinConsentRecord? {
        guard let reply = await socket.call("consent.get") else {
            readError = socket.lastError
            return nil
        }
        guard let result = reply.result, let record = JoinConsentRecord.parse(result) else {
            readError = reply.error ?? "no consent record in the answer"
            return nil
        }
        readError = nil
        return record
    }

    func set(_ surface: JoinConsentSurface, granted: Bool, ticket: JoinConsentGrantTicket?) async -> JoinConsentRecord? {
        let params: [String: Any] = ["surface": surface.rawValue, "granted": granted]
        // SECURITY: a grant is written only through its ticket; a revoke has none.
        if granted, ticket == nil { return nil }
        let gate: (@Sendable (() -> Void) -> Bool)? = ticket.map { ticket in { @Sendable bytes in ticket.write(bytes) } }
        let reply = await socket.call("consent.set", params, gate: gate)
        guard let reply, let result = reply.result, let record = JoinConsentRecord.parse(result) else {
            readError = reply?.error ?? socket.lastError
            return nil
        }
        return record
    }

    func close() {
        socket.close()
    }
}

/// The `cmux share-host serve --person-key-fd 0` this app starts when the share host on the socket cannot
/// take its person key (an unsigned DEV share host, another install's, or none). It binds the device
/// channel of this build's node home (``ShareHostConsentLine/nodeHome``). Only NIGHTLY's is the shared
/// `~/.acpmux` the launchd job serves: NIGHTLY boots that job out first (one share host per home) and
/// bootstraps it again when the app quits. Any other build has a home of its own and never touches the
/// job, NIGHTLY's socket or NIGHTLY's consent record. Once per launch.
/// Known gap: after an app crash the child keeps running and the job stays out until the next launch or
/// login (the share host has no exit-with-parent yet).
@MainActor
final class ShareHostServeChild {
    static let shared = ShareHostServeChild()
    private var process: Process?
    private var tried = false
    private var quitObserver: (any NSObjectProtocol)?
    /// The launchd job this app stopped to take the socket; bootstrapped again when the app quits.
    private var stoppedJob: String?
    private static let jobLabel = "com.cmuxterm.share-host"

    /// The running child's pid: the only unsigned share host this app proves to.
    var pid: pid_t? { process.flatMap { $0.isRunning ? $0.processIdentifier : nil } }

    /// Starts the child and waits (bounded) until the socket at `socketPath` is a new one. Nil when it was
    /// already tried this launch; false when it did not start or bind in time.
    func start(cli: URL, socketPath: String) async -> Bool? {
        guard !tried else { return nil }
        tried = true
        let before = Self.inode(socketPath)
        // One share host per node home: the launchd job's stops while this app's runs (both would run the
        // hub link for one device), and starts again when the app quits. Only when this app's node home is
        // the job's: a build with its own home never stops a job it did not start.
        if ShareHostConsentLine.usesSharedNodeHome(BuildIdentity(bundle: .main)) {
            stoppedJob = Self.stopLaunchdJob()
        }
        let process = Process()
        process.executableURL = cli
        process.arguments = ["share-host", "serve", "--person-key-fd", "0"]
        // This build's node home, named: never one inherited from another app's terminal.
        var environment = ProcessInfo.processInfo.environment
        environment["ACPMUX_HOME"] = nil
        guard let home = ShareHostConsentLine.nodeHome else {
            restartLaunchdJob()
            return false
        }
        environment["ACPMUX_HOME"] = home
        process.environment = environment
        let keyPipe = Pipe()
        process.standardInput = keyPipe
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            restartLaunchdJob()
            return false
        }
        // The key goes only down this pipe, then it closes: never argv, environment or a file. A child that
        // already exited must not SIGPIPE the app.
        _ = fcntl(keyPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? keyPipe.fileHandleForWriting.write(contentsOf: Data((ShareHostPersonKey.current + "\n").utf8))
        try? keyPipe.fileHandleForWriting.close()
        self.process = process
        quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                              queue: .main) { _ in
            MainActor.assumeIsolated { ShareHostServeChild.shared.stop() }
        }
        return await Self.waitForNewSocket(socketPath, replacing: before, deadline: .seconds(5))
    }

    /// Ends the child and gives the socket back to the launchd job's share host.
    func stop() {
        if let process, process.isRunning { process.terminate() }
        process = nil
        restartLaunchdJob()
    }

    /// `launchctl bootout` of the share host's LaunchAgent when it is installed; its plist path, or nil.
    private static func stopLaunchdJob() -> String? {
        guard let home = getpwuid(geteuid())?.pointee.pw_dir else { return nil }
        let plist = String(cString: home) + "/Library/LaunchAgents/\(jobLabel).plist"
        guard FileManager.default.fileExists(atPath: plist) else { return nil }
        launchctl(["bootout", "gui/\(getuid())/\(jobLabel)"], wait: true)
        return plist
    }

    private func restartLaunchdJob() {
        guard let plist = stoppedJob else { return }
        stoppedJob = nil
        Self.launchctl(["bootstrap", "gui/\(getuid())", plist], wait: false)
    }

    private static func launchctl(_ arguments: [String], wait: Bool) {
        let run = Process()
        run.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        run.arguments = arguments
        run.standardOutput = FileHandle.nullDevice
        run.standardError = FileHandle.nullDevice
        guard (try? run.run()) != nil else { return }
        if wait { run.waitUntilExit() }
    }

    nonisolated private static func inode(_ path: String) -> ino_t? {
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK else { return nil }
        return info.st_ino
    }

    /// Event-driven: the share-host folder's changes (``FolderChanges``), bounded by `deadline`.
    nonisolated private static func waitForNewSocket(_ path: String, replacing before: ino_t?, deadline: Duration) async -> Bool {
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                let changes = await FolderChanges(folders: [folder]).events()
                // A bind before the watch was armed sends no event: look once now.
                if let now = inode(path), now != before { return true }
                for await _ in changes {
                    if let now = inode(path), now != before { return true }
                }
                return false
            }
            group.addTask {
                // A bounded wait for a process start, not synchronization: the folder watch above decides.
                try? await Task.sleep(for: deadline)
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
    }
}

/// This launch's person key for the share host: 32 random bytes as lowercase hex, made on first use and
/// kept in memory only (never a file, log, environment or argv).
nonisolated enum ShareHostPersonKey {
    static let current: String = randomHex(32)

    static func nonce() -> String { randomHex(16) }

    private static func randomHex(_ count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &generator)) }.joined()
    }

    /// `person.prove`'s proof: lowercase hex HMAC-SHA256(key, "acpmux-person-v1" 0 "unix" 0 nonce 0 connection).
    static func proof(key: String, nonce: String, connection: String) -> String? {
        tagged(key: key, label: "acpmux-person-v1", parts: ["unix", nonce, connection])
    }

    /// `person.holds`'s expected proof: HMAC-SHA256(key, "acpmux-person-holds-v1" 0 instance 0 nonce).
    static func holdsProof(key: String, instance: String, nonce: String) -> String? {
        tagged(key: key, label: "acpmux-person-holds-v1", parts: [instance, nonce])
    }

    /// Constant-time comparison of two hex strings.
    static func same(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func tagged(key: String, label: String, parts: [String]) -> String? {
        guard let keyBytes = hexBytes(key), keyBytes.count == 32 else { return nil }
        var message = Data(label.utf8)
        for part in parts {
            message.append(0)
            message.append(Data(part.utf8))
        }
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: keyBytes))
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    private static func hexBytes(_ hex: String) -> Data? {
        guard hex.count.isMultiple(of: 2) else { return nil }
        var bytes = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }
}

/// The device channel's unix socket: blocking reads and writes on one serial queue, every call bounded
/// by the connection's deadline (`SO_RCVTIMEO` / `SO_SNDTIMEO`).
nonisolated final class ShareHostDeviceSocket: Sendable {
    enum Failure: Error { case unreachable, refused(String) }

    struct Reply: @unchecked Sendable {
        let result: [String: Any]?
        let error: String?
    }

    let peer: UnixSocketPeer
    private let descriptor: Int32
    private let queue = DispatchQueue(label: "cmux.share-host.device-channel")
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var closed = false
        var nextID = 0
        var buffer = Data()
        var lastError: String?
    }

    var lastError: String? { state.withLockUnchecked { $0.lastError } }

    private init(descriptor: Int32, peer: UnixSocketPeer) {
        self.descriptor = descriptor
        self.peer = peer
    }

    static func connect(path: String, deadline: Duration) async -> Result<ShareHostDeviceSocket, Failure> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: connectNow(path: path, deadline: deadline))
            }
        }
    }

    private static func connectNow(path: String, deadline: Duration) -> Result<ShareHostDeviceSocket, Failure> {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failure(.refused("no socket: errno \(errno)")) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let fits = withUnsafeMutableBytes(of: &address.sun_path) { buffer -> Bool in
            let bytes = Array(path.utf8)
            guard bytes.count < buffer.count else { return false }
            buffer.copyBytes(from: bytes)
            return true
        }
        guard fits else {
            Darwin.close(fd)
            return .failure(.refused("the socket path is too long"))
        }
        var noSignal: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        let seconds = deadline.components.seconds
        var timeout = timeval(tv_sec: Int(max(seconds, 1)), tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            let code = errno
            Darwin.close(fd)
            return .failure(code == ECONNREFUSED || code == ENOENT ? .unreachable : .refused("connect failed: errno \(code)"))
        }
        // SECURITY: the peer of this very descriptor, before the first byte.
        guard let peer = UnixSocketPeer(descriptor: fd) else {
            Darwin.close(fd)
            return .failure(.refused("the share host's process could not be read"))
        }
        guard peer.uid == geteuid() else {
            Darwin.close(fd)
            return .failure(.refused("the share host socket belongs to another user"))
        }
        return .success(ShareHostDeviceSocket(descriptor: fd, peer: peer))
    }

    /// One request and its answer; nil when the line closed, timed out, or a gate refused the write.
    /// With `gate`, the bytes go out only inside it (a grant's ticket), on this queue.
    func call(_ method: String, _ params: [String: Any]? = nil,
              gate: (@Sendable (() -> Void) -> Bool)? = nil) async -> Reply? {
        let frame: Data? = state.withLockUnchecked { state in
            guard !state.closed else { return nil }
            state.nextID += 1
            var object: [String: Any] = ["id": state.nextID, "method": method]
            if let params { object["params"] = params }
            guard var data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
            data.append(0x0A)
            return data
        }
        guard let frame else { return nil }
        let box = UncheckedFrame(frame)
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: exchange(box.data, gate: gate))
            }
        }
    }

    private func exchange(_ frame: Data, gate: (@Sendable (() -> Void) -> Bool)?) -> Reply? {
        guard !state.withLockUnchecked({ $0.closed }) else { return nil }
        var wrote = false
        let write = { wrote = self.writeAll(frame) }
        if let gate {
            guard gate(write) else {
                fail("the grant was stale; nothing was sent")
                return nil
            }
        } else {
            write()
        }
        guard wrote, let line = readLine(),
              let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else {
            fail("the share host closed the line or did not answer")
            return nil
        }
        if object["ok"] as? Bool == true {
            return Reply(result: object["result"] as? [String: Any] ?? [:], error: nil)
        }
        let message = (object["error"] as? [String: Any])?["message"] as? String ?? "refused"
        state.withLockUnchecked { $0.lastError = message }
        return Reply(result: nil, error: message)
    }

    private func writeAll(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(descriptor, base + offset, raw.count - offset, 0)
                if sent < 0, errno == EINTR { continue }
                guard sent > 0 else { return false }
                offset += sent
            }
            return true
        }
    }

    private func readLine() -> Data? {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let line = state.withLockUnchecked({ state -> Data? in
                guard let newline = state.buffer.firstIndex(of: 0x0A) else { return nil }
                let line = Data(state.buffer[state.buffer.startIndex..<newline])
                state.buffer.removeSubrange(state.buffer.startIndex...newline)
                return line
            }) { return line }
            let count = Darwin.recv(descriptor, &chunk, chunk.count, 0)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            let tooLong = state.withLockUnchecked { state -> Bool in
                state.buffer.append(contentsOf: chunk[0..<count])
                return state.buffer.count > 1 << 20
            }
            if tooLong { return nil }
        }
    }

    private func fail(_ why: String) {
        state.withLockUnchecked { $0.lastError = why }
        close()
    }

    func close() {
        let shouldClose = state.withLockUnchecked { state -> Bool in
            guard !state.closed else { return false }
            state.closed = true
            return true
        }
        if shouldClose { Darwin.shutdown(descriptor, SHUT_RDWR) }
    }

    deinit {
        Darwin.close(descriptor)
    }

    private struct UncheckedFrame: @unchecked Sendable {
        let data: Data
        init(_ data: Data) { self.data = data }
    }
}
