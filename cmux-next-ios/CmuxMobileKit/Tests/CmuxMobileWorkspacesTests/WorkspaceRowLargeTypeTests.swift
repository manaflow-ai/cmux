#if os(iOS)
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A workspace row at accessibility sizes wraps its name only between words (T40: on an iPhone 16e
/// at AX5 "cmux" broke as "cmu / x" and "ghostty" as "ghost- / ty"). The rendered line breaks are
/// read in `WorkspacesLargeTypeUITests`; these check the pieces a name may wrap between and that
/// the row still lays out at every accessibility size on the narrowest phone.
@MainActor @Suite struct WorkspaceRowLargeTypeTests {
    @Test func aNameWrapsAtSpacesAndAfterHyphens() {
        #expect(WorkspaceRow.wrapWords("cmux") == ["cmux"])
        #expect(WorkspaceRow.wrapWords("design system") == ["design", "system"])
        #expect(WorkspaceRow.wrapWords("cmux-next-ios") == ["cmux-", "next-", "ios"])
        #expect(WorkspaceRow.wrapWords("cmux.com") == ["cmux.com"], "no break at a dot")
        #expect(WorkspaceRow.wrapWords("release 0.64") == ["release", "0.64"])
        // A hyphen before a digit or at an end is not a break.
        #expect(WorkspaceRow.wrapWords("v-2 -x x-") == ["v-2", "-x", "x-"])
        #expect(WorkspaceRow.wrapWords("  spaced   out ") == ["spaced", "out"])
    }

    nonisolated static let sizes: [DynamicTypeSize] = [.accessibility1, .accessibility3, .accessibility5]

    private func row(_ title: String, icon: String? = nil) -> WorkspaceRow {
        var workspace = Workspace(id: "ws-\(title)", macID: "mac-1", title: title, directory: "~/p", branch: "main",
                                  tabs: [], lastActivityAt: Date(timeIntervalSince1970: 1_000_000))
        workspace.icon = icon
        return WorkspaceRow(workspace: workspace, status: .needsYou)
    }

    private func size(_ row: WorkspaceRow, _ type: DynamicTypeSize, width: CGFloat) -> CGSize {
        let host = UIHostingController(rootView: row.dynamicTypeSize(type))
        return host.sizeThatFits(in: CGSize(width: width, height: 4000))
    }

    /// The iPhone 16e's 375 pt: every row keeps to the width, and a name too long for its line
    /// takes more height rather than more width.
    @Test(arguments: sizes) func rowsKeepToTheNarrowestPhone(type: DynamicTypeSize) {
        let width: CGFloat = 375
        for (title, icon) in [("cmux", "terminal"), ("ghostty", nil), ("cmux.com", "globe"), ("cmux-next-ios", "iphone"),
                              ("workspace_transport_refactor_with_no_spaces", nil)] as [(String, String?)] {
            let measured = size(row(title, icon: icon), type, width: width)
            #expect(measured.width <= width + 0.5, "\(title) at \(type): \(measured.width) pt wide")
            #expect(measured.height > 0)
        }
        let short = size(row("cmux"), type, width: width).height
        let wraps = size(row("cmux-next-ios", icon: "iphone"), type, width: width).height
        #expect(wraps >= short, "\(type): a wrapped name \(wraps) pt, one line \(short) pt")
    }
}
#endif
