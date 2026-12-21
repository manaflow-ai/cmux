#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Metal list's row heights against today's SwiftUI cells (`WorkspaceRow`), from the pixel diffs of the stills
/// (iPhone 17 Pro and 16e, old vs Metal): rows drifted a pixel every two rows, and at accessibility sizes a long name
/// took three lines with its time under it where the cell keeps two lines beside the time.
@MainActor
struct WorkspacesMetalPresenterTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func height(title: String, category: UIContentSizeCategory, width: CGFloat = 402, scale: CGFloat = 3) -> CGFloat {
        let ws = Workspace(id: "a", macID: "mac-1", title: title, directory: "~/a", branch: "main", tabs: [],
                           lastActivityAt: now.addingTimeInterval(-360))
        let model = WorkspaceRowModel(workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true,
                                      canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false)
        let content = WorkspacesMetalSnapshotBuilder.rowContent(model, spacing: 0, now: now)
        let context = ListLayoutContext(width: width, scale: scale,
                                        appearance: ListAppearance(contentSizeCategory: category.rawValue), fonts: ListFontRegistry())
        var builder = ListDisplayBuilder(context: context)
        return WorkspacesMetalPresenter().layout(ListRow(id: "ws.a", content: content), into: &builder)
    }

    /// SwiftUI sizes a `Text` to whole pixels (17 pt body: 20.29 → 20.33 at 3x), so a row is a whole number of pixels.
    @Test(arguments: [CGFloat(2), 3])
    func aRowIsAWholeNumberOfPixels(scale: CGFloat) {
        let height = Self.height(title: "badge glyph pairing hitch", category: .large, scale: scale)
        #expect(abs((height * scale).rounded() - height * scale) < 0.001, "\(height) pt at \(scale)x")
    }

    /// `accessibleNameLine`'s first layout (`ViewThatFits(in: .horizontal)`) holds while every word fits beside the
    /// time: a name cut after its second line is as tall as one that just fills two lines.
    @Test func atAccessibilitySizesALongNameStaysBesideItsTime() {
        let twoLines = Self.height(title: "unread release sidebar groups", category: .accessibilityLarge)
        let cut = Self.height(title: "unread release sidebar groups sidebar hitch pins PR", category: .accessibilityLarge)
        #expect(cut == twoLines)
    }
}
#endif
