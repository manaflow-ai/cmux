public import AppKit
import CmuxNextCompat

extension LinkRouter {
    /// Opens `url` with the app at `app`: a plain open, or a launch with the profile arguments, which carry the URL.
    public func open(_ url: URL, launch: TerminalLinkOpenerLaunch, withApplicationAt app: URL) {
        guard !launch.arguments.isEmpty else { return open(url, withApplicationAt: app) }
        record("app:\(app.deletingPathExtension().lastPathComponent):\(launch.arguments.joined(separator: " "))")
        #if DEBUG
        if recordsExternalOpens { return }
        #endif
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = launch.arguments
        configuration.createsNewApplicationInstance = launch.newInstance
        configuration.activates = true
        NSWorkspace.shared.openApplicationInBackground(at: app, configuration: configuration)
    }
}
