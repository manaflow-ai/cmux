import Foundation

extension RemoteLocalhostService {
    /// A tab bound to a chat's machine (``boundTabs``), and the sign-in callback its loopback page may show.
    struct SignInBinding {
        enum Callback {
            case active(port: UInt16, owner: String?, current: @MainActor () -> Bool)
            case restored

            func allows(_ url: URL) -> Bool {
                guard case .active(let port, _, let current) = self else { return false }
                return url.scheme == "http" && url.host == "localhost" && url.port == Int(port)
                    && url.path == "/callback" && url.user == nil && url.password == nil && current()
            }
        }

        let machine: String?
        let callback: Callback?

        init(machine: String?, callback: Callback? = nil) {
            self.machine = machine
            self.callback = callback
        }
    }
}
