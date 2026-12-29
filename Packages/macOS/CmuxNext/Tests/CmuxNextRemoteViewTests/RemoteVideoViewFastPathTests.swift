import AppKit
@testable import CmuxNextRemoteView
import Testing

/// Verifies ``RemoteVideoView`` guards redundant frame-pixel and remote-cursor updates cleanly.
@MainActor @Suite struct RemoteVideoViewFastPathTests {
    @Test func guardsDuplicateFrameSizeAndCursorUpdates() {
        let view = RemoteVideoView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        view.setFramePixels(CGSize(width: 1280, height: 720))
        view.layout()
        #expect(view.framePixels == CGSize(width: 1280, height: 720))

        // Duplicate frame pixel size does not re-dirty layout.
        view.needsLayout = false
        view.setFramePixels(CGSize(width: 1280, height: 720))
        #expect(!view.needsLayout)

        // Setting hidden cursor twice is a clean no-op.
        view.setRemoteCursor(nil, drawsOverlay: false)
        view.setRemoteCursor(nil, drawsOverlay: false)
        #expect(!view.drawsCursorOverlay)
    }
}
