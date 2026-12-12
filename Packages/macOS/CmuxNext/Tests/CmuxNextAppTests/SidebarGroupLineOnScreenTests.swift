import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import QuartzCore
import Testing

// Which corners a joined group's bar and line round ON SCREEN. `SidebarGroupLineLayoutTests` pins the mask each layer
// holds, and a mask names corners in the layer's own coordinates: the same mask squares the bar's top-left or its
// bottom-left depending on which way the layer's y runs. The bar and the line chose their mask from the layers above
// them at the moment they were laid out (`contentsAreFlipped`), the reading that turned a group's arrow up (user,
// 2026-12-08): AppKit links a view's layer into its window's tree only when the window next draws, so a bar laid out
// before that (the card a drag lifts) read a tree that was not the one it is drawn in. This case carries each rounded
// corner's own point through every layer up to the root of the window's tree and names it as it shows there.
extension SidebarGroupLineLayoutTests {
    static let everyCorner: Set<String> = ["top left", "top right", "bottom left", "bottom right"]
    static let everyCornerButBottomLeft: Set<String> = ["top left", "top right", "bottom right"]
    static let bottomEnd: Set<String> = ["bottom left", "bottom right"]

    /// One frame of the window as its display cycle runs it: layout, then the display pass, which links the layers of
    /// the views added since the last one into the window's tree, then the commit.
    static func runFrame(_ window: NSWindow) {
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    /// The corners `layer`'s mask rounds, named as they show on screen. Throws when the layers above `layer` do not
    /// reach `sidebar`'s own (the sidebar is in the window): a layer cut from it is not on screen, and the window's
    /// next frame links it.
    static func roundedOnScreen(_ layer: CALayer, in sidebar: SidebarView) throws -> Set<String> {
        var layers = [layer]
        while let up = layers[layers.count - 1].superlayer { layers.append(up) }
        let anchor = try #require(sidebar.layer, "the sidebar has no layer")
        try #require(layers.contains(where: { $0 === anchor }), "the layer is not in the sidebar's tree (\(layers.count) layers up)")
        let root = layers[layers.count - 1]
        // The root of a window's tree counts y upward unless its own geometry is flipped; the screen is read downward.
        let flipped = root.isGeometryFlipped
        let box = layer.bounds
        let middle = layer.convert(CGPoint(x: box.midX, y: box.midY), to: root)
        let corners: [(bit: CACornerMask, point: CGPoint)] = [
            (CACornerMask.layerMinXMinYCorner, CGPoint(x: box.minX, y: box.minY)),
            (CACornerMask.layerMaxXMinYCorner, CGPoint(x: box.maxX, y: box.minY)),
            (CACornerMask.layerMinXMaxYCorner, CGPoint(x: box.minX, y: box.maxY)),
            (CACornerMask.layerMaxXMaxYCorner, CGPoint(x: box.maxX, y: box.maxY)),
        ]
        var shown: Set<String> = []
        for corner in corners where layer.maskedCorners.contains(corner.bit) {
            let at = layer.convert(corner.point, to: root)
            let above = flipped ? at.y < middle.y : at.y > middle.y
            shown.insert((above ? "top" : "bottom") + (at.x < middle.x ? " left" : " right"))
        }
        return shown
    }

    /// Joined, on screen: an open group's bar rounds every corner but its bottom-left, where its line runs out; the
    /// line keeps its top square under the bar and rounds its bottom end; a closed group's bar rounds all four. Read in
    /// the list after the window's frame, and on the card that lifts the open group in a drag, whose header and line
    /// are made and laid out before the card is in the window.
    @Test func joinedTheBarAndItsLineRoundTheRightCornersOnScreen() throws {
        try Self.withLayout(.joined) {
            try #require(GroupLineView.joinsBar, "the joined layout joins the default header's bar")
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            let list = sidebar.list
            Self.runFrame(window)
            let open = try #require(list.rowViews[.group(Self.group)] as? GroupHeaderRowView, "the list shows no header of the open group")
            let folded = try #require(list.rowViews[.group(Self.closed)] as? GroupHeaderRowView, "the list shows no header of the closed group")
            let openBar = try Self.roundedOnScreen(open.pill, in: sidebar)
            #expect(openBar == Self.everyCornerButBottomLeft, "in the list, the open group's bar rounds \(openBar.sorted()) on screen")
            let foldedBar = try Self.roundedOnScreen(folded.pill, in: sidebar)
            #expect(foldedBar == Self.everyCorner, "in the list, the closed group's bar rounds \(foldedBar.sorted()) on screen")
            let lineFrame = try #require(list.groupLineViews.shown[Self.group]?.frame, "the open group has no line")
            let line = try #require(GroupPaletteDefaultTests.views(GroupLineView.self, in: sidebar).first(where: { $0.frame == lineFrame }),
                                    "no view draws the open group's line")
            let lineEnd = try Self.roundedOnScreen(try #require(line.layer), in: sidebar)
            #expect(lineEnd == Self.bottomEnd, "in the list, the open group's line rounds \(lineEnd.sorted()) on screen")

            let row = try #require(list.displayed.row(for: .group(Self.group)), "the list shows no row of the open group")
            let press = SidebarPress(key: row.key, point: NSPoint(x: 80, y: row.y + row.height / 2))
            list.press = press
            list.beginDrag(press)
            defer { list.cancelDrag() }
            let card = try #require(list.drag?.lift, "the group did not lift")
            Self.runFrame(window)
            let lifted = try #require(GroupPaletteDefaultTests.views(GroupHeaderRowView.self, in: card).first, "the card draws no group header")
            let liftedBar = try Self.roundedOnScreen(lifted.pill, in: sidebar)
            #expect(liftedBar == Self.everyCornerButBottomLeft, "on the lifted card, the open group's bar rounds \(liftedBar.sorted()) on screen")
            let rails = GroupPaletteDefaultTests.views(GroupLineView.self, in: card).filter { !$0.isBlock }
            #expect(!rails.isEmpty, "the lifted card draws no line for its open group")
            for rail in rails {
                let end = try Self.roundedOnScreen(try #require(rail.layer), in: sidebar)
                #expect(end == Self.bottomEnd, "on the lifted card, the open group's line rounds \(end.sorted()) on screen")
            }
        }
    }
}
