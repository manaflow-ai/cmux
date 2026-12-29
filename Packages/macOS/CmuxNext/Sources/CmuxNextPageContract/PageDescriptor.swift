public import Foundation

/// One React page the app hosts (plans/cmux-next/react-pages.md 1, pane-protocol.md "Pages"):
/// its id (also the origin host, `cmux-page://<id>`), its bundled resource directory, and what it
/// may call. One origin per page id, so a page never shares an origin with another page.
public nonisolated struct PageDescriptor: Sendable, Hashable {
    public static let scheme = "cmux-page"

    /// `cmux.history`, `cmux.apps`, `cmux.settings`.
    public let id: String
    /// The directory under `Resources/pages/` that holds the page's `index.html`.
    public let resource: String
    /// Op and stream name prefixes the page may use (`cmux.history.`).
    public let namespaces: [String]
    /// Native UI ops the page may call (`cmux.app.action.run`).
    public let nativeOps: Set<String>
    /// Ops never allowed from this page even inside its namespaces (`cmux.settings.domains.publish`).
    public let denied: Set<String>
    /// Registry actions the page may run through `cmux.app.action.run` (`history.open`). A page
    /// runs nothing else, so a page bug cannot reach unrelated app actions.
    public let actions: Set<String>
    /// Of ``actions``, those the person's own fresh click or key in the page view runs as theirs
    /// (origin `user`, as the palette and menus run it), one gesture spent per run
    /// (``PageGestureActionProvider``): an action whose handler only opens its setup sheet for the person
    /// (`newCloudMachine` on Home). Page script alone, or a spent gesture, still runs it as `page`.
    public let gestureActions: Set<String>
    /// Of ``gestureActions``, those whose gesture must also be the HID system's own input (the app's
    /// `PersonInputLedger`): a click another process posts reaches WebKit as a real event, so a page
    /// gesture alone does not prove the person (``PageGestureActionProvider`` refuses it).
    public let personBackedActions: Set<String>
    /// The dispatcher commands this page takes on `cmux.page.command` (default: every page command).
    public let commands: Set<String>
    /// Namespace ops the page may only run through `cmux.app.action.run {action: <op>, args}`: the
    /// host shows the native confirmation of that kind, then runs the op as the user's own
    /// (deleting data, money, publishing, signing in). The page never calls them directly.
    public let confirmedOps: [String: PageConfirmation.Kind]
    /// Confirmed ops that guard nothing irreversible (opening a machine, signing in or out, opening
    /// billing): the person's own click in this page view (`PageCallContext.userGesture`, the host's
    /// record) runs one with no sheet, as the palette does; page script alone still gets the sheet.
    /// RFD 0058: a confirm stays only before an action that can't be undone.
    public let clickRunsOps: Set<String>
    /// Why each confirmed op a person's click still meets keeps its sheet (``PageConfirmation/Guard``):
    /// irreversible, spends money, or exposes a machine. Only ops in ``confirmedOps`` and not in
    /// ``clickRunsOps``; one with no guard is in ``guardlessConfirms``.
    public let confirmGuards: [String: PageConfirmation.Guard]
    /// The page's Content Security Policy (``PageCSP``); strict unless a first-party page widens it, or
    /// another built-in page adds image sources.
    public let csp: PageCSP
    /// The file `cmux-page://<id>/` serves (default `index.html`): a page whose root is a shared
    /// build (the diff viewer in the one webviews-app build) names its own entry html. A nested
    /// entry (`ui/index.html`, an extension's) is also the page URL's path (``url(route:)``).
    public let entry: String
    /// First path components the page instance's ``PageDynamicResourceSource`` answers
    /// (`__patch`); the scheme handler never serves a static file under one.
    public let dynamicPrefixes: Set<String>
    /// The page has its own search field: Cmd-F (the `find` action) sends it
    /// `focusSearch`, which focuses and selects that field (Settings,
    /// Keyboard Shortcuts, Passwords), instead of a find bar.
    public let ownsSearchField: Bool
    /// A first click in an inactive window reaches the page (``PageWKWebView``), as on the native
    /// controls. Off by default (fail closed): a page opts in only when no control on it acts on one
    /// click without a host confirmation sheet, so a click that only meant to bring the window
    /// forward cannot run one (Settings' browsing-data Clear, the agent pane's permission cards,
    /// Push, Apply and Remove, an app page's own content; those also say false explicitly, so a
    /// later default change cannot turn them on). A page that is off keeps WebKit's answer.
    public let acceptsFirstMouse: Bool
    /// The page shows saved documents in passive (sandboxed, scriptless) srcdoc frames, as the agent
    /// pane does: a frame's `about:srcdoc` load from the page's own document is allowed, and any
    /// navigation such a frame starts, or that would replace its document, is cancelled
    /// (``PageNavigation``). Off by default: other pages' frames keep their navigation hook.
    public let passiveFrames: Bool
    /// The page belongs to the Chief chat (Bring your history): Agent Chat Zoom scales it too
    /// (``PageWebView/followsChatZoom``). Off by default: a page keeps `app.uiScale` alone.
    public let followsChatZoom: Bool
    /// The router serves this page built-in host ops and streams with no descriptor entry: the title
    /// bar double-click, the swipe's two, the heartbeat, popups, the context menu and the built-in
    /// streams (``PageRouter``). False for an app page (``appPage(id:resource:namespaces:entry:)``):
    /// every message it sends passes ``admits(_:)`` before anything runs, and its namespaces are its
    /// own (`<host>.`), so it reaches none of them (next-review's BLOCK on #43033).
    public let servesHostOps: Bool

    public init(id: String, resource: String, namespaces: [String], nativeOps: Set<String> = [], denied: Set<String> = [],
                actions: Set<String> = [], gestureActions: Set<String> = [], personBackedActions: Set<String> = [], commands: Set<String> = PageNativeOp.commands,
                confirmedOps: [String: PageConfirmation.Kind] = [:], clickRunsOps: Set<String> = [],
                confirmGuards: [String: PageConfirmation.Guard] = [:], csp: PageCSP = .strict, entry: String = "index.html",
                dynamicPrefixes: Set<String> = [], ownsSearchField: Bool = false, acceptsFirstMouse: Bool = false,
                passiveFrames: Bool = false, followsChatZoom: Bool = false, servesHostOps: Bool = true) {
        self.id = id
        self.resource = resource
        self.namespaces = namespaces
        self.nativeOps = nativeOps
        self.denied = denied.union(confirmedOps.keys)
        self.actions = actions
        self.gestureActions = gestureActions.intersection(actions)
        self.personBackedActions = personBackedActions.intersection(self.gestureActions)
        self.commands = commands
        self.confirmedOps = confirmedOps
        self.clickRunsOps = clickRunsOps.intersection(confirmedOps.keys)
        self.confirmGuards = confirmGuards.filter { confirmedOps[$0.key] != nil && !clickRunsOps.contains($0.key) }
        // Only a first-party page may widen its policy (PageID). Another built-in (`cmux.`) page may
        // add image sources only (the GitHub page's image proxy), which loads pixels and runs nothing,
        // and keeps no daemon access, while its own narrowing (inline script off) stands (review
        // follow-up on #38075, F2); any other id gets the strict one.
        self.csp = PageID.isFirstParty(id) ? csp
            : PageID.isReserved(id) ? PageCSP(image: csp.image, inlineScript: csp.inlineScript) : .strict
        // A file inside the root: a name or a nested path (`ui/index.html`, an app's entry), never
        // an empty, `.`/`..` or dot-file component, a backslash or an absolute path.
        self.entry = Self.isEntryPath(entry) ? entry : "index.html"
        self.dynamicPrefixes = dynamicPrefixes
        self.ownsSearchField = ownsSearchField
        self.acceptsFirstMouse = acceptsFirstMouse
        self.passiveFrames = passiveFrames
        self.followsChatZoom = followsChatZoom
        self.servesHostOps = servesHostOps
    }

    /// Whether the page may call `op` (or subscribe to the stream `op`).
    public func admits(_ op: String) -> Bool {
        guard !denied.contains(op) else { return false }
        if nativeOps.contains(op) { return true }
        let opLen = op.utf8.count
        for ns in namespaces where opLen > ns.utf8.count && op.hasPrefix(ns) {
            return true
        }
        return false
    }

    /// Whether the router may run a built-in host op or stream `op` for this page: always for a page
    /// it serves them (``servesHostOps``), else only one the descriptor admits.
    public func admitsHostOp(_ op: String) -> Bool {
        servesHostOps || admits(op)
    }

    /// Whether `entry` names a file inside the page's root (``entry``).
    package static func isEntryPath(_ entry: String) -> Bool {
        var copy = entry
        let fast: Bool? = copy.withUTF8 { bytes in
            let n = bytes.count
            guard n > 0 else { return false }
            var segStart = 0
            for i in 0..<n {
                let b = bytes[i]
                if b == 0x2F { // /
                    if i == segStart { return false }
                    segStart = i + 1
                } else if b == 0x5C { // \
                    return false
                } else if i == segStart && b == 0x2E { // leading .
                    if i + 1 < n && bytes[i + 1] >= 0x80 { return nil } // combining mark fallback
                    return false
                }
            }
            return segStart < n
        }
        if let fast { return fast }
        let parts = entry.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("\\") }
    }

    /// `cmux-page://<id>`.
    public var origin: String { "\(Self.scheme)://\(id)" }

    /// The page URL, with `route` as the fragment (`#/settings/appearance?focus=<key>`). A route's
    /// valid escapes stay as they are (a fragment the page read from `location.hash`, where `%26`
    /// is a `&` inside a value, not a separator); everything else the fragment may not hold is encoded.
    public func url(route: String? = nil) -> URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = id
        // A nested entry loads at its own path, so its relative links resolve as in its folder.
        components.path = entry.utf8.contains(0x2F) ? "/" + entry : "/"
        if let route, !route.isEmpty {
            let fragment = route.hasPrefix("#") ? String(route.dropFirst()) : route
            if fragment.removingPercentEncoding != nil, let encoded = fragment.addingPercentEncoding(withAllowedCharacters: Self.encodedFragmentCharacters) {
                components.percentEncodedFragment = encoded
            } else {
                components.fragment = fragment
            }
        }
        return components.url ?? URL(fileURLWithPath: "/")
    }

    /// What an already encoded fragment may hold as is: the fragment's characters and the escapes' `%`.
    private static let encodedFragmentCharacters = CharacterSet.urlFragmentAllowed.union(CharacterSet(charactersIn: "%"))

    /// Whether `url` is a document of this page (its own origin).
    public func owns(_ url: URL?) -> Bool {
        guard let url, var scheme = url.scheme, var host = url.host else { return false }
        let schemeMatches = scheme.withUTF8 { b in
            b.count == 9 &&
            (b[0] | 0x20) == 0x63 && (b[1] | 0x20) == 0x6D && (b[2] | 0x20) == 0x75 && (b[3] | 0x20) == 0x78 &&
            b[4] == 0x2D &&
            (b[5] | 0x20) == 0x70 && (b[6] | 0x20) == 0x61 && (b[7] | 0x20) == 0x67 && (b[8] | 0x20) == 0x65
        }
        guard schemeMatches else { return false }
        var idCopy = id
        let hostMatches: Bool? = host.withUTF8 { hb in
            idCopy.withUTF8 { ib in
                guard hb.count == ib.count else {
                    for b in hb where b >= 0x80 { return nil }
                    for b in ib where b >= 0x80 { return nil }
                    return false
                }
                for i in 0..<hb.count {
                    let a = hb[i]
                    let b = ib[i]
                    if a >= 0x80 || b >= 0x80 { return nil }
                    let la = (a >= 0x41 && a <= 0x5A) ? (a | 0x20) : a
                    let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                    if la != lb { return false }
                }
                return true
            }
        }
        return hostMatches ?? (host.lowercased() == id.lowercased())
    }
}

public extension PageDescriptor {
    /// Whether OP runs with no sheet: one of ``clickRunsOps`` that the person's own click started.
    func runsOnClick(_ op: String, _ context: PageCallContext) -> Bool {
        context.userGesture && clickRunsOps.contains(op)
    }

    /// Confirmed ops whose sheet a person's own click still meets with no ``confirmGuards`` reason:
    /// confirms that guard nothing irreversible (RFD 0132's goal is none).
    var guardlessConfirms: Set<String> {
        Set(confirmedOps.keys).subtracting(clickRunsOps).subtracting(confirmGuards.keys)
    }
}

public extension PageCallContext {
    /// The call as the user's own after a confirmation (or a click that stands for one), keeping
    /// the click's record for an owner that needs it (opening the browser to sign in).
    var asConfirmedUser: PageCallContext {
        PageCallContext(page: page, origin: "user", confirmed: true, opid: opid, userGesture: userGesture, gestureEvent: gestureEvent)
    }
}
