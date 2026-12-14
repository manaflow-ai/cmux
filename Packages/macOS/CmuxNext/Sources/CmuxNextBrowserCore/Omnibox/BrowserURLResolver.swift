public import Foundation

/// Decides whether address bar text is a URL to load or a search query. The
/// rules live in Rust (cmux-url-input `TypedInput`, src/typed.rs, over
/// URLInputFFI); this type keeps the home folder and the tab's engine.
///
/// Rules, in order:
/// 1. Line breaks and tabs from a wrapped terminal paste are removed only
///    when the break comes after the URL's authority (host) has ended, so
///    `https://example.com/very/\nlong/path` loads while `example.\ncom`
///    searches.
/// 2. Explicit `http`, `https`, `file`, and `about:blank` load; with
///    `allowsChromiumSchemes` (Chromium tabs) also `chrome://` WebUI,
///    `chrome-extension://` pages, `view-source:` of web/file/extension pages,
///    and `about:` aliases of WebUI pages, in
///    Chromium's canonical form (ChromiumInternalURL: `chrome://extensions`
///    is `chrome://extensions/`); every tab also takes the `chrome://` pages
///    cmux shows itself (ChromiumPageRoute), `cmux://stashed`, the Stashed Tabs page
///    (`cmuxAppPageHosts`; the App opens it), and Mac Screen addresses
///    (`cmux://mac-screen`; an old `cmux-vnc://pair?…` pairing link, which the host refuses
///    with a word and never loads). Every other scheme (`javascript:`,
///    `data:`, `mailto:`, ...) is searched, so typed text can never run
///    script or open another app.
/// 3. `/abs/path`, `~`, and `~/path` are file URLs, spaces allowed.
/// 4. Remaining text with whitespace is a search, except an explicit
///    `http`, `https` or `file` URL whose spaces all come after its host:
///    it loads with them percent-encoded, as in Chrome.
/// 5. Scheme-less text: userinfo (`user@host`) is refused, loopback hosts
///    and non-unique hosts (private IPs, `devbox:8080`, `router/`,
///    `nas.local`) get `http`, other dotted hosts, IPv6 literals or hosts
///    with a port get `https`, and single words search.
public nonisolated struct BrowserURLResolver: Sendable {
    private let homeDirectory: URL
    public var allowsChromiumSchemes: Bool

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser, allowsChromiumSchemes: Bool = false) {
        self.homeDirectory = homeDirectory
        self.allowsChromiumSchemes = allowsChromiumSchemes
    }

    /// Whether `text` holds an old Mac Screen pairing link (`cmux-vnc://pair?…`
    /// or `cmux-vnc:pair?…`, any case, anywhere in the text). The link carries a
    /// room secret, so no input surface loads, searches or sends such text to an
    /// agent: the address bar, the New Tab field and `newTab.submit` refuse it with
    /// Mac Screen's word. The New Tab page's `newTabIntent.ts` keeps the same rule;
    /// `webviews/test/fixtures/new-tab-intents.json` holds both to it.
    public static func containsPairingLink(_ text: String) -> Bool {
        URLInputFFI.containsPairingLink(text)
    }

    private static let viewSourcePrefix = "view-source:"
    private static let viewSourceInnerSchemes: Set<String> = ["http", "https", "file", "chrome-extension"]

    /// Whether typed `text` names a page that opens only in Chromium
    /// (`chrome://`, `chrome-extension://`, an `about:` WebUI alias, or `view-source:`).
    public static func isChromiumOnlyTyped(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return ChromiumInternalURL(typed: trimmed) != nil
            || BrowserURLResolver(allowsChromiumSchemes: true).url(for: trimmed)?.scheme?.lowercased() == "view-source"
    }

    /// A URL to load, or nil when the text should be searched.
    public func url(for input: String) -> URL? {
        let home = homeDirectory.path(percentEncoded: false)
        if let viewSource = viewSourceURL(for: input, home: home) {
            return viewSource
        }
        return URLInputFFI.resolveTyped(input, home: home, allowsChromium: allowsChromiumSchemes)
            .flatMap { URL(string: $0) }
    }

    /// Resolves `view-source:<target>` in Chromium tabs (`allowsChromiumSchemes`).
    /// Only safe inner destinations (`http`, `https`, `file`, `chrome-extension`,
    /// or `about:blank`) load; nested `view-source:`, scripts, and cmux
    /// pairing/internal addresses return nil so they search instead.
    private func viewSourceURL(for input: String, home: String) -> URL? {
        guard allowsChromiumSchemes, !Self.containsPairingLink(input) else { return nil }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > Self.viewSourcePrefix.count,
              trimmed.prefix(Self.viewSourcePrefix.count).lowercased() == Self.viewSourcePrefix
        else { return nil }
        let inner = String(trimmed.dropFirst(Self.viewSourcePrefix.count))
        guard let first = inner.first, !first.isWhitespace,
              !inner.lowercased().hasPrefix(Self.viewSourcePrefix)
        else { return nil }
        guard let resolved = URLInputFFI.resolveTyped(inner, home: home, allowsChromium: true),
              let innerURL = URL(string: resolved),
              let scheme = innerURL.scheme?.lowercased(),
              Self.viewSourceInnerSchemes.contains(scheme) || resolved.lowercased() == "about:blank"
        else { return nil }
        return URL(string: Self.viewSourcePrefix + resolved)
    }

    /// `localhost`, `*.localhost`, `127.0.0.0/8`, `::1`, and `0.0.0.0`
    /// (`host` lowercased, IPv6 brackets stripped).
    package static func isLoopback(_ host: String) -> Bool {
        URLInputFFI.isLoopbackHost(host)
    }
}
