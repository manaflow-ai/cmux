import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import QuartzCore
import Testing

// A colored workspace row's glass wash is lit along its top edge and fades down the row. The row chose which end of
// the gradient is its top from the layers above the wash at the moment it painted (`contentsAreFlipped`): the reading
// that turned a group's arrow up (user, 2026-12-08), because AppKit links a view's layer into its window's tree only
// when the window next draws. These cases read the wash ON SCREEN, as `GroupChevronDirectionTests` reads an arrow: the
// gradient's two ends carried through every layer up to the root of the window's tree. The lit end is above the faded
// one in the list, in a sidebar built ahead of its window, and on the card a drag lifts.
extension GroupChevronDirectionTests {
    static let washed = GroupID("dir-washed")
    static let washedAlone = WorkspaceID("dir-washed-alone")

    /// An open group of three colored workspaces, a colored workspace on its own, and two plain ones.
    static func washNodes() -> [SidebarNode] {
        let colors: [GroupColor] = [.blue, .green, .purple]
        let members = colors.indices.map { index in
            SidebarWorkspace(id: WorkspaceID("dir-washed-\(index)"), title: "washed \(index)", color: colors[index])
        }
        let group = SidebarGroup(id: washed, name: "washed", color: .blue, isCollapsed: false, workspaces: members)
        let alone = SidebarWorkspace(id: washedAlone, title: "washed alone", color: .green)
        let colored: [SidebarNode] = [SidebarNode.group(group), SidebarNode.workspace(alone)]
        return colored + loose(2, "dir-plain")
    }

    /// `point`, in `layer`'s own coordinates, as it shows on screen: x to the right and y DOWN, from an origin that
    /// does not matter to a comparison. Carried through every layer from `layer` to the root of the window's tree as
    /// the tree is linked now; throws when those layers do not reach the window.
    static func onScreen(_ point: CGPoint, of layer: CALayer, in window: NSWindow) throws -> CGPoint {
        let layers = chain(layer)
        let content = try #require(window.contentView?.layer, "the window's content view has no layer")
        try #require(layers.contains(where: { $0 === content }), "the layers do not reach the window: \(describe(layers))")
        let root = layers[layers.count - 1]
        let at = layer.convert(point, to: root)
        // The root of a window's tree counts y upward unless its own geometry is flipped; the screen is read downward.
        return CGPoint(x: at.x, y: root.isGeometryFlipped ? at.y : -at.y)
    }

    /// Reads every colored row `root` draws (default: the window's whole content) whose wash shows: the wash's lit end
    /// (its gradient's start) is above its faded end on screen. Returns how many washes were read.
    @discardableResult
    static func expectWashesLitAtTheTop(_ h: Harness, _ when: String, in root: NSView? = nil,
                                        sourceLocation: SourceLocation = #_sourceLocation) throws -> Int {
        let top = try #require(root ?? h.window.contentView, "the window has no content view", sourceLocation: sourceLocation)
        var read = 0
        for row in views(WorkspaceRowView.self, in: top) where !row.isHiddenOrHasHiddenAncestor && row.rowColor?.style == .glass {
            if row.glassLayer == nil {
                // A row paints its wash when its window draws it. A window that is never shown may not have asked it yet.
                print("GROUP-CHEVRON wash \(when): \(row.key) had not painted, asked to here")
                row.updateLayer()
            }
            let wash = try #require(row.glassLayer, "\(when): \(row.key) is a glass row with no wash", sourceLocation: sourceLocation)
            guard !wash.isHidden else { continue }
            let box = wash.bounds
            try #require(box.height > 0, "\(when): \(row.key)'s wash has no height", sourceLocation: sourceLocation)
            let start = CGPoint(x: box.minX + wash.startPoint.x * box.width, y: box.minY + wash.startPoint.y * box.height)
            let end = CGPoint(x: box.minX + wash.endPoint.x * box.width, y: box.minY + wash.endPoint.y * box.height)
            let lit = try onScreen(start, of: wash, in: h.window)
            let faded = try onScreen(end, of: wash, in: h.window)
            read += 1
            let layers = describe(chain(wash))
            let edge = lit.y < faded.y ? "top" : "bottom"
            print("GROUP-CHEVRON wash \(when): \(row.key) lit at its \(edge) on screen, unit y \(wash.startPoint.y), layers \(layers)")
            #expect(lit.y < faded.y, """
                \(when): \(row.key)'s wash is lit at its bottom edge on screen (its gradient starts at unit y \
                \(wash.startPoint.y), \(faded.y - lit.y) pt above its end). Layers: \(layers)
                """, sourceLocation: sourceLocation)
        }
        return read
    }

    /// In the list: rows made in the window, and rows made, configured and laid out before any window held them.
    @Test(arguments: [false, true])
    func aColoredRowsWashIsLitAtItsTopInTheList(_ builtBeforeItsWindow: Bool) throws {
        let h = try builtBeforeItsWindow ? Self.make(Self.washNodes(), beforeItsWindow: { _ in }) : Self.make(Self.washNodes())
        defer { h.window.close() }
        Self.runFrame(h.window)
        let read = try Self.expectWashesLitAtTheTop(h, "first frame")
        #expect(read == 4, "the sidebar draws \(read) washed rows, not its four")
        Self.runFrame(h.window)
        try Self.expectWashesLitAtTheTop(h, "second frame")
    }

    /// On a lifted card, whose rows are made and configured with no window and then added to the card: a group held in
    /// a drag carries its three colored members. Held, and let go.
    @Test func aLiftedGroupsColoredRowsAreLitAtTheirTops() throws {
        let h = try Self.make(Self.washNodes())
        defer { h.window.close() }
        Self.runFrame(h.window)
        _ = try Self.lift(h, Self.washed)
        Self.runFrame(h.window)
        let card = try #require(h.list.drag?.lift, "the drag holds no card")
        let read = try Self.expectWashesLitAtTheTop(h, "a held group", in: card)
        #expect(read == 3, "the card draws \(read) washed rows, not the group's three")
        h.list.cancelDrag()
        Self.runFrame(h.window)
        try Self.expectWashesLitAtTheTop(h, "let go")
    }

    /// One colored row held in a drag. The press selects the row, and a selected row that runs into the content card
    /// hides its wash, so no count is asked for: every wash the card shows is read.
    @Test func aLiftedColoredRowIsLitAtItsTop() throws {
        let h = try Self.make(Self.washNodes())
        defer { h.window.close() }
        Self.runFrame(h.window)
        let row = try #require(h.list.displayed.row(for: .workspace(Self.washedAlone)), "the list shows no row of the colored workspace")
        let press = SidebarPress(key: row.key, point: NSPoint(x: 80, y: row.y + row.height / 2))
        h.list.press = press
        h.list.beginDrag(press)
        let card = try #require(h.list.drag?.lift, "the row did not lift")
        Self.runFrame(h.window)
        let read = try Self.expectWashesLitAtTheTop(h, "a held row", in: card)
        print("GROUP-CHEVRON wash a held row: \(read) washes read on the card")
        h.list.cancelDrag()
        Self.runFrame(h.window)
        try Self.expectWashesLitAtTheTop(h, "a held row let go")
    }
}
