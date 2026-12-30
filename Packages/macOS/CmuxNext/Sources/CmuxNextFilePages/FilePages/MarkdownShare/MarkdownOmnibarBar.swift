public import AppKit
public import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextDesign

/// What the Markdown omnibar asks of its tab's owner (``FilePageService``).
public struct MarkdownOmnibarActions {
    /// Opens a committed URL: `disposition` nil loads it in this tab (a Markdown file in place,
    /// anything else beside it), else in a new tab or window.
    public var open: (URL, OmnibarDisposition?) -> Void
    /// Gives the keyboard back to the page (after a commit or Escape).
    public var returnFocus: () -> Void
    /// The local live link of a file (``MarkdownLiveShareServer``).
    public var liveLink: (URL) async -> URL?
    /// Opens a web URL in a cmux browser tab beside the page.
    public var openInBrowser: (URL) -> Void
    /// Back, Forward and Reload (Cmd-[, Cmd-], Cmd-R): the page's link history and the file again
    /// from disk (the page's `back`, `forward` and `reload` commands).
    public var back: () -> Void
    public var forward: () -> Void
    public var reload: () -> Void

    public init(open: @escaping (URL, OmnibarDisposition?) -> Void, returnFocus: @escaping () -> Void, liveLink: @escaping (URL) async -> URL?, openInBrowser: @escaping (URL) -> Void, back: @escaping () -> Void = {}, forward: @escaping () -> Void = {}, reload: @escaping () -> Void = {}) {
        self.open = open
        self.returnFocus = returnFocus
        self.liveLink = liveLink
        self.openInBrowser = openInBrowser
        self.back = back
        self.forward = forward
        self.reload = reload
    }
}

/// The Markdown tab's top bar (plans/cmux-next/markdown-omnibar-DESIGN.md sections 2 and 2b): the
/// browser's own omnibar row (``OmnibarToolbarView``, one implementation with the browser tab:
/// Back, Forward and Reload, field, glass, suggestions, keys) showing the file's path, and the Share
/// menu on the page-info chip. The bar shows no repo chip at its end (Lucas 2026-12-05: "for files in
/// the omnibar we should not display this"): the Share menu's first row names the path in its repo.
/// It only uses the omnibar's public API.
public final class MarkdownOmnibarBar: NSView {
    public let toolbar: OmnibarToolbarView
    private let reader: MarkdownFileLocationReader
    private let actions: MarkdownOmnibarActions
    private var file: URL?
    public private(set) var location: MarkdownFileLocation?
    private var reading: Task<Void, Never>?
    private var canBack = false
    private var canForward = false

    public init(suggestionEngine: OmniboxSuggestionEngine, reader: MarkdownFileLocationReader = MarkdownFileLocationReader(),
         actions: MarkdownOmnibarActions) {
        toolbar = OmnibarToolbarView(suggestionEngine: suggestionEngine, navigation: true)
        self.reader = reader
        self.actions = actions
        super.init(frame: .zero)
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(toolbar)
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: trailingAnchor),
            toolbar.topAnchor.constraint(equalTo: topAnchor),
            toolbar.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        toolbar.onBack = actions.back
        toolbar.onForward = actions.forward
        toolbar.onReload = actions.reload
        let bar = toolbar.addressBar
        bar.onEvent = { [weak self] event in self?.handle(event) }
        bar.onPageInfo = { [weak self] in self?.popUpShareMenu() }
        bar.setAccessibilityIdentifier("cmux.markdown.omnibar")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The tab shows `file` (nil: the empty state): the field shows its path; the Share menu's git
    /// rows follow once git answers.
    public func show(_ file: URL?) {
        let file = file?.standardizedFileURL
        guard file != self.file else { return }
        self.file = file
        location = nil
        updateNavigation()
        toolbar.addressBar.update(url: file, security: .local)
        reading?.cancel()
        guard let file else { return }
        reading = Task { [weak self, reader] in
            let location = await reader.read(file)
            guard let self, !Task.isCancelled, self.file == file else { return }
            self.location = location
        }
    }

    /// The page's link history moved (`cmux.markdown.history`): Back and Forward follow it.
    public func setHistory(canBack: Bool, canForward: Bool) {
        self.canBack = canBack
        self.canForward = canForward
        updateNavigation()
    }

    /// Back and Forward follow the page's history; Reload needs a file (not the empty state).
    private func updateNavigation() {
        toolbar.setNavigation(canGoBack: canBack, canGoForward: canForward, canReload: file != nil)
    }

    /// The git state may have changed (a save): read it again.
    public func refresh() {
        let file = file
        self.file = nil
        show(file)
    }

    /// Focus Location Bar (Cmd-L) on a Markdown tab: the field takes the keyboard, path selected.
    public func focusLocation() {
        toolbar.addressBar.focus()
    }

    private func handle(_ event: OmnibarEvent) {
        switch event {
        case .didEndEditing(.commit(let url)):
            toolbar.addressBar.showPageURL()
            actions.returnFocus()
            actions.open(url, nil)
        case .didEndEditing(.open(let url, let disposition)):
            toolbar.addressBar.showPageURL(); actions.returnFocus()
            actions.open(url, disposition)
        case .didOpenInBackground(let url): actions.open(url, .newBackgroundTab)
        case .didEndEditing(.cancel), .didEndEditing(.keyword), .didEndEditing(.switchToTab):
            toolbar.addressBar.showPageURL()
            actions.returnFocus()
        case .didBeginEditing, .didEndEditing(.blur), .didEnterKeywordInBackground: break
        }
    }

    // MARK: Share menu

    private func popUpShareMenu() {
        let anchor = toolbar.addressBar.pageInfoAnchor
        let menu = shareMenu()
        menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(for: menu, in: anchor, gap: PopupPlacement.defaultGap), in: anchor)
    }

    /// The Share menu (design section 4): path, GitHub link, local live link, Finder, and the
    /// hosted live share, shown but not built yet.
    public func shareMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        guard let file else { return menu }
        let location = location
        let header = NSMenuItem(title: location?.displayPath ?? MarkdownFileLocation.tildePath(file.path, home: NSHomeDirectory()),
                                action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        menu.addItem(MarkdownMenuAction.item(MarkdownShareStrings.copyPath) { Self.copy(file.path) })
        if let git = location?.git, let blob = git.blobURL {
            let title = git.blobIsExact ? MarkdownShareStrings.copyGitHubLink : MarkdownShareStrings.copyGitHubLinkLastPushed
            menu.addItem(MarkdownMenuAction.item(title) { Self.copy(blob.absoluteString) })
        } else if location?.git?.githubRepository != nil {
            let none = NSMenuItem(title: MarkdownShareStrings.noGitHubLink, action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        let actions = actions
        menu.addItem(MarkdownMenuAction.item(MarkdownShareStrings.copyLiveLink) {
            // task-owner: one link request; ends when the server answers
            Task { if let link = await actions.liveLink(file) { Self.copy(link.absoluteString) } }
        })
        menu.addItem(MarkdownMenuAction.item(MarkdownShareStrings.openLiveLink) {
            // task-owner: one link request; ends when the server answers
            Task { if let link = await actions.liveLink(file) { actions.openInBrowser(link) } }
        })
        menu.addItem(MarkdownMenuAction.item(MarkdownShareStrings.revealInFinder) {
            NSWorkspace.shared.revealInBackground([file])
        })
        menu.addItem(.separator())
        let later = NSMenuItem(title: MarkdownShareStrings.liveShareLater, action: nil, keyEquivalent: "")
        later.isEnabled = false
        menu.addItem(later)
        return menu
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
