public import CmuxNextSettings
import Foundation

/// Whether a Chromium tab that committed a page moves to WebKit for its `browser.siteEngines` rule.
///
/// The resolver (`BrowserEngineResolver`) reads the rule only when a tab is made with a URL. A tab
/// that reaches the site later (an address typed on the New Tab page, a restored record, a search
/// result clicked in the same tab) kept Chromium, and Spotify then showed "Playback of protected
/// content is not enabled" (https://github.com/manaflow-ai/cmux/issues/45018) or played its clear
/// lead and stopped. A committed page moves when the tab entered the site: its first web page, an
/// address the person typed, or a page reached from a page no WebKit rule covers (a link, a server
/// redirect). A sign-in's legs stay with the cookies the sign-in set (``BrowserSignInLegs``), and so
/// does a page that keeps `window.opener`; the protected-media probe (`BrowserProtectedMedia`) still
/// moves them if playback is refused. Pure.
///
/// ```swift
/// let move = BrowserSiteEngineNavigation(siteEngine: rules.engine(for: url), engineIsChromium: true, enteredSite: true,
///                                        signInLeg: false, keepsOpener: false, enginePinned: false, alreadyReopened: false,
///                                        agentDriven: false)
/// if move.reopensInWebKit { ... }
/// ```
public nonisolated struct BrowserSiteEngineNavigation: Sendable, Equatable {
    /// The `browser.siteEngines` rule for the committed page, nil when none matches.
    public var siteEngine: BrowserDefaultEngine?
    /// The tab shows its page in Chromium (a WebKit tab never moves).
    public var engineIsChromium: Bool
    /// The tab entered the page's site: its first web page (after the New Tab page, a blank page, a
    /// restore), an address the person typed, or a page reached from a page no WebKit rule covers
    /// (a search result, a link, a server redirect). A page reached from a page under a WebKit rule
    /// (Spotify to Spotify in a tab that stayed) did not.
    public var enteredSite: Bool
    /// The page is a leg of a sign-in: an authorization request, or the page it returns to.
    public var signInLeg: Bool
    /// The page was made by its opener's engine and keeps `window.opener` (a popup adopted as a tab).
    public var keepsOpener: Bool
    /// Someone asked for the tab's engine (`--engine chromium`, the other-browser modifier): their
    /// choice wins.
    public var enginePinned: Bool
    /// The tab reopened in WebKit once already (a site rule or a protected media refusal).
    public var alreadyReopened: Bool
    /// An agent drives the tab: moving it would take the page from under the agent.
    public var agentDriven: Bool

    public init(siteEngine: BrowserDefaultEngine?, engineIsChromium: Bool, enteredSite: Bool, signInLeg: Bool, keepsOpener: Bool,
                enginePinned: Bool, alreadyReopened: Bool, agentDriven: Bool) {
        self.siteEngine = siteEngine
        self.engineIsChromium = engineIsChromium
        self.enteredSite = enteredSite
        self.signInLeg = signInLeg
        self.keepsOpener = keepsOpener
        self.enginePinned = enginePinned
        self.alreadyReopened = alreadyReopened
        self.agentDriven = agentDriven
    }

    /// True when the tab reopens in WebKit at the committed address.
    public var reopensInWebKit: Bool {
        siteEngine == .webkit && engineIsChromium && enteredSite && !signInLeg && !keepsOpener && !enginePinned
            && !alreadyReopened && !agentDriven
    }
}

/// The legs of the sign-ins one tab runs. An OAuth 2.0 or OpenID Connect authorization request
/// (RFC 6749 section 4.1.1: `client_id`, `response_type`, `redirect_uri`), an OpenID 2.0 one
/// (`openid.return_to`) or a SAML one (`SAMLRequest`) starts a sign-in whose state lives in the
/// cookies of the engine that sent it, on both ends: the identity provider's and the site the answer
/// returns to. Moving the request, or the page it returns to, to WebKit loses them. An identity
/// provider that has to ask for a password first redirects the request to its sign-in page and
/// carries it in a parameter (`accounts.spotify.com/login?continue=<the authorize URL>`), so a URL
/// that carries one counts too.
///
/// The request is a leg; so is the first page the tab then commits on a host the sign-in returns to
/// (its `redirect_uri` or `openid.return_to`, and the page that sent it), which ends that sign-in. A
/// sign-in that never comes back keeps its hosts until the tab commits one. Pure.
nonisolated struct BrowserSignInLegs: Sendable, Equatable {
    /// Hosts a sign-in this tab started returns to.
    private var returns: Set<String> = []

    /// Notes `url`, the page the tab committed after `previous`; true when it is a leg of a sign-in.
    mutating func commit(_ url: URL, after previous: URL?) -> Bool {
        if let answers = Self.request(in: url, depth: 2) {
            returns.formUnion([previous?.host()?.lowercased()].compactMap(\.self) + answers)
            return true
        }
        guard let host = url.host()?.lowercased() else { return false }
        return returns.remove(host) != nil
    }

    /// The hosts a sign-in request in `url`, or in a URL it carries (`depth` levels down), returns to;
    /// nil when it carries none.
    private static func request(in url: URL, depth: Int) -> Set<String>? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var found = items.contains { requestNames.contains($0.name) }
        var answers = Set(items.filter { answerNames.contains($0.name) }.compactMap { $0.value.flatMap(URL.init(string:))?.host()?.lowercased() })
        guard depth > 0 else { return found ? answers : nil }
        for value in items.compactMap(\.value) where value.hasPrefix("http://") || value.hasPrefix("https://") {
            guard let carried = URL(string: value), let inner = request(in: carried, depth: depth - 1) else { continue }
            found = true
            answers.formUnion(inner)
        }
        return found ? answers : nil
    }

    private static let requestNames: Set<String> = ["client_id", "response_type", "redirect_uri", "openid.return_to", "SAMLRequest"]
    private static let answerNames: Set<String> = ["redirect_uri", "openid.return_to"]
}
