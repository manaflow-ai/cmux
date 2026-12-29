import AppKit
import CmuxTerminal
import CmuxTerminalCore
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// Owns the terminal, raw receiver and counting launch wrappers for one benchmark.
@MainActor
final class PlainPastePTYFixture {
    let root: URL
    let launches: URL
    let surface: TerminalSurface
    let window: NSWindow
    private let previousMenu: NSMenu?
    private let workerClient: TerminalPastePreparationWorkerClient
    var view: GhosttyNSView { surface.hostedView.surfaceView }

    init(optimized: Bool, workerStartupDelay: Double = 0, preparedText: String? = nil) throws {
        previousMenu = NSApp.mainMenu
        root = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-paste-pty-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        launches = root.appendingPathComponent("launches.txt")
        try Data().write(to: launches)
        let app = try #require(Bundle.main.executableURL)
        let helper = try #require(Bundle.main.url(forResource: "cmux-paste-text-worker", withExtension: nil, subdirectory: "bin"))
        let fullWrapper = root.appendingPathComponent("full")
        let textWrapper = root.appendingPathComponent("text")
        for (url, executable, label) in [(fullWrapper, app, "full"), (textWrapper, helper, "text")] {
            let script = "#!/bin/sh\nprintf '%s\\n' '\(label)' >> \(launches.path.terminalShellEscaped)\nsleep \(workerStartupDelay)\nexec \(executable.path.terminalShellEscaped) \"$@\"\n"
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        let owner = GhosttyApp.terminalPasteboard
        let client = TerminalPastePreparationWorkerClient(
            executableURL: fullWrapper, pasteboardService: owner,
            plainTextExecutableURL: optimized ? textWrapper : nil,
            prewarmPlainTextWorker: workerStartupDelay > 0
        )
        workerClient = client
        let service = TerminalImageTransferPreparationService(
            operation: { request in
                // Dictation tests exercise the native request and PTY without
                // replacing the user's clipboard or launching a reader.
                if let preparedText { return .terminal(.insertText(preparedText)) }
                return try await client.prepare(request)
            },
            cleanup: { $0.cleanupTransferredTemporaryFiles(using: owner) }
        )
        let live = GhosttyApp.terminalSurfaceRuntimeDependencies
        let dependencies = TerminalSurfaceRuntimeDependencies(
            registry: live.registry, engine: live.engine,
            viewProvider: TerminalSurfaceViewFactory(imageTransferPreparation: service),
            spawnPolicy: live.spawnPolicy, byteTee: live.byteTee,
            rendererRealization: live.rendererRealization, hibernationRecorder: live.hibernationRecorder,
            runtimeTeardown: live.runtimeTeardown, restoreSpawnScheduler: live.restoreSpawnScheduler,
            runtimeFilesystem: live.runtimeFilesystem, sessionPortBase: live.sessionPortBase,
            sessionPortRangeSize: live.sessionPortRangeSize,
            scrollbackReplayEnvironmentKey: live.scrollbackReplayEnvironmentKey
        )
        let receiver = root.appendingPathComponent("receiver.py")
        try """
        import json, os, pathlib, select, sys, termios, time, tty
        root = pathlib.Path(sys.argv[1])
        old = termios.tcgetattr(0)
        try:
            tty.setraw(0)
            os.write(1, b'\\x1b[?2004hPASTE_READY\\r\\n')
            pending = b''
            for trial in range(6):
                deadline = time.monotonic() + 20
                while b'\\x1b[201~' not in pending and time.monotonic() < deadline:
                    if select.select([0], [], [], 0.1)[0]:
                        pending += os.read(0, 65536)
                received_at = time.time()
                end = pending.index(b'\\x1b[201~') + 6 if b'\\x1b[201~' in pending else len(pending)
                data, pending = pending[:end], pending[end:]
                temp = root / ('receipt-%d.tmp' % trial)
                temp.write_text(json.dumps({'hex': data.hex(), 'received_at': received_at}))
                temp.rename(root / ('receipt-%d.json' % trial))
        finally:
            termios.tcsetattr(0, termios.TCSADRAIN, old)
        """.write(to: receiver, atomically: true, encoding: .utf8)
        surface = TerminalSurface(
            tabId: UUID(), context: GHOSTTY_SURFACE_CONTEXT_SPLIT, configTemplate: nil,
            initialCommand: "/usr/bin/python3 \(receiver.path.terminalShellEscaped) \(root.path.terminalShellEscaped)",
            dependencies: dependencies
        )
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
                          styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let content = try #require(window.contentView)
        let hosted = surface.hostedView
        hosted.frame = content.bounds
        hosted.autoresizingMask = [.width, .height]
        content.addSubview(hosted)
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        content.layoutSubtreeIfNeeded()
        hosted.setVisibleInUI(true)
        hosted.setActive(true)
        try #require(window.makeFirstResponder(hosted.surfaceView))
        // The app-host's normal menu targets its workspace window, not this
        // isolated terminal. Keep AppKit menu dispatch, with an explicit target.
        let menu = NSMenu()
        let edit = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Edit")
        let paste = NSMenuItem(title: "Paste", action: #selector(GhosttyNSView.paste(_:)), keyEquivalent: "v")
        paste.target = hosted.surfaceView
        submenu.addItem(paste)
        edit.submenu = submenu
        menu.addItem(edit)
        NSApp.mainMenu = menu
    }

    func waitUntilReady() async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while surface.readText(region: .screen)?.contains("PASTE_READY") != true,
              ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(surface.readText(region: .screen)?.contains("PASTE_READY") == true)
    }

    /// Proves the prewarmed plain-text reader started at init, before any
    /// paste asked for it, and has served one read, so it is at its request
    /// wait. The pool reads a reader's readiness byte only with its first
    /// request, and a wrapper launch can take over a second on a loaded runner
    /// (see ``warmWorkerLaunchPath()``).
    func waitUntilStandbyReaderServes() async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while launchLabels() != ["text"], ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(launchLabels() == ["text"], "The plain-text reader was not prewarmed at init")
        NSPasteboard.general.clearContents()
        try #require(NSPasteboard.general.setString("cmux-paste-pty-standby", forType: .string))
        let result = try await workerClient.prepare(TerminalPastePreparationRequest(
            pasteboard: TerminalPasteboardReadRequest(pasteboard: NSPasteboard.general),
            mode: .paste,
            destination: .terminal
        ))
        guard case .terminal(.insertText("cmux-paste-pty-standby")) = result else {
            Issue.record("Standby reader did not serve the readiness read: \(result)")
            return
        }
        try #require(launchLabels() == ["text"], "The readiness read must reuse the prewarmed reader")
    }

    private func launchLabels() -> [String] {
        ((try? String(contentsOf: launches, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Warms this fixture's worker launch path before the timed trials.
    ///
    /// The launch-counting wrapper is a fresh shell script per fixture, and
    /// its first launch of the app binary is slow on the owned Mac runners:
    /// 0.86-1.1 s on an idle mini, over the paste service's 5 s deadline on a
    /// loaded one, which drops trial 0 as `deadlineExceeded`. The same binary
    /// launched directly, as the app does, answered the same general-pasteboard
    /// paste request in ~50 ms just before, and every later wrapper launch
    /// takes ~15-50 ms. So run one preparation through the wrapper, outside the
    /// service and its deadline, then clear the launch log so the per-trial
    /// counts are unchanged and trial 0 measures a fresh worker per paste.
    func warmWorkerLaunchPath() async throws {
        NSPasteboard.general.clearContents()
        try #require(NSPasteboard.general.setString("cmux-paste-pty-warmup", forType: .string))
        let started = ContinuousClock.now
        let result = try await workerClient.prepare(TerminalPastePreparationRequest(
            pasteboard: TerminalPasteboardReadRequest(pasteboard: NSPasteboard.general),
            mode: .paste,
            destination: .terminal
        ))
        let elapsed = started.duration(to: .now)
        guard case .terminal(.insertText("cmux-paste-pty-warmup")) = result else {
            Issue.record("Worker warm-up did not read the warm-up text: \(result)")
            return
        }
        try Data().write(to: launches)
        print("PASTE_PTY_WARMUP duration=\(elapsed)")
    }

    func receipt(trial: Int) async throws -> [String: Any] {
        let url = root.appendingPathComponent("receipt-\(trial).json")
        let deadline = ContinuousClock.now + .seconds(20)
        while !FileManager.default.fileExists(atPath: url.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: url.path), Comment(rawValue:
            "No PTY receipt; launches=\(String(describing: try? String(contentsOf: launches, encoding: .utf8))) " +
            "screen=\(surface.readText(region: .screen) ?? "unavailable")"
        ))
        return try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func close() {
        NSApp.mainMenu = previousMenu
        surface.teardownHostedSurfaceForTesting()
        window.orderOut(nil)
        try? FileManager.default.removeItem(at: root)
    }
}
