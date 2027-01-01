import CmuxAuthRuntime
public import Foundation

// The hosted sign-in in a cmux tab: which page it opened, and which link of a tab may finish it.
extension CloudAuth {
    /// ``openSignInInApp``, noting the page it opens; nil when the App installed none.
    var tabSignInOpener: (@MainActor (URL) -> Bool)? {
        guard let open = openSignInInApp else { return nil }
        return { [weak self] url in
            self?.signInPage = url
            return open(url)
        }
    }

    /// Whether a cmux tab's `url` may finish the sign-in in progress: only this build's exact callback, from the tab
    /// opened for it (`pages`: the flow pages that tab began at) and with its state. Nil: a link in another scheme. For
    /// a build that does not register its sign-in scheme, whose links macOS would give to another app.
    public func acceptsTabCallback(_ url: URL, from pages: [URL]) -> Bool? {
        guard url.scheme?.lowercased() == configuration.callbackScheme.lowercased() else { return nil }
        guard configuration.isExactCallback(url), let signInPage, pages.contains(signInPage) else { return false }
        return browserSignIn.awaitsCallback(url)
    }

    /// The page of the sign-in in progress when the default browser may show it, else nil.
    var signInURLForBrowser: URL? { configuration.callbackComesBack() ? browserSignIn.activeAttemptSignInURL : nil }

    /// Ends the sign-in in progress.
    public func cancelSignIn() { browserSignIn.cancelSignIn() }
}
