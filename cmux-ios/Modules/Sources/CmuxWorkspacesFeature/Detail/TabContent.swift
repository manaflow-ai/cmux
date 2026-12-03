import CmuxDesignSystem
import CmuxDomain
import SwiftUI
import UIKit

// The seam between the tabs screen and what a tab shows.
//
// The screen owns the Safari-style chrome (toolbar, grid, zoom, menus, close and its question).
// A `TabContentProvider` owns everything inside a tab: its live page, its card in the grid and
// the row above the keyboard. The terminal renderer, the browser stream and the agent chat plug
// in here; nothing in this folder changes when they do.

/// Where and how a tab's page is shown.
public struct TabContentContext {
    /// The full size the page is laid out at. The chrome scales the page into its card during a
    /// zoom, so a page never lays itself out from its on-screen size.
    public var pageSize: CGSize
    /// What the chrome covers: the status bar and toolbar at the top, the home indicator at the bottom.
    public var safeAreaInsets: EdgeInsets
    /// The page is settled full screen and takes input (no zoom, swipe or menu over it).
    public var isInteractive: Bool
    /// A pinch is driving the tab zoom: a page stops its own pinch while this is true.
    public var isZoomGestureActive: Bool
    /// The toolbar is collapsed into its pill.
    public var isToolbarCollapsed: Bool
    /// Finger travel on the page, in points (positive: the finger moves down). Scrolling up
    /// collapses the toolbar and scrolling down brings it back.
    public var reportScroll: @MainActor (CGFloat) -> Void

    public init(
        pageSize: CGSize, safeAreaInsets: EdgeInsets, isInteractive: Bool, isZoomGestureActive: Bool,
        isToolbarCollapsed: Bool, reportScroll: @escaping @MainActor (CGFloat) -> Void
    ) {
        self.pageSize = pageSize
        self.safeAreaInsets = safeAreaInsets
        self.isInteractive = isInteractive
        self.isZoomGestureActive = isZoomGestureActive
        self.isToolbarCollapsed = isToolbarCollapsed
        self.reportScroll = reportScroll
    }
}

/// A page with an address and a history (a browser tab), as its content knows it. The toolbar
/// draws the address capsule, back and forward, reload and the load line from this.
public struct TabBrowsing: Equatable, Sendable {
    /// The page's own title. Nil: the tab's title.
    public var title: String?
    /// The page's address. Nil: a new, empty tab ("Search or enter website").
    public var url: URL?
    public var canGoBack: Bool
    public var canGoForward: Bool
    public var isLoading: Bool
    /// Load progress, 0 to 1.
    public var progress: Double

    public init(
        title: String? = nil, url: URL? = nil, canGoBack: Bool = false, canGoForward: Bool = false,
        isLoading: Bool = false, progress: Double = 1
    ) {
        self.title = title
        self.url = url
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.isLoading = isLoading
        self.progress = progress
    }
}

/// What the toolbar asks of a page that browses.
public enum TabBrowsingAction: Equatable, Sendable {
    case back
    case forward
    /// Reload, or stop while the page loads.
    case reloadOrStop
    /// The address field's Go: an address or a search.
    case navigate(String)
}

/// The status bar over a page whose top is always dark or always light, whatever the appearance.
public enum TabStatusBar: Sendable, Equatable {
    /// Light clock and icons, over a dark page (a terminal).
    case light
    /// Dark clock and icons, over a light page.
    case dark
}

/// A row a tab's content adds to the top of its page menu (a terminal's Paste, Find and Clear).
public struct TabContentAction: Identifiable {
    public var id: String
    public var title: String
    public var symbol: String
    public var isEnabled: Bool
    public var isDestructive: Bool
    public var perform: @MainActor () -> Void

    public init(
        id: String? = nil, title: String, symbol: String, isEnabled: Bool = true, isDestructive: Bool = false,
        perform: @escaping @MainActor () -> Void
    ) {
        self.id = id ?? title
        self.title = title
        self.symbol = symbol
        self.isEnabled = isEnabled
        self.isDestructive = isDestructive
        self.perform = perform
    }
}

/// What the tabs of a workspace show. Only `page` and `card` are required.
///
/// Everything read here is read while views update: a provider creates a tab's renderer, session
/// or web view in `willShow(_:)` or when its page appears, never in `card`, `browsing` or `isReady`.
@MainActor
public protocol TabContentProvider {
    /// A tab's live page.
    associatedtype Page: View
    /// A tab's card in the grid.
    associatedtype Card: View
    /// A row above the keyboard for the tab on screen (a composer, a key bar).
    associatedtype Accessory: View = EmptyView

    /// The live page, laid out at `context.pageSize` and drawn under the status bar and the toolbar
    /// (`context.safeAreaInsets` says how much they cover).
    @ViewBuilder func page(for tab: WorkspaceTab, in workspace: Workspace, context: TabContentContext) -> Page
    /// The tab's card: the page as it looks at rest, laid out at the full page size (the grid scales
    /// it down and shows its top). `insets` are the chrome's insets the pages were last laid out with.
    /// A card shows what the provider already has (a kept frame, a snapshot); it starts nothing.
    @ViewBuilder func card(for tab: WorkspaceTab, in workspace: Workspace, insets: EdgeInsets) -> Card
    /// The row above the keyboard. Default: none.
    @ViewBuilder func accessory(for tab: WorkspaceTab, in workspace: Workspace, context: TabContentContext) -> Accessory

    /// False while the page would still be blank (a terminal attaching): the tab's card stays over
    /// it, so opening a card never flashes an empty page. Default: true.
    func isReady(_ tab: WorkspaceTab) -> Bool
    /// The page's address and history, for a tab that browses. Nil (the default): the toolbar shows
    /// the tab's title, with no address field, reload, back or forward.
    func browsing(for tab: WorkspaceTab) -> TabBrowsing?
    /// A toolbar action on a tab whose `browsing(for:)` is not nil.
    func perform(_ action: TabBrowsingAction, in tab: WorkspaceTab)
    /// Replaces the second line of the toolbar's title while the tab's state matters more than its
    /// directory ("Reattaching…"). Default: nil.
    func status(for tab: WorkspaceTab) -> String?
    /// The status bar over the page. Default: nil, it follows the appearance.
    func statusBar(for tab: WorkspaceTab) -> TabStatusBar?
    /// Rows the content adds at the top of the tab's page menu. Default: none.
    func actions(for tab: WorkspaceTab, in workspace: Workspace) -> [TabContentAction]

    /// The tab is about to be on screen (selected, or the workspace opened on it). `isNew`: the
    /// person just created it, so a terminal or a chat opens ready to type.
    func willShow(_ tab: WorkspaceTab, in workspace: Workspace, isNew: Bool)
    /// The grid is about to open over `active`: refresh what the cards show, once.
    func gridWillAppear(active: WorkspaceTab?, tabs: [WorkspaceTab], in workspace: Workspace)
    /// The grid became visible (true) or a page covered it (false): cards follow their tabs only
    /// while it is visible, and never when the app is in the background.
    func gridVisibilityChanged(_ visible: Bool)
    /// The grid started (true) or stopped (false) scrolling: a card changes nothing in a scroll frame.
    func gridScrollingChanged(_ scrolling: Bool)
    /// True for a tab whose page becomes a picture while the grid shows (a terminal: its card is
    /// the frame it last drew, so the zoom never shows a renderer mid-resize). Default: false, the
    /// live page stays under its card.
    func showsStaticCard(for tab: WorkspaceTab) -> Bool
    /// The tab closed: drop what was kept for it.
    func didClose(_ id: WorkspaceTab.ID)
    /// Hands the content where its own failures go: one line when its Mac refused something the
    /// content asked for ("Couldn't restart zsh."), which the screen shows as its toast. Called
    /// when the screen appears. Default: the content reports none.
    func reportsFailures(to show: @escaping @MainActor (String) -> Void)
    /// True when a drag that starts at `point` (in `window`'s coordinates) belongs to the content
    /// and must not start the swipe back to the list (a terminal's key bar: its keys scroll and
    /// repeat). Default: false.
    func excludesSwipeBack(at point: CGPoint, in window: UIWindow?) -> Bool
}

extension TabContentProvider where Accessory == EmptyView {
    public func accessory(for tab: WorkspaceTab, in workspace: Workspace, context: TabContentContext) -> EmptyView { EmptyView() }
}

extension TabContentProvider {
    public func isReady(_ tab: WorkspaceTab) -> Bool { true }
    public func browsing(for tab: WorkspaceTab) -> TabBrowsing? { nil }
    public func perform(_ action: TabBrowsingAction, in tab: WorkspaceTab) {}
    public func status(for tab: WorkspaceTab) -> String? { nil }
    public func statusBar(for tab: WorkspaceTab) -> TabStatusBar? { nil }
    public func actions(for tab: WorkspaceTab, in workspace: Workspace) -> [TabContentAction] { [] }
    public func willShow(_ tab: WorkspaceTab, in workspace: Workspace, isNew: Bool) {}
    public func gridWillAppear(active: WorkspaceTab?, tabs: [WorkspaceTab], in workspace: Workspace) {}
    public func gridVisibilityChanged(_ visible: Bool) {}
    public func gridScrollingChanged(_ scrolling: Bool) {}
    public func showsStaticCard(for tab: WorkspaceTab) -> Bool { false }
    public func didClose(_ id: WorkspaceTab.ID) {}
    public func reportsFailures(to show: @escaping @MainActor (String) -> Void) {}
    public func excludesSwipeBack(at point: CGPoint, in window: UIWindow?) -> Bool { false }
}

/// The content of a build that does not show tabs' contents yet: each page and card says what the
/// tab is, and that this build does not show it. Nothing is drawn that looks like a terminal, a
/// web page or a chat.
public struct PendingTabContent: TabContentProvider {
    public init() {}

    public func page(for tab: WorkspaceTab, in workspace: Workspace, context: TabContentContext) -> PendingTabPage {
        PendingTabPage(tab: tab, insets: context.safeAreaInsets)
    }

    public func card(for tab: WorkspaceTab, in workspace: Workspace, insets: EdgeInsets) -> PendingTabPage {
        // The same view as the page, so the zoom between a card and its page swaps nothing.
        PendingTabPage(tab: tab, insets: insets)
    }
}

/// What a tab is, and one line that this build does not show it, in the app's empty-state style.
public struct PendingTabPage: View {
    let tab: WorkspaceTab
    let insets: EdgeInsets

    public init(tab: WorkspaceTab, insets: EdgeInsets) {
        self.tab = tab
        self.insets = insets
    }

    public var body: some View {
        EmptyStateView(symbol: tab.kind.symbol, title: tab.title, message: message)
            .padding(.top, insets.top)
            .padding(.bottom, insets.bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.bg)
            .accessibilityIdentifier("workspace.tab.pending.\(tab.id)")
    }

    private var message: String {
        let detail = tab.kind == .browser ? (tab.url.map(TabFace.host) ?? tab.subtitle) : tab.subtitle
        let what = [tab.kind.name, detail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return "\(what)\n\(tab.kind.pendingLine)"
    }
}

extension WorkspaceTab.Kind {
    /// The kind's glyph: on a card's title row, in the new-tab menu and on a tab group's rows.
    var symbol: String {
        switch self {
        case .terminal: "apple.terminal"
        case .browser: "globe"
        case .agentChat: "sparkle"
        }
    }

    /// The kind's name as a person reads it.
    var name: String {
        switch self {
        case .terminal: "Terminal"
        case .browser: "Browser"
        case .agentChat: "Agent chat"
        }
    }

    /// The honest line of a build without tab contents.
    var pendingLine: String {
        switch self {
        case .terminal: "This build doesn't show the terminal's screen yet."
        case .browser: "This build doesn't show the page yet."
        case .agentChat: "This build doesn't show the conversation yet."
        }
    }
}
