package import CmuxNextPageContract
package import Foundation

extension WebAuthSessionBroker: GitHubInstallWebAuthRequesting {
    package func beginHTTPS(url: URL, callbackHost: String, callbackPath: String,
                            matches: @escaping @MainActor (URL) -> Bool,
                            redirect: @escaping @MainActor (URL) -> URL?,
                            complete: @escaping @MainActor (URL) -> Void,
                            cancel: @escaping @MainActor () -> Void) {
        begin(InAppWebAuthRequest(
            url: url, callback: .https(host: callbackHost, path: callbackPath),
            matches: matches, redirect: redirect, complete: complete, cancel: cancel
        ))
    }
}

extension WebAuthSessionHandler {
    /// Creates the shared web-auth broker, lets `configure` attach in-app flows (such as Connect GitHub),
    /// installs the system session handler, and returns it.
    @MainActor
    package static func install(opener: any WebAuthSessionOpening,
                                configure: @MainActor (any GitHubInstallWebAuthRequesting) -> Void) -> WebAuthSessionHandler {
        let broker = WebAuthSessionBroker(opener: opener)
        configure(broker)
        let handler = WebAuthSessionHandler(broker: broker)
        WebAuthSessionHandler.install(handler)
        return handler
    }
}
