#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// At accessibility sizes the cell's icon is inline in the name's text, joined to it by a no-break space in the font
/// the text inherits (`nameText(holdingIcon:)`). The Metal list put 5 pt there, and every name with an icon started
/// 6 to 7 px left of the cell's at AX-L (the stills at 2977f00d, iPhone 17 Pro), its icon in place.
@MainActor
struct WorkspacesMetalInlineIconTests {
    static let sizes: [DynamicTypeSize] = [.accessibility1, .accessibility2, .accessibility3, .accessibility5]

    /// How far past the icon's leading edge the cell's name starts: `Text(icon + no-break space + name)` less the
    /// name alone, each sized on a 3x screen.
    static func cellLead(icon: String, title: String, size: DynamicTypeSize) -> CGFloat {
        func width(_ text: Text) -> CGFloat {
            let view = text.lineLimit(1).fixedSize()
                .environment(\.dynamicTypeSize, size)
                .environment(\.displayScale, 3)
            let host = UIHostingController(rootView: view)
            host.traitOverrides.displayScale = 3
            return host.sizeThatFits(in: CGSize(width: 4000, height: 1000)).width
        }
        let name = Text(verbatim: title).font(.body.weight(.semibold))
        let glyph = Text(Image(systemName: icon)).font(.body)
        return width(Text("\(glyph)\u{00A0}\(name)")) - width(name)
    }

    /// The same in the Metal row: its title's leading edge less its icon's.
    static func metalLead(icon: String, title: String, category: UIContentSizeCategory) throws -> CGFloat {
        let now = WorkspacesMetalPresenterTests.now
        var ws = Workspace(id: "a", macID: "mac-1", title: title, directory: "~/a", branch: "main", tabs: [],
                           lastActivityAt: now.addingTimeInterval(-360))
        ws.icon = icon
        let model = WorkspaceRowModel(workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true,
                                      canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false)
        let content = WorkspacesMetalSnapshotBuilder.rowContent(model, spacing: 0, now: now)
        let context = ListLayoutContext(width: 402, scale: 3, appearance: ListAppearance(contentSizeCategory: category.rawValue),
                                        fonts: ListFontRegistry())
        let display = ListLayoutEngine.layout(ListRow(id: "ws.a", content: content), presenter: WorkspacesMetalPresenter(),
                                              context: context)
        let glyph = try #require(display.items.first { $0.tag == "icon" })
        let name = try #require(display.items.first { $0.tag == .text("title") })
        return name.frame.minX - glyph.frame.minX
    }

    @Test(arguments: ["hammer", "doc", "bubble.left"])
    func atAccessibilitySizesTheNameStartsWhereTheCellsDoes(icon: String) throws {
        var table: [String] = []
        var off = 0
        for size in Self.sizes {
            let cell = Self.cellLead(icon: icon, title: "Fix", size: size)
            let metal = try Self.metalLead(icon: icon, title: "Fix", category: WorkspacesMetalLinePitchTests.category(size))
            table.append("\(size): cell \(cell) metal \(metal)")
            // Each width is rounded up to a pixel, so their difference is good to a third of a point.
            if abs(cell - metal) > 0.34 { off += 1 }
        }
        #expect(off == 0, "\(table.joined(separator: "\n"))")
    }
}
#endif
