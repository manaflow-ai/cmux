import AppKit
import CmuxNextActions
@testable import CmuxNextPalette
import Testing

/// Every open starts with the list at the top: its first header right under the field. The panel is kept between
/// opens, and its list kept the last offset; an open that selected the same first row asked for no scroll, so
/// Cmd-Shift-P opened with "Suggested" under the field and its rows a header's height in (Lucas 2026-12-15).
@MainActor
@Suite(.paletteRanker)
struct PaletteOpenScrollTopTests {
    private static let page = PalettePageSpec(
        id: "rows", title: "Rows", placeholder: "",
        providers: [StaticPaletteProvider(id: "rows", items: (0..<30).map { n in
            PaletteItem(id: "r\(n)", title: "Row \(n)", section: PaletteSection(id: "suggested", title: "Suggested", order: 0),
                        primary: PaletteCommand(id: "run", title: "Run", effect: .perform {}))
        })],
        keepsSectionOrder: true)

    /// How far the list sits from the top, in points (0: the first header right under the field).
    private static func offset(_ view: PaletteContentView) -> CGFloat {
        view.list.contentView.bounds.minY + view.list.contentInsets.top
    }

    @Test func aReopenStartsAtTheTop() async throws {
        _ = NSApplication.shared
        let palette = PaletteController(registry: ActionRegistry.standard(), sources: PaletteSources(), frecencyPersistence: nil)
        defer { palette.hide() }
        let model = palette.model
        let view = PaletteContentView(model: model)
        view.frame = NSRect(origin: .zero, size: PaletteLayout.windowSize)
        view.layoutSubtreeIfNeeded()

        model.reset(to: Self.page)
        await model.settle()
        view.render()
        #expect(Self.offset(view) == 0, "the first open sits \(Self.offset(view)) pt in")

        // The person scrolls the list, then closes the palette with the first row still selected.
        view.list.contentView.scroll(to: NSPoint(x: 0, y: 300))
        view.list.reflectScrolledClipView(view.list.contentView)
        #expect(Self.offset(view) > 0)

        model.reset(to: Self.page)
        await model.settle()
        view.render()
        #expect(model.selectedRowID == "r0")
        #expect(Self.offset(view) == 0, "the reopen sits \(Self.offset(view)) pt in")
    }

    /// The first result selected (by a key, or a header that came after the scroll) shows its header too.
    @Test func theFirstRowShowsItsHeader() throws {
        _ = NSApplication.shared
        let list = PaletteListView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        list.contentInsets = NSEdgeInsets(top: 63, left: 0, bottom: 8, right: 0)
        list.setSections(PaletteRowsKeptTests.sections("a", [20], titled: false))
        list.setSelection("a0.0")
        list.contentView.scroll(to: NSPoint(x: 0, y: 300))
        list.reflectScrolledClipView(list.contentView)
        list.scrollToSelection()
        // The header comes with the full list, after the first frame scrolled to its first row.
        list.setSections(PaletteRowsKeptTests.sections("a", [20]))
        #expect(list.contentView.bounds.minY == -63, "the list sits \(list.contentView.bounds.minY + 63) pt in")
    }
}
