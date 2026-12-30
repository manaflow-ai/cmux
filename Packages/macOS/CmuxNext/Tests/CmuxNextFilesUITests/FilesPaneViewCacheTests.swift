import AppKit
import CmuxNextDesign
import CmuxNextFiles
@testable import CmuxNextFilesUI
import Foundation
import Testing

@MainActor
struct FilesPaneViewCacheTests {
    @Test func cachesSidebarReloadAndAvailableByteFormattingAcrossRenders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("FilesPaneCache-\(UUID().uuidString)")
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("FilesPaneCacheOther-\(UUID().uuidString)")
        let suiteName = "FilesPaneViewCacheTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = FileBrowserModel(folder: root)
        let sidebar = SidebarModel(home: root, defaults: defaults, volumes: { [] })
        let pane = FilesPaneView(model: model, sidebar: sidebar, icons: FileIconProvider(), home: root) { _ in }
        defer { pane.stop() }

        pane.renderForTesting()
        let baseline = pane.sidebarReloadCount
        #expect(baseline >= 1)

        // Repeated render with unchanged favorites, locations, home, and folder hits cache.
        pane.renderForTesting()
        pane.renderForTesting()
        #expect(pane.sidebarReloadCount == baseline)

        // Adding a favorite invalidates the sidebar cache.
        sidebar.addFavorite(other, at: 0)
        pane.renderForTesting()
        #expect(pane.sidebarReloadCount == baseline + 1)

        // Hiding and showing the sidebar re-populates cleanly.
        sidebar.isVisible = false
        pane.renderForTesting()
        sidebar.isVisible = true
        pane.renderForTesting()
        #expect(pane.sidebarReloadCount == baseline + 2)

        // Changing Text Size (Typography.userScale) invalidates the sidebar cache once.
        let previousChromeFont = DesignSettings.shared.overrides[.chromeFontSize]
        defer { DesignSettings.shared.setOverride(.chromeFontSize, previousChromeFont) }
        DesignSettings.shared.setOverride(.chromeFontSize, (previousChromeFont ?? 13) + 3)
        pane.renderForTesting()
        #expect(pane.sidebarReloadCount == baseline + 3)
        pane.renderForTesting()
        #expect(pane.sidebarReloadCount == baseline + 3)

        // ByteCountFormatter output is cached for repeated identical byte counts.
        let firstText = pane.formattedAvailableBytesForTesting(1_048_576)
        let secondText = pane.formattedAvailableBytesForTesting(1_048_576)
        #expect(firstText == secondText)
        #expect(pane.byteFormatCount == 1)

        _ = pane.formattedAvailableBytesForTesting(2_097_152)
        #expect(pane.byteFormatCount == 2)
    }
}
