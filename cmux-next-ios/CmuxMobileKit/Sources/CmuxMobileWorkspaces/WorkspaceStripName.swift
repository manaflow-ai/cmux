#if os(iOS)
import CmuxMobileDesign
import SwiftUI

/// The workspace's name under the open tab's title, in the page's strip (`tabsKitStripSubtitle`): the bar
/// names the tab and the workspace it is in at all times (Aziz, 2026-12-18). It reads the workspace, so a
/// rename on the Mac re-runs this line alone; a name wider than the chip truncates at its end.
struct WorkspaceStripName: View {
    let source: WorkspaceTabsSource

    var body: some View {
        Text(source.workspace?.title ?? "")
            .fontWeight(.medium)
            .foregroundStyle(CmuxMobileTheme.standard.colors.label2.color)
            .lineLimit(1)
            .truncationMode(.tail)
            .accessibilityIdentifier("workspace.subtitle")
    }
}
#endif
