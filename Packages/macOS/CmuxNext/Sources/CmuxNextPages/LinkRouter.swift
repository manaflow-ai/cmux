public import AppKit
public import CmuxNextSettings
import CmuxNextCompat

/// The one place a link the person clicks in cmux goes (cx-ir3z4): terminals, agent chats, the
/// Home transcript, cmux pages, the Help menu and update notes all open through ``shared``. The
/// rule is ``LinkRouting`` (`browser.openLinksInCmuxBrowser`, `.hostsToOpenInEmbeddedBrowser`,
/// `.urlsToAlwaysOpenExternally`): an http(s) link opens in a cmux browser tab unless the rule
/// sends it to the default browser; any other scheme goes to the system. The App sets the
/// closures once at launch; before that a link goes to the system.
public final class LinkRouter {
    public static let shared = LinkRouter()

    /// The routing settings, read on every open.
    public var routing: () -> LinkRouting = { .fallback }
    /// `files.textEditor`, read when a path menu opens.
    public var textEditor: () -> String = { "" }
    /// A link this app opens itself whatever the setting (a Chief subagent's link); true when it did.
    /// `click` is how it was clicked, for an app link that falls back to its web page.
    public var appLink: (_ url: URL, _ click: Click) -> Bool = { _, _ in false }
    /// Opens a web link in a cmux browser tab of the current window, in the background (not
    /// selected) when asked. `source` is the tab the link was clicked in (a tab id), nil for the
    /// focused pane: the App places the tab beside it (`layout.linkPlacement`).
    public var openInCmux: (_ url: URL, _ background: Bool, _ source: String?) -> Void = { url, _, _ in NSWorkspace.shared.openInBackground(url) }
    /// Opens a web link a terminal program asked a browser for without the focus (``openTerminalLink``
    /// with `background`: an agent's command, or a program whose output is not a terminal): a cmux
    /// browser tab beside `source` that shows there (selected in the pane on the right, or in a new split)
    /// while the keyboard stays where it is. A sign-in page made unselected behind another tab never
    /// showed (Lawrence 2026-11-12, `pscale auth login`). The App places it; false (no pane shows `source`): ``openInCmux`` in the background.
    public var openProgramLink: (_ url: URL, _ source: String?) -> Bool = { _, _ in false }
    /// The tab (a tab id) of the pane showing a clicked view, nil when no pane shows it: the App
    /// finds the pane holding the view (``open(_:otherTarget:from:)``).
    public var sourceTab: (_ view: NSView) -> String? = { _ in nil }
    /// Whether the cmux GitHub page shows `url` (a github.com pull request): nil when it never does,
    /// true when a chat's click opens it there (`browser.openPullRequestsInGitHubPage`), false when
    /// the click opens its web page. The App sets it (CmuxNextGitHubViewer's `GitHubLink.clickOpensPage`).
    public var gitHubPage: (_ url: URL) -> Bool? = { _ in nil }
    /// Opens `url` in the cmux GitHub page whatever the setting, beside `source` (a tab id, nil: the
    /// focused pane); false when it could not, and the caller opens its web page.
    public var openGitHubPage: (_ url: URL, _ source: String?) -> Bool = { _, _ in false }
    /// Opens a Connect GitHub page (install, account chooser, installation settings, authorize) in the app's own panel,
    /// whose return the app finishes itself; false when it could not, and the caller opens it as a link. The App sets it.
    public var openGitHubInstall: (_ url: URL) -> Bool = { _ in false }
    /// Runs before a web link opens in a cmux browser tab, with the link, the tab it was clicked in (nil: the
    /// focused pane) and the open itself, which it calls once: now, or after it has readied the tab's profile.
    /// The App sets it so a page of cmux's own site opens signed in (`SignedInWebPage`); the default opens now.
    public var prepareCmuxPage: (_ url: URL, _ source: String?, _ open: @escaping () -> Void) -> Void = { _, _, open in open() }

    /// Opens a web link in the split on the right of `source` (a tab id, nil: the focused pane): a Shift-click
    /// (``opensInSplit(_:)``). The App runs Open Link in Split Right (`browser.link.openInSplit`), so the
    /// click, the menu row, the palette and the CLI take one path. False when nothing opened.
    public var splitOpener: (_ url: URL, _ source: String?) -> Bool = { _, _ in false }

    /// Connect GitHub's page: the app's own panel (``openGitHubInstall``), else where a link goes.
    public func openGitHubConnect(_ url: URL) {
        if openGitHubInstall(url) { return }
        open(url)
    }

    #if DEBUG
    /// `CMUX_NEXT_TEST_RECORD_EXTERNAL_OPENS=1` (live scripts): what would go to another app is
    /// recorded instead of opened. Every open is recorded either way (``recorded``).
    public let recordsExternalOpens = ProcessInfo.processInfo.environment["CMUX_NEXT_TEST_RECORD_EXTERNAL_OPENS"] == "1"
    /// Where links went, oldest first: `browser:<url>` (`browser-background:` for a background
    /// tab, `browser-program:` for a terminal program's link shown without the focus), `system:<url>`, `app:<app name>:<path>`, `default:<path>` (its default app), `finder:<path>`, `file:<path>` (a cmux file page), `cmux:<url>` (a link the app opened itself, ``appLink``).
    public var recorded: [String] = []
    #endif

    public init() {}

    /// How a link was clicked (``open(_:otherTarget:explicit:background:source:)``'s arguments), kept
    /// for an app link whose open falls back to the link's web page.
    public struct Click: Sendable, Equatable {
        public var otherTarget = false
        public var explicit = false
        public var background = false
        public var source: String?

        public init(otherTarget: Bool = false, explicit: Bool = false, background: Bool = false, source: String? = nil) {
            (self.otherTarget, self.explicit, self.background, self.source) = (otherTarget, explicit, background, source)
        }
    }

    /// Opens `url` where the rule sends a link clicked as `click`.
    public func open(_ url: URL, as click: Click) {
        open(url, in: target(for: url, otherTarget: click.otherTarget, explicit: click.explicit), background: click.background, source: click.source)
    }

    /// Shift-Command on a click: open the link in the browser the setting does not pick.
    public static func isOtherTarget(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.intersection(.deviceIndependentFlagsMask).isSuperset(of: [.command, .shift])
    }

    /// Shift alone on a click: the link opens in the split on the right (Lawrence 2026-12-06: "hold shift click
    /// should just open in split to right"). Shift with Command keeps picking the other browser.
    public static func opensInSplit(_ flags: NSEvent.ModifierFlags) -> Bool {
        flags.intersection([.command, .shift, .control, .option]) == .shift
    }

    /// Command without Shift on a click: the link's tab opens in the background, as Chrome's
    /// Cmd-click does; a plain click's tab takes the focus (Leo 2026-10-21).
    public static func opensInBackground(_ flags: NSEvent.ModifierFlags) -> Bool {
        let flags = flags.intersection(.deviceIndependentFlagsMask)
        return flags.contains(.command) && !flags.contains(.shift)
    }

    /// Where `url` goes now (``LinkRouting/target(for:otherTarget:explicit:)``).
    public func target(for url: URL, otherTarget: Bool = false, explicit: Bool = false) -> LinkRouting.Target {
        routing().target(for: url, otherTarget: otherTarget, explicit: explicit)
    }

    /// Opens a clicked link where the rule sends it; `otherTarget` is Shift-Command on the click,
    /// `background` a page's Cmd-click, `source` the tab it was clicked in (nil: the focused pane).
    /// Returns where it went, nil for an app link. `split` (a Shift-click): a web link in the split on the right
    /// (``openInSplit(_:source:)``), else as a plain click.
    @discardableResult
    public func open(_ url: URL, otherTarget: Bool = false, explicit: Bool = false, split: Bool = false, background: Bool = false,
                     source: String? = nil) -> LinkRouting.Target? {
        if split, case let shifted = openSplitClick(url, source: source), shifted.handled { return shifted.target }
        return open(url, otherTarget: otherTarget, explicit: explicit, background: background, source: source, program: false)
    }

    /// `program`: a terminal program asked for the link (``openTerminalLink``), so a background tab still shows (``openProgramLink``).
    private func open(_ url: URL, otherTarget: Bool, explicit: Bool, background: Bool, source: String?, program: Bool) -> LinkRouting.Target? {
        if openApp(url, Click(otherTarget: otherTarget, explicit: explicit, background: background, source: source)) { return nil }
        let target = target(for: url, otherTarget: otherTarget, explicit: explicit)
        open(url, in: target, background: background, source: source, program: program)
        return target
    }

    /// Opens a link clicked in `view` (a chat transcript, a cmux page) where the rule sends it,
    /// beside the pane that shows `view` (``sourceTab``), not the focused pane: Cmd-click always
    /// lands right of what was clicked.
    /// `split` (a Shift-click, ``opensInSplit(_:)``): a web link opens in the split on the right (``openInSplit(_:source:)``).
    @discardableResult
    public func open(_ url: URL, otherTarget: Bool = false, split: Bool = false, from view: NSView) -> LinkRouting.Target? {
        let source = sourceTab(view)
        if split, case let shifted = openSplitClick(url, source: source), shifted.handled { return shifted.target }
        return open(url, otherTarget: otherTarget, source: source)
    }

    /// Opens a link clicked in `view` with `modifiers` held (``open(_:otherTarget:from:)``):
    /// Shift-Command picks the other browser, Command alone opens the tab in the background,
    /// Shift alone opens it in the split on the right.
    @discardableResult
    public func open(_ url: URL, modifiers: NSEvent.ModifierFlags, from view: NSView) -> LinkRouting.Target? {
        open(url, modifiers: modifiers, source: sourceTab(view))
    }

    /// ``open(_:modifiers:from:)`` from tab `source` (nil: the focused pane).
    @discardableResult
    public func open(_ url: URL, modifiers: NSEvent.ModifierFlags, source: String?) -> LinkRouting.Target? {
        if Self.opensInSplit(modifiers), case let shifted = openSplitClick(url, source: source), shifted.handled { return shifted.target }
        return open(url, otherTarget: Self.isOtherTarget(modifiers), background: Self.opensInBackground(modifiers), source: source)
    }

    /// A Shift-click: a link this app opens itself (``appLink``) as a click does, else a web link in the split on the
    /// right (``openInSplit(_:source:)``), with where it went (nil: an app link). Not `handled` when neither took it:
    /// the caller opens it as a plain click.
    private func openSplitClick(_ url: URL, source: String?) -> (handled: Bool, target: LinkRouting.Target?) {
        if appLink(url, Click(source: source)) { return (true, nil) }
        return openInSplit(url, source: source) ? (true, .cmuxBrowser) : (false, nil)
    }

    /// A Shift-click's web link in the split on the right of `source` (``splitOpener``): the person asked for a
    /// cmux browser split, so only the external rules and host list send it out (as Cmd-Option's `explicit`).
    /// False, opening nothing, for any other link (a path, a `cmux://` link), a link those rules send out, or
    /// while the cmux browser is off: the caller opens it as a plain click. True once it is the cmux browser's.
    @discardableResult
    public func openInSplit(_ url: URL, source: String?) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), routing().browserEnabled,
              target(for: url, explicit: true) == .cmuxBrowser else { return false }
        record("browser-split:" + url.absoluteString)
        // A split that cannot open (no window or pane for `source`, the action unavailable) still opens the link,
        // where a plain click puts it: a Shift-click never loses its link, also after a cmux site page's profile
        // was readied first (the open then runs later, when no caller can fall back any more).
        prepareCmuxPage(url, source) { [self] in
            if !splitOpener(url, source) { record("browser:" + url.absoluteString); openInCmux(url, false, source) }
        }
        return true
    }

    /// Opens `url` in `target` whatever the link setting (a menu's Open in cmux Browser, Open in
    /// Default Browser). A non-web URL never opens in cmux, nor any URL while the cmux browser is
    /// off (`browser.enabled`). `source` is the tab it was clicked in (nil: the focused pane).
    public func open(_ url: URL, in target: LinkRouting.Target, background: Bool = false, source: String? = nil) {
        open(url, in: target, background: background, source: source, program: false)
    }

    private func open(_ url: URL, in target: LinkRouting.Target, background: Bool, source: String?, program: Bool) {
        let web = url.scheme?.lowercased() == "http" || url.scheme?.lowercased() == "https"
        if target == .cmuxBrowser, web, routing().browserEnabled {
            prepareCmuxPage(url, source) { [self] in
                if program, background, openProgramLink(url, source) { return record("browser-program:" + url.absoluteString) }
                record((background ? "browser-background:" : "browser:") + url.absoluteString)
                openInCmux(url, background, source)
            }
            return
        }
        if recordsInstead("system:" + url.absoluteString) { return }
        // Never the blocking open: a click handler may hold a renderer lock.
        NSWorkspace.shared.openInBackground(url)
    }

    /// Opens a link a terminal program asked a browser for (`browser.open_link`) in cmux: in a cmux
    /// browser tab whatever the rule when `explicit` (a `target` or a `terminal.linkOpener` rule
    /// names cmux), else where the rule sends it, beside `source`, the tab of the caller's terminal.
    /// Returns where it went (an app link counts as cmux), or nil when it opened nothing because
    /// `terminal` was named but no tab shows it (`source` nil) and the link would open in a cmux
    /// tab: that tab never lands beside whichever pane has focus, which may be another window or
    /// browser profile (#29224). With no `terminal` the focused pane is meant.
    public func openTerminalLink(_ url: URL, terminal: String?, source: String?, explicit: Bool,
                                 background: Bool) -> LinkRouting.Target? {
        if terminal != nil, source == nil, routing().browserEnabled, explicit || target(for: url) == .cmuxBrowser { return nil }
        guard explicit else { return open(url, otherTarget: false, explicit: false, background: background, source: source, program: true) ?? .cmuxBrowser }
        open(url, in: .cmuxBrowser, background: background, source: source, program: true)
        return routing().browserEnabled ? .cmuxBrowser : .system
    }

    /// Opens `file` (or a web link) with the app at `app`.
    public func open(_ url: URL, withApplicationAt app: URL) {
        if recordsInstead("app:\(app.deletingPathExtension().lastPathComponent):\(url.isFileURL ? url.path : url.absoluteString)") { return }
        NSWorkspace.shared.openInBackground([url], withApplicationAt: app)
    }

    /// Opens a file or folder in its default app (a folder in Finder).
    public func openFile(_ file: URL) {
        if recordsInstead("default:" + file.path) { return }
        NSWorkspace.shared.openInBackground(file)
    }

    /// A folder opens in Finder; a package (an app, a bundle) and a file show selected in their
    /// folder, never launched.
    public func showInFinder(_ url: URL, reveal: Bool = false) {
        if recordsInstead("finder:" + url.path) { return }
        if reveal || (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true {
            NSWorkspace.shared.revealInBackground([url])
        } else {
            NSWorkspace.shared.openInBackground(url)
        }
    }

    public func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Opens a cmux app link in the app (``appLink``), recording `cmux:<url>` (DEBUG); false when it is no app link.
    public func openApp(_ url: URL, _ click: Click = Click()) -> Bool {
        guard appLink(url, click) else { return false }
        record("cmux:" + url.absoluteString)
        return true
    }

    /// Records `entry` (DEBUG); true when the open must not happen (a recording run).
    private func recordsInstead(_ entry: String) -> Bool {
        record(entry)
        #if DEBUG
        return recordsExternalOpens
        #else
        return false
        #endif
    }

    public func record(_ entry: String) {
        #if DEBUG
        recorded.append(entry)
        #endif
    }
}
