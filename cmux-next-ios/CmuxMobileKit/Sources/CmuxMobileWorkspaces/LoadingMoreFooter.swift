#if os(iOS)
import CmuxMobileDesign
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// The line under a Mac's rows while the rest of its list is read (`WorkspacesListItem.loadingMore`).
/// One view, so its look can change in one place. A one-line row high (the row's own minimum height
/// and insets), so the rows that replace it as they come never move the list.
struct LoadingMoreFooter: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            CmuxSpinner()
            Text("Loading workspaces…")
                .font(theme.type.rowTitle)
                .foregroundStyle(theme.colors.label2)
                .lineLimit(1)
        }
        .padding(.leading, WorkspaceRow.textLeading(typeSize))
        .frame(minHeight: 32, alignment: .center)
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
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
