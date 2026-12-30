import AppKit
@testable import CmuxNextFilesUI
import Testing

@MainActor
@Suite struct FileListViewFIFOCacheTests {
    @Test func formattedSizeRetainsRecentEntriesAcrossCapOverflow() {
        _ = NSApplication.shared
        let view = FileListView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))

        // Fill cache past its 512-entry cap: bounded FIFO should evict only the oldest entries.
        for byteCount: Int64 in 1...520 {
            _ = view.formattedSize(for: byteCount)
        }
        let afterFill = view.sizeFormatCount
        #expect(afterFill == 520)

        // Recent entries remain resident (no cache-cliff wipe).
        _ = view.formattedSize(for: 520)
        _ = view.formattedSize(for: 100)
        #expect(view.sizeFormatCount == afterFill)

        // Oldest entry (1) was evicted and must format again.
        _ = view.formattedSize(for: 1)
        #expect(view.sizeFormatCount == afterFill + 1)
    }
}
