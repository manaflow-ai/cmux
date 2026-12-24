import CmuxNextCompat
import CmuxNextSettings
public import Darwin
import Foundation
import os

/// A started or attached helper: the socket to it and, for one cmux started, its pid.
public nonisolated struct RemoteLayerHelperHandle: Sendable {
    public var fd: Int32
    /// 0 for an attached helper.
    public var pid: pid_t
    /// A new build of a helper built on this Mac that the person has not looked at: it runs in Preview, where none of
    /// the person's input reaches it, until they choose Use This Build (PROTOCOL.md, "Which helpers cmux shows").
    public var preview: RemoteLayerHelperSigner?
    /// That build's code is not sealed (``RemoteLayerCode/sealed``): once the person uses it, cmux still asks about each
    /// of its starts, and the Preview strip says so before they choose.
    public var previewNotSealed = false
    /// The app the helper's code is (``RemoteLayerHelperLook/app(containing:)``): the tab shows its icon. Nil for a
    /// bare executable.
    public var app: String?
    /// What it may use of cmux itself, by the person's list and the code that runs.
    public var standing = RemoteLayerHelperStanding()
    /// Where cmux is, when it may use it.
    public var facts: RemoteLayerCmuxFacts?
    /// The helper the person added that this code is, sealed (``RemoteLayerHelperLauncher/sealedHelper(_:)``): the only
    /// code their word on cmux's shortcuts can reach. Nil for any other.
    public var sealedHelper: RemoteLayerAddedHelper?
}

/// Starts or reaches helpers; a seam so tests use a stand-in.
public nonisolated protocol RemoteLayerHelperLaunching: Sendable {
    /// Starts or reaches the helper, off the main thread (it checks files, spawns and connects). `once`: the person
    /// said, on cmux's approval card, to show this added helper this time, though its code is not sealed
    /// (``RemoteLayerHelperLauncher/Failure/notSealed(_:)``).
    func start(_ source: RemoteLayerHelperSource, once: RemoteLayerHelperSigner?) async throws -> RemoteLayerHelperHandle
    /// Calls `ended` once, on a queue of its own, when `pid` ends (reaping it). Never for pid 0.
    func watchExit(of pid: pid_t, ended: @escaping @Sendable (RemoteLayerHelperExit) -> Void)
    /// What the running helper `pid` may use of cmux now, read again from the person's list and its running code, and
    /// where cmux is when it may; the control socket holds it to that from this call on.
    func standing(of pid: pid_t) async -> (RemoteLayerHelperStanding, RemoteLayerCmuxFacts?)
}

nonisolated extension RemoteLayerHelperLaunching {
    /// Starts or reaches the helper with no answer of the person's for this start.
    public func start(_ source: RemoteLayerHelperSource) async throws -> RemoteLayerHelperHandle {
        try await start(source, once: nil)
    }

    /// A stand-in's helpers use nothing of cmux.
    public func standing(of pid: pid_t) async -> (RemoteLayerHelperStanding, RemoteLayerCmuxFacts?) { (RemoteLayerHelperStanding(), nil) }
}

public nonisolated struct RemoteLayerHelperLauncher: RemoteLayerHelperLaunching {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case notExecutable(String)
        case backgroundDisabled
        case socket(Int32)
        case spawn(Int32)
        case connect(String, Int32)
        case notSameUser(String)
        /// macOS cannot start it apart from cmux's privacy permissions (``DisclaimedSpawn``), so it is not started.
        case disclaimUnavailable
        /// Its code has no valid signature, so it cannot be one the person added.
        case notSigned(RemoteLayerSignatureProblem)
        /// The person has not added this helper (PROTOCOL.md, "Which helpers cmux shows").
        case notAdded(RemoteLayerHelperSigner)
        /// A helper the person added, whose process macOS does not keep to code its signer vouches for
        /// (``RemoteLayerCode/sealed``): a library swapped beside it, or one inserted as it starts, would run as the
        /// helper. cmux shows it only when the person says so on the card, for that one start.
        case notSealed(RemoteLayerHelperSigner)
        case notAllowedSource(String)
        /// This cmux itself: another cmux is a helper only by its socket (``RemoteLayerEmbeddedApp``).
        case thisApp(String)

        public var description: String {
            switch self {
            case .backgroundDisabled: "the helper is no longer approved to open at launch"
            case .notExecutable(let path): "\(path) is not an executable"
            case .socket(let error): "could not make a socket (\(String(cString: strerror(error))))"
            case .spawn(let error): "could not start the helper (\(String(cString: strerror(error))))"
            case .connect(let path, let error): "no helper is listening at \(path) (\(String(cString: strerror(error))))"
            case .notSameUser(let path): "the helper at \(path) runs as another user"
            case .disclaimUnavailable: "could not start the helper apart from cmux's privacy permissions"
            case .notSigned(let problem): problem.description
            case .notAdded(let signer): "\(signer.path) is not a helper you added to cmux"
            case .notSealed(let signer):
                "\(signer.path) does not have macOS check the code it loads, so cmux asks the person each time it starts; "
                    + "signing it with the hardened runtime (codesign --options runtime) ends that"
            case .notAllowedSource(let path):
                "\(path) is blocked by Helpers: Allowed Sources. Only sealed helpers signed with Developer ID may start."
            case .thisApp(let path): "\(path) is this cmux: start another cmux with \(RemoteLayerEmbeddedApp.listenArgument) PATH, then open it by --socket"
            }
        }
    }

    /// Where the helpers it starts are listed while they run (the app's: ``RemoteLayerPanes/helpers``).
    let running: RemoteLayerHelperPIDs
    /// The helpers the person added: cmux starts or reaches no other (nil: every helper, tests' stand-ins).
    let approvals: RemoteLayerHelperApprovals?
    /// cmux's own code (this app, a DEV build's sample), by its signature: part of cmux, not added.
    let ownCode: RemoteLayerOwnCode
    let sourcePolicy: RemoteLayerHelperSourcePolicy
    /// Automatic starts must still match this approval before the process can run.
    var backgroundID: String?
    /// A headless diagnostic follows the same admission path, with no socket or daemon grants.
    var diagnosing = false

    public init(running: RemoteLayerHelperPIDs, approvals: RemoteLayerHelperApprovals? = nil, ownCode: RemoteLayerOwnCode = .none,
                sourcePolicy: RemoteLayerHelperSourcePolicy = .init()) {
        self.running = running
        self.approvals = approvals
        self.ownCode = ownCode
        self.sourcePolicy = sourcePolicy
    }

    /// The code at `path` (an app bundle or an executable), checked as ``admit(_:once:)`` checks it; throws unless
    /// cmux shows it, and for this app, wherever its file is. Off the main thread.
    @discardableResult
    private func admit(file path: String, once: RemoteLayerHelperSigner?, sources: RemoteLayerHelperAllowedSources)
        throws -> Result<RemoteLayerCode, RemoteLayerSignatureProblem>? {
        guard approvals != nil || sources != .any else { return nil }
        let read = RemoteLayerCode.file(path)
        if case .success(let code) = read, ownCode.isThisApp(code) { throw Failure.thisApp(path) }
        _ = try admit(read, once: once, launched: true, sources: sources)
        return read
    }

    /// Nil when `read` is cmux's own code or code the person added; a new build of a helper they built on this Mac
    /// and added, which runs in Preview: that build. Throws for any other code. `launched`: cmux starts this code
    /// itself (``RemoteLayerOwnCode/owns(_:launched:)``). Off the main thread.
    func admit(_ read: Result<RemoteLayerCode, RemoteLayerSignatureProblem>, once: RemoteLayerHelperSigner? = nil,
               launched: Bool = false, sources: RemoteLayerHelperAllowedSources = .any) throws -> RemoteLayerHelperSigner? {
        guard approvals != nil || sources != .any else { return nil }
        // Source trust precedes all exemptions, including cmux's own sample, Preview and Show Once.
        let code = try read.mapError { Failure.notSigned($0) }.get()
        guard code.allowed(by: sources) else { throw Failure.notAllowedSource(code.signer.path) }
        guard let approvals, !ownCode.owns(code, launched: launched) else { return nil }
        return try Self.admit(read, approvals: approvals, once: once)
    }

    /// Throws unless `read` is code the person added, or a new build of a helper they built on this Mac and added,
    /// which runs in Preview: that build, else nil. Added code that is not sealed (``RemoteLayerCode/sealed``) is shown
    /// only on the person's word for this start (`once`, the signer the card named): the list names its signer, which
    /// covers its executable alone, and anything could run beside that.
    static func admit(_ read: Result<RemoteLayerCode, RemoteLayerSignatureProblem>, approvals: RemoteLayerHelperApprovals,
                      once: RemoteLayerHelperSigner? = nil) throws -> RemoteLayerHelperSigner? {
        let code: RemoteLayerCode
        switch read {
        case .success(let read): code = read
        case .failure(let problem): throw Failure.notSigned(problem)
        }
        // The signer the person's Add or Use This Build records: each build of a running helper's universal file.
        switch approvals.verdict(for: code) {
        case .added:
            if code.sealed || allows(once, code) { return nil }
            throw Failure.notSealed(code.withFileBuilds().signer)
        case .notAdded: throw Failure.notAdded(code.withFileBuilds().signer)
        // A build in Preview gets none of the person's input until they choose Use This Build on it, sealed or not.
        case .changed: return code.withFileBuilds().signer
        }
    }

    /// Whether the build in Preview (`preview`, nil: none) runs as code that is not sealed, by the same read of the
    /// running code that admitted it.
    static func notSealed(_ preview: RemoteLayerHelperSigner?, _ read: Result<RemoteLayerCode, RemoteLayerSignatureProblem>) -> Bool {
        guard preview != nil, case .success(let code) = read else { return false }
        return !code.sealed
    }

    /// Whether the person's word for one start, about `once`, covers `code`: the same helper's code, by the rule the
    /// list keeps.
    private static func allows(_ once: RemoteLayerHelperSigner?, _ code: RemoteLayerCode) -> Bool {
        guard let once else { return false }
        let entry = RemoteLayerAddedHelper(signer: once, name: "")
        return entry.covers(code.signer) && code.satisfies(entry.requirement)
    }

    /// The executable of `path`: itself, or a bundle's `CFBundleExecutable`.
    public static func executable(for path: String) -> String? {
        var isDirectory: ObjCBool = false
        guard FileManager.checked.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue {
            return Bundle(path: path)?.executablePath
        }
        return FileManager.checked.isExecutableFile(atPath: path) ? path : nil
    }

    @concurrent
    public func start(_ source: RemoteLayerHelperSource, once: RemoteLayerHelperSigner?) async throws -> RemoteLayerHelperHandle {
        switch source {
        case .launch(let path, let arguments): try await launch(path: path, arguments: arguments, once: once)
        case .attach(let socket): try await attach(socket: socket, once: once)
        }
    }

    private func launch(path: String, arguments: [String], once: RemoteLayerHelperSigner?) async throws -> RemoteLayerHelperHandle {
        guard let executable = Self.executable(for: path) else { throw Failure.notExecutable(path) }
        // A launched cmux would start as a whole second cmux beside this one, never as its helper.
        guard executable != Bundle.main.executablePath else { throw Failure.thisApp(path) }
        // What the file may use of cmux decides its variables; the process that runs is asked again below.
        let sources = await sourcePolicy.current()
        let expected = standing(try admit(file: path, once: once, sources: sources), launched: true)
        if let backgroundID, expected.id != backgroundID || expected.openAtLaunch != true {
            throw Failure.backgroundDisabled
        }
        let facts = await handOver(expected)
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw Failure.socket(errno) }
        _ = fcntl(pair[0], F_SETFD, FD_CLOEXEC)
        Self.noSigPipe(pair[0])
        // The helper has its own copy of its end.
        defer { Darwin.close(pair[1]) }
        do {
            var environment = Self.helperEnvironment(from: ProcessInfo.processInfo.environment)
            if expected.helper != nil, let facts { environment.merge(facts.startEnvironment) { _, cmux in cmux } }
            let pid = try Self.spawn(executable: executable, arguments: arguments, socket: pair[1], environment: environment).spawn()
            running.insert(pid)
            // The process that runs must be cmux's own code or code the person added, each by its signature: a file
            // swapped after the check above (the sample's too) is caught here, before the pane shows a frame of it or
            // sends it a key. It is checked stopped, before any of its code runs: started running, other code could
            // pass the socket on and exec the added helper's in its place before this check.
            var preview: RemoteLayerHelperSigner?, sealed: RemoteLayerAddedHelper?
            var notSealed = false
            do {
                let activeSources = await sourcePolicy.current()
                if approvals != nil || activeSources != .any {
                    let code = RemoteLayerCode.process(pid)
                    preview = try admit(code, once: once, launched: true, sources: activeSources)
                    sealed = sealedHelper(code)
                    notSealed = Self.notSealed(preview, code)
                }
            } catch {
                Darwin.kill(pid, SIGKILL)
                watchExit(of: pid) { _ in }
                throw error
            }
            // SECURITY: the socket, then the daemon, hold this pid to the level of the code the kernel runs in it, before it runs.
            let allowed = standing(RemoteLayerCode.process(pid), launched: true)
            if let backgroundID, allowed.id != backgroundID || allowed.openAtLaunch != true || preview != nil {
                Darwin.kill(pid, SIGKILL)
                watchExit(of: pid) { _ in }
                throw Failure.backgroundDisabled
            }
            running.set(allowed.helper, for: pid)
            if allowed.helper != expected.helper, let id = expected.id {
                // The process is not what its file said: the level the daemon was told for the file is taken back.
                _ = await running.handover?.facts(id, expected.name, nil, 0)
            } else if allowed.helper != nil { _ = await handOver(allowed, pid: pid) }
            Darwin.kill(pid, SIGCONT)
            return RemoteLayerHelperHandle(fd: pair[0], pid: pid, preview: preview, previewNotSealed: notSealed,
                                           app: RemoteLayerHelperLook.app(containing: path),
                                           standing: allowed, facts: allowed.helper == expected.helper ? facts : nil, sealedHelper: sealed)
        } catch let refused as Failure {
            Darwin.close(pair[0])
            throw refused
        } catch {
            Darwin.close(pair[0])
            if case DisclaimedSpawn.Failure.spawn(let status) = error { throw Failure.spawn(status) }
            throw Failure.disclaimUnavailable
        }
    }

    /// The variables of cmux's environment a started helper gets; it gets no other (PROTOCOL.md, "Isolation and
    /// safety"). A name ending in `*` stands for every name it begins (`LC_*`: each locale category).
    ///
    /// cmux's environment holds its own `CMUX_*` variables (where its secrets file, its config and its sockets are)
    /// and whatever tokens the shell that started it exported; a helper is another program, and needs none of them.
    /// What it needs to run as the person's program is here: where programs are, who and where the person is
    /// (home, shell, temporary folder), and their language and text encoding.
    static let inheritedEnvironment = ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "LC_*", "__CF_USER_TEXT_ENCODING"]

    /// A started helper's environment: the ``inheritedEnvironment`` part of `environment` (cmux's), and
    /// `CMUX_REMOTE_LAYER_FD=3`, the socket's descriptor.
    static func helperEnvironment(from environment: [String: String]) -> [String: String] {
        var inherited = environment.filter { name, _ in
            inheritedEnvironment.contains { $0.hasSuffix("*") ? name.hasPrefix($0.dropLast()) : name == $0 }
        }
        inherited["CMUX_REMOTE_LAYER_FD"] = "3"
        return inherited
    }

    /// How a helper starts: `socket` as its fd 3, stdin `/dev/null`, stdout and stderr cmux's, no other descriptor
    /// (cmux's own are close-on-exec), stopped until its code is checked, its own process group (a signal to cmux's
    /// group never reaches it), and responsibility disclaimed (``DisclaimedSpawn``): macOS checks the helper's privacy
    /// permissions (Screen Recording, Accessibility, camera, microphone, files) as its own, never as cmux's. cmux holds
    /// Screen Recording and Accessibility for Computer Use; a helper started without the disclaim would get both.
    static func spawn(executable: String, arguments: [String], socket: Int32, environment: [String: String]) -> DisclaimedSpawn {
        DisclaimedSpawn(executable: executable, arguments: arguments, environment: environment,
                        descriptors: [0: .nullInput, 1: .inherit, 2: .inherit, 3: .copy(socket)], ownProcessGroup: true,
                        startSuspended: true)
    }

    private func attach(socket path: String, once: RemoteLayerHelperSigner?) async throws -> RemoteLayerHelperHandle {
        let fd = try Self.connect(socket: path)
        // And only a helper the person added: the code of the process that listens, by the kernel's audit token for it.
        // That code is also the app the tab shows the icon of, never a name the helper gives itself.
        let sources = await sourcePolicy.current()
        let code = Self.listenerCode(fd)
        // cmux's own code by its signature, such as another cmux as this one's helper (``RemoteLayerEmbeddedApp``),
        // needs no adding.
        let preview: RemoteLayerHelperSigner?
        do {
            preview = try admit(code, once: once, sources: sources)
        } catch {
            Darwin.close(fd)
            throw error
        }
        let signed = try? code.get().signer.path
        // A helper reached by its socket is not cmux's child: the socket checks it as any process of the person's
        // (PROTOCOL.md, "Isolation and safety"). It is told its level and where cmux is, as a started one is.
        let allowed = standing(code, launched: false)
        return RemoteLayerHelperHandle(fd: fd, pid: 0, preview: preview, previewNotSealed: Self.notSealed(preview, code),
                                       app: signed.flatMap(RemoteLayerHelperLook.app(containing:)),
                                       standing: allowed, facts: await handOver(allowed), sealedHelper: sealedHelper(code))
    }

    /// The code of the process listening on connected socket `fd`, by the kernel's audit token for it.
    static func listenerCode(_ fd: Int32) -> Result<RemoteLayerCode, RemoteLayerSignatureProblem> {
        guard let token = peerToken(fd) else { return .failure(.gone) }
        return RemoteLayerCode.process(auditToken: token)
    }

    /// A connection to a helper listening at `path`, run by this user. Off the main thread.
    static func connect(socket path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.socket(errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        noSigPipe(fd)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            Darwin.close(fd)
            throw Failure.connect(path, ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else {
            let error = errno
            Darwin.close(fd)
            throw Failure.connect(path, error)
        }
        // The helper sees everything typed into its pane: only a helper of this user may get it.
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
            Darwin.close(fd)
            throw Failure.notSameUser(path)
        }
        return fd
    }

    /// The audit token of the process on the other end of connected socket `fd` (`LOCAL_PEERTOKEN`).
    static func peerToken(_ fd: Int32) -> audit_token_t? {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        return getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0 ? token : nil
    }

    /// A write to a helper that has gone fails with EPIPE instead of killing cmux with SIGPIPE.
    private static func noSigPipe(_ fd: Int32) {
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    public func watchExit(of pid: pid_t, ended: @escaping @Sendable (RemoteLayerHelperExit) -> Void) {
        guard pid > 0 else { return }
        // A process source: the kernel tells the main queue when the pid ends; nothing waits or polls. `once` keeps
        // the source's handler and the check below (for a pid that ended before the source was armed) from both reporting.
        let once = OSAllocatedUnfairLock(initialState: false)
        let reap: @Sendable (Int32) -> Void = { options in
            var status: Int32 = 0
            var result = waitpid(pid, &status, options)
            while result < 0, errno == EINTR { result = waitpid(pid, &status, options) }
            guard result == pid, once.withLock({ fired in defer { fired = true }; return !fired }) else { return }
            running.remove(pid)
            ended((status & 0x7F) == 0 ? .exited((status >> 8) & 0xFF) : .signaled(status & 0x7F))
        }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        source.setEventHandler {
            source.cancel()
            reap(0)
        }
        source.activate()
        // Reaped off the main queue: a helper that ended before the source was armed reports here.
        DispatchQueue.global(qos: .utility).async { reap(WNOHANG) }
    }
}
