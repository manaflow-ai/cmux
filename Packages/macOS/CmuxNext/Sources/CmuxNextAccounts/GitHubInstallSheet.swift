package import CmuxNextCloud
package import CmuxNextPageContract
import CmuxNextPages
package import Foundation

/// Connect GitHub's pages (the App's install page, its account chooser, an installation's settings, GitHub's authorize
/// page) open in the app's own sign-in panel over the window the person clicked in, not a browser tab or another app.
/// GitHub's return to the App's Setup URL (the console's `/integrations/callback`) is stopped before it loads, and the
/// app finishes the connect itself with its own sign-in: the only page left is GitHub's own. Leo, 2026-11-25: "it also
/// said "this app wants to reopen in" but you're already in the app. so it shouldnt say stuff" and "like cant we own
/// more of this end of the flow?" The rules are ``CloudGitHubCompletion``'s (`opensInApp`, `endsInApp`, `nextInApp`).
@MainActor
package struct GitHubInstallSheet {
    package init() {}
    /// Wires Connect GitHub's in-app panel (every ``LinkRouter/openGitHubConnect(_:)`` link, and GitHub's return
    /// in a WebKit tab via `setOwnReturn`) onto `broker`.
    package static func wire(broker: any GitHubInstallWebAuthRequesting, auth: CloudAuth,
                             setOwnReturn: (@escaping @MainActor (URL) -> URL?) -> Void) {
        LinkRouter.shared.openGitHubInstall = { open($0, broker: broker, auth: auth) }
        setOwnReturn { CloudGitHubCompletion.ownReturn($0, auth: auth) }
    }

    /// Opens `url` in the panel when it is a github.com page; false for anything else (the caller opens it as before).
    static func open(_ url: URL, broker: any GitHubInstallWebAuthRequesting, auth: CloudAuth) -> Bool {
        guard CloudGitHubCompletion.opensInApp(url) else { return false }
        let scheme = auth.configuration.callbackScheme, api = auth.configuration.ownerAPIBaseURL()
        let console = CloudGitHubCompletion.consoleHost(production: auth.configuration.isProductionAuth)
        broker.beginHTTPS(
            url: url, callbackHost: console, callbackPath: CloudGitHubCompletion.consoleCallbackPath,
            matches: { CloudGitHubCompletion.endsInApp($0, scheme: scheme, api: api) },
            redirect: { CloudGitHubCompletion.nextInApp($0, scheme: scheme, api: api) },
            complete: { CloudGitHubCompletion.finishInApp($0, auth: auth) },
            cancel: { auth.gitHubChanges.closedGitHub() }
        )
        auth.gitHubChanges.openedGitHub()
        return true
    }
}
