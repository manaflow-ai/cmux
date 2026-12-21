#if os(iOS)
import CmuxTabsKit
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileLinkFFI
import CmuxMobileModel
import CmuxMobileScreenSharing
import Observation
import QuartzCore
import OSLog
import SwiftUI
import UIKit

/// A tab's live page, by kind.
struct WorkspaceTabPage: View {
    let source: WorkspaceTabsSource
    let tabID: String
    let context: TabsKitContentContext
    /// The Terminal and Chat toggle: read so turning it off while a chat face shows gives the
    /// terminal its size claim back (`coversTerminal` reads the same key, `TerminalChatPage`).
    @AppStorage(CmuxMobilePreferences.Key.terminalChatToggle)
    private var chatToggleOn = CmuxMobilePreferences.defaultTerminalChatToggle
    @Environment(\.cmuxMobileLayoutClass) private var layoutClass

    var body: some View {
        let _ = chatToggleOn
        // The tab's own entry, not the workspace: a Mac publish re-runs the
        // page only when this tab changed.
        if tabID == WorkspaceTabsSource.screenSharingTabID {
            ScreenSharingTabPage(source: source, context: context)
        } else if let tab = source.entry(tabID)?.tab, let workspace = source.listedWorkspace {
            page(tab, workspace)
                // A chat on a page the person does not look at now (a neighbour page, the tab grid,
                // a swipe or a menu over it) is not being read (`AgentChatStore.reading`).
                .environment(\.chatPageAway, !(context.isActivePage && context.isInteractive))
                .onAppear {
                    source.remember(context.safeAreaInsets, pageSize: context.pageSize)
                    source.pageAppeared(tabID)
                }
                // The chrome's insets settle after the first appearance (the top bar's inset follows
                // the safe area, zero on a cold launch's first pass): the page notice sits under the
                // bar's settled edge, never over it. Cards follow the page's insets when they change
                // with no page appearing too (iPhone Duo folded or unfolded, its side bar moving to the
                // other edge).
                .onChange(of: context.safeAreaInsets) { _, insets in
                    source.remember(insets, pageSize: context.pageSize)
                }
        }
    }

    @ViewBuilder
    private func page(_ tab: WorkspaceTab, _ workspace: Workspace) -> some View {
        let insets = context.safeAreaInsets
        switch tab.kind {
        case .agent:
            let surface = source.surface(tab.id)
            AgentChatTranscript(
                store: source.chatStore(tab, workspace), surface: surface,
                topInset: insets.top + 8, chromeBottom: insets.top,
                leadingInset: insets.leading, trailingInset: insets.trailing,
                onUserScroll: { context.reportScroll(fingerDelta: $0) }
            )
            .background(CmuxMobileChatBackdrop())
            // A page built during a zoom or swipe is laid out before its
            // composer is measured; once it settles, a following chat goes
            // to its newest turn above the composer on Jump to bottom's
            // motion (I57: never a snap; nothing moves when it is there).
            .onChange(of: context.isInteractive) { _, interactive in
                if interactive, surface.following { surface.scrollToBottom() }
            }
            // Beside the tab on screen with nothing sliding it in: its list stops following the
            // stream change by change (`AgentChatSurface.pageOffScreen`).
            .onChange(of: context.isOffScreen, initial: true) { _, offScreen in
                if surface.pageOffScreen != offScreen { surface.pageOffScreen = offScreen }
            }
        case .terminal:
            // Claude Code and Codex: the terminal and a View Only chat of its session, both parked;
            // the page menu's Show Chat / Show Terminal row swaps them.
            TerminalChatPage(source: source, tab: tab, workspace: workspace, topInset: insets.top,
                             leadingInset: insets.leading, trailingInset: insets.trailing,
                             reportScroll: { context.reportScroll(fingerDelta: $0) }) {
                terminalPage(tab, workspace)
            }
        case .browser:
            // With the horizontal tabs on a phone the bottom row is the old bottom bar, and the page
            // ends where it ended above that bar: nothing of it hides under the row (I30). On a wide
            // window the row is under the strip, Safari's toolbar there, and the page starts under it.
            let row = context.showsTabStrip
            let atTop = row && WorkspaceTabAccessory.browserRowAtTop(layoutClass)
            let metrics = TabsKitTheme.mobile.metrics
            let pageInsets = atTop ? BrowserBottomRow.topPageInsets(insets, metrics: metrics)
                : row ? BrowserBottomRow.pageInsets(insets, metrics: metrics) : insets
            browserPage(tab, insets: pageInsets, row: row)
                .overlay(alignment: .top) {
                    if atTop {
                        WorkspaceTabAccessory.browserRow(source: source, tab: tab, workspace: workspace, tabID: tabID,
                                                         context: context, atTop: true)
                            .padding(.top, insets.top)
                            .padding(.leading, insets.leading)
                            .padding(.trailing, insets.trailing)
                    }
                }
        case .simulator:
            if let model = source.simulator(tab) {
                StreamedSimulatorPage(model: model, insets: insets)
            } else {
                Text("Connect to \(source.macName) to see this simulator.")
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                    .environment(\.colorScheme, .dark)
            }
        }
    }

    /// A browser tab's page under `insets`; `row`: the address row is the page's (the strip shows).
    @ViewBuilder
    private func browserPage(_ tab: WorkspaceTab, insets: EdgeInsets, row: Bool) -> some View {
        if let model = source.nativeBrowser(tab) {
            NativeBrowserPage(model: model, macName: source.macName, insets: insets,
                              isZoomGestureActive: context.isZoomGestureActive,
                              reportScroll: { context.reportScroll(fingerDelta: $0) },
                              canMirror: source.canMirror(tab), mirror: { source.mirrorFromMac(tab.id) },
                              isActive: source.activeTabID == tab.id, announce: { source.show($0) })
        } else if source.defersWebView(tab) {
            // A neighbour of the active page, before `browser(_:)` would make its web view:
            // its card covers it (`isContentReady`) until the web view is built, once the
            // screen is still (+NeighbourWebView).
            Color.clear
                .task(id: tab.id) { await source.buildNeighbourWebViewWhenIdle(tab.id) }
        } else if let model = source.browser(tab) as? StreamedBrowserModel {
            // The Keyboard button lines up with the toolbar's ‹ › dock (TabsKit's metrics); with
            // the horizontal tabs it is the bottom row's trailing control instead
            // (`BrowserBottomRow`), and the key bar's Hide Keyboard lines up under that.
            let metrics = TabsKitTheme.mobile.metrics
            StreamedBrowserPage(model: model, insets: insets,
                                controls: row ? BrowserBottomRow.controls(metrics) : .init(size: metrics.control, side: metrics.topSideInset),
                                keyboardButton: !row, isActive: context.isActivePage,
                                reportScroll: { context.reportScroll(fingerDelta: $0) })
        } else {
            let model = source.localBrowser(tab)
            ZStack {
                BrowserPage(model: model, insets: insets, isZoomGestureActive: context.isZoomGestureActive,
                            reportScroll: { context.reportScroll(fingerDelta: $0) })
                    .browserPageSideInsets(insets)
                HeldBrowserFrame(model: model, insets: insets)
            }
        }
    }

    /// A terminal tab's terminal face. Nothing is ever drawn over it: a shell the Mac says ended
    /// shows its last screen, and the page's top toast says "Process exited" with Restart
    /// Shell Here, as the Mac's status line does (Aziz, 2026-12-03: "get rid of this shell
    /// completed completely, I should never see this").
    private func terminalPage(_ tab: WorkspaceTab, _ workspace: Workspace) -> some View {
        source.terminal.page(for: tab, in: workspace, context: terminalContext(tab, workspace))
    }

    /// A card's space under its newest turn: the page's own at rest, above the composer
    /// (`AgentChatSurface.restingTranscriptBottomInset`), so the card opens into its page
    /// without a jump (Leo 2026-11-17: the card had 4 pt more, and 66 pt less for a tab
    /// whose composer was not measured yet).
    static func bottomInset(surface: AgentChatSurface) -> CGFloat {
        surface.restingTranscriptBottomInset
    }

    private func terminalContext(_ tab: WorkspaceTab, _ workspace: Workspace) -> TerminalTabContext {
        let context = context
        let tabID = tabID
        let ended = source.showsEndedShell(tab)
        // Spelled as a statement body: Xcode 27.2 types a single-expression closure in a ternary
        // as `() async -> ()?` and refuses it here.
        var restart: (@MainActor () async -> Void)?
        if ended, source.canEditTabs {
            restart = { [weak source] in
                guard let source else { return }
                await source.restartShell(tabID)
            }
        }
        var terminal = TerminalTabContext(safeAreaInsets: context.safeAreaInsets, isInteractive: context.isInteractive,
                                          isZoomGestureActive: context.isZoomGestureActive,
                                          reportScroll: { context.reportScroll(fingerDelta: $0) },
                                          openLink: { [weak source] url in Task { await source?.openLink(url, fromTab: tabID) } },
                                          shellEnded: ended, restartShell: restart)
        // The terminal's size counts on the Mac only while the person looks at it: not under its
        // own chat face (it stays built behind it), a sheet, an alert or a quick slide, and a page
        // beside the active one that was never shown gives up its claim at once.
        terminal.isCovered = source.coversTerminal(tab, in: workspace) || context.isQuickSliding
        terminal.isNeighbour = !context.isActivePage
        return terminal
    }
}
#endif
