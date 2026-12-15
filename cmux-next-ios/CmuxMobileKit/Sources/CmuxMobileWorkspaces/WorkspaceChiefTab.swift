#if os(iOS)
import CmuxTabsKit
import CmuxMobileDesign
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard

/// Chief as the first tab of its own workspace (the Mac's Home less its chat dock, `ChiefArea`):
/// the Chief tab's zoom-out button opens Chief's tabs the way a workspace's tab button does, and
/// Chief is the card it zooms out of (Aziz, 2026-12-14: "i want the chief to have a zoom out button
/// just like workspaces do to let the user see the other open tabs"). The tab is this phone's own,
/// like the Screen Sharing tab: it lists before the Mac's tabs, asks the Mac for nothing, and is
/// never closed. Its page and card are the Chief screen as it was when the button was tapped;
/// opening it goes back to the live Chief screen (`open`).
public struct WorkspaceChiefTab {
    /// The tab's id: never a Mac tab id (those are the Mac's UUIDs).
    public static let id = "phone:chief"

    public var title: String
    public var subtitle: String
    /// The Chief screen when the button was tapped: the tab's page and card.
    public var still: UIImage?
    /// The Chief tab shows again (its card was opened, and the zoom into it ended).
    public var open: @MainActor () -> Void

    public init(title: String = "Chief", subtitle: String = "", still: UIImage?, open: @escaping @MainActor () -> Void) {
        self.title = title
        self.subtitle = subtitle
        self.still = still
        self.open = open
    }
}

extension WorkspaceTabsSource {
    /// Whether `id` is one of this phone's own tabs (Screen Sharing, Chief), never a Mac tab.
    static func isPhoneTab(_ id: String?) -> Bool { id == screenSharingTabID || id == WorkspaceChiefTab.id }

    var isChiefTabListed: Bool { chiefTab != nil }

    var chiefKitTab: TabsKitTab? {
        guard let chiefTab else { return nil }
        return TabsKitTab(
            id: WorkspaceChiefTab.id, kind: TabsKitTabKind("chief"), title: chiefTab.title,
            subtitle: chiefTab.subtitle, systemImage: "bubble.left.fill",
            address: .title(chiefTab.title, subtitle: chiefTab.subtitle),
            // Back leaves for the Chief tab: the tab has no history of its own.
            navigation: TabsKitNavigationState(canGoBack: true, canGoBackInPage: false),
            features: [.history, .permanent]
        )
    }

    /// The Chief card was opened: it is the tab on screen, and the screen hands back to Chief once
    /// the zoom into it has ended (`WorkspaceScreen` calls `chiefTabShown()`).
    func activateChiefTab() {
        guard isChiefTabListed else { return }
        selectedTabID = WorkspaceChiefTab.id
        CmuxMobileTheme.standard.haptics.selection()
    }

    /// The grid closed on the Chief tab: back to the live Chief screen.
    public func chiefTabShown() {
        guard selectedTabID == WorkspaceChiefTab.id else { return }
        chiefTab?.open()
    }
}

/// The Chief tab's page (and card): the Chief screen as it was, edge to edge, so the zoom out of
/// it and back into it are the real screen's pixels.
struct ChiefTabStill: View {
    let still: UIImage?

    var body: some View {
        Group {
            if let still {
                Image(uiImage: still).resizable().scaledToFill()
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "bubble.left.fill").font(theme.type.heroTitle).foregroundStyle(theme.colors.label2)
                    Text("Chief").font(theme.type.rowTitle).foregroundStyle(theme.colors.label)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.colors.bg.color)
            }
        }
        .ignoresSafeArea()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Chief")
        .accessibilityIdentifier("chief.tabPage")
    }
}
#endif
