// DEBUG and Demo builds only: mock mode's terminals on the real attach path, for UI proofs.
#if DEBUG
import CmuxMobileTransport
import Foundation

/// Mock mode's Mac terminals on the live attach path (`-cmux-mobile-mock-mac-terminals answers|silent`).
///
/// Mock mode's terminals play a scripted shell and never attach, so no UI test could see a New Tab
/// terminal attach or Retry start an attach (cmux#74169). With this, a terminal tab gets the
/// production `DaemonTerminalSession` and the production host logic around it. Only the Mac is
/// faked: an in-process daemon that answers `attach-surface` with a screen.
///
/// `silent`: the link carries nothing until a session suspects it (a path that roamed and died,
/// Aziz's phone on 2026-12-04). A channel opened on the dead path stays dead; one opened after the
/// session suspected the link (the link redialed) answers.
///
/// `pane`: a Mac whose pane has a grid of its own and shares it with the phone's claims as the
/// daemon's sizing does, with a full-screen app redrawing at the grid (`MockMacPane`).
///
/// `-cmux-mobile-mock-mac-detach on` (`answers`): the Mac's terminals have durable ids, its shell
/// echoes what it is sent, and a line typed into one as `!detach REASON[@BY][+HOLD]` makes the
/// Mac's daemon detach that terminal, as a real Mac decides to: `REASON` is a `detach_reason`
/// (`network`, `host-shutdown`, `disconnected-by`, `superseded`), `none` (a stream end with no
/// reason), `exit` (a stream end whose terminal exited) or `closed` (one whose terminal is gone);
/// `BY` names who did it; the daemon stays unreachable for `HOLD` seconds (a restart), so what is
/// typed meanwhile waits. The test says when, so nothing races a timer from launch. For the
/// detach/reattach proof (`TerminalDetachReattachUITests`).
@MainActor public final class MockMacTerminals {
    public enum Link: String, Sendable { case answers, silent, pane }

    private let daemon: Daemon
    private var surfaces: [String: Int] = [:]
    /// The sessions handed out, for the detach command.
    private var sessions: [WeakSession] = []
    /// `-cmux-mobile-mock-mac-detach on`.
    private var detaches = false

    private struct WeakSession { weak var session: DaemonTerminalSession? }

    /// One `!detach REASON[@BY][+HOLD]` command typed into a terminal of the mock Mac.
    struct DetachStep: Equatable, Sendable {
        var reason: String
        var by: String?
        var hold: Double

        static let prefix = "!detach "

        /// The command in `typed` (a line the Mac's shell was sent), or nil.
        static func parse(_ typed: String) -> DetachStep? {
            guard let start = typed.range(of: prefix) else { return nil }
            var rest = typed[start.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            var hold = 0.0
            if let plus = rest.lastIndex(of: "+"), let seconds = Double(rest[rest.index(after: plus)...]) {
                hold = seconds
                rest = String(rest[..<plus])
            }
            let named = rest.split(separator: "@", maxSplits: 1).map(String.init)
            guard let reason = named.first, !reason.isEmpty, !reason.contains(" ") else { return nil }
            return DetachStep(reason: reason, by: named.count == 2 ? named[1] : nil, hold: hold)
        }
    }
    #if os(iOS)
    private let pane: MockMacPane?
    #endif

    public init(link: Link) {
        daemon = Daemon(silent: link == .silent)
        #if os(iOS)
        pane = link == .pane ? MockMacPane() : nil
        #endif
        // Wired once every member is set (the closure holds `self`).
        if link == .answers, UserDefaults.standard.string(forKey: "cmux-mobile-mock-mac-detach") == "on" {
            detaches = true
            daemon.onDetach = { surface, step in
                Task { @MainActor [weak self] in self?.detach(step, surface: surface) }
            }
        }
    }

    /// The tab's session: a surface number of its own, attached through the mock Mac.
    public func session(tabID: String, programName: String) -> DaemonTerminalSession {
        let surface = surfaces[tabID] ?? 100 + surfaces.count
        surfaces[tabID] = surface
        #if os(iOS)
        if let pane {
            let session = DaemonTerminalSession(
                surface: surface, programName: programName,
                clientInfo: ["name": "demo iPhone", "kind": "ios", "device_kind": "iphone", "device_name": "demo iPhone"],
                open: { DaemonClient(channel: pane.open()) }
            )
            session.macName = "Demo Mac"
            return session
        }
        #endif
        let daemon = self.daemon
        // Detaching, the terminal has a durable id, as a Mac's list gives it, so a reattach asks
        // the Mac where it is (and whether it exited).
        let terminalID = detaches ? "term_mock_\(surface)" : nil
        let session = DaemonTerminalSession(surface: surface, terminalID: terminalID, programName: programName, open: {
            await daemon.waitWhileHeld()
            let silent = daemon.isSilent
            let link = MockMacLink { service, data in silent ? [] : daemon.respond(service, data) }
            return DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        })
        session.macName = "Demo Mac"
        session.onLinkSuspect = { daemon.redial() }
        sessions.append(WeakSession(session: session))
        return session
    }

    /// The Mac's daemon detaches the terminal on `surface`, as `step` says.
    private func detach(_ step: DetachStep, surface: Int) {
        var line: [String: Any] = ["event": "detached"]
        switch step.reason {
        case "none": break
        case "exit": daemon.setEnd(.exited)
        case "closed": daemon.setEnd(.gone)
        default: line["reason"] = step.reason
        }
        if let by = step.by { line["by"] = ["device_name": by] }
        if step.hold > 0 { daemon.hold(for: step.hold) }
        line["surface"] = surface
        for case let session? in sessions.map(\.session) where session.isAttached && session.surface == surface {
            session.handle(Daemon.line(line))
        }
    }

    /// The Mac's daemon: answers every request, and an attach with the surface's screen.
    final class Daemon: @unchecked Sendable {
        private let lock = NSLock()
        private var silent: Bool

        init(silent: Bool) { self.silent = silent }

        /// How every terminal ends once the script says so (`exit`, `closed`).
        enum End { case exited, gone }
        private var end: End?
        private var heldUntil: Date?

        func setEnd(_ end: End) { lock.withLock { self.end = end } }

        /// What each terminal was typed since its last Return.
        private var typing: [Int: String] = [:]

        /// Called with a `!detach` command a terminal was sent (set once, before any session).
        var onDetach: (@Sendable (Int, DetachStep) -> Void)?

        /// Unreachable for `seconds` (a daemon restarting): channels opened meanwhile wait.
        func hold(for seconds: Double) { lock.withLock { heldUntil = Date().addingTimeInterval(seconds) } }

        func waitWhileHeld() async {
            while let until = lock.withLock({ heldUntil }), until > Date() {
                // The mock Mac's own outage (a demo), polled.
                try? await Task.sleep(for: .milliseconds(50))
            }
        }

        var isSilent: Bool { lock.withLock { silent } }

        /// The phone suspected its link: the next channel rides a fresh path.
        func redial() { lock.withLock { silent = false } }

        func respond(_ service: String, _ data: Data) -> [Data] {
            guard service == "daemon" else { return [] }
            return data.split(separator: 0x0A).flatMap { respondLine(Data($0)) }
        }

        private func respondLine(_ line: Data) -> [Data] {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = object["id"] as? String, let cmd = object["cmd"] as? String else { return [] }
            let reply = { (data: [String: Any]) in Self.line(["id": id, "ok": true, "data": data]) }
            if cmd == "resolve-terminal", let terminal = object["terminal_id"] as? String,
               let surface = Int(terminal.replacingOccurrences(of: "term_mock_", with: "")) {
                switch lock.withLock({ end }) {
                case .exited?: return [reply(["surface": NSNull(), "terminal_id": terminal, "lifecycle": "exited"])]
                case .gone?: return [Self.line(["id": id, "ok": false, "error": "terminal_not_found"])]
                case nil: return [reply(["surface": surface, "terminal_id": terminal])]
                }
            }
            if cmd == "send", let surface = object["surface"] as? Int {
                // The shell echoes what it is sent (a Return as a new line).
                let bytes = (object["bytes"] as? String).flatMap { Data(base64Encoded: $0) }
                    ?? (object["text"] as? String).map { Data(($0 + ((object["submit"] as? Bool) == true ? "\r" : "")).utf8) }
                    ?? Data()
                let typed = String(decoding: bytes, as: UTF8.self)
                // A line of the shell's, as typed so far: a command can come in several sends.
                let line: String? = lock.withLock {
                    typing[surface, default: ""] += typed
                    guard let buffered = typing[surface], buffered.contains("\r") else { return nil }
                    typing[surface] = nil
                    return buffered
                }
                if let line, let step = DetachStep.parse(line), let onDetach {
                    // The Mac's own decision: answered, never echoed, then the detach.
                    onDetach(surface, step)
                    return [reply([:])]
                }
                let echo = typed.replacingOccurrences(of: "\r", with: "\r\n")
                return [reply([:]), Self.line(["event": "output", "surface": surface, "data": Data(echo.utf8).base64EncodedString()])]
            }
            guard cmd == "attach-surface", let surface = object["surface"] as? Int else { return [reply([:])] }
            let screen = "Demo Mac: attached to surface \(surface)\r\n~/project $ "
            return [
                Self.line(["event": "vt-state", "surface": surface, "cols": 80, "rows": 24,
                           "data": Data(screen.utf8).base64EncodedString()]),
                reply(["lease": "mock-\(surface)"]),
            ]
        }

        static func line(_ object: [String: Any]) -> Data {
            var data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
            data.append(0x0A)
            return data
        }
    }
}
#endif
