public import Foundation

/// A Cloud chat's one-click sign-in (CloudSignIn.tsx; Leo 2026-11-02: one "Sign in to Claude"
/// button): the person's click starts the agent's own login on the machine
/// (`_acpmux/agent_login/start`, which takes the click's gesture), and that same start opens the
/// page the login names, once, with no second click (``AgentPaneTransport/takeSignInPage(_:)``).
/// Only a provider's own sign-in page over https may be opened this way: the hosts of acpmux's
/// `agent_login::parse::ALLOWED_HOSTS` and `CURSOR_HOSTS`, and the page's `SIGN_IN_HOSTS`, plus
/// GitHub's device page (``githubDevicePage``) and nothing else on github.com: a Cloud chat's
/// "Sign in to GitHub" (`_acpmux/account/sign_in`, the page's `accountSignInURL`).
public struct AgentPaneSignInPage {
    /// The policy for opening a provider's own approval page.
    public init() {}

    private static let claudeHosts: Set<String> = [
        "claude.com",
        "claude.ai",
        "platform.claude.com",
        "console.anthropic.com",
        "auth.anthropic.com",
    ]
    private static let hosts = claudeHosts.union([
        "auth.openai.com",
        // Google OAuth for Gemini CLI and Antigravity (`agy acp --login`).
        "accounts.google.com",
        // The Grok CLI device flow (`grok login --device-auth`).
        "accounts.x.ai",
        "auth.x.ai",
        // Cursor's sign-in (`cursor-agent login`, acpmux `agent_login::parse::CURSOR_HOSTS`).
        "cursor.com",
    ])

    /// The one github.com page a sign-in may open: `gh auth login --web`'s device page. Its host is
    /// not in ``hosts``, so no other github.com page qualifies (Leo: "we likewise want gh auth or
    /// device stuff to be much more convienient ui/ux wise").
    static let githubDevicePage = (host: "github.com", path: "/login/device")

    /// How long after the start the open may come: the machine reads its CLI's link for up to
    /// 20 s (acpmux `agent_login::URL_WAIT`), then the answer crosses the link back to this Mac.
    static let lifetime: TimeInterval = 90

    public static func allowed(_ url: URL) -> Bool { Self().allowed(url) }

    /// `url` is a provider sign-in page: https, no user info or port, on ``hosts``; or exactly
    /// ``githubDevicePage``, with no query or fragment. `forClaude` allows only Claude's hosts.
    public func allowed(_ url: URL, forClaude: Bool = false) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased() else { return false }
        if host == Self.githubDevicePage.host {
            return !forClaude && url.path == Self.githubDevicePage.path && url.query == nil && url.fragment == nil
        }
        return (forClaude ? Self.claudeHosts : Self.hosts).contains(host)
    }

    /// `browser.openIn`'s browser for Claude's automatic page (the page's `SIGN_IN_ON_MACHINE`): a
    /// Chromium tab of this app whose localhost is the chat's machine (``AgentPaneModel/onOpenSignInOnMachine``).
    static let chatMachineBrowser = "cmux-chat-machine"

    /// The exact loopback callback an automatic provider sign-in redirects to on its machine.
    public nonisolated struct CallbackTarget: Equatable, Sendable {
        public let host: String
        public let port: UInt16
        public let path: String

        public init(host: String, port: UInt16, path: String) {
            self.host = host
            self.port = port
            self.path = path
        }
    }

    /// The port of a provider's own listener when `url` is its automatic page: an ``allowed(_:)``
    /// page whose one `redirect_uri` matches acpmux's `agent_login::parse::auto_url`. Nil otherwise.
    public static func callbackPort(_ url: URL) -> UInt16? { Self().callbackTarget(url)?.port }

    public static func callbackTarget(_ url: URL) -> CallbackTarget? { Self().callbackTarget(url) }

    public func claudeCallbackPort(_ url: URL) -> UInt16? { callbackTarget(url)?.port }

    public func callbackTarget(_ url: URL) -> CallbackTarget? {
        guard allowed(url),
              let pageHost = url.host?.lowercased(),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        let expectedHost: String
        let expectedPath: String
        if Self.claudeHosts.contains(pageHost) {
            expectedHost = "localhost"
            expectedPath = "/callback"
        } else if pageHost == "accounts.google.com" {
            expectedHost = "localhost"
            expectedPath = "/oauth2callback"
        } else if pageHost == "auth.openai.com" {
            expectedHost = "127.0.0.1"
            expectedPath = "/auth/callback"
        } else {
            return nil
        }
        let redirects = items.filter { $0.name == "redirect_uri" }
        let prefix = "http://\(expectedHost):"
        guard redirects.count == 1, let redirect = redirects[0].value,
              redirect.hasPrefix(prefix), redirect.hasSuffix(expectedPath) else { return nil }
        let rest = redirect.dropFirst(prefix.count)
        let digits = rest.dropLast(expectedPath.count)
        guard let port = UInt16(digits), port > 0, String(port) == digits else { return nil }
        return CallbackTarget(host: expectedHost, port: port, path: expectedPath)
    }
}

extension AgentPaneTransport {
    /// Spends the sign-in page credit a gesture-granted `_acpmux/agent_login/start` left on the
    /// current connection, for one open of `url`: true once, within ``AgentPaneSignInPage/lifetime``,
    /// and only for a provider sign-in page (any other URL leaves the credit).
    func takeSignInPage(_ url: URL) -> Bool {
        guard AgentPaneSignInPage().allowed(url) else { return false }
        return signInPageCredit.take(connection: current, now: gestures.uptime, lifetime: AgentPaneSignInPage.lifetime) == true
    }
}
