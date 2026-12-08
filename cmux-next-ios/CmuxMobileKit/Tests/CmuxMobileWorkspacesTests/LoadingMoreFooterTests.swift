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

    static func group(_ id: String, mac: String) -> (String, WorkspacesListItem) {
        let group = MacWorkspaceGroup(id: id, name: id, color: "red")
        return ("group.\(id)", .group(WorkspaceGroupHeaderModel(group: group, macID: mac, count: 3, canEdit: true)))
    }

    /// Where the lines go, and which Macs still need the list's end line.
    static func place(_ entries: [(String, WorkspacesListItem)], loading: Set<String>, together: Bool, scope: String? = nil)
        -> (ids: [String], endLine: Bool) {
        var entries = entries
        let placed = WorkspacesList.placeLoadingLines(&entries, loading: loading, keepsMacsTogether: together)
        return (entries.map(\.0), WorkspacesList.listLoadsMore(loading.subtracting(placed), scope: scope))
    }

    /// In All Macs in the Macs' order, the line goes under the loading Mac's last row, not at the
    /// end of every Mac's rows; a Mac that is not loading gets none (review N2 of #77177).
    @Test func theLineSitsUnderTheLoadingMacsRows() {
        let one = Self.place([Self.row("a1", mac: "A"), Self.row("a2", mac: "A"), Self.row("b1", mac: "B")], loading: ["A"], together: true)
        #expect(one.ids == ["a1", "a2", "loadingMore.A", "b1"])
        #expect(!one.endLine)
        let both = Self.place([Self.row("a1", mac: "A"), Self.row("b1", mac: "B")], loading: ["A", "B"], together: true)
        #expect(both.ids == ["a1", "loadingMore.A", "b1", "loadingMore.B"])
    }

    /// Recent mixes every Mac's rows: no line among them (it would sit among another Mac's rows,
    /// with no name), one at the list's end.
    @Test func aMixedListHasOneLineAtItsEnd() {
        let mixed = Self.place([Self.row("a1", mac: "A"), Self.row("b1", mac: "B"), Self.row("a2", mac: "A")], loading: ["A"], together: false)
        #expect(mixed.ids == ["a1", "b1", "a2"])
        #expect(mixed.endLine)
    }

    /// A Mac still loading with no row shown gets the end line, beside another Mac's placed one.
    @Test func aLoadingMacWithNoRowShownGetsTheEndLine() {
        let placed = Self.place([Self.row("b1", mac: "B")], loading: ["A", "B"], together: true)
        #expect(placed.ids == ["b1", "loadingMore.B"])
        #expect(placed.endLine, "A has no row: its line is at the end")
        #expect(!Self.place([Self.row("b1", mac: "B")], loading: ["A"], together: true, scope: "B").endLine,
                "filtered to B, A's line is not shown")
    }

    /// A Mac whose last rows are in a collapsed group: the line goes after the group's header,
    /// never above it.
    @Test func theLineGoesAfterACollapsedGroup() {
        let placed = Self.place([Self.row("a1", mac: "A"), Self.group("g", mac: "A"), Self.row("b1", mac: "B")],
                                loading: ["A"], together: true)
        #expect(placed.ids == ["a1", "group.g", "loadingMore.A", "b1"])
    }
}
#endif
