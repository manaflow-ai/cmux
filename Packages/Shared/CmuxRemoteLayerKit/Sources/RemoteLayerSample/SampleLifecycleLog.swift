import CmuxRemoteLayerKit
import Foundation

/// The sample's lifecycle log: one file per process, ~/Library/Logs/cmux-helper-sample/<pid>.log, a line per event with
/// its time, so a run of the helper (a background start at cmux's launch, panes opened and closed, idle, quit) can be
/// read afterwards with the panes gone. Every surface state with its reason, every app lifecycle event with
/// `isActive`/`isIdle` as the SDK holds them after it, and the quit.
@MainActor
final class SampleLifecycleLog {
    let path: String
    private let handle: FileHandle?
    private let stamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    init(directory: URL = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/cmux-helper-sample")) {
        path = directory.appending(path: "\(getpid()).log").path
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: nil)
        handle = FileHandle(forWritingAtPath: path)
        _ = try? handle?.seekToEnd()
    }

    func write(_ line: String) {
        // Written through at once: a crash, a kill after willQuit or cmux's restart must not lose the last lines.
        handle?.write(Data("\(stamp.string(from: Date())) \(line)\n".utf8))
    }

    /// Logs everything the helper hears about its process and its panes.
    func follow(_ helper: RemoteLayerHelper) {
        let state = { [weak helper] in "isActive=\(helper?.isActive ?? false) isIdle=\(helper?.isIdle ?? false)" }
        write("start pid=\(getpid()) args=\(CommandLine.arguments.dropFirst().joined(separator: " "))")
        helper.onConnection = { [weak self] connected in
            self?.write("connection \(connected ? "connected" : "disconnected") \(state())")
        }
        helper.onSurfaceOpen = { [weak self] open in
            self?.write("surface.open id=\(open.id) focused=\(open.focus.focused) args=\(open.args.joined(separator: " ")) \(state())")
        }
        helper.onSurfaceState = { [weak self] surface in
            self?.write("surface id=\(surface.id) state=\(surface.state.rawValue) reason=\(surface.reason?.rawValue ?? "none") \(state())")
        }
        helper.onSurfaceClosed = { [weak self] close in
            self?.write("surface.close id=\(close.id) reason=\(close.reason ?? "none") \(state())")
        }
        helper.onLifecycle = { [weak self] lifecycle in
            var detail = ""
            if let appearance = lifecycle.appearance { detail += " dark=\(appearance.dark)" }
            if let access = lifecycle.access { detail += " access=\(access.access.rawValue)" }
            self?.write("lifecycle event=\(lifecycle.event.rawValue)\(detail) \(state())")
        }
        helper.onWillQuit = { [weak self] in
            self?.write("quit \(state())")
        }
    }
}
