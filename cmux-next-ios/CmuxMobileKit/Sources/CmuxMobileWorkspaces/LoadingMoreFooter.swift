#if os(iOS)
import CmuxMobileDesign
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The line under a Mac's rows while the rest of its list is read (`WorkspacesListItem.loadingMore`),
/// never in place of rows: the rows above it are whole and in the Mac's order. The quiet spinner of the
/// footer prototype (`aziz/ios-workspaces-loading-footer-proto`, option 1): one row tall (a row's
/// minimum height in a row's insets, so the rows that replace it never move the list), centred, a small
/// spinner and "Loading workspaces…" in secondary text, a still ellipsis under Reduce Motion, no
/// touches, one VoiceOver element. One view, so its look changes in one place.
struct LoadingMoreFooter: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            if reduceMotion {
                Image(systemName: "ellipsis")
                    .foregroundStyle(theme.colors.label3)
            } else {
                CmuxSpinner()
                    .controlSize(.small)
            }
            Text("Loading workspaces…")
                .font(theme.type.rowSubtitle)
                .foregroundStyle(theme.colors.label2)
        }
        .frame(maxWidth: .infinity, minHeight: WorkspaceRow.minHeight - 20)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Loading more workspaces"))
        .accessibilityIdentifier("workspaces.loadingMore")
    }
}

extension WorkspacesList {
    /// Whether the list ends in the loading line: a Mac it shows reads the rest of its list.
    static func listLoadsMore(_ loading: Set<String>, scope: String?) -> Bool {
        guard !loading.isEmpty else { return false }
        guard let scope else { return true }
        return loading.contains(scope)
    }
}
#endif
