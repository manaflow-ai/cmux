import AppKit
@testable import CmuxNextFileGrid
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct FileGridCellCacheTests {
    private struct StubGenerator: ThumbnailGenerating {
        func thumbnail(for url: URL, side: CGFloat, scale: CGFloat) async -> CGImage? { nil }
        func duration(for url: URL) async -> TimeInterval? { nil }
    }

    private func makeItem(_ name: String) -> FileGridItem {
        FileGridItem(url: URL(fileURLWithPath: "/tmp/\(name)"), kind: .image, size: 1024,
                     modified: Date(timeIntervalSince1970: 1_700_000_000), sourceID: "src")
    }

    @Test func viewDidLayoutCachesBadgeMeasurementAndGeometry() {
        let cell = FileGridCell()
        _ = cell.view
        cell.view.frame = NSRect(x: 0, y: 0, width: 160, height: 180)
        var badgeMeasures = 0
        var layoutApplies = 0
        cell.measureBadgeSize = { field in
            badgeMeasures += 1
            return field.intrinsicContentSize
        }
        cell.onLayoutApply = { layoutApplies += 1 }

        let cache = ThumbnailCache(generator: StubGenerator())
        let icons = NSCache<NSString, NSImage>()
        let appearance = FileGridAppearance(text: .red, selection: .blue, tileFill: .green, cornerRadius: 12)
        cell.configure(makeItem("photo.png"), appearance: appearance, cache: cache, icons: icons, scale: 2)

        cell.viewDidLayout()
        #expect(badgeMeasures == 1)
        #expect(layoutApplies == 1)

        // Repeat layout at identical bounds and appearance skips measurement and frame/corner writes.
        cell.viewDidLayout()
        #expect(badgeMeasures == 1)
        #expect(layoutApplies == 1)

        // External layer drift invalidates the fast path.
        cell.view.layer?.cornerRadius = 0
        cell.viewDidLayout()
        #expect(layoutApplies == 2)
        #expect(cell.view.layer?.cornerRadius == 12)

        // Bounds resize invalidates layout while keeping cached badge measurement.
        cell.view.frame = NSRect(x: 0, y: 0, width: 200, height: 220)
        cell.viewDidLayout()
        #expect(badgeMeasures == 1)
        #expect(layoutApplies == 3)
    }

    @Test func configureAndSelectionSkipRedundantWritesAndInvalidateOnChange() {
        let cell = FileGridCell()
        _ = cell.view
        cell.view.frame = NSRect(x: 0, y: 0, width: 160, height: 180)
        var styleApplies = 0
        var selectionApplies = 0
        cell.onStyleApply = { styleApplies += 1 }
        cell.onSelectionApply = { selectionApplies += 1 }

        let cache = ThumbnailCache(generator: StubGenerator())
        let icons = NSCache<NSString, NSImage>()
        let item = makeItem("shot.png")
        let light = FileGridAppearance(text: .black, selection: .systemBlue, tileFill: .lightGray, cornerRadius: 10)
        let dark = FileGridAppearance(text: .white, selection: .systemPurple, tileFill: .darkGray, cornerRadius: 10)

        cell.configure(item, appearance: light, cache: cache, icons: icons, scale: 2)
        cell.viewDidLayout()
        #expect(styleApplies == 1)
        #expect(selectionApplies == 1)

        // Repeat configure with identical item and appearance skips style/selection writes.
        cell.configure(item, appearance: light, cache: cache, icons: icons, scale: 2)
        #expect(styleApplies == 1)
        #expect(selectionApplies == 1)

        // Theme color change refreshes style and selection.
        cell.isSelected = true
        #expect(selectionApplies == 2)
        cell.configure(item, appearance: dark, cache: cache, icons: icons, scale: 2)
        #expect(styleApplies == 2)
        #expect(selectionApplies == 3)

        // External selection background drift re-applies cleanly.
        cell.view.layer?.backgroundColor = nil
        cell.configure(item, appearance: dark, cache: cache, icons: icons, scale: 2)
        #expect(selectionApplies == 4)
        #expect(cell.view.layer?.backgroundColor == dark.selection.cgColor)

        // prepareForReuse clears caches so re-configuring applies fresh state.
        cell.prepareForReuse()
        cell.configure(item, appearance: dark, cache: cache, icons: icons, scale: 2)
        #expect(styleApplies == 3)
        #expect(selectionApplies == 5)
    }
}
