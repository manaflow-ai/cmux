import CmuxDesignSystem
import CmuxDomain
import CmuxTabsKit
import SwiftUI

/// How a workspace tab shows in the tabs chrome: its card's title row, the toolbar's capsule and
/// the controls the toolbar offers. Pure: the same tab and content state always give the same face.
enum TabFace {
    /// The tab as the chrome draws it.
    ///
    /// - `browsing`: the page's address and history when the tab's content browses, else nil.
    /// - `status`: replaces a terminal's directory in the toolbar while it matters more.
    static func kitTab(
        _ tab: WorkspaceTab, in workspace: Workspace, browsing: TabBrowsing?, status: String?, statusBar: TabStatusBar?
    ) -> TabsKitTab {
        // A pinned tab's title row shows the pin in place of its kind's glyph.
        let symbol = tab.isPinned ? "pin.fill" : tab.kind.symbol
        // Back leaves the workspace: these tabs have no history of their own.
        let leaves = TabsKitNavigationState(canGoBack: true, canGoBackInPage: false)
        let barStyle: TabsKitStatusBarStyle? = statusBar.map { $0 == .light ? .lightContent : .darkContent }
        switch tab.kind {
        case .agentChat:
            let line = [tab.subtitle, workspace.name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            return TabsKitTab(
                id: tab.id, kind: .agentChat, title: tab.title, subtitle: line, systemImage: symbol,
                address: .title(tab.title, subtitle: line), navigation: leaves, features: [.history, .pageMenu],
                statusBarStyle: barStyle
            )
        case .terminal:
            let directory = tab.subtitle ?? ""
            return TabsKitTab(
                id: tab.id, kind: .terminal, title: tab.title, subtitle: directory, systemImage: symbol,
                // The directory is set in the terminal's own face; a status line reads as prose.
                address: .title(tab.title, subtitle: status ?? directory, monospaced: status == nil),
                navigation: leaves, features: [.history, .pageMenu], statusBarStyle: barStyle
            )
        case .browser:
            guard let browsing else {
                // No page behind the tab: the capsule names it, and offers no address field,
                // reload or history, since none of them would do anything.
                let host = tab.url.map(Self.host) ?? tab.subtitle ?? ""
                return TabsKitTab(
                    id: tab.id, kind: .web, title: tab.title, subtitle: host, systemImage: symbol,
                    address: .title(tab.title, subtitle: host), navigation: leaves, features: [.history, .pageMenu],
                    statusBarStyle: barStyle
                )
            }
            // A new tab's about:blank is no address: the field reads "Search or enter website".
            let url = (browsing.url ?? tab.url).flatMap { $0.absoluteString == "about:blank" ? nil : $0 }
            let host = url.map(Self.host) ?? ""
            return TabsKitTab(
                id: tab.id, kind: .web,
                title: pageTitle(browsing.title, fallback: tab.title, url: url, label: host),
                subtitle: host, systemImage: symbol,
                address: url == nil
                    ? .placeholder("Search or enter website")
                    : .url(display: host, editingText: url?.absoluteString ?? ""),
                // Back walks the page's history first, then leaves the workspace.
                navigation: TabsKitNavigationState(
                    canGoBack: true, canGoForward: browsing.canGoForward, isLoading: browsing.isLoading,
                    progress: browsing.progress, canGoBackInPage: browsing.canGoBack
                ),
                features: .web, statusBarStyle: barStyle
            )
        }
    }

    /// Safari's short label for an address: the host without `www.`, or a local file's name.
    static func host(_ url: URL) -> String { TabsKitAddress.displayLabel(for: url) }

    /// A page without a title of its own shows the short label, never the raw address (a file
    /// page's title is its whole path).
    static func pageTitle(_ pageTitle: String?, fallback: String, url: URL?, label: String) -> String {
        let title = pageTitle.flatMap { $0.isEmpty ? nil : $0 } ?? fallback
        guard let url, !label.isEmpty else { return title }
        let raw = [url.absoluteString, url.absoluteString.removingPercentEncoding ?? url.absoluteString, url.path]
        return title.isEmpty || raw.contains(title) ? label : title
    }
}

extension TabsKitTabKind {
    static let agentChat = TabsKitTabKind("agent")
}

/// The entries of the grid's (+) menu.
enum NewTabOption {
    /// A kind the Mac can't open now is still listed; picking it says why.
    static let unavailablePrefix = "unavailable:"

    static func option(_ kind: WorkspaceTab.Kind, available: Bool = true) -> TabsKitNewTabOption {
        let id = (available ? "" : unavailablePrefix) + kind.rawValue
        return TabsKitNewTabOption(id: id, title: title(kind), systemImage: kind.symbol, kind: kitKind(kind))
    }

    /// The Mac's own menu titles.
    static func title(_ kind: WorkspaceTab.Kind) -> String {
        switch kind {
        case .agentChat: "New Agent Chat"
        case .terminal: "New Terminal"
        case .browser: "New Browser Tab"
        }
    }

    /// The options for what the Mac allows: what it opens, in its order, then what it can't yet.
    static func options(_ capabilities: WorkspaceTabCapabilities) -> [TabsKitNewTabOption] {
        capabilities.creatable.map { option($0) }
            + capabilities.unavailable
                .filter { !capabilities.creatable.contains($0.kind) }
                .map { option($0.kind, available: false) }
    }

    /// The kind an option opens, and whether the Mac can open it now.
    static func kind(of option: TabsKitNewTabOption) -> (kind: WorkspaceTab.Kind, available: Bool)? {
        let available = !option.id.hasPrefix(unavailablePrefix)
        let raw = available ? option.id : String(option.id.dropFirst(unavailablePrefix.count))
        return WorkspaceTab.Kind(rawValue: raw).map { ($0, available) }
    }

    /// "Opening a terminal…" while the Mac makes the tab.
    static func openingText(_ title: String) -> String {
        var name = title
        if name.hasPrefix("New ") { name.removeFirst(4) }
        if name.hasSuffix("…") { name.removeLast() }
        if name.hasPrefix("Agent Chat") { return "Opening an agent chat…" }
        if name == "Duplicate Tab" { return "Opening a copy…" }
        return "Opening a \(name.lowercased())…"
    }

    private static func kitKind(_ kind: WorkspaceTab.Kind) -> TabsKitTabKind {
        switch kind {
        case .agentChat: .agentChat
        case .terminal: .terminal
        case .browser: .web
        }
    }
}

extension TabsKitTheme {
    /// The tabs chrome on the app's tokens: the app's own grounds and labels, a neutral grid
    /// wallpaper and a neutral accent, with the page toolbar under the status bar (the bottom edge
    /// belongs to a tab's composer, and Back stays one tap away with the keyboard up).
    static var workspace: TabsKitTheme {
        var theme = TabsKitTheme()
        theme.colors.label = Palette.label.color
        theme.colors.secondaryLabel = Palette.label2.color
        theme.colors.pageBackground = Palette.bg.color
        theme.colors.overviewTop = Palette.tabGridTop.color
        theme.colors.overviewBottom = Palette.tabGridBottom.color
        theme.colors.accent = Palette.tabsAccent.color
        theme.metrics.barEdge = .top
        return theme
    }
}
