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
/// shares the first one's terminal daemon (``BuildIdentity/appSession`` is the build's), so another build is the way
/// to show a cmux with terminals of its own. It runs cmux's
/// own code, so the cmux that attaches it shows it without the approval card (``RemoteLayerPanes/ownCode(in:)``).
/// ``RemoteLayerPanes/embedded`` is the app's one.
@MainActor
public final class RemoteLayerEmbeddedApp {
    public nonisolated static let listenArgument = "--remote-layer-listen"
    private var helper: RemoteLayerHelper?

    public nonisolated init() {}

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
        helper.start(listen: path)
    }
}

extension RemoteLayerPanes {
    /// cmux's own code, which needs no adding: the sample a DEV build carries, and this app itself (its bundle, the
    /// path a running process reads as, and its executable): another cmux as this one's helper (``RemoteLayerEmbeddedApp``).
    public nonisolated static func ownCode(in bundle: Bundle) -> Set<String> {
        var paths: Set<String> = [sample(in: bundle.bundleURL).path, bundle.bundleURL.path]
        if let executable = bundle.executablePath { paths.insert(executable) }
        return paths
    }
}
