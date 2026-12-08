#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The "Loading workspaces…" line under a list still being read (`LoadingMoreFooter`): one row
/// tall, and its words never under the New Task button that floats at the bottom trailing corner,
/// even as the last item of a short first page, where the list's bottom room does not lift it.
@MainActor @Suite struct LoadingMoreFooterTests {
    /// The words sit between two bands at least as wide as the button's column (its width and its
    /// margin from the screen edge), so the button's frame and the words' never meet.
    @Test func theWordsKeepClearOfTheNewTaskButton() {
        let column = NewTaskFloatingButton.size + CmuxMobileTheme.standard.metrics.sideMargin
        #expect(LoadingMoreFooter.buttonColumn >= column)
        for width in [320.0, 390.0, 440.0] {
            let wordsEnd = width - LoadingMoreFooter.buttonColumn
            let buttonStart = width - CmuxMobileTheme.standard.metrics.sideMargin - NewTaskFloatingButton.size
            #expect(wordsEnd <= buttonStart, "at \(width) pt the words reach \(wordsEnd), the button starts at \(buttonStart)")
        }
    }

    /// On the narrowest phone, at the default and at the largest non-accessibility text size, the
    /// footer stays one row tall (the words never wrap into a second line that would move the list).
    @Test(arguments: [DynamicTypeSize.large, .xxxLarge])
    func theFooterIsOneRowTallOnTheNarrowestPhone(size: DynamicTypeSize) {
        let host = UIHostingController(rootView: LoadingMoreFooter().environment(\.dynamicTypeSize, size))
        let fitted = host.sizeThatFits(in: CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude))
        #expect(fitted.height <= WorkspaceRow.minHeight - 20 + 0.5, "\(size): \(fitted.height) pt")
    }

    static func row(_ id: String, mac: String) -> (String, WorkspacesListItem) {
        let ws = Workspace(id: id, macID: mac, title: id, directory: "~", tabs: [], lastActivityAt: Date())
        return (id, .row(WorkspaceRowModel(workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true,
                                           canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false)))
    }

    /// In All Macs, the line goes under the loading Mac's last row, not at the end of every Mac's
    /// rows; a Mac that is not loading gets none (review N2 of #77177).
    @Test func theLineSitsUnderTheLoadingMacsRows() {
        var entries = [Self.row("a1", mac: "A"), Self.row("a2", mac: "A"), Self.row("b1", mac: "B"), Self.row("b2", mac: "B")]
        var placed: Set<String> = []
        WorkspacesList.placeLoadingLines(&entries, loading: ["A"], placed: &placed)
        #expect(entries.map(\.0) == ["a1", "a2", "loadingMore.A", "b1", "b2"])
        #expect(placed == ["A"])
        var both = [Self.row("a1", mac: "A"), Self.row("b1", mac: "B"), Self.row("a2", mac: "A")]
        placed = []
        WorkspacesList.placeLoadingLines(&both, loading: ["A", "B"], placed: &placed)
        #expect(both.map(\.0) == ["a1", "b1", "loadingMore.B", "a2", "loadingMore.A"])
        var none = [Self.row("b1", mac: "B")]
        placed = []
        WorkspacesList.placeLoadingLines(&none, loading: ["A"], placed: &placed)
        #expect(none.count == 1 && placed.isEmpty, "a Mac with no row shown gets its line at the list's end instead")
    }
}
#endif
