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
@MainActor public final class MockMacTerminals {
    /// `offline` (in-action states report): the Mac went offline, so a terminal says so instead of attaching.
    public enum Link: String, Sendable { case answers, silent, offline }
    private let offline: Bool

    private let daemon: Daemon
    private var surfaces: [String: Int] = [:]

    public init(link: Link) {
        daemon = Daemon(silent: link != .answers)
        offline = link == .offline
    }

    /// The tab's session: a surface number of its own, attached through the mock Mac.
    public func session(tabID: String, programName: String) -> DaemonTerminalSession {
        let surface = surfaces[tabID] ?? 100 + surfaces.count
        surfaces[tabID] = surface
        let daemon = self.daemon
        let session = DaemonTerminalSession(surface: surface, programName: programName, open: {
            let silent = daemon.isSilent
            let link = MockMacLink { service, data in silent ? [] : daemon.respond(service, data) }
            return DaemonClient(channel: try await link.openChannel(service: "daemon", args: [:]))
        })
        session.macName = "Demo Mac"
        session.onLinkSuspect = { [offline] in if !offline { daemon.redial() } }
        if offline { session.setMacOffline(true) }
        // In-action states report: `terminal.mac=offline-after-N`, the Mac goes offline N s after the tab opens
        // (the coordinator's word on the Mac, as `LiveCoordinator` says it).
        if let after = MockFaults.mode("terminal.mac").flatMap({ Double($0.replacingOccurrences(of: "offline-after-", with: "")) }) {
            Task { @MainActor [weak session] in
                try? await Task.sleep(for: .seconds(after))
                session?.setMacOffline(true)
            }
        }
        return session
    }

    /// In-action states report: `terminal.upload=hang|fail`, a composer attachment's upload to the Mac never
    /// ends or is refused (nil: mock mode's terminals have no uploader, as before).
    public var faultUploader: (@MainActor (LinkUpload.Payload, String) async throws -> String)? {
        switch MockFaults.mode("terminal.upload") {
        case "hang"?: return { _, name in try await Task.sleep(for: .seconds(3_600)); return "/tmp/\(name)" }
        case "fail"?: return { _, _ in throw LinkError(code: "upload", message: "Demo Mac refused the file.") }
        default: return nil
        }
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

        /// When the first attach was answered (`terminal.drop`).
        private var attachedAt: Date?

        private func respondLine(_ line: Data) -> [Data] {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = object["id"] as? String, let cmd = object["cmd"] as? String else { return [] }
            let reply = { (data: [String: Any]) in Self.line(["id": id, "ok": true, "data": data]) }
            // In-action states report faults (`CMUX_MOBILE_FAULTS`):
            // - `terminal.drop=N`: the Mac goes quiet N s after the first attach (the liveness probe drops the channel,
            //   and every reattach waits);
            // - `terminal.send=refuse`: the daemon takes the composer's paste-and-submit, then refuses it;
            // - `terminal.attach=hang|fail`: the attach is never answered / is refused every time.
            if let quietAfter = MockFaults.mode("terminal.drop").flatMap(Double.init),
               let at = lock.withLock({ attachedAt }), Date().timeIntervalSince(at) > quietAfter { return [] }
            if MockFaults.mode("terminal.send") == "refuse" {
                if cmd == "identify" { return [reply(["capabilities": ["send-expect-agent-v1"]])] }
                if cmd == "send", object["paste"] as? Bool == true {
                    return [Self.line(["id": id, "ok": false, "error": "the terminal did not take the text"])]
                }
            }
            if cmd == "attach-surface" {
                switch MockFaults.mode("terminal.attach") {
                case "hang"?: return []
                case "fail"?: return [Self.line(["id": id, "ok": false, "error": "attach failed"])]
                default: lock.withLock { if attachedAt == nil { attachedAt = Date() } }
                }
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
