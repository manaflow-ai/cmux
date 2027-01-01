import AppKit
import CmuxNextDesign
import CmuxNextFiles
@testable import CmuxNextFilesUI
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct FileIconItemCacheTests {
    @Test func refreshTypographySkipsRedundantFontWritesAndInvalidatesOnScaleOrDrift() {
        let design = DesignSettings.shared
        let previous = design.overrides[.chromeFontSize]
        defer { design.setOverride(.chromeFontSize, previous) }
        design.setOverride(.chromeFontSize, nil)

        let item = FileIconItem()
        _ = item.view
        var typographyApplies = 0
        item.onApplyTypography = { typographyApplies += 1 }

        // Already applied in loadView; repeat refresh is a cache hit.
        item.refreshTypography()
        #expect(typographyApplies == 0)

        // Changing userScale invalidates the cache.
        design.setOverride(.chromeFontSize, Metrics.tokens.bodySize + 2)
        item.refreshTypography()
        #expect(typographyApplies == 1)
        item.refreshTypography()
        #expect(typographyApplies == 1)

        // External font mutation invalidates the cache.
        item.textField?.font = .systemFont(ofSize: 20)
        item.refreshTypography()
        #expect(typographyApplies == 2)
    }

    @Test func showAndSelectionSkipRedundantWorkAndResetOnReuse() {
        let item = FileIconItem()
        _ = item.view
        var showApplies = 0
        var selectionApplies = 0
        item.onShowApply = { showApplies += 1 }
        item.onSelectionApply = { selectionApplies += 1 }

        let icons = FileIconProvider()
        let folder = FileEntry(name: "Docs", in: URL(fileURLWithPath: "/tmp"), kind: .folder)
        let hiddenFolder = FileEntry(name: ".hidden", in: URL(fileURLWithPath: "/tmp"), kind: .folder)

        item.show(folder, size: 64, icons: icons)
        #expect(showApplies == 1)

        // Repeat show with identical entry, size, and provider is a cache hit.
        item.show(folder, size: 64, icons: icons)
        #expect(showApplies == 1)

        // Different size or different entry invalidates the cache.
        item.show(folder, size: 96, icons: icons)
        #expect(showApplies == 2)
        item.show(hiddenFolder, size: 96, icons: icons)
        #expect(showApplies == 3)
        #expect(item.view.alphaValue == 0.55)

        // External alpha drift invalidates the cache.
        item.view.alphaValue = 1
        item.show(hiddenFolder, size: 96, icons: icons)
        #expect(showApplies == 4)
        #expect(item.view.alphaValue == 0.55)

        // Selection skips duplicate writes and recovers from external layer drift.
        item.isSelected = true
        #expect(selectionApplies == 1)
        item.isSelected = true
        #expect(selectionApplies == 1)
        item.view.layer?.backgroundColor = nil
        item.isSelected = true
        #expect(selectionApplies == 2)
        item.isSelected = false
        #expect(selectionApplies == 3)

        // prepareForReuse invalidates the shown cache.
        item.prepareForReuse()
        item.show(hiddenFolder, size: 96, icons: icons)
        #expect(showApplies == 5)
    }
}
