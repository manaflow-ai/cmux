import AppKit
@testable import CmuxNextLayout
import Testing

@MainActor @Suite struct OverlayPlaneClipCacheTests {
    @Test func cachesClipMaskPathAcrossIdenticalSyncFramePassesAndInvalidatesOnResizeOrCornerChange() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        root.wantsLayer = true
        window.contentView = root

        let clippedHost = NSView(frame: NSRect(x: 20, y: 20, width: 200, height: 160))
        clippedHost.wantsLayer = true
        clippedHost.layer?.masksToBounds = true
        clippedHost.layer?.cornerRadius = 12
        root.addSubview(clippedHost)

        let home = NSView(frame: clippedHost.bounds)
        clippedHost.addSubview(home)

        let overlayContainer = NSView(frame: root.bounds)
        root.addSubview(overlayContainer)

        let plane = OverlayPlane(home: home)
        var clipApplies = 0
        plane.onApplyClip = { clipApplies += 1 }
        overlayContainer.addSubview(plane)

        plane.syncFrame()
        #expect(clipApplies == 1)

        // Identical syncFrame hits cache and avoids rebuilding CGPath.
        plane.syncFrame()
        #expect(clipApplies == 1)

        // Changing ancestor corner radius invalidates clip cache once.
        clippedHost.layer?.cornerRadius = 18
        plane.syncFrame()
        #expect(clipApplies == 2)
        plane.syncFrame()
        #expect(clipApplies == 2)

        // Moving home back to no clip clears mask and resets cache.
        clippedHost.layer?.masksToBounds = false
        plane.syncFrame()
        #expect(plane.layer?.mask == nil)
        clippedHost.layer?.masksToBounds = true
        plane.syncFrame()
        #expect(clipApplies == 3)
    }
}
