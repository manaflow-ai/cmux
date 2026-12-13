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
@MainActor public final class MockMacTerminals {
    public enum Link: String, Sendable { case answers, silent, pane }

    private let daemon: Daemon
    private var surfaces: [String: Int] = [:]
    #if os(iOS)
    private let pane: MockMacPane?
    #endif

    public init(link: Link) {
        daemon = Daemon(silent: link == .silent)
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
        let session = DaemonTerminalSession(surface: surface, programName: programName, open: {
            let silent = daemon.isSilent
            let link = MockMacLink { service, data in silent ? [] : daemon.respond(service, data) }
            return DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        })
        session.macName = "Demo Mac"
        session.onLinkSuspect = { daemon.redial() }
        return session
    }

    /// The Mac's daemon: answers every request, and an attach with the surface's screen.
    final class Daemon: @unchecked Sendable {
        private let lock = NSLock()
        private var silent: Bool

        init(silent: Bool) { self.silent = silent }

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
