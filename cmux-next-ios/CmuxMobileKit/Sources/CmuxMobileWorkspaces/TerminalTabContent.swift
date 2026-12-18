#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

/// What a terminal tab's page needs to know from the tabs chrome.
public struct TerminalTabContext {
    /// Status bar (top) and tab toolbar (bottom) over the page, and the screen's side insets
    /// (`TabsKitContentContext.safeAreaInsets`): keep the rows and controls between them.
    public var safeAreaInsets: EdgeInsets
    /// The page is settled full screen and takes input.
    public var isInteractive: Bool
    /// Something of the workspace covers the settled page: its chat face, or a sheet that takes
    /// the screen. The person is not looking at the terminal, so its size goes back to the Mac.
    public var isCovered: Bool = false
    /// A live page beside the active one (a warm neighbour of the horizontal tabs).
    public var isNeighbour: Bool = false
    /// A pinch is driving the tab zoom: suspend the terminal's own pinch.
    public var isZoomGestureActive: Bool
    /// Finger travel on the page (positive = finger down); collapses and
    /// expands the tab toolbar.
    public var reportScroll: @MainActor (CGFloat) -> Void
    /// A terminal web link that opens on the Mac (one only the Mac reaches, or Open on Mac):
    /// a cmux browser tab beside the terminal, in the same
    /// workspace (the Mac's Cmd-click). Nil where no workspace can open one.
    public var openLink: (@MainActor (URL) -> Void)?
    /// The Mac's live list says this tab's shell ended: the page says what the Mac's status line
    /// says ("Process exited") in the page's top toast, with no card over the terminal.
    public var shellEnded: Bool
    /// The Mac's Restart Shell Here for an ended shell (nil: this phone cannot edit tabs).
    public var restartShell: (@MainActor () async -> Void)?

    public init(safeAreaInsets: EdgeInsets, isInteractive: Bool, isZoomGestureActive: Bool,
                reportScroll: @escaping @MainActor (CGFloat) -> Void, openLink: (@MainActor (URL) -> Void)? = nil,
                shellEnded: Bool = false, restartShell: (@MainActor () async -> Void)? = nil) {
        self.safeAreaInsets = safeAreaInsets
        self.isInteractive = isInteractive
        self.isZoomGestureActive = isZoomGestureActive
        self.reportScroll = reportScroll
        self.openLink = openLink
        self.shellEnded = shellEnded
        self.restartShell = restartShell
    }
}

/// The seam CmuxMobileTerminal plugs into: a workspace's terminal tabs ask this for
/// their page (laid out at full screen size, drawn under the status bar and
/// the tab toolbar), their grid card, and an optional row above the toolbar
/// (the key bar and composer of SPEC 10.2, riding the keyboard).
@MainActor
public protocol TerminalTabContent: AnyObject {
    func page(for tab: WorkspaceTab, in workspace: Workspace, context: TerminalTabContext) -> AnyView
    /// The tab's grid card. Read in a card's body: no host, session or
    /// request is made here once `prepareCard` ran for the tab.
    func card(for tab: WorkspaceTab, in workspace: Workspace) -> AnyView
    /// Makes what the tab's card shows (its host, its first screen read),
    /// outside any view update: when the tab is listed and when the grid opens.
    func prepareCard(for tab: WorkspaceTab, in workspace: Workspace)
    func accessory(for tab: WorkspaceTab, in workspace: Workspace, context: TerminalTabContext) -> AnyView?
    /// The terminal's own actions, shown first in the tab's page menu
    /// (TabsKit owns the toolbar, so this is where the keyboard toggle,
    /// Files and Links, and the control keys live).
    func actions(for tab: WorkspaceTab, in workspace: Workspace) -> [TerminalTabAction]
    /// The tab grid is about to open with `tab` active: refresh its card.
    func overviewWillAppear(active tab: WorkspaceTab)
    /// The tab grid is about to open: the other terminal cards ask the Mac
    /// for its screen now, so none shows an old saved frame (T-TABS-01).
    func overviewWillAppear(inactive tabs: [WorkspaceTab])
    /// `tab` was left while its page may still be drawn (a live neighbour of the paged strip):
    /// take its card's still again from the page, off the main thread; nothing when the page is
    /// not in a window or has drawn nothing new.
    func refreshCardStill(for tab: WorkspaceTab)
    /// The settled grid shows `tab`'s card (`card(for:)`, its snapshot) in
    /// place of its live page, so the active card shows the page's bottom
    /// like the others (VERIFY-round5 V5-6). True only with a snapshot.
    func showsStaticCard(for tab: WorkspaceTab) -> Bool
    /// TabsKit's `zoomContentOffset` for `tab`: how far its page moves up on a card that shows
    /// the page's top `visibleHeight` points, so the card ends just under the newest rows; the
    /// zoom moves the page there as it shrinks. 0 for a tab with no host or no frame. Read
    /// during view updates: must not create a tab's host.
    func cardContentOffset(for tab: WorkspaceTab, pageWidth: CGFloat, visibleHeight: CGFloat, insets: EdgeInsets) -> CGFloat
    /// Page points at a terminal page's bottom that hold no rows: the bottom bar's inset
    /// (`insets.bottom`) and the key row and composer at rest, where a card's still ends
    /// (`TerminalCardCrop.bottomTrim`). Read during view updates: must not create a tab's host.
    func cardBottomChrome(insets: EdgeInsets) -> CGFloat
    /// The grid became visible (true) or was covered by a page (false).
    /// While visible, cards follow their terminals (full verify D6,
    /// T-TABS-01); `tabs` reads the workspace's terminal tabs as they are now.
    func overviewVisibilityChanged(_ visible: Bool, tabs: @escaping @MainActor () -> [WorkspaceTab])
    /// A zoom from the grid heads to a page (true), or was turned back to the grid before it
    /// landed (false): the terminal pages' docks follow.
    func overviewLeavingChanged(_ leaving: Bool)
    /// The grid started or stopped scrolling: no card changes in a scroll frame.
    func overviewScrollingChanged(_ scrolling: Bool)
    /// A new terminal tab or workspace: put the keyboard up on its composer.
    func focusInput(for tab: WorkspaceTab, in workspace: Workspace)
    /// New Tab from Text's `!command`: the command waits in the terminal's composer, typed and
    /// not run (the Mac's `newTab.submit` types it into the new terminal), with the keyboard up.
    func draft(_ text: String, for tab: WorkspaceTab, in workspace: Workspace)
    /// Replaces the title pill's subtitle (the working directory) while the
    /// tab's state matters more, e.g. "Reattaching…" after a slow reattach
    /// (design/terminal P5). Nil keeps the directory. Read during view
    /// updates: must not create a tab's host or write state.
    func statusSubtitle(for tab: WorkspaceTab) -> String?
    /// What the tab's page says in the workspace's top toast (a send that did not go, the
    /// connection's line with Retry, "Process exited" with Restart Shell Here), never in its dock.
    /// Read during view updates: must not create a tab's host; observed once the host exists.
    func pageNotice(for tab: WorkspaceTab) -> PageNotice?
    /// The terminal page's background, which TabsKit runs up under the top bar
    /// (`TabsKitTab.pageColor`). Read during view updates: must not create a tab's host.
    func pageBackground(for tab: WorkspaceTab, in workspace: Workspace) -> Color?
    /// The app went to the background (false) or came back: the grid's view
    /// still counts as visible in the background, so its refresh stops here.
    func sceneActiveChanged(_ active: Bool)
    /// `handler` hears each terminal the Mac says drew output (its tab id and
    /// Mac; a nil tab: any terminal of that Mac may have, its event stream
    /// started again) while `owner` lives. One handler per owner.
    func observeOutput(_ owner: AnyObject, _ handler: @escaping @MainActor (String?, String) -> Void)
    /// A finger is on something that opens `tab`: a workspace row pressed, a tab card
    /// touched or lifted, a toolbar swipe toward it. Start what its page needs (its Mac
    /// attach and replay, no surface) so the page built after the lift adopts it.
    /// Bounded and cheap; it may do nothing (memory short, already live).
    func attachAhead(for tab: WorkspaceTab, in workspace: Workspace)
    /// The touch became a scroll: let go of what ``attachAhead(for:in:)`` started.
    func letGoAttachAhead()
    /// A tab opened on this phone before its Mac made it (`WorkspaceTab.isProvisional`) is now
    /// `tab`, the Mac's: its host, page and composer move to `tab`'s id as they are (the page
    /// on screen does not change), and it attaches to the Mac's terminal. What was typed while
    /// it waited goes to that terminal.
    func rebind(from provisionalID: String, to tab: WorkspaceTab, in workspace: Workspace)
    /// The Mac's terminal shown under tab `oldID` is now `tab` (`WorkspaceTab.terminalID`: the Mac's
    /// daemon restarted and numbered its surfaces again). The same host, page, key row, composer
    /// and draft are `tab`'s from now on, as they are: nothing is built and nothing attaches again
    /// (the terminal's session follows its terminal by id itself).
    func sameTerminal(from oldID: String, to tab: WorkspaceTab, in workspace: Workspace)
    /// What was typed in the tab's composer and not sent (nil: nothing): the close notice offers
    /// to copy it once the Mac closed the tab.
    func unsentText(for tabID: String) -> String?
    /// The Mac closed the tab (`ClosedLedger`): its host goes now, not after the reconnect grace,
    /// so its attach, its size claim and its reattach end with it, and its kept draft goes (the
    /// close notice holds it).
    func tabClosed(_ tabID: String)
}

extension TerminalTabContent {
    public func unsentText(for tabID: String) -> String? { nil }
    public func tabClosed(_ tabID: String) {}
    public func accessory(for tab: WorkspaceTab, in workspace: Workspace, context: TerminalTabContext) -> AnyView? { nil }
    public func actions(for tab: WorkspaceTab, in workspace: Workspace) -> [TerminalTabAction] { [] }
    public func prepareCard(for tab: WorkspaceTab, in workspace: Workspace) {}
    public func pageNotice(for tab: WorkspaceTab) -> PageNotice? { nil }
    public func overviewWillAppear(active tab: WorkspaceTab) {}
    public func overviewWillAppear(inactive tabs: [WorkspaceTab]) {}
    public func showsStaticCard(for tab: WorkspaceTab) -> Bool { false }
    public func cardContentOffset(for tab: WorkspaceTab, pageWidth: CGFloat, visibleHeight: CGFloat, insets: EdgeInsets) -> CGFloat { 0 }
    public func cardBottomChrome(insets: EdgeInsets) -> CGFloat { insets.bottom }
    public func refreshCardStill(for tab: WorkspaceTab) {}
    public func overviewVisibilityChanged(_ visible: Bool, tabs: @escaping @MainActor () -> [WorkspaceTab]) {}
    public func overviewLeavingChanged(_ leaving: Bool) {}
    public func overviewScrollingChanged(_ scrolling: Bool) {}
    public func focusInput(for tab: WorkspaceTab, in workspace: Workspace) {}
    public func draft(_ text: String, for tab: WorkspaceTab, in workspace: Workspace) {}
    public func statusSubtitle(for tab: WorkspaceTab) -> String? { nil }
    /// The placeholder terminal page is black.
    public func pageBackground(for tab: WorkspaceTab, in workspace: Workspace) -> Color? { .black }
    public func sceneActiveChanged(_ active: Bool) {}
    public func observeOutput(_ owner: AnyObject, _ handler: @escaping @MainActor (String?, String) -> Void) {}
    public func attachAhead(for tab: WorkspaceTab, in workspace: Workspace) {}
    public func letGoAttachAhead() {}
    public func rebind(from provisionalID: String, to tab: WorkspaceTab, in workspace: Workspace) {}
    public func sameTerminal(from oldID: String, to tab: WorkspaceTab, in workspace: Workspace) {}
}

/// A page menu row a terminal tab adds.
public struct TerminalTabAction {
    public var title: String
    public var systemImage: String
    public var isEnabled: Bool
    public var isDestructive: Bool
    public var perform: @MainActor () -> Void

    public init(title: String, systemImage: String, isEnabled: Bool = true, isDestructive: Bool = false,
                perform: @escaping @MainActor () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.isEnabled = isEnabled
        self.isDestructive = isDestructive
        self.perform = perform
    }
}

/// The default when no terminal content is wired (previews and tests; the
/// shell passes the Ghostty content). It says so instead of drawing a fake
/// shell.
public final class PlaceholderTerminalTabContent: TerminalTabContent {
    let reload: (@MainActor (Workspace) async -> Void)?

    public init(reload: (@MainActor (Workspace) async -> Void)? = nil) { self.reload = reload }

    func retry(_ workspace: Workspace) async { await reload?(workspace) }

    public func page(for tab: WorkspaceTab, in workspace: Workspace, context: TerminalTabContext) -> AnyView {
        var retryAction: (@MainActor () async -> Void)?
        if reload != nil {
            retryAction = { [weak self] in
                guard let self else { return }
                await self.retry(workspace)
            }
        }
        return AnyView(PlaceholderTerminalPage(tab: tab, insets: context.safeAreaInsets, retry: retryAction))
    }

    public func card(for tab: WorkspaceTab, in workspace: Workspace) -> AnyView {
        AnyView(PlaceholderTerminalPage(tab: tab, insets: EdgeInsets(top: 62, leading: 0, bottom: 90, trailing: 0)))
    }
}

/// No card over the page (Aziz, 2026-12-03: nothing that looks like the shell-ended card): a
/// black terminal page whose one dim line sits where the terminal's status line does, with Retry.
struct PlaceholderTerminalPage: View {
    let tab: WorkspaceTab
    let insets: EdgeInsets
    var retry: (@MainActor () async -> Void)? = nil

    var body: some View {
        Color.black
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 6) {
                    Text("This terminal isn't available.")
                    if let retry {
                        Text(verbatim: "·").accessibilityHidden(true)
                        RetryButton(style: .inline, action: retry).accessibilityIdentifier("terminal.placeholder.retry")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                // Inside the screen's side insets (the black still runs under them).
                .padding(.leading, insets.leading)
                .padding(.trailing, insets.trailing)
                .padding(.bottom, insets.bottom + 8)
            }
            .ignoresSafeArea()
            .environment(\.colorScheme, .dark)
    }
}
#endif
