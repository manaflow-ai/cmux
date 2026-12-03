#if os(iOS) && DEBUG
import CmuxMobileDesign
import Foundation
import UIKit

/// DEBUG `-cmux-mobile-grid-probe`: each terminal page writes what its Ghostty surface holds, so the iOS grid
/// parity check (scripts/ci/cmux_next_pair_e2e.py `grid-parity`) can compare the phone's terminal with the Mac's
/// own grid (cmux-tui `render-state`) cell by cell. Leo, 2026-11-30: "the phone got the resized like 59 or
/// whatever 72 38 39 32 etc thing from the mac and then the mac itself was feeding that representation to the
/// phone": the phone's terminal is the Mac's terminal, the same rows and columns, text and colors.
///
/// Every quarter second, when the surface drew since the last write (or a second passed), the page writes
/// `Documents/grid-probe/<page>/snapshot.bin` (a GHOSTSNP READY of the surface: grid, screens, styles, the
/// program's color overrides) and then `state.json`: the grid, the viewport's rows as text, the theme the
/// surface draws with (its config lines: default colors and palette), the session's kind and the page's
/// `debugState`. `state.json` is written last and names the snapshot's sequence number.
@MainActor
final class TerminalGridProbe {
    static let argument = "-cmux-mobile-grid-probe"
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains(argument) }
    private static var probes: [ObjectIdentifier: TerminalGridProbe] = [:]

    private weak var controller: TerminalViewController?
    private let directory: URL
    private var timer: Timer?
    private var lastDraws = -1
    private var lastWrite = Date.distantPast
    private var seq = 0
    private var writing = false

    static func start(for controller: TerminalViewController) {
        guard enabled else { return }
        let key = ObjectIdentifier(controller)
        guard probes[key] == nil else { return }
        let probe = TerminalGridProbe(controller: controller, key: key)
        probes[key] = probe
        probe.timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let probe = probes[key] else { return }
                guard probe.controller != nil else {
                    probe.timer?.invalidate()
                    probes[key] = nil
                    return
                }
                probe.tick()
            }
        }
    }

    private init(controller: TerminalViewController, key: ObjectIdentifier) {
        self.controller = controller
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        directory = documents.appendingPathComponent("grid-probe/page-\(UInt(bitPattern: key.hashValue))", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func tick() {
        guard let controller, !writing else { return }
        runCommand(controller)
        let surface = controller.surface
        guard surface.draws != lastDraws || Date().timeIntervalSince(lastWrite) >= 1 else { return }
        lastDraws = surface.draws
        writing = true
        surface.encodeProbeSnapshot { [weak self] data in
            guard let self else { return }
            self.writing = false
            self.write(snapshot: data)
        }
    }

    /// `Documents/grid-probe/command`, written by the check: `drag ROWS` drags the full-screen app on the
    /// page in view by ROWS cells (positive: toward older rows), as a slow finger with no fling. Taken once
    /// (the file is removed), then `state.json` names it in `commands`.
    private func runCommand(_ controller: TerminalViewController) {
        guard controller.viewIfLoaded?.window != nil else { return }
        let file = directory.deletingLastPathComponent().appendingPathComponent("command")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: file)
        let words = text.split(whereSeparator: \.isWhitespace)
        if words.count == 2, words[0] == "drag", let rows = Double(words[1]) {
            controller.tuiDrag(rows: rows)
        }
        commands.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
        lastDraws = -1
    }

    private var commands: [String] = []

    private func write(snapshot: Data?) {
        guard let controller else { return }
        let surface = controller.surface
        let model = controller.model
        seq += 1
        lastWrite = Date()
        if let snapshot {
            try? snapshot.write(to: directory.appendingPathComponent("snapshot.bin"), options: .atomic)
        }
        let grid = surface.grid
        let session = model.session
        let state: [String: Any] = [
            "seq": seq,
            "time": Date().timeIntervalSince1970,
            "visible": controller.viewIfLoaded?.window != nil,
            "snapshot": snapshot != nil,
            "cols": grid.columns,
            "rows": grid.rows,
            "tui_rows": controller.tuiRows,
            "alternate": model.isTUI,
            "session": String(describing: type(of: session)),
            "program": session.programName,
            "remote_cols": session.remoteColumns ?? -1,
            "remote_rows": session.remoteRows ?? -1,
            "pty_resizes_sent": model.ptyResizesSent,
            "see_through": surface.seeThrough,
            "theme": surface.hostTheme?.lines ?? [],
            "font_size": surface.fontSize,
            "viewport": surface.probeViewportRows() ?? [],
            "debug": controller.debugState,
            "commands": commands,
        ]
        guard JSONSerialization.isValidJSONObject(state),
              let json = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) else { return }
        try? json.write(to: directory.appendingPathComponent("state.json"), options: .atomic)
    }
}
#endif
