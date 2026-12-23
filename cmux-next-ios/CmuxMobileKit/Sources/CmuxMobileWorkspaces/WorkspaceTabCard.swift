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

/// A tab's card in the grid: the page as it looks at rest.
struct WorkspaceTabCard: View {
    let source: WorkspaceTabsSource
    @Environment(\.tabsKitCardPageSize) private var kitPageSize
    @Environment(\.tabsKitFrozenPreview) private var frozenPreview
    /// Drawn into a still (`TabsKitStill`: the dock's previews, a dragged card).
    @Environment(\.tabsKitStill) private var still
    let tabID: String
    /// The page's insets the card is laid out with: the source's (`lastInsets`, read here in the
    /// body so the card follows them), unless given.
    var fixedInsets: EdgeInsets? = nil

    init(source: WorkspaceTabsSource, tabID: String, insets: EdgeInsets? = nil) {
        self.source = source
        self.tabID = tabID
        self.fixedInsets = insets
    }

    private var insets: EdgeInsets { fixedInsets ?? source.lastInsets }

    var body: some View {
        // The app's tint on the card itself: a card is also drawn outside the app's tabs (the dock's
        // stills, a dragged card, its long-press preview), where a share glyph drew in the system blue.
        // In a still, every moving view in it at rest (`cmuxMobileStill`), for every kind of tab:
        // a running subagent's dots and the Working row's spinner drew as prohibited signs.
        content.cmuxMobileTint().cmuxMobileStill(still)
    }

    @ViewBuilder
    private var content: some View {
        // Its own tab's entry (one card re-runs when its tab changes), and
        // values only: no host or store is made here.
        if tabID == WorkspaceTabsSource.screenSharingTabID {
            ScreenSharingTabCard(insets: insets)
        } else if let tab = source.entry(tabID)?.tab, let workspace = source.listedWorkspace {
            #if DEBUG
            if ListStressSettings.shared.plainCards.contains(tab.kind.rawValue) {
                Color.cmuxMobileBackground
            } else {
                card(tab, workspace)
            }
            #else
            card(tab, workspace)
            #endif
        } else {
            Color.cmuxMobileBackground
        }
    }

    @ViewBuilder
    private func card(_ tab: WorkspaceTab, _ workspace: Workspace) -> some View {
            preview(tab, workspace)
                // The card shows the top of the page, scaled down: the chip sits there, sized
                // in page points so it reads like the card's title.
                // Under the group chip: which of the Mac's screens the tab is on, when the workspace
                // has more than one (the card shows only the top of the page).
                .overlay(alignment: .topLeading) {
                    VStack(alignment: .leading, spacing: 8) {
                        if let group = tab.group { TabGroupChip(group: group) }
                        if let screen = workspace.screenLabel(ofTab: tab.id) { ScreenChip(title: screen) }
                    }
                    .padding(.leading, 16).padding(.top, 14)
                }
                // The page size the kit lays the grid's cards out at (the full page, scaled down):
                // a grid shown before any page, or rotated with the grid up, gives it. Its long-press
                // and drag previews give the same size; never the card's own (nil where none is known).
                .onChange(of: kitPageSize, initial: true) { _, size in if let size { source.rememberPageSize(size) } }
    }

    @ViewBuilder
    private func preview(_ tab: WorkspaceTab, _ workspace: Workspace) -> some View {
            switch tab.kind {
            case .agent:
                let surface = source.surface(tab.id)
                // A picture of the preview once drawn (`AgentCardRasterizer`), the live preview until then.
                AgentTabCard(feed: source.cardFeed(tab, workspace), rasterizer: source.rasterizer, cardScale: source.cardScale,
                             page: CGSize(width: source.pageWidth, height: source.pageHeight), topInset: insets.top + 8,
                             bottomInset: WorkspaceTabPage.bottomInset(surface: surface),
                             leading: insets.leading, trailing: insets.trailing)
            case .terminal:
                source.terminal.card(for: tab, in: workspace)
                    // The page's own insets: a card laid out for the bottom bar (62 pt on top) put the
                    // terminal's text 60 pt too high under the top bar, and the paged strip's swipe
                    // shows the neighbor's card at full size before its live page takes over.
                    .environment(\.workspaceTabCardInsets, insets)
                    .environment(\.workspaceTabCardPrefersFrame, frozenPreview)
            case .browser:
                // A card built in the grid takes its picture before a far one (+BrowserCards).
                Group {
                    if let model = source.nativeBrowser(tab) {
                        BrowserCard(model: model, still: source.phoneCardStills[tab.id], insets: insets)
                            .onAppear { source.watchPhoneCard(model, tabID: tab.id) }
                    } else if let model = source.streamedBrowser(tab) {
                        // Laid out as its page is: the card covers an opening page (`isContentReady`).
                        StreamedBrowserCard(model: model, insets: insets)
                    } else {
                        // The tab's model only if its page was shown: a card never makes a web view.
                        BrowserCard(model: source.existingBrowser(tab.id), still: source.phoneCardStills[tab.id], insets: insets)
                    }
                }
                .onAppear { source.browserCardBuilt(tab.id, true) }
                .onDisappear { source.browserCardBuilt(tab.id, false) }
            case .simulator:
                if let model = source.simulator(tab) {
                    StreamedBrowserCard(model: model, placeholder: CmuxMobileDevice.symbol, fit: true)
                } else {
                    // On its page's black, in the dark (`WorkspaceTabPage`'s "Connect to ..." page): in
                    // light mode the dock's still drew a dark glyph on black, which read as nothing.
                    Image(systemName: CmuxMobileDevice.symbol).font(.system(size: 72, weight: .light)).foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black)
                        .environment(\.colorScheme, .dark)
                }
            }
    }
}
#endif
