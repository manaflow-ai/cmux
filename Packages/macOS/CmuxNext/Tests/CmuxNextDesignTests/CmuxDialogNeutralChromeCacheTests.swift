import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite struct CmuxDialogNeutralChromeCacheTests {
    @Test func headerCloseButtonsShareCloseSymbolImage() {
        _ = NSApplication.shared
        let first = CmuxDialogHeaderCloseButton(target: nil, action: #selector(NSObject.description))
        let second = CmuxDialogHeaderCloseButton(target: nil, action: #selector(NSObject.description))
        #expect(first.image != nil)
        #expect(first.image === second.image)
    }
}
