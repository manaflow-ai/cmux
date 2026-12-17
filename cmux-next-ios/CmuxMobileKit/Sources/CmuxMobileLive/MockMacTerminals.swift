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
/// `-cmux-mobile-mock-mac-detach "SECONDS:REASON[@BY][+HOLD];..."` (`answers`): that many seconds
/// after the first session, the Mac's daemon detaches every attached terminal with `REASON` (a
/// `detach_reason`: `network`, `host-shutdown`, `disconnected-by`, `superseded`; `none` for a
/// stream end with no reason; `exit` for a stream end whose terminal exited; `closed` for one
/// whose terminal is gone), naming `BY` as who did it, and stays unreachable for `HOLD` seconds
/// (a daemon restarting), so what is typed meanwhile waits. The Mac's terminal echoes what it is
/// sent, as a shell does. For the detach/reattach proof (`TerminalDetachReattachUITests`).
@MainActor public final class MockMacTerminals {
    public enum Link: String, Sendable { case answers, silent, pane }

    private let daemon: Daemon
    private var surfaces: [String: Int] = [:]
    /// The sessions handed out, for the detach script.
    private var sessions: [WeakSession] = []
    private var detachScript: [DetachStep] = []
    private var detachScriptStarted = false

    private struct WeakSession { weak var session: DaemonTerminalSession? }

    /// One step of `-cmux-mobile-mock-mac-detach`.
    struct DetachStep: Equatable {
        var at: Double
        var reason: String
        var by: String?
        var hold: Double

        /// `SECONDS:REASON[@BY][+HOLD];...`, in time order.
        static func parse(_ spec: String?) -> [DetachStep] {
            (spec ?? "").split(separator: ";").compactMap { item in
                let parts = item.split(separator: ":", maxSplits: 1).map(String.init)
                guard parts.count == 2, let at = Double(parts[0]) else { return nil }
                var rest = parts[1]
                var hold = 0.0
                if let plus = rest.lastIndex(of: "+"), let seconds = Double(rest[rest.index(after: plus)...]) {
                    hold = seconds
                    rest = String(rest[..<plus])
                }
                let named = rest.split(separator: "@", maxSplits: 1).map(String.init)
                guard let reason = named.first, !reason.isEmpty else { return nil }
                return DetachStep(at: at, reason: reason, by: named.count == 2 ? named[1] : nil, hold: hold)
            }.sorted { $0.at < $1.at }
        }
    }
    #if os(iOS)
    private let pane: MockMacPane?
    #endif

    public init(link: Link) {
        daemon = Daemon(silent: link == .silent)
        if link == .answers {
            detachScript = DetachStep.parse(UserDefaults.standard.string(forKey: "cmux-mobile-mock-mac-detach"))
        }
        #if os(iOS)
        pane = link == .pane ? MockMacPane() : nil
        #endif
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
        // With a detach script the terminal has a durable id, as a Mac's list gives it, so a
        // reattach asks the Mac where it is (and whether it exited).
        let terminalID = detachScript.isEmpty ? nil : "term_mock_\(surface)"
        let session = DaemonTerminalSession(surface: surface, terminalID: terminalID, programName: programName, open: {
            await daemon.waitWhileHeld()
            let silent = daemon.isSilent
            let link = MockMacLink { service, data in silent ? [] : daemon.respond(service, data) }
            return DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        })
        session.macName = "Demo Mac"
        session.onLinkSuspect = { daemon.redial() }
        sessions.append(WeakSession(session: session))
        startDetachScript()
        return session
    }

    /// Runs `-cmux-mobile-mock-mac-detach` once, from the first session.
    private func startDetachScript() {
        guard !detachScript.isEmpty, !detachScriptStarted else { return }
        detachScriptStarted = true
        let steps = detachScript
        Task { @MainActor [weak self] in
            var elapsed = 0.0
            for step in steps {
                // The script's own timeline (a demo), not a synchronization wait.
                try? await Task.sleep(for: .seconds(max(0, step.at - elapsed)))
                elapsed = step.at
                self?.detach(step)
            }
        }
    }

    /// The Mac's daemon detaches every attached terminal, as `step` says.
    private func detach(_ step: DetachStep) {
        var line: [String: Any] = ["event": "detached"]
        switch step.reason {
        case "none": break
        case "exit": daemon.setEnd(.exited)
        case "closed": daemon.setEnd(.gone)
        default: line["reason"] = step.reason
        }
        if let by = step.by { line["by"] = ["device_name": by] }
        if step.hold > 0 { daemon.hold(for: step.hold) }
        for case let session? in sessions.map(\.session) where session.isAttached {
            line["surface"] = session.surface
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
                let echo = String(decoding: bytes, as: UTF8.self).replacingOccurrences(of: "\r", with: "\r\n")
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
