import CmuxNextDesign
import CmuxNextPalette
import CmuxNextSidebar
@testable import CmuxNextSidebarActions
import Testing

/// The Create a Space page's Background row opens Set Space Background (Lucas 2026-12-08, after the palette's Set
/// Space Theme step): Same as App, None and Desktop Wallpaper first, then every bundled picture under its collection,
/// the space's own pick checked and selected, and a pick reports the value `appearance.background` takes (nil for
/// Same as App).
@MainActor @Suite struct SpaceComposerBackgroundStepTests {
    private func rows(current: String?, choose: @escaping @MainActor (String?) -> Void = { _ in }) -> (PalettePageSpec, [PaletteItem]) {
        let page = SpaceComposerBackgroundStep.page(catalog: BackdropCatalog.bundled, current: current, choose: choose, preview: { _ in })
        return (page, page.providers.first?.immediateItems ?? [])
    }

    @Test func theStepListsTheChoicesUnderTheirSections() throws {
        let (page, items) = rows(current: nil)
        #expect(page.title == SpaceComposerView.setBackgroundTitle)
        #expect(page.placeholder == SpaceComposerView.chooseBackgroundTitle)
        #expect(items.prefix(3).map(\.id) == ["option:inherit", "option:none", "option:\(BackdropSelection.desktopID)"])
        #expect(items.count == 3 + BackdropCatalog.bundled.count)
        let art = try #require(BackdropCatalog.bundled.first)
        let row = try #require(items.first { $0.id == "option:\(art.id)" })
        #expect(row.section.title == art.pickerCollection?.title)
        #expect(row.imageFillsTile)
    }

    @Test func noOwnBackgroundChecksSameAsApp() {
        let (page, items) = rows(current: nil)
        #expect(items.first?.accessory == "\u{2713}")
        #expect(page.emptyQuerySelectionID == "option:inherit")
        #expect(SpaceComposerBackgroundStep.title(nil) == nil)
    }

    @Test func theSpacesOwnPickIsChecked() throws {
        let art = try #require(BackdropCatalog.bundled.first)
        let (page, items) = rows(current: art.id)
        #expect(items.filter { $0.accessory == "\u{2713}" }.map(\.id) == ["option:\(art.id)"])
        #expect(page.emptyQuerySelectionID == "option:\(art.id)")
        #expect(SpaceComposerBackgroundStep.title(art.id) == art.title)
        #expect(SpaceComposerBackgroundStep.title("none") == SpaceComposerView.backgroundNoneTitle)
    }

    @Test func aPickReportsItsValue() throws {
        var picked: [String?] = []
        let (_, items) = rows(current: nil) { picked.append($0) }
        for id in ["option:none", "option:inherit"] {
            let item = try #require(items.first { $0.id == id })
            guard case .perform(let run) = item.primary.effect else { Issue.record("\(id) does not run"); continue }
            run()
        }
        #expect(picked == ["none", nil])
    }
}
