import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor @Suite struct WindowControlsAvoidanceCacheTests {
    private final class MockAvoidingView: NSView, WindowControlsAvoiding {
        var updates = 0
        func updateWindowControlsAvoidance() { updates += 1 }
    }

    @Test func windowControlsMaxXComputesOverlapWithoutMisses() {
        let rect = CGRect(x: 0, y: 760, width: 400, height: 40)
        let shown = CGRect(x: 0, y: 760, width: 400, height: 40)
        let lights = CGRect(x: 12, y: 772, width: 54, height: 16)
        let accessory = CGRect(x: 78, y: 766, width: 84, height: 28)

        #expect(WindowTitlebar.windowControlsMaxX(over: rect, shown: shown, lights: nil, accessory: nil) == nil)
        #expect(WindowTitlebar.windowControlsMaxX(over: rect, shown: shown, lights: lights, accessory: nil) == lights.maxX)
        #expect(WindowTitlebar.windowControlsMaxX(over: rect, shown: shown, lights: nil, accessory: accessory) == accessory.maxX)
        #expect(WindowTitlebar.windowControlsMaxX(over: rect, shown: shown, lights: lights, accessory: accessory) == accessory.maxX)

        // When shown clips away the overlapping region, returns nil.
        let clippedShown = CGRect(x: 200, y: 760, width: 200, height: 40)
        #expect(WindowTitlebar.windowControlsMaxX(over: rect, shown: clippedShown, lights: lights, accessory: accessory) == nil)

        // Disjoint rect and shown returns nil.
        let disjointShown = CGRect(x: 0, y: 0, width: 100, height: 100)
        #expect(WindowTitlebar.windowControlsMaxX(over: rect, shown: disjointShown, lights: lights, accessory: accessory) == nil)
    }

    @Test func avoidersBatchesSkipsHiddenAndPrunesDetachedViews() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.close() }
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        window.contentView = content

        let visibleView = MockAvoidingView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        let hiddenView = MockAvoidingView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        hiddenView.isHidden = true
        let detachedView = MockAvoidingView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        content.addSubview(visibleView)
        content.addSubview(hiddenView)

        let avoiders = WindowControlsAvoiders()
        avoiders.update(in: window) // empty fast-path

        avoiders.add(visibleView)
        avoiders.add(hiddenView)
        avoiders.add(detachedView)
        #expect(avoiders.count == 3)

        avoiders.batching(in: window) {
            avoiders.update(in: window)
            avoiders.update(in: window)
            #expect(visibleView.updates == 0)
        }
        #expect(visibleView.updates == 1)
        #expect(hiddenView.updates == 0)
        #expect(detachedView.updates == 0)
        #expect(avoiders.count == 2)
    }
}
