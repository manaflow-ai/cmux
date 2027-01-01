import AppKit
import CmuxNextDesign
import CmuxNextFiles
@testable import CmuxNextFilesUI
import Testing

@MainActor @Suite(.serialized) struct FileInfoWindowCacheTests {
    private static func sampleFolderInfo(locked: Bool = false, permissions: Int = 0o755) -> FileInfo {
        FileInfo(
            url: URL(fileURLWithPath: "/nonexistent/cmux-pr76/Projects"),
            kind: "Folder",
            size: nil,
            allocatedSize: nil,
            created: Date(timeIntervalSince1970: 1_700_000_000),
            modified: Date(timeIntervalSince1970: 1_700_100_000),
            lastOpened: nil,
            permissions: permissions,
            owner: "tester",
            isLocked: locked,
            isExtensionHidden: false,
            fileKind: .folder
        )
    }

    @Test func updatesFolderSizeInPlaceWithoutRebuildingGridAndInvalidatesOnInfoOrFontScaleChange() throws {
        let previousFontSize = DesignSettings.shared.overrides[.chromeFontSize]
        defer { DesignSettings.shared.setOverride(.chromeFontSize, previousFontSize) }

        let url = URL(fileURLWithPath: "/nonexistent/cmux-pr76/Projects")
        let window = FileInfoWindow(url: url, icon: NSImage(size: NSSize(width: 16, height: 16)), onClose: {})
        defer { window.windowWillClose(Notification(name: NSWindow.willCloseNotification)) }

        let info = Self.sampleFolderInfo()
        window.fill(info, folderSize: nil)
        #expect(window.gridRebuildCount == 1)
        #expect(window.sizeUpdateCount == 0)
        let kindField = try #require(window.infoGrid.cell(atColumnIndex: 1, rowIndex: 0).contentView as? NSTextField)
        let sizeField = try #require(window.infoGrid.cell(atColumnIndex: 1, rowIndex: 1).contentView as? NSTextField)
        #expect(sizeField.stringValue == FilesStrings.infoCalculating)

        // Identical repeat is a complete no-op.
        window.fill(info, folderSize: nil)
        #expect(window.gridRebuildCount == 1)
        #expect(window.sizeUpdateCount == 0)

        // Async folderSize arrival updates only the size field in place without rebuilding the grid.
        let computed = FolderSize(bytes: 4096, allocated: 4096, items: 12)
        window.fill(info, folderSize: computed)
        #expect(window.gridRebuildCount == 1)
        #expect(window.sizeUpdateCount == 1)
        #expect(window.infoGrid.cell(atColumnIndex: 1, rowIndex: 0).contentView === kindField)
        #expect(window.infoGrid.cell(atColumnIndex: 1, rowIndex: 1).contentView === sizeField)
        #expect(sizeField.stringValue != FilesStrings.infoCalculating)

        // Identical folderSize repeat is a no-op.
        window.fill(info, folderSize: computed)
        #expect(window.gridRebuildCount == 1)
        #expect(window.sizeUpdateCount == 1)

        // nil -> value -> nil transition updates back in place cleanly.
        window.fill(info, folderSize: nil)
        #expect(window.gridRebuildCount == 1)
        #expect(window.sizeUpdateCount == 2)
        #expect(sizeField.stringValue == FilesStrings.infoCalculating)

        // Changing FileInfo invalidates and rebuilds the grid.
        let lockedInfo = Self.sampleFolderInfo(locked: true, permissions: 0o700)
        window.fill(lockedInfo, folderSize: nil)
        #expect(window.gridRebuildCount == 2)

        // Changing Typography.userScale invalidates and rebuilds the grid.
        DesignSettings.shared.setOverride(.chromeFontSize, previousFontSize == 18 ? 14 : 18)
        window.fill(lockedInfo, folderSize: nil)
        #expect(window.gridRebuildCount == 3)
    }

    @Test func permissionTextMatchesExpectedPOSIXFormat() {
        #expect(FileInfoWindow.permissionText(0o755) == "rwxr-xr-x (755)")
        #expect(FileInfoWindow.permissionText(0o644) == "rw-r--r-- (644)")
        #expect(FileInfoWindow.permissionText(0) == "--------- (0)")
    }
}
