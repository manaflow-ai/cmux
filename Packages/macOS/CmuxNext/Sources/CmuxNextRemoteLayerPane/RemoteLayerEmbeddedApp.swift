public import AppKit
import CmuxRemoteLayerKit

/// cmux as another cmux's helper (Packages/Shared/CmuxRemoteLayerKit/PROTOCOL.md): started with
/// `--remote-layer-listen PATH`, this cmux shows its main window's content in a pane of the cmux that attaches there
/// (`cmux helper open --socket PATH`), not in a window of its own. It is the heaviest helper there is (terminals drawn
/// with Metal, SwiftUI, a large accessibility tree), so the panes are checked against a real app with it.
///
/// Start such a cmux with its own state, settings and socket (`CMUX_NEXT_STATE_ROOT`, `CMUX_NEXT_CONFIG_FILE`,
/// `CMUX_NEXT_SOCKET_PATH`) and `CMUX_NEXT_NO_ACTIVATE=1`; beside a running copy of the same app, also
/// `CMUX_NEXT_ALLOW_SECOND_INSTANCE=1`, or it hands off to that copy and exits (`SingleInstanceGuard`); that copy also
/// shares the first one's terminal daemon (``BuildIdentity/appSession`` is the build's). Its code signature is cmux's
/// own, so the cmux that attaches it shows it without the approval card when it runs with the hardened runtime; a DEV
/// build's gets the card, as any code reached running does (``RemoteLayerOwnCode``).
///
/// Whoever connects sees all of this cmux and drives it as the person would, so only this app may: the socket takes a
/// process whose running code is this app's, by its signature and whole (``admits(_:ownCode:)``), and closes any other,
/// as the cmux that attaches checks the code listening. Another channel or DEV tag of cmux is another app: it cannot
/// show this one.
/// ``RemoteLayerPanes/embedded`` is the app's one.
@MainActor
public final class RemoteLayerEmbeddedApp {
    public nonisolated static let listenArgument = "--remote-layer-listen"
    private var helper: RemoteLayerHelper?
    /// This app's code: the only code the socket takes.
    private nonisolated let ownCode: RemoteLayerOwnCode

    /// `ownCode`: this app's, read from its process (``RemoteLayerOwnCode/of(_:)``); with none, the socket takes nobody.
    public nonisolated init(ownCode: RemoteLayerOwnCode = .none) {
        self.ownCode = ownCode
    }

    /// The socket this launch listens at: the absolute path after ``listenArgument``; nil on a normal launch.
    public nonisolated static func listenPath(in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: listenArgument), arguments.indices.contains(index + 1) else { return nil }
        let path = arguments[index + 1]
        return path.hasPrefix("/") ? path : nil
    }

    /// At launch. With ``listenArgument``: when `whenShown` runs its work (the App's window shows its content), that
    /// window's content moves into a helper listening at the path, and the window leaves the screen. A normal launch:
    /// nothing, and `whenShown` is never called.
    public func startIfAsked(arguments: [String] = CommandLine.arguments, whenShown: (@escaping @MainActor () -> Void) -> Void,
                                    window: @escaping @MainActor () -> NSWindow?) {
        guard helper == nil, let path = Self.listenPath(in: arguments) else { return }
        whenShown { [weak self] in self?.adopt(window(), listen: path) }
    }

    private func adopt(_ window: NSWindow?, listen path: String) {
        guard helper == nil, let window, let content = window.contentView else { return }
        // The window keeps an empty view and leaves the screen; its content draws in the helper's window, which the
        // other cmux's pane shows.
        window.contentView = NSView(frame: content.frame)
        window.orderOut(nil)
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "cmux"
        let helper = RemoteLayerHelper(name: name, view: content)
        self.helper = helper
        helper.start(listen: path, admitting: { [ownCode] token in Self.admits(token, ownCode: ownCode) })
    }

    /// Whether the process `token` names, which connected to this cmux's socket, may show this cmux: its running code is
    /// this app's (``RemoteLayerOwnCode/admitsHost(_:)``). Off the main thread: it reads the process's signature.
    nonisolated static func admits(_ token: audit_token_t, ownCode: RemoteLayerOwnCode) -> Bool {
        guard case .success(let code) = RemoteLayerCode.process(auditToken: token) else { return false }
        return ownCode.admitsHost(code)
    }
}
