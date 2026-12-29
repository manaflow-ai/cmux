public import CmuxNextCompat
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
            if let prevHost = previous?.host() {
                returns.insert(Self.lowercaseHost(prevHost))
            }
            if !answers.isEmpty { returns.formUnion(answers) }
            return true
        }
        guard !returns.isEmpty, let host = url.host() else { return false }
        return returns.remove(Self.lowercaseHost(host)) != nil
    }

    /// The hosts a sign-in request in `url`, or in a URL it carries (`depth` levels down), returns to;
    /// nil when it carries none.
    private static func request(in url: URL, depth: Int) -> Set<String>? {
        if url.baseURL == nil {
            switch fastRequest(in: url.absoluteString, depth: depth) {
            case let .resolved(result): return result
            case .fallback: break
            }
        }
        return referenceRequest(in: url, depth: depth)
    }

    private enum FastRequestResult {
        case resolved(Set<String>?)
        case fallback
    }

    /// Single-pass UTF-8 query scanner avoiding `URLComponents` and `[URLQueryItem]` on ordinary URLs.
    private static func fastRequest(in absolute: String, depth: Int) -> FastRequestResult {
        var copy = absolute
        return copy.withUTF8 { buf in
            let n = buf.count
            var qStart = -1
            var qEnd = n
            var i = 0
            while i < n {
                let c = buf[i]
                if c == 0x23 { qEnd = i; break } // "#"
                if c == 0x3F && qStart == -1 { qStart = i + 1 } // "?"
                i += 1
            }
            guard qStart != -1 else { return .resolved(nil) }
            var found = false
            var answers: Set<String> = []
            var pos = qStart
            while pos <= qEnd {
                var itemEnd = pos
                var eqIdx = -1
                while itemEnd < qEnd {
                    let c = buf[itemEnd]
                    if c == 0x26 { break } // "&"
                    if c == 0x3D && eqIdx == -1 { eqIdx = itemEnd } // "="
                    itemEnd += 1
                }
                if itemEnd > pos {
                    let nameEnd = eqIdx == -1 ? itemEnd : eqIdx
                    // Fall back if parameter name is percent-encoded or non-ASCII.
                    for k in pos..<nameEnd {
                        let c = buf[k]
                        if c == 0x25 || c >= 0x80 { return .fallback }
                    }
                    let nameKind = classifyName(buf, start: pos, end: nameEnd)
                    if nameKind != .other { found = true }
                    if eqIdx != -1 {
                        let valStart = eqIdx + 1
                        let valLen = itemEnd - valStart
                        let needAnswer = nameKind == .answer
                        let maybeCarried = depth > 0 && valLen >= 7
                            && (buf[valStart] == 0x68 || buf[valStart] == 0x25) // "h" or "%"
                        if needAnswer || maybeCarried {
                            var hasPercent = false
                            for k in valStart..<itemEnd where buf[k] == 0x25 { hasPercent = true; break }
                            let rawVal = String(decoding: buf[valStart..<itemEnd], as: UTF8.self)
                            let decoded: String
                            if hasPercent {
                                guard let unescaped = rawVal.removingPercentEncoding else { return .fallback }
                                decoded = unescaped
                            } else {
                                decoded = rawVal
                            }
                            if needAnswer, let host = URL(string: decoded)?.host() {
                                answers.insert(lowercaseHost(host))
                            }
                            if maybeCarried,
                               decoded.hasPrefix("http://") || decoded.hasPrefix("https://"),
                               let carried = URL(string: decoded),
                               let inner = request(in: carried, depth: depth - 1) {
                                found = true
                                answers.formUnion(inner)
                            }
                        }
                    }
                }
                if itemEnd == qEnd { break }
                pos = itemEnd + 1
            }
            return .resolved(found ? answers : nil)
        }
    }

    private enum ParamKind { case other, requestOnly, answer }

    private static func classifyName(_ buf: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> ParamKind {
        let len = end - start
        switch len {
        case 9: return equalsASCII(buf, start: start, "client_id") ? .requestOnly : .other
        case 11: return equalsASCII(buf, start: start, "SAMLRequest") ? .requestOnly : .other
        case 12: return equalsASCII(buf, start: start, "redirect_uri") ? .answer : .other
        case 13: return equalsASCII(buf, start: start, "response_type") ? .requestOnly : .other
        case 16: return equalsASCII(buf, start: start, "openid.return_to") ? .answer : .other
        default: return .other
        }
    }

    private static func equalsASCII(_ buf: UnsafeBufferPointer<UInt8>, start: Int, _ lit: StaticString) -> Bool {
        lit.withUTF8Buffer { lbuf in
            for i in 0..<lbuf.count where buf[start + i] != lbuf[i] { return false }
            return true
        }
    }

    private static func lowercaseHost(_ host: String) -> String {
        for b in host.utf8 {
            if (b >= 0x41 && b <= 0x5A) || b >= 0x80 { return host.lowercased() }
        }
        return host
    }

    private static func referenceRequest(in url: URL, depth: Int) -> Set<String>? {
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
