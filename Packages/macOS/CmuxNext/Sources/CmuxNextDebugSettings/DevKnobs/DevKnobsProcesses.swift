#if DEBUG
import CmuxNextControl
import CmuxNextSettings
import CmuxNextWakeups
import Darwin
import Foundation

/// The helper processes a DEV build's dev knobs ask for (the plan's `processes`: `cmux dev load` for CPU
/// and memory pressure, `cmux app perf sim` for fake agents and busy terminals). A process restarts only
/// when its argv changes (``DevKnobsProcessDiff``), gets SIGTERM when its knob turns off, and is not restarted
/// when it exits by itself (its row then says why). Each one's output goes to `dev-knobs-<id>.log` beside
/// `dev-knobs.json`: `/bin/sh` opens the file and execs the helper, so the app opens no file on the main thread.
///
/// A crashed app leaves nothing behind: both helpers end by themselves when their parent goes (they
/// watch it), so the app keeps no pid file and never looks at other processes.
@MainActor
final class DevKnobsProcesses {
    private struct Entry {
        var argv: [String]
        var process: Process?
        var error: String?
    }

    private var entries: [String: Entry] = [:]
    private let folder: URL?
    private let launcher = ProcessLauncher(label: "com.cmuxterm.next.dev-knobs", priority: .bestEffort)
    /// After a process starts, stops or exits.
    var onChange: @MainActor () -> Void = {}

    /// - Parameters:
    ///   - folder: Where the logs go (the folder of `dev-knobs.json`).
    init(folder: URL?) {
        self.folder = folder
    }

    /// Runs exactly `planned`: stops what left the plan or changed, starts what is new or changed.
    func apply(_ planned: [(id: String, argv: [String])]) {
        let running = entries.compactMapValues { $0.process?.isRunning == true ? $0.argv : nil }
        let diff = DevKnobsProcessDiff(running: running, planned: planned)
        for id in diff.stop { terminate(id) }
        let wanted = Set(planned.map(\.id))
        entries = entries.filter { wanted.contains($0.key) }
        for process in diff.start { launch(process.id, argv: process.argv) }
        onChange()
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
        guard !argv.isEmpty else { return }
        let log = folder?.appending(path: "dev-knobs-\(id).log", directoryHint: .notDirectory).path ?? "/dev/null"
        // main-actor-ok(NSProcess): ProcessLauncher configures and spawns this helper on its utility queue.
        let process = Process()
        // `sh -c SCRIPT LOG ARGV...`: $0 is the log, "$@" the helper; exec keeps the helper's pid the one recorded here.
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", #"exec "$@" >"$0" 2>&1"#, log] + argv
        // This app's socket only (`--app-socket` in argv), never one a terminal it was started from passed down.
        var environment = ProcessInfo.processInfo.environment
        for key in ["CMUX_SOCKET_PATH", "CMUX_BUNDLE_ID", "CMUX_TAG", "ACPMUX_SOCKET"] { environment[key] = nil }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.terminationHandler = { [weak self] ended in
            let tag = ObjectIdentifier(ended), status = ended.terminationStatus, signaled = ended.terminationReason == .uncaughtSignal
            // Foundation calls this on a thread of its own: the exit is recorded on the main thread.
            MainDelivery().run { [weak self] in self?.exited(id, tag, status: status, signaled: signaled) }
        }
        entries[id] = Entry(argv: argv, process: process, error: nil)
        launcher.launch(process) { [weak self] error in
            MainDelivery().run { [weak self] in
                guard let self else { return }
                self.entries[id]?.process = nil
                self.entries[id]?.error = String(describing: error)
                self.onChange()
            }
        }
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
        onChange()
    }
}
#endif
