import AppKit
import CmuxNextDesign
@testable import CmuxNextMacScreen
import Testing

/// ``MacScreenButton`` caches key-hint space width across hover/color refreshes and skips
/// redundant symbol configuration rebuilds when point size is unchanged.
@MainActor @Suite struct MacScreenButtonRefreshCacheTests {
    @Test func cachesHintSpaceWidthAcrossRefreshes() {
        let button = MacScreenButton("Approve", role: .primary, hint: .return) {}
        var measured: [Int] = []
        button.measureSpaceWidth = { font in
            measured.append(Int(font.pointSize))
            return 4
        }

        // Multiple color/enable refreshes with the same caption font measure the space once.
        button.apply(MacScreenColors())
        button.apply(MacScreenColors())
        button.isEnabled = false
        button.isEnabled = false
        button.isEnabled = true
        #expect(measured.count == 1)
    }
}
