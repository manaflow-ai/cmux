import AppKit
import CmuxNextCompat
import CmuxScreenKit
import CoreGraphics
import Foundation

/// This Mac's own app pane (Leo, 2026-12-14: "im just saying we could try embedding apps"): one window of
/// this Mac shown live in a pane, its input going to that window's app in the background. The same cmux.rd/1
/// host (`MacScreenRdHost`, `cmux rd serve`) and viewer (`MacScreenSession`) a device hub session runs, joined
/// in this process by ``MacScreenLoopbackSignaling`` instead of a hub ticket: no hub, no sign-in, no second Mac.
@MainActor
final class MacScreenLocalHost {
    private let name: String
    private var host: MacScreenRdHost?
    private var viewerEnd: MacScreenLoopbackSignaling?
    private var serving: Task<Void, Never>?

    init(name: String) {
        self.name = name
    }

    /// A new session's signaling: ends the last one, starts this Mac's host on the other end.
    func makeSignaling() -> any ScreenSignaling {
        stop()
        let (viewer, hostEnd) = MacScreenLoopbackSignaling.pair()
        let host = MacScreenRdHost(session: MacScreenRdHost.Session(id: UUID().uuidString, name: name, viewerID: "this-mac",
                                                                     viewOnly: false, servers: MacScreenRdServers([])))
        self.host = host
        viewerEnd = viewer
        // task-owner: this pane's local session; ends with its signaling (stop) or the host's process
        serving = Task { try? await host.serve(hostEnd) }
        return viewer
    }

    /// Ends the session: the host hears bye and stops its process.
    func stop() {
        viewerEnd?.close()
        viewerEnd = nil
        serving?.cancel()
        serving = nil
        host?.disconnectViewer()
        host = nil
    }
}

/// Two ends of one in-process signaling channel: what one end sends, the other reads. Each end reads
/// `hello` first (the other side is there), so the viewer sends its offer at once. ICE runs on host
/// candidates only (loopback), so no STUN or TURN server is asked.
nonisolated final class MacScreenLoopbackSignaling: ScreenSignaling {
    private let stream: AsyncThrowingStream<ScreenSignal, any Error>
    private let inbox: AsyncThrowingStream<ScreenSignal, any Error>.Continuation
    private let peer = Mutex<MacScreenLoopbackSignaling?>(nil)

    private init() {
        (stream, inbox) = AsyncThrowingStream.makeStream(of: ScreenSignal.self, throwing: (any Error).self,
                                                         bufferingPolicy: .bufferingOldest(512))
        inbox.yield(.hello(peerPresent: true))
    }

    static func pair() -> (viewer: MacScreenLoopbackSignaling, host: MacScreenLoopbackSignaling) {
        let viewer = MacScreenLoopbackSignaling(), host = MacScreenLoopbackSignaling()
        viewer.peer.withLock { $0 = host }
        host.peer.withLock { $0 = viewer }
        return (viewer, host)
    }

    var endsSessionOnClose: Bool { true }

    func messages() -> AsyncThrowingStream<ScreenSignal, any Error> { stream }

    func send(_ signal: ScreenSignal) async throws {
        switch signal {
        case .offer, .answer, .candidate, .bye: peer.withLock { $0 }?.inbox.yield(signal)
        case .hello, .peerJoined, .peerLeft, .path: break
        }
    }

    func iceServers() async throws -> [ICEServerConfig] { [] }

    /// Ends both ends: the other side reads `bye`, and the pair's references to each other go.
    func close() {
        let other = peer.withLock { current in
            defer { current = nil }
            return current
        }
        other?.peer.withLock { $0 = nil }
        other?.inbox.yield(.bye)
        other?.inbox.finish()
        inbox.finish()
    }
}

/// This Mac's windows an app pane may show, front to back: the window server's list, judged by Rust's rule
/// (cmux-rd-ffi `appPane.offered`, the screen host's own).
nonisolated enum MacScreenLocalWindows {
    struct Window: Equatable, Sendable, Decodable {
        var id: UInt32
        /// The owning process (`appPane.follow` tells a relaunched app's window by it).
        var pid: Int32?
        var app: String?
        var bundle: String?
        var title: String
        var width: Int
        var height: Int

        /// `App — Title` for a menu row (the title alone when it is the app's name).
        var menuTitle: String {
            guard let app, !app.isEmpty, app != title else { return title }
            return "\(app) — \(title)"
        }

        var asResolveArgument: [String: Any] {
            ["id": id, "pid": pid ?? 0, "app": app ?? NSNull(), "bundle": bundle ?? NSNull(), "title": title, "width": width,
             "height": height]
        }
    }

    /// The offered windows now (empty without Screen Recording: the window server then gives no titles).
    static func offered() -> [Window] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
        let candidates: [[String: Any]] = list.compactMap { info in
            guard let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { return nil }
            let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            var bounds = CGRect.zero
            if let dictionary = info[kCGWindowBounds as String] as? NSDictionary {
                bounds = CGRect(dictionaryRepresentation: dictionary) ?? .zero
            }
            return ["id": id, "layer": (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0,
                    "onScreen": (info[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false,
                    "title": info[kCGWindowName as String] as? String ?? NSNull(), "pid": pid,
                    "bundle": NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? NSNull(),
                    "app": info[kCGWindowOwnerName as String] as? String ?? NSNull(),
                    "width": Double(bounds.width), "height": Double(bounds.height)]
        }
        let answer = RdUI.call("appPane.offered", ["candidates": candidates, "ownPids": [Int(getpid())]])
        return RdUI.decode(answer, as: [Window].self) ?? []
    }

    /// The window `app` or `window` names among `windows` (`window` first): its id, or the refusal's words.
    static func resolve(app: String?, window: UInt32?, among windows: [Window]) -> (id: UInt32?, refusal: String?) {
        let answer = RdUI.call("appPane.resolve", ["windows": windows.map(\.asResolveArgument),
                                                   "app": app ?? NSNull(), "window": window.map { Int($0) } ?? NSNull()]) as? [String: Any]
        if let id = (answer?["id"] as? NSNumber)?.uint32Value { return (id, nil) }
        let failure = answer?["failure"] as? [String: Any]
        return (nil, message(key: failure?["key"] as? String, value: failure?["value"] as? String ?? ""))
    }

    static func message(key: String?, value: String) -> String {
        switch key {
        case "appPane.error.noSuchWindow":
            String(format: L.t("appPane.error.noSuchWindow", "No window %@ is open to show. `cmux app-pane list` lists them."), value)
        case "appPane.error.noMatch":
            String(format: L.t("appPane.error.noMatch", "No open window matches “%@”. `cmux app-pane list` lists them."), value)
        case "appPane.error.nothingNamed":
            L.t("appPane.error.nothingNamed", "Name an app (--app) or a window (--window).")
        default:
            L.t("appPane.error.noWindows", "No app window on this Mac can be shown. Open the app, and check that cmux has Screen Recording permission.")
        }
    }
}
