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

    /// The trailing band the New Task button floats in (its width and its margin), kept free on
    /// both sides so the words stay centred.
    static let buttonColumn = NewTaskFloatingButton.size + theme.metrics.sideMargin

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
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        // Centred between two bands as wide as the New Task button's column, so the button that
        // floats at the bottom trailing corner never covers the words, even when the footer is the
        // last item of a short first page, where the list's bottom room does not lift it.
        .padding(.horizontal, Self.buttonColumn)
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
