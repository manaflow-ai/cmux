import CmuxDesignSystem
import CmuxDomain
import CmuxTabsKit
import SwiftUI

// What the tabs chrome asks the screen for, per tab: the live page, the card and the row above
// the keyboard. Each reads its own tab from the port and hands it to the content provider.

extension TabContentContext {
    /// The chrome's context, as a tab's content takes it.
    @MainActor
    init(_ context: TabsKitContentContext) {
        self.init(
            pageSize: context.pageSize, safeAreaInsets: context.safeAreaInsets, isInteractive: context.isInteractive,
            isZoomGestureActive: context.isZoomGestureActive, isToolbarCollapsed: context.isToolbarCollapsed,
            reportScroll: { context.reportScroll(fingerDelta: $0) }
        )
    }
}

/// A tab's live page.
struct TabPage<Provider: TabContentProvider>: View {
    let source: WorkspaceTabsSource<Provider>
    let tabID: WorkspaceTab.ID
    let context: TabsKitContentContext

    var body: some View {
        if let tab = source.port.tab(tabID) {
            source.provider.page(for: tab, in: source.workspace, context: TabContentContext(context))
                .onAppear { source.remember(context.safeAreaInsets) }
        }
    }
}

/// A tab's card in the grid: its page as it looks at rest, with its tab group's chip.
struct TabCard<Provider: TabContentProvider>: View {
    let source: WorkspaceTabsSource<Provider>
    let tabID: WorkspaceTab.ID

    var body: some View {
        if let tab = source.port.tab(tabID) {
            source.provider.card(for: tab, in: source.workspace, insets: source.lastInsets)
                // The card shows the top of the page, scaled down: the chip sits there, sized in
                // page points so it reads like the card's title.
                .overlay(alignment: .topLeading) {
                    if let group = tab.group {
                        TabGroupChip(group: group)
                            .padding(.leading, Spacing.l)
                            .padding(.top, 14)
                    }
                }
        } else {
            Palette.bg.color
        }
    }
}

/// The row above the keyboard for the tab on screen.
struct TabAccessory<Provider: TabContentProvider>: View {
    let source: WorkspaceTabsSource<Provider>
    let tabID: WorkspaceTab.ID
    let context: TabsKitContentContext

    var body: some View {
        if let tab = source.port.tab(tabID) {
            source.provider.accessory(for: tab, in: source.workspace, context: TabContentContext(context))
        }
    }
}

/// A tab group's name on its member's card, in the group's color (the Mac's group chip).
struct TabGroupChip: View {
    let group: WorkspaceTabGroup

    var body: some View {
        HStack(spacing: Spacing.s) {
            if let icon = group.icon { TabGroupIcon(icon: icon) }
            Text(group.displayName)
        }
        // Page points: the grid draws a card at under half size.
        .font(.system(size: 26, weight: .semibold))
        .lineLimit(1)
        .foregroundStyle(Palette.onTabGroup)
        .padding(.horizontal, Spacing.l)
        .padding(.vertical, 6)
        .background(Palette.tabGroup(group.color), in: .capsule)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("In tab group \(group.displayName)")
    }
}

/// A tab group's icon: an SF Symbol the phone draws, else the emoji as text.
struct TabGroupIcon: View {
    let icon: String

    var body: some View {
        if UIImage(systemName: icon) != nil {
            Image(systemName: icon)
        } else if icon.hasPrefix("image:") || icon.hasPrefix("svg:") {
            // A picture the Mac stores: the phone has no copy of it.
            Image(systemName: "photo")
        } else {
            Text(verbatim: icon)
        }
    }
}
