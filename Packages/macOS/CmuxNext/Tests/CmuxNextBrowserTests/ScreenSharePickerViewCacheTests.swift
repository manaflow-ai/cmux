import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import Testing

@Suite("ScreenSharePickerView cache")
@MainActor
struct ScreenSharePickerViewCacheTests {
    @Test func skipsDuplicateBackingHeightUpdatesAndUpdatesOnShow() {
        let picker = ScreenSharePickerView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        var updates = 0
        picker.onUpdateHeight = { updates += 1 }

        let display = BrowserCaptureSource(id: "display:1", kind: .display, title: "Main", width: 1920, height: 1080, isMain: true)
        picker.show([display])
        #expect(updates == 1)

        picker.viewDidChangeBackingProperties()
        picker.viewDidChangeBackingProperties()
        #expect(updates == 1)

        let win = BrowserCaptureSource(id: "window:2", kind: .window, title: "Editor", width: 1200, height: 800)
        picker.show([display, win])
        #expect(updates == 2)
    }
}
