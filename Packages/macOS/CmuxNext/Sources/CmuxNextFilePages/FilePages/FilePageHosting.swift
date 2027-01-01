public import CmuxNextDesign
public import CmuxNextFiles
public import CmuxNextPages
public import CmuxNextSettings
public import Foundation

/// What a file page tab asks of its owner (``FilePageService``): the workspace roots, the
/// recents and picker, the look (settings section, theme.css), preference writes, and where a
/// followed link opens.
public protocol FilePageHosting: AnyObject {
    var roots: FileWorkspaceRoots { get }
    /// `markdown.remoteImages`: load web images without a per-document click (default false).
    var remoteImages: Bool { get }
    /// `{home, items: [{path, name?, openedAt}]}` (diff-host.md "Empty state").
    func recents() -> JSONValue
    func record(_ url: URL)
    func chooseFile(start: URL?) async -> URL?
    /// `{settings?, themeCSS?, syntaxTheme?, languages?, screenReader?}`.
    func look() -> JSONValue
    func listenLook(_ onLook: @escaping @MainActor (JSONValue) -> Void) -> () -> Void
    /// Writes one `<section>.<key>` setting (PAGE-PREFS) as `writer`.
    func setPreference(key: String, value: JSONValue, by writer: SettingWriter) async throws
    /// The tab now shows `url` (its title follows the file).
    func opened(_ url: URL)
    /// http(s) in a cmux browser tab; mailto: and tel: through the system handler.
    func openExternal(_ url: URL)
    /// Another file, through the file routing (its own page tab).
    func openFile(_ url: URL)
    /// A cmux app link (`cmux://workspace/ws_…` and the other deep links) opened inside this app,
    /// never through the system; false when the app does not open it.
    func openAppLink(_ url: URL) -> Bool
    /// Whether `path` (canonical) is a recents entry the user opened.
    func isRecent(_ path: String) -> Bool
    /// The native "Open <path>?" sheet for a link outside every granted document's folder: shown
    /// only after a real user gesture, one at a time; false when refused or not shown.
    func confirmOpen(_ url: URL, userGesture: Bool) async -> Bool
    /// The native omnibar shows the file's path above the page (the Markdown omnibar), so the
    /// page's toolbar drops its own file name (config `omnibar: true`).
    var showsOmnibar: Bool { get }
    /// The page's link history moved (`cmux.markdown.history`): the omnibar's Back and Forward follow.
    func historyChanged(canBack: Bool, canForward: Bool)
    /// A page's edit of `url` (the R96 quit hook): the document's unsaved state and its draft.
    func edited(_ url: URL, text: String, baseHash: String?, writable: Bool) -> RecoveryDraftAcceptance
    /// A normal save of `url` wrote `hash`.
    func saved(_ url: URL, hash: String)
    func read(_ text: String, of url: URL) // the page saw `text` as `url`'s content (on disk or typed): its tab's name follows its title
    /// A runbook's Run (a new terminal beside the page) or Run all (a new agent chat), started in `cwd`; false when none opened.
    func run(_ run: RunbookRun, cwd: String) -> Bool
}

public extension FilePageHosting {
    func read(_ text: String, of url: URL) {}
    var showsOmnibar: Bool { false }
    func historyChanged(canBack: Bool, canForward: Bool) {}
    func run(_ run: RunbookRun, cwd: String) -> Bool { false }
}
