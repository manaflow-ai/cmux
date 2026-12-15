import AppKit

/// About cmux: AppKit's standard panel with cmux's credits (``AboutPanelCredits``). It lists what is in
/// this build (Leo 2026-11-26: "hm do we display which prs go into which nightly maybe that'd be useful per
/// thing?"): the PRs this build's signed notes name, by area; and the engines the build runs: Chromium's and
/// Ghostty's versions. ``UpdaterService/about`` owns it.
@MainActor
public final class AboutPanel {
    /// Reads the engines' versions; the App sets it (Chromium's and Ghostty's modules are not the
    /// updater's). Nil names none.
    public var engineVersions: (@MainActor () async -> AboutPanelVersions)?
    private var versions: AboutPanelVersions?
    private var pullRequests: BuildPullRequests?
    private var pullRequestsTask: Task<Void, Never>?

    init() {}

    /// Opens About cmux at once. This build's PRs (`readPullRequests`) join its credits when read
    /// (cache-first, once per launch): a panel still on screen is shown again with them, a later open has
    /// them. The engines' versions are read at each open, since Chromium's full version is known once its
    /// first tab loaded it; a panel still on screen is shown again when they changed.
    func show(readPullRequests: @escaping @MainActor () async -> BuildPullRequests?) {
        let bundle = Bundle.main
        present(bundle: bundle)
        if let engineVersions {
            // task-owner: one read per About open; it only re-shows a panel still on screen.
            Task { [weak self] in
                let read = await engineVersions()
                guard let self, read != versions else { return }
                versions = read
                if Self.isOpen { present(bundle: bundle) }
            }
        }
        guard pullRequests == nil, pullRequestsTask == nil else { return }
        // task-owner: the once-per-launch read of this build's PRs.
        pullRequestsTask = Task { [weak self] in
            guard let read = await readPullRequests(), let self else { return }
            pullRequests = read
            if !read.isEmpty, Self.isOpen { present(bundle: bundle) }
        }
    }

    private func present(bundle: Bundle) {
        let credits = AboutPanelCredits(bundle: bundle, pullRequests: pullRequests, versions: versions).credits
        NSApp.orderFrontStandardAboutPanel(options: credits.map { [.credits: $0] } ?? [:])
    }

    /// AppKit's standard About panel (a private NSPanel subclass, "NSAboutPanel") still on screen: a
    /// panel the person closed is not opened again.
    private static var isOpen: Bool { openPanel != nil }

    private static var openPanel: NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.className.contains("About") }
    }

    /// What the About cmux panel on screen shows, top to bottom: every label's and the credits' text; nil
    /// when no About panel is open. For `debug.about_panel` (scripts/cmux-next/chrome-internal-pages-live.py).
    public func visibleTexts() -> [String]? {
        guard let content = Self.openPanel?.contentView else { return nil }
        var texts: [String] = []
        func collect(_ view: NSView) {
            if let field = view as? NSTextField, !field.stringValue.isEmpty { texts.append(field.stringValue) }
            if let text = view as? NSTextView, !text.string.isEmpty { texts.append(text.string) }
            view.subviews.forEach(collect)
        }
        collect(content)
        return texts
    }
}
