public import CmuxNextBrowserCore
import CmuxNextCompat
import CmuxNextComputerUse
import CmuxNextWakeups
import Darwin
import Security
public import Foundation
import os

/// The Screen Sharing helper (plans/cmux-next/screen-sharing-helper.md): the signed app
/// `<app> Helper.app` in `Contents/Library` (`<app> Screen Sharing.app` in builds before
/// 2026-11-22; bundle id `<app id>.screen-sharing` in both), whose executable is the cmux.rd/1 host
/// (`cmux-rd`, cmux-tui/crates/cmux-rd-host). It holds this Mac's Screen Recording and
/// Accessibility grants for screen sharing, so macOS prompts for, lists and restarts the
/// helper, never cmux: a grant never relaunches this app. Each use is a fresh helper process
/// (the permission probe, a request, one session's `serve`), started from its verified copy
/// outside the app with responsibility disclaimed (``SignedHelperLaunch``); closing its stdin,
/// or this app ending, ends it.
public nonisolated final class MacScreenHelper: Sendable {
    /// The helper's executable inside its bundle.
    static let executableName = "cmux-screen-sharing"
    /// Every channel's helper bundle ends with one of these, preferred first: `cmux NIGHTLY
    /// Helper.app` (the name macOS permission alerts show), or `cmux NIGHTLY Screen Sharing.app`
    /// in an app built before the rename. Another bundle may end in " Helper.app": the helper is
    /// the one carrying ``executableName``.
    static let bundleSuffixes = [" Helper.app", " Screen Sharing.app"]

    /// The bundled helper app (`CMUX_NEXT_SCREEN_HELPER_APP` in development), its name without
    /// `.app` (what System Settings lists), and the launch that stages and starts it.
    public let app: URL
    let name: String
    private let launch: SignedHelperLaunch
    /// The staged executable, once staged (a later stage reuses a matching copy anyway).
    private let staged = Mutex<URL?>(nil)
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "mac-screen-helper")

    /// How long a short command (a probe, a request) may take before it is ended.
    private let clock: any Clock<Duration>

    /// `launch` defaults to the copy named by the helper's own bundle id (one per channel: a
    /// NIGHTLY side build carries NIGHTLY's helper, every DEV build the one DEV helper).
    init(app: URL, launch: SignedHelperLaunch? = nil, clock: any Clock<Duration> = ContinuousClock()) {
        self.app = app
        name = String(app.deletingPathExtension().lastPathComponent)
        self.launch = launch ?? .screenSharing(helperBundleID: SignedHelperLaunch.bundleIdentifier(of: app))
        self.clock = clock
    }

    /// This build's helper, or nil when it carries none (a build without the helper serves and
    /// checks permissions in the app, as before the helper). A disk lookup: call it off the main
    /// actor; ``MacScreenShareHost`` keeps the one it found.
    public static func bundled(_ bundle: Bundle = .main) -> MacScreenHelper? {
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["CMUX_NEXT_SCREEN_HELPER_APP"], !path.isEmpty {
            return MacScreenHelper(app: URL(fileURLWithPath: path))
        }
        #endif
        let library = bundle.bundleURL.appending(path: "Contents/Library", directoryHint: .isDirectory)
        guard let names = try? FileManager.checked.contentsOfDirectory(atPath: library.path) else { return nil }
        let sorted = names.sorted()
        for suffix in bundleSuffixes {
            for found in sorted where found.hasSuffix(suffix) {
                let app = library.appending(path: found, directoryHint: .isDirectory)
                if FileManager.checked.isExecutableFile(atPath: app.appending(path: "Contents/MacOS/\(executableName)").path) {
                    return MacScreenHelper(app: app)
                }
            }
        }
        return nil
    }

    /// The installed apps whose helper a build without one runs Computer Use in, in order (cmux-signed-bundle `INSTALLED_APPS`).
    public static let installedApps = ["/Applications/cmux NIGHTLY.app", "/Applications/cmux.app"]

    /// The helper Computer Use runs in: this build's, else an installed cmux's, the one the daemon's worker
    /// runs (computer_use_host/macos.rs `find_helper`). Setup reads and asks for that helper's grants, so a
    /// build without its own helper does not say "no computer use" while agents can use it.
    public static func computerUse(_ bundle: Bundle = .main, installed: [String] = installedApps) -> MacScreenHelper? {
        bundled(bundle) ?? installed.lazy.compactMap { Bundle(path: $0) }.compactMap { bundled($0) }.first
    }

    /// The helper did not start because its verified copy could not be made: the copy out of
    /// the app failed, or the copy failed its code signature check (``SignedHelperLaunch/stage(_:)``,
    /// the Computer Use helper's pinned Developer ID requirement, or the separate helper's
    /// designated requirement). The viewer's card shows this text, so it names the cause.
    struct NotStaged: LocalizedError {
        var helper: String
        var errorDescription: String? {
            String(format: L.t("macScreen.helper.notStaged", "%@ could not be copied out of cmux, or its copy failed its code signature check"), helper)
        }
    }

    /// The executable of the verified copy to start; nil when it cannot be staged (then the
    /// helper does not run: never from inside this app, where macOS would check cmux instead).
    @concurrent func executable() async -> URL? {
        if let url = staged.withLock({ $0 }), FileManager.checked.isExecutableFile(atPath: url.path) { return url }
        guard let copy = await launch.stage(app) else {
            logger.error("the Screen Sharing helper could not be copied out of the app: \(self.app.path, privacy: .public)")
            return nil
        }
        let url = copy.appending(path: "Contents/MacOS/\(Self.executableName)")
        staged.withLock { $0 = url }
        return url
    }

    /// Starts `arguments` (`serve`) with responsibility disclaimed, its stdio on these pipes.
    static func spawn(_ executable: URL, _ arguments: [String], stdin: Pipe, stdout: Pipe, stderr: Pipe) throws -> pid_t {
        let pid = try SignedHelperLaunch.spawn(executable: executable, arguments: arguments,
                                               stdin: stdin.fileHandleForReading.fileDescriptor,
                                               stdout: stdout.fileHandleForWriting.fileDescriptor,
                                               stderr: stderr.fileHandleForWriting.fileDescriptor)
        // The child has its own copies; ours would keep the pipes open past its exit.
        try? stdin.fileHandleForReading.close()
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()
        return pid
    }

    /// This build's helper as the browser's page capture helper (``BrowserCaptureHelper/Lookup``, which
    /// `BrowserSharedStores.application` takes): nil when the build carries none (pages then capture in cmux, as
    /// before). A directory read, off the main actor.
    @concurrent public static func pageCaptureHelper() async -> BrowserCaptureHelper? {
        guard let helper = bundled() else { return nil }
        let readsLocation = Bundle(url: helper.app)?.object(forInfoDictionaryKey: "NSLocationUsageDescription") is String
        return BrowserCaptureHelper(name: helper.name, readsLocation: readsLocation) { await helper.startPageCapture(channel: $0) }
    }

    /// Starts the helper's capture worker for pages' screen shares (`__browser-capture`,
    /// cmux-tui/crates/cmux-rd-host/src/browser_capture.rs) on `channel`, the CEF shim's end of its control socket,
    /// as its stdin and stdout (stderr /dev/null), and reaps it when it exits. The worker checks with the kernel
    /// that this process started it, and exits when the channel closes. Its pid, or nil when it did not start.
    @concurrent func startPageCapture(channel: Int32) async -> Int32? {
        guard let executable = await executable() else { return nil }
        guard let null = FileHandle(forUpdatingAtPath: "/dev/null") else { return nil }
        defer { try? null.close() }
        do {
            let pid = try SignedHelperLaunch.spawn(executable: executable, arguments: ["__browser-capture"], stdin: channel, stdout: channel,
                                                   stderr: null.fileDescriptor)
            SignedHelperLaunch.reap(pid)
            return pid
        } catch {
            logger.error("the page capture worker did not start: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// The helper's own grants, or nil when the helper did not answer.
    package struct Permissions: Decodable, Equatable, Sendable {
        package var screenRecording: Bool
        package var accessibility: Bool

        enum CodingKeys: String, CodingKey {
            case screenRecording = "screen_recording"
            case accessibility
        }
    }

    /// Why a short helper command gave no grants: each its own cause, so a helper that would not
    /// start, one that was ended at the deadline and one that exited without a reading never all
    /// read as the same "no answer" (and never as a grant that is off).
    enum NoAnswer: Equatable, Sendable {
        /// Its verified copy could not be made, or the spawn failed.
        case didNotStart(String)
        /// It gave no answer within the deadline and was ended.
        case timedOut
        /// It exited (`status`, the raw `waitpid` status) without a grants line.
        case exited(status: Int32)

        /// The words `mac_screen` reports for it.
        var reason: String {
            switch self {
            case let .didNotStart(why): "the Screen Sharing helper did not start: \(why)"
            case .timedOut: "the Screen Sharing helper gave no answer within 10 seconds and was ended"
            case let .exited(status):
                (status & 0x7f) == 0 ? "the Screen Sharing helper exited (status \((status >> 8) & 0xff)) without reading its grants"
                    : "the Screen Sharing helper was ended by signal \(status & 0x7f) before reading its grants"
            }
        }
    }

    /// Why the last short command gave no grants; nil after one that answered.
    var lastNoAnswer: NoAnswer? { noAnswer.withLock { $0 } }
    private let noAnswer = Mutex<NoAnswer?>(nil)

    /// `permissions`: a fresh helper reads its own grants and exits (no prompt).
    @concurrent package func permissions() async -> Permissions? {
        await answer(["permissions"])
    }

    /// `request-permission screen-recording|accessibility`: macOS's prompt for the helper, then
    /// the helper's grants (still off until the person answers macOS).
    @concurrent func request(screenRecording: Bool) async -> Permissions? {
        await answer(["request-permission", screenRecording ? "screen-recording" : "accessibility"])
    }

    /// The bundled helper's prompt for `permission` (`screen-recording`, `accessibility`). Bluetooth is not one of
    /// its commands: the Computer Use worker asks for it when iPhone Use's HID link starts (the phone list's next
    /// readiness read, which Allow Bluetooth forces), so this asks nothing for it rather than Accessibility.
    @concurrent static func requestBundledGrant(_ permission: String) async {
        guard let screenRecording = bundledGrantIsScreenRecording(permission) else { return }
        _ = await computerUse()?.request(screenRecording: screenRecording)
    }

    /// Which `request-permission` command asks for `permission`: true for Screen Recording, false for Accessibility,
    /// nil for a grant the helper's command does not ask for (Bluetooth).
    nonisolated static func bundledGrantIsScreenRecording(_ permission: String) -> Bool? {
        switch permission {
        case "screen-recording": true
        case "accessibility": false
        default: nil
        }
    }

    /// Runs one short helper command and decodes its one JSON line. Bounded: a helper that does
    /// not answer within 10 s is ended. No answer is nil, its cause kept in ``lastNoAnswer``.
    @concurrent private func answer(_ arguments: [String]) async -> Permissions? {
        let outcome = await run(arguments)
        noAnswer.withLock { $0 = outcome.failure }
        return try? outcome.get()
    }

    @concurrent private func run(_ arguments: [String]) async -> Result<Permissions, NoAnswerError> {
        switch await response(arguments) {
        case let .failure(error): return .failure(error)
        case let .success(data):
            guard let line = data.split(separator: UInt8(ascii: "\n")).first,
                  let permissions = try? JSONDecoder().decode(Permissions.self, from: Data(line)) else {
                return .failure(.init(.exited(status: 0)))
            }
            return .success(permissions)
        }
    }

    /// The Rust helper uses HOME. A fresh side instance can have a different HOME
    /// from Foundation's account directory. A grant cannot resolve that mismatch.
    package static func matchesSafariDirectory(_ directory: URL, home: String? = ProcessInfo.processInfo.environment["HOME"]) -> Bool {
        let root = home.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.homeDirectoryForCurrentUser
        return root.appending(path: "Library/Safari").standardizedFileURL.path == directory.standardizedFileURL.path
    }

    /// The staged copy's signature must also match the identity we expect
    /// independently of the source bundle's designated requirement.
    private static func trustedForSafari(_ bundle: URL) -> Bool {
        guard let id = Bundle.main.bundleIdentifier, !id.isEmpty,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 }) else { return false }
        let channel = id.hasPrefix("com.cmuxterm.app.debug.") ? "com.cmuxterm.app.debug" : id
        let identifier = channel + ".screen-sharing"
        guard SignedHelperLaunch.bundleIdentifier(of: bundle) == identifier else { return false }
        var text = "anchor apple generic and certificate leaf[subject.OU] = \"7WLXT3NR37\" and identifier \"\(identifier)\""
        #if DEBUG
        // A side instance has a unique bundle ID and a helper pinned to its app's code hash.
        if id.hasPrefix("com.cmuxterm.app.side-"), ProcessInfo.processInfo.environment["CMUX_NEXT_SCREEN_HELPER_APP"] != nil {
            text = "identifier \"\(identifier)\""
        }
        #endif
        var requirement: SecRequirement?
        var code: SecStaticCode?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(bundle as CFURL, [], &code) == errSecSuccess, let code else { return false }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        // concurrency-allow: executed only by the @concurrent helper launch.
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }

    /// Only offer the bundle that actually ran a compatible, authenticated probe.
    /// An older helper, a failed signature check or a failed launch yields no drag target.
    @concurrent package func safariImportAccess(for directory: URL) async -> (app: URL, bookmarks: Bool, history: Bool)? {
        struct Access: Decodable { let bookmarks: String; let history: String }
        guard Self.matchesSafariDirectory(directory),
              let data = try? await response(["__safari-import", "probe"]).get(),
              let access = try? JSONDecoder().decode(Access.self, from: data),
              [access.bookmarks, access.history].contains(where: { $0 == "readable" || $0 == "denied" }),
              let executable = staged.withLock({ $0 }) else { return nil }
        let bundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return (bundle, access.bookmarks == "readable", access.history == "readable")
    }

    @concurrent package func safariImportData(_ store: String) async -> Data? {
        guard ["bookmarks", "history", "history-wal"].contains(store),
              Self.matchesSafariDirectory(FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Safari")) else { return nil }
        return try? await response(["__safari-import", store]).get()
    }

    @concurrent private func response(_ arguments: [String]) async -> Result<Data, NoAnswerError> {
        guard let executable = await executable() else { return .failure(.init(.didNotStart(NotStaged(helper: name).localizedDescription))) }
        // Its stdin and stderr are /dev/null: nothing to send, and nothing of its diagnostics to keep.
        let null = FileHandle(forUpdatingAtPath: "/dev/null")
        guard let null else { return .failure(.init(.didNotStart("/dev/null could not be opened"))) }
        defer { try? null.close() }
        let reader: FileHandle
        let writer: FileHandle
        if arguments.first == "__safari-import" {
            let bundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            guard Self.trustedForSafari(bundle) else { return .failure(.init(.didNotStart("Unverified import helper"))) }
            // The helper verifies the audit token on this socket before writing any data.
            var sockets: [Int32] = [-1, -1]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else {
                return .failure(.init(.didNotStart("Could not open import socket")))
            }
            reader = FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true)
            writer = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
            var enabled: Int32 = 1
            for fd in sockets {
                guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                      setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                    return .failure(.init(.didNotStart("Could not isolate import socket")))
                }
            }
        } else {
            let stdout = Pipe()
            reader = stdout.fileHandleForReading
            writer = stdout.fileHandleForWriting
        }
        let pid: pid_t
        do {
            pid = try SignedHelperLaunch.spawn(executable: executable, arguments: arguments, stdin: null.fileDescriptor,
                                               stdout: writer.fileDescriptor, stderr: null.fileDescriptor)
        } catch {
            logger.error("the Screen Sharing helper did not start: \(String(describing: error), privacy: .public)")
            return .failure(.init(.didNotStart(String(describing: error))))
        }
        try? writer.close()
        // The kill and the reap take turns on `gate`, so the kill never reaches a reused pid.
        let gate = ReapGate(pid: pid)
        let deadline = DemandTimer(owner: "mac-screen-helper.answer-deadline", clock: clock)
        deadline.schedule(after: .seconds(10)) {
            gate.kill()
        }
        // @concurrent, never the main actor. A failed or incomplete transfer is discarded.
        // FileHandle returns nil for a clean EOF with no bytes (an absent Safari WAL).
        // A read error or a nonzero exit must still fail the entire transfer.
        let data = try? (reader.blockingReadToEnd() ?? Data())
        deadline.cancel()
        gate.close()
        try? reader.close()
        var status: Int32 = 0
        // concurrency-allow: @concurrent; the helper closed its stdout, so it is exiting now.
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        guard !gate.killed, status == 0, let data else {
            let cause: NoAnswer = gate.killed ? .timedOut : .exited(status: status)
            logger.error("the Screen Sharing helper gave no answer to \(arguments.first ?? "", privacy: .public): \(cause.reason, privacy: .public)")
            return .failure(.init(cause))
        }
        return .success(data)
    }

    /// ``NoAnswer`` as a `Result` failure.
    struct NoAnswerError: Error {
        var cause: NoAnswer
        init(_ cause: NoAnswer) { self.cause = cause }
    }
}

private nonisolated extension Result where Failure == MacScreenHelper.NoAnswerError {
    var failure: MacScreenHelper.NoAnswer? {
        if case let .failure(error) = self { return error.cause }
        return nil
    }
}

/// A deadline's SIGKILL for a helper that is not reaped yet: ``kill()`` does nothing once
/// ``close()`` ran (before the reap), so it never reaches a pid the system has handed on.
private nonisolated final class ReapGate: Sendable {
    private let pid: pid_t
    // carve-out: a deadline thread and the reaper read these synchronously; an actor hop would race the reap.
    private let reaped = Mutex(false)
    private let ended = Mutex(false)

    init(pid: pid_t) {
        self.pid = pid
    }

    /// The deadline ended the helper.
    var killed: Bool { ended.withLock { $0 } }

    func kill() {
        reaped.withLock {
            guard !$0 else { return }
            _ = Darwin.kill(pid, SIGKILL)
            ended.withLock { $0 = true }
        }
    }

    func close() {
        reaped.withLock { $0 = true }
    }
}
