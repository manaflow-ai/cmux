import CmuxNextCompat
import CmuxNextComputerUse
public import Foundation
import os

/// Reads the files macOS guards with Full Disk Access (Safari's bookmarks, history and cookies).
///
/// Why a helper: macOS ties a Full Disk Access grant to the process it was checked for, so a running
/// cmux that was denied stays denied until it quits (System Settings offers "Quit & Reopen" for all
/// of cmux). Each read first tries this process (a cmux someone already granted keeps working);
/// when macOS refuses it, the Screen Sharing helper (`<app> Helper.app`,
/// ``ScreenSharingHelperBundle``) reads it instead, a fresh process for every call started with
/// responsibility disclaimed (cmux-rd-host `src/protected_files.rs`). Full Disk Access is then the
/// helper's, a grant reaches the next call with no restart, and only the helper is ever named or
/// restarted. The helper reads only Safari's own files and only for a cmux app of its team; the
/// bytes come back on a pipe and are never written to disk.
public nonisolated struct ProtectedFileReader: Sendable {
    /// One read: the bytes, no such file, or refused (no grant for this process or the helper).
    public enum Read: Sendable, Equatable {
        case data(Data)
        case missing
        case denied
    }

    /// The app that holds Full Disk Access for these reads: the helper, nil when this app reads them itself.
    public let holder: URL?
    /// The home whose Safari files the helper reads.
    let home: URL
    private let ask: @Sendable ([String]) async -> HelperAnswer?

    /// What one helper call gave: its exit status and its stdout.
    struct HelperAnswer: Sendable {
        var status: Int32
        var output: Data
    }

    init(holder: URL?, home: URL = FileManager.default.homeDirectoryForCurrentUser,
         ask: @escaping @Sendable ([String]) async -> HelperAnswer?) {
        self.holder = holder
        self.home = home
        self.ask = ask
    }

    /// Reads in this process only (no helper: tests, a build without one).
    public static let inProcess = ProtectedFileReader(holder: nil) { _ in nil }

    /// This build's: its helper when it carries one, else ``inProcess``.
    public static let shared: ProtectedFileReader = {
        guard let helper = ScreenSharingHelperBundle.bundled() else { return .inProcess }
        let client = HelperClient(helper: helper)
        return ProtectedFileReader(holder: helper.app) { await client.run($0) }
    }()

    /// ``shared``'s holder, looked up off the caller's actor (the first use lists the app's `Contents/Library`).
    @concurrent public static func sharedHolder() async -> URL? { shared.holder }

    /// The files the helper reads, home-relative (the Rust list, `protected_files::allowed_files`).
    static let helperFolders = ["Library/Safari", "Library/SafariTechnologyPreview",
                                "Library/Containers/com.apple.Safari/Data/Library/Safari",
                                "Library/Containers/com.apple.SafariTechnologyPreview/Data/Library/Safari"]
    static let helperFolderFiles = ["Bookmarks.plist", "History.db", "History.db-wal"]
    static let helperCookieFiles = ["Library/Containers/com.apple.Safari/Data/Library/Cookies/Cookies.binarycookies",
                                    "Library/Containers/com.apple.SafariTechnologyPreview/Data/Library/Cookies/Cookies.binarycookies"]

    /// Whether the helper would read `url` (one of Safari's files under `home`).
    public static func helperReads(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        let allowed = helperFolders.flatMap { folder in helperFolderFiles.map { "\(folder)/\($0)" } } + helperCookieFiles
        let path = url.standardizedFileURL.path.lowercased()
        return allowed.contains { home.appending(path: $0).standardizedFileURL.path.lowercased() == path }
    }

    /// `url`'s access: this process's, else (refused here) the helper's.
    @concurrent public func probe(_ urls: [URL]) async -> [URL: FileAccess] {
        var result: [URL: FileAccess] = [:]
        for url in urls { result[url] = FileAccess.probe(url) }
        let asked = urls.filter { result[$0] == .denied && holder != nil && Self.helperReads($0, home: home) }
        guard !asked.isEmpty, let answer = await ask(["probe"] + asked.map(\.path)), answer.status == 0,
              let line = answer.output.split(separator: UInt8(ascii: "\n")).first,
              let decoded = try? JSONDecoder().decode(ProbeLine.self, from: Data(line)) else { return result }
        for file in decoded.files {
            guard let url = asked.first(where: { $0.path == file.path }) else { continue }
            result[url] = switch file.access {
            case "readable": .readable
            case "missing": .missing
            default: .denied
            }
        }
        return result
    }

    private struct ProbeLine: Decodable {
        struct File: Decodable {
            var path: String
            var access: String
        }

        var files: [File]
    }

    /// `url`'s bytes: read here, else (refused here) by the helper.
    @concurrent public func read(_ url: URL) async -> Read {
        switch FileAccess.probe(url) {
        case .missing: return .missing
        case .readable:
            // concurrency-allow: callers read off the main actor (an import's run, a sync's read).
            if let data = try? Data(blockingContentsOf: url) { return .data(data) }
            return .denied
        case .denied:
            guard holder != nil, Self.helperReads(url, home: home), let answer = await ask(["read", url.path]) else { return .denied }
            return Self.read(answer)
        }
    }

    /// The helper's answer to `read` (its exit codes: cmux-rd-host `protected_files`).
    static func read(_ answer: HelperAnswer) -> Read {
        switch answer.status {
        case 0: .data(answer.output)
        case 10: .missing
        default: .denied
        }
    }
}

/// Starts the helper's verified copy for one `__protected-files` call and collects its output.
private nonisolated final class HelperClient: Sendable {
    private let helper: ScreenSharingHelperBundle
    private let launch: SignedHelperLaunch
    private let staged = Mutex<URL?>(nil)
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "protected-files")

    init(helper: ScreenSharingHelperBundle) {
        self.helper = helper
        launch = .screenSharing(helperBundleID: SignedHelperLaunch.bundleIdentifier(of: helper.app))
    }

    @concurrent func run(_ arguments: [String]) async -> ProtectedFileReader.HelperAnswer? {
        let executable: URL
        if let url = staged.withLock({ $0 }), FileManager.checked.isExecutableFile(atPath: url.path) {
            executable = url
        } else {
            // Never from inside this app's bundle: macOS would check cmux instead of the helper.
            guard let copy = await launch.stage(helper.app) else {
                logger.error("the helper could not be staged for a protected read")
                return nil
            }
            executable = copy.appending(path: "Contents/MacOS/\(ScreenSharingHelperBundle.executableName)")
            staged.withLock { $0 = executable }
        }
        guard let null = FileHandle(forUpdatingAtPath: "/dev/null") else { return nil }
        defer { try? null.close() }
        let stdout = Pipe()
        let pid: pid_t
        do {
            pid = try SignedHelperLaunch.spawn(executable: executable, arguments: ["__protected-files"] + arguments,
                                               stdin: null.fileDescriptor, stdout: stdout.fileHandleForWriting.fileDescriptor,
                                               stderr: null.fileDescriptor)
        } catch {
            logger.error("the helper did not start: \(String(describing: error), privacy: .public)")
            return nil
        }
        try? stdout.fileHandleForWriting.close()
        let reader = stdout.fileHandleForReading
        // concurrency-allow: @concurrent; the helper reads one local file and exits (its output ends at EOF).
        let output = (try? reader.blockingReadToEnd()) ?? nil
        try? reader.close()
        var status: Int32 = 0
        // concurrency-allow: @concurrent; the helper closed its stdout, so it is exiting now.
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        let exited = (status & 0x7f) == 0
        return ProtectedFileReader.HelperAnswer(status: exited ? (status >> 8) & 0xff : -1, output: output ?? Data())
    }
}
