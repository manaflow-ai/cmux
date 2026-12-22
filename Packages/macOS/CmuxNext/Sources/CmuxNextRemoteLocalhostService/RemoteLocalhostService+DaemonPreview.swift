public import CmuxNextBrowser
public import Foundation

extension RemoteLocalhostService {
    /// A new page's configuration for a tab bound to remote daemon `daemon` (`loopback-forward-v1`):
    /// isolates the page in `daemon`'s derived store with `.loopbackOnly`. Nil when remote
    /// localhost is disabled, `daemon` lacks `loopback-forward-v1`, or the proxy fails to listen.
    public func boundConfiguration(forDaemon daemon: any RemoteLocalhostDaemon, url: URL,
                                   base: BrowserTabConfiguration) async -> BrowserTabConfiguration? {
        guard !daemon.isLocal,
              case .machine(let name) = route(daemon: daemon, workspace: nil, engine: .cef) else { return nil }
        var configuration = base
        configuration.initialURL = url
        return await derivedConfiguration(configuration, daemon: daemon, name: name)
    }
}

extension ChatMachineSignInTab {
    /// Opens a remote/peer chat's loopback preview URL in a CEF browser tab bound to `daemon`'s
    /// `loopback-forward-v1` tunnel, placed beside `host` via `placeSignInTab`.
    package func openPreview(_ url: URL, daemon: any RemoteLocalhostDaemon, from host: any ChatMachineSignInHost) -> Bool {
        guard !daemon.isLocal,
              case .machine = localhost.route(daemon: daemon, workspace: nil, engine: .cef),
              chromiumAvailable() else { return false }
        let profile = host.signInProfile()
        // task-owner: one machine-bound CEF preview page built and handed to `host`; ends once placed or closed.
        Task { [weak self, weak host] in
            guard let self, let host,
                  let config = await localhost.boundConfiguration(forDaemon: daemon, url: url,
                                                                  base: BrowserTabConfiguration(profile: profile.engine, navigationGuard: .noLoopback)),
                  let page = try? await makePage(config) else { return }
            var handed = false
            let opened = host.placeSignInTab { adopt in
                handed = true
                self.localhost.expectPage(page, machine: daemon.machineID)
                let made = adopt(page, profile.wire)
                if !made { page.close() }
                return made
            }
            if !opened, !handed { page.close() }
        }
        return true
    }
}
