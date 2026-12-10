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

    /// The port of Claude's own listener when `url` is its automatic page: an ``allowed(_:)`` page
    /// whose one `redirect_uri` is exactly `http://localhost:<port>/callback` (acpmux's
    /// `agent_login::parse::auto_url`). Nil for any other page.
    public static func callbackPort(_ url: URL) -> UInt16? { Self().claudeCallbackPort(url) }

    public func claudeCallbackPort(_ url: URL) -> UInt16? {
        let host = url.host?.lowercased()
        let isClaude = allowed(url, forClaude: true)
        let isGoogle = allowed(url) && host == "accounts.google.com"
        let isOpenAI = allowed(url) && host == "auth.openai.com"
        guard isClaude || isGoogle || isOpenAI,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        let redirects = items.filter { $0.name == "redirect_uri" }
        guard redirects.count == 1, let redirect = redirects[0].value else { return nil }
        let digits: Substring
        if isOpenAI {
            let rest: Substring
            if redirect.hasPrefix("http://127.0.0.1:") {
                rest = redirect.dropFirst("http://127.0.0.1:".count)
            } else if redirect.hasPrefix("http://localhost:") {
                rest = redirect.dropFirst("http://localhost:".count)
            } else {
                return nil
            }
            guard rest.hasSuffix("/auth/callback") else { return nil }
            digits = rest.dropLast("/auth/callback".count)
        } else {
            guard redirect.hasPrefix("http://localhost:") else { return nil }
            let rest = redirect.dropFirst("http://localhost:".count)
            if rest.hasSuffix("/callback") {
                digits = rest.dropLast("/callback".count)
            } else if rest.hasSuffix("/oauth2callback") {
                digits = rest.dropLast("/oauth2callback".count)
            } else {
                return nil
            }
        }
        guard let port = UInt16(digits), port > 0, String(port) == digits else { return nil }
        return port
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
