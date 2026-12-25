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

    static func height(title: String, category: UIContentSizeCategory, width: CGFloat = 402, scale: CGFloat = 3,
                       icon: String? = nil) -> CGFloat {
        var ws = Workspace(id: "a", macID: "mac-1", title: title, directory: "~/a", branch: "main", tabs: [],
                           lastActivityAt: now.addingTimeInterval(-360))
        ws.icon = icon
        let model = WorkspaceRowModel(workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true,
                                      canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false)
        let content = WorkspacesMetalSnapshotBuilder.rowContent(model, spacing: 0, now: now)
        let context = ListLayoutContext(width: width, scale: scale,
                                        appearance: ListAppearance(contentSizeCategory: category.rawValue), fonts: ListFontRegistry())
        var builder = ListDisplayBuilder(context: context)
        return WorkspacesMetalPresenter().layout(ListRow(id: "ws.a", content: content), into: &builder)
    }

    /// Line 2 under an icon taller than the name's line sat 1 to 5 px high on a 3x screen (the doc, sparkles and
    /// hammer symbols at Large, from the stills): the cell centres its name in the icon's height and line 1's extra
    /// height around it, so line 2 alone moves, half the difference down, and the row keeps its height.
    @Test func aTallIconMovesLineTwoHalfItsExtraHeightDown() {
        #expect(WorkspacesMetalPresenter.lineTwoDrop(images: [20.33 + 10.0 / 3], line: 20.33, scale: 3) == 5.0 / 3)
        #expect(WorkspacesMetalPresenter.lineTwoDrop(images: [20.33 + 2.0 / 3], line: 20.33, scale: 3) == 1.0 / 3)
        #expect(WorkspacesMetalPresenter.lineTwoDrop(images: [18, 20], line: 20.33, scale: 3) == 0)
        #expect(WorkspacesMetalPresenter.lineTwoDrop(images: [], line: 20.33, scale: 3) == 0)
        #expect(Self.height(title: "pins context release", category: .large, icon: "hammer")
            == Self.height(title: "pins context release", category: .large))
    }

    /// Lifted, the row is the UIKit list's drag preview: its cell on the page's colour with corners rounded 12
    /// (`dragPreviewParametersForItemAt`). The Metal list lifted a square row (the into-group drag's clip at f27b5caf).
    @Test func aLiftedRowHasThePreviewsRoundedCorners() throws {
        var ws = Workspace(id: "a", macID: "mac-1", title: "release 0.64", directory: "~/a", branch: "main", tabs: [],
                           lastActivityAt: Self.now.addingTimeInterval(-360))
        ws.icon = nil
        let model = WorkspaceRowModel(workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true,
                                      canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false)
        let content = WorkspacesMetalSnapshotBuilder.rowContent(model, spacing: 0, now: Self.now)
        func background(_ state: ListRowState) throws -> ListDrawItem {
            let context = ListLayoutContext(width: 402, scale: 3,
                                            appearance: ListAppearance(contentSizeCategory: UIContentSizeCategory.large.rawValue),
                                            state: state, fonts: ListFontRegistry())
            let display = ListLayoutEngine.layout(ListRow(id: "ws.a", content: content), presenter: WorkspacesMetalPresenter(),
                                                  context: context)
            return try #require(display.items.first { $0.kind == .rect && $0.frame.minX == 0 && $0.frame.width == 402 })
        }
        #expect(try background([]).radius == 0)
        #expect(try background(.lifted).radius == 12)
        #expect(WorkspacesMetalController.motion.liftShadow.radius == 12)
    }

    /// A group header the drop goes into has one tint, its own (the label at 0.14, the UIKit list's tint as the
    /// system's drag dims it), and no second one from the engine's drop-target highlight: both drew in the into-group
    /// clip at 1c217ff9 (240,243,246 behind the lifted card where the UIKit list's header read 246,246,246).
    @Test func aHeaderTheDropGoesIntoHasOneTint() throws {
        let group = MacWorkspaceGroup(id: "g", name: "Ship")
        let header = WorkspaceGroupHeaderModel(group: group, macID: "mac-1", count: 2, canEdit: true)
        let row = ListRow(id: "group.g", kind: WorkspacesMetalKind.group.rawValue,
                          content: WorkspacesMetalSnapshotBuilder.content(.group(header), spacing: 0, now: Self.now,
                                                                          hostedHeight: nil),
                          acceptsInto: true)
        let context = ListLayoutContext(width: 402, scale: 3,
                                        appearance: ListAppearance(contentSizeCategory: UIContentSizeCategory.large.rawValue),
                                        state: .dropTarget, fonts: ListFontRegistry())
        let presenter = WorkspacesMetalPresenter()
        #expect(presenter.highlight(.dropTarget, for: row, size: CGSize(width: 402, height: 44), context: context) == nil)
        presenter.emphasize(["group.g"])
        let display = ListLayoutEngine.layout(row, presenter: presenter, context: context)
        let tints = display.items.filter { $0.kind == .rect && $0.radius == 10 }
        #expect(tints.count == 1, "\(tints)")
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

    /// A row held at its 40 pt minimum centres its content as SwiftUI does: in whole pixels, a half pixel down the
    /// screen. At XS (a 17 pt name and a 14⅓ pt status line, 17/6 pt of room above) it sat a pixel high: 8.5 px
    /// computed in points was 8.4999999 and rounded down.
    @Test func aHalfPixelOfRoomCentresDownTheScreen() {
        #expect(WorkspacesMetalPresenter.centred(room: 40 - (17 + 3 + 43.0 / 3), scale: 3) == 3)
        #expect(WorkspacesMetalPresenter.centred(room: 2, scale: 3) == 1)
        #expect(WorkspacesMetalPresenter.centred(room: 1.0 / 3, scale: 3) == 1.0 / 3)
        #expect(WorkspacesMetalPresenter.centred(room: 0.5, scale: 2) == 0.5)
        #expect(WorkspacesMetalPresenter.centred(room: 0, scale: 3) == 0)
    }

    /// SwiftUI's `Text` breaks with the standard strategy's push-out: a paragraph that fits never ends on one word
    /// when the line before can give it another (the cell's "Metal / workspace badge", not "Metal workspace / badge").
    @Test func aWrappedNameNeverEndsOnALoneWord() {
        let font = UIFont.systemFont(ofSize: 17, weight: .semibold)
        let fontKey = NSAttributedString.Key(kCTFontAttributeName as String)
        func width(_ string: String) -> CGFloat {
            CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: [fontKey: font])),
                                               nil, nil, nil))
        }
        let text = NSAttributedString(string: "Metal workspace badge", attributes: [fontKey: font])
        // Room for "workspace badge" and not the whole name.
        let room = max(width("workspace badge"), width("Metal workspace")) + 1
        let lines = WorkspacesMetalPresenter.lineRanges(text, widths: [room], maxLines: 2)
            .map { (text.string as NSString).substring(with: $0).trimmingCharacters(in: .whitespaces) }
        #expect(lines == ["Metal", "workspace badge"])
        // A name cut at its last line keeps the greedy breaks (the last line truncates).
        let long = NSAttributedString(string: "Metal workspace badge glyph pairing hitch", attributes: [fontKey: font])
        #expect(WorkspacesMetalPresenter.lineRanges(long, widths: [room], maxLines: 2).count == 2)
    }
}
#endif
