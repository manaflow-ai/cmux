import Foundation

/// Who can reach a link, as the Rust classifier (`link_open_side` in
/// cmux-mobile-link-ffi) decides from its address.
public enum TerminalLinkReach: Equatable, Sendable {
    /// A public address: this iPhone reaches it as well as the Mac does.
    case phone
    /// An address only the Mac reaches: loopback, a LAN or tailnet host, a bare host name.
    case mac
    /// A file on the terminal's Mac (a path the program printed, `file://`): only the Mac
    /// opens it, in a cmux browser tab as its Cmd-click does.
    case macFile
    /// Not a page to open (`javascript:`, an app's scheme, no host).
    case notWeb
}

/// How the person opened a link in a terminal on this iPhone.
public enum TerminalLinkAction: Equatable, Sendable {
    /// A tap on the link in the terminal's rows.
    case tap
    /// Open Link in the selection's edit menu: the in-app browser, like the Mac's Cmd-click.
    case openLink
    /// Open in Safari in the selection's edit menu.
    case openInSafari
}

/// Where a link opened from a terminal on this iPhone goes.
public enum TerminalLinkDestination: Equatable, Sendable {
    /// A Safari view over the terminal, on this iPhone (Safari's passkeys, AutoFill and
    /// cookies; Done comes back to the terminal).
    case phone(URL)
    /// Safari, or the default browser, on this iPhone.
    case systemBrowser(URL)
    /// A cmux browser tab beside the terminal in its workspace (the Mac's Cmd-click): the
    /// Mac opens it, and this iPhone shows it where Settings → Browser → Open New Pages says.
    case browserTab(URL)
    /// Nothing opens.
    case none
}

/// What the selection's edit menu offers for the link it touches.
public enum TerminalLinkMenuItem: Equatable, Sendable {
    case openLink
    case openInSafari
    /// Copy Link, or Copy Path for a file.
    case copyLink
}

/// Decides where a terminal's link opens. A tap opens a web link where it can be reached
/// (a public page on this iPhone, a page only the Mac reaches in a browser tab beside the
/// terminal). Open Link in the selection's menu opens any link in that browser tab, the
/// in-app browser, as the Mac's Cmd-click does; Open in Safari opens a public page in Safari.
///
/// ```swift
/// let route = TerminalLinkRoute(opensOnMac: true)
/// route.destination(for: github, reach: .phone, action: .tap)       // .phone(github)
/// route.destination(for: github, reach: .phone, action: .openLink)  // .browserTab(github)
/// route.destination(for: localhost, reach: .mac, action: .tap)      // .browserTab(localhost)
/// route.menu(for: github, reach: .phone)                            // [.openLink, .openInSafari, .copyLink]
/// ```
public struct TerminalLinkRoute: Equatable, Sendable {
    /// The terminal's workspace can open a browser tab on its Mac.
    public var opensOnMac: Bool

    public init(opensOnMac: Bool) {
        self.opensOnMac = opensOnMac
    }

    public func destination(for url: URL, reach: TerminalLinkReach, action: TerminalLinkAction) -> TerminalLinkDestination {
        switch reach {
        case .notWeb:
            return .none
        case .macFile:
            // Only the Mac has the file; Safari has nothing to show.
            return opensOnMac && action != .openInSafari ? .browserTab(url) : .none
        case .phone, .mac:
            switch action {
            case .openInSafari: return .systemBrowser(url)
            case .openLink: return opensOnMac ? .browserTab(url) : .phone(url)
            case .tap: return reach == .mac && opensOnMac ? .browserTab(url) : .phone(url)
            }
        }
    }

    /// The edit menu's link rows, in order: Open Link when it opens somewhere, Open in
    /// Safari for a public page, and Copy Link always.
    public func menu(for url: URL, reach: TerminalLinkReach) -> [TerminalLinkMenuItem] {
        var items: [TerminalLinkMenuItem] = []
        if destination(for: url, reach: reach, action: .openLink) != .none { items.append(.openLink) }
        // Copy Link before Open in Safari: the edit menu shows two items a page on a phone.
        if reach != .notWeb { items.append(.copyLink) }
        if reach == .phone { items.append(.openInSafari) }
        return items
    }
}

/// The one link a terminal selection offers in its edit menu: the link any selected cell
/// is part of, found in the text (``TerminalLinkFinder/links(touching:)``) or set by the
/// program with OSC 8 (`ESC ] 8 ; ; URI ESC \`), whose shown text can be any words.
///
/// ```swift
/// TerminalSelectionLink.resolve(hyperlinks: [], textLinks: [docs])          // docs.url
/// TerminalSelectionLink.resolve(hyperlinks: ["https://a.io"], textLinks: []) // https://a.io
/// TerminalSelectionLink.resolve(hyperlinks: [], textLinks: [docs, blog])    // nil: which one?
/// ```
public enum TerminalSelectionLink {
    /// The link to offer: the OSC 8 link when the selection touches exactly one (its text
    /// may itself read as another URL, the program's label for it); else the one link in
    /// the text. Nil when there is none, or more than one to choose from.
    public static func resolve(hyperlinks: [String], textLinks: [TerminalLink]) -> URL? {
        var targets: [URL] = []
        for uri in hyperlinks {
            guard let url = hyperlinkURL(uri) else { continue }
            if !targets.contains(url) { targets.append(url) }
        }
        if !targets.isEmpty { return targets.count == 1 ? targets[0] : nil }
        let urls = textLinks.map(\.url).reduce(into: [URL]()) { if !$0.contains($1) { $0.append($1) } }
        return urls.count == 1 ? urls[0] : nil
    }

    /// An OSC 8 target the menu may open: an `http(s)` page with a host, or a file
    /// (`file://host/path`, `ls --hyperlink`'s form, read as the path on the terminal's Mac).
    /// Nil for any other scheme: the terminal's text comes from the Mac and runs nothing.
    public static func hyperlinkURL(_ uri: String) -> URL? {
        guard let url = URL(string: uri.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        switch url.scheme?.lowercased() {
        case "http", "https": return url.host()?.isEmpty == false ? url : nil
        case "file": return url.path.count > 1 ? URL(fileURLWithPath: url.path) : nil
        default: return nil
        }
    }

    /// What Copy Link puts on the pasteboard: a file's path (`~/…` as printed for one under the
    /// home folder), any other link's address.
    public static func copyText(_ url: URL) -> String {
        homePath(url) ?? (url.isFileURL ? url.path : url.absoluteString)
    }

    /// A file under the home folder of the terminal's Mac, `~/…` as a program printed it: this
    /// iPhone does not know where that folder is, so the URL keeps the `~` (`file:///~/…`) and
    /// the Mac's side resolves it when the link opens (`LiveWorkspaceCreationBackend.macFileURL`).
    public static func homeURL(_ path: String) -> URL {
        URL(fileURLWithPath: "/" + path)
    }

    /// The `~/…` path of a ``homeURL(_:)``, nil for any other link.
    public static func homePath(_ url: URL) -> String? {
        guard url.isFileURL else { return nil }
        let path = url.path(percentEncoded: false)
        guard path.hasPrefix("/~/"), path.count > 3 else { return nil }
        return String(path.dropFirst())
    }
}
