#if DEBUG
import CmuxNextControl
import CmuxNextSettings
import Darwin
import Foundation

/// The helper processes a DEV build's dev knobs ask for (the plan's `processes`: `cmux dev load` for CPU
/// and memory pressure, `cmux app perf sim` for fake agents and busy terminals). A process restarts only
/// when its argv changes (``DevKnobsProcessDiff``), gets SIGTERM when its knob turns off and when the app
/// quits, and is not restarted when it exits by itself (its row then says why). Each one's output goes to
/// `dev-knobs-<id>.log` beside `dev-knobs.json`.
///
/// The pids are kept in `dev-knobs-processes.json`, so a launch after a crash stops the helpers the last
/// one left (only a pid whose executable is still the one it started).
@MainActor
final class DevKnobsProcesses {
    private struct Entry {
        var argv: [String]
        var process: Process?
        var error: String?
    }

    private struct Recorded: Codable {
        var pid: Int32
        var executable: String
    }

    private var entries: [String: Entry] = [:]
    private let folder: URL?
    private let writes: DispatchQueue
    /// After a process starts, stops or exits.
    var onChange: @MainActor () -> Void = {}

    /// - Parameters:
    ///   - folder: Where the logs and the pid file go (the folder of `dev-knobs.json`).
    ///   - writes: The serial queue of the dev knobs' file writes.
    init(folder: URL?, writes: DispatchQueue) {
        self.folder = folder
        self.writes = writes
    }

    private var pidFile: URL? { folder?.appending(path: "dev-knobs-processes.json", directoryHint: .notDirectory) }

    /// Stops the helpers a previous launch left running (it crashed or was killed before its quit).
    func stopLeftovers() {
        // concurrency-allow: one small DEV-only file, read once at launch
        guard let pidFile, let data = try? Data(contentsOf: pidFile),
              let recorded = try? JSONDecoder().decode([Recorded].self, from: data) else { return }
        for entry in recorded where Self.executable(of: entry.pid) == Self.resolved(entry.executable) {
            kill(entry.pid, SIGTERM)
        }
        persist()
    }

    /// Runs exactly `planned`: stops what left the plan or changed, starts what is new or changed.
    func apply(_ planned: [(id: String, argv: [String])]) {
        let running = entries.compactMapValues { $0.process?.isRunning == true ? $0.argv : nil }
        let diff = DevKnobsProcessDiff(running: running, planned: planned)
        for id in diff.stop { terminate(id) }
        let wanted = Set(planned.map(\.id))
        entries = entries.filter { wanted.contains($0.key) }
        for process in diff.start { launch(process.id, argv: process.argv) }
        persist()
        onChange()
    }

    /// SIGTERM to every helper (the app's quit).
    func stopAll() {
        for id in entries.keys { terminate(id) }
        entries.removeAll()
        persist()
    }

    /// `[{id, running, pid?, error?}]`, by id.
    func status() -> [JSONValue] {
        entries.keys.sorted().map { id in
            let entry = entries[id]
            var row: [String: JSONValue] = ["id": .string(id), "running": .bool(entry?.process?.isRunning == true)]
            if let process = entry?.process, process.isRunning { row["pid"] = JSONValue(Int(process.processIdentifier)) }
            if let error = entry?.error { row["error"] = .string(error) }
            return .object(row)
        }
    }

    private func launch(_ id: String, argv: [String]) {
        guard let executable = argv.first else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(argv.dropFirst())
        // This app's socket only (`--app-socket` in argv), never one a terminal it was started from passed down.
        var environment = ProcessInfo.processInfo.environment
        for key in ["CMUX_SOCKET_PATH", "CMUX_BUNDLE_ID", "CMUX_TAG", "ACPMUX_SOCKET"] { environment[key] = nil }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let log = logHandle(id)
        process.standardOutput = log ?? FileHandle.nullDevice
        process.standardError = log ?? FileHandle.nullDevice
        process.terminationHandler = { [weak self] ended in
            let tag = ObjectIdentifier(ended), status = ended.terminationStatus, signaled = ended.terminationReason == .uncaughtSignal
            // task-owner: one hop to record the exit; the entry, not the task, outlives it
            Task { @MainActor [weak self] in self?.exited(id, tag, status: status, signaled: signaled) }
        }
        var entry = Entry(argv: argv, process: process, error: nil)
        do {
            // main-actor-ok: one posix_spawn of a DEV helper when a knob changes
            try process.run()
        } catch {
            entry.process = nil
            entry.error = String(describing: error)
        }
        try? log?.close()
        entries[id] = entry
    }

    private func terminate(_ id: String) {
        guard let process = entries[id]?.process, process.isRunning else { return }
        entries[id]?.process = nil
        process.terminate()
    }

    private func exited(_ id: String, _ tag: ObjectIdentifier, status: Int32, signaled: Bool) {
        guard let process = entries[id]?.process, ObjectIdentifier(process) == tag else { return }
        entries[id]?.process = nil
        entries[id]?.error = signaled ? "ended by signal \(status)" : "exited with status \(status)"
        persist()
        onChange()
    }

    /// `dev-knobs-<id>.log`, truncated at each start.
    private func logHandle(_ id: String) -> FileHandle? {
        guard let folder else { return nil }
        let url = folder.appending(path: "dev-knobs-\(id).log", directoryHint: .notDirectory)
        // main-actor-ok: one create of a DEV helper's log when a knob changes
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { return nil }
        return try? FileHandle(forWritingTo: url)
    }

    private func persist() {
        guard let pidFile else { return }
        let recorded = entries.values.compactMap { entry -> Recorded? in
            guard let process = entry.process, process.isRunning, let executable = entry.argv.first else { return nil }
            return Recorded(pid: process.processIdentifier, executable: executable)
        }
        guard let data = try? JSONEncoder().encode(recorded) else { return }
        writes.async { try? data.write(to: pidFile, options: .atomic) }
    }

    nonisolated private static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// The executable of a live `pid`, nil when it is gone.
    nonisolated private static func executable(of pid: Int32) -> String? {
        guard pid > 0, kill(pid, 0) == 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return resolved(String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }
}
#endif
