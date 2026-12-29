import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor
struct RemoteVideoViewCacheTests {
    @Test func skipsRedundantLayoutCursorAndBackgroundTransactions() {
        let view = RemoteVideoView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        view.setFramePixels(CGSize(width: 1280, height: 720))

        view.layout()
        #expect(view.layoutApplyCount == 1)
        #expect(view.cursorApplyCount == 1)

        view.layout()
        #expect(view.layoutApplyCount == 1)
        #expect(view.cursorApplyCount == 1)

        let bgA = NSColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 1)
        let bgB = NSColor(srgbRed: 0.95, green: 0.95, blue: 0.97, alpha: 1)
        view.setBackground(bgA)
        #expect(view.backgroundApplyCount == 1)
        view.setBackground(bgA)
        #expect(view.backgroundApplyCount == 1)
        view.setBackground(bgB)
        #expect(view.backgroundApplyCount == 2)

        let cursorA = RemoteCursorState(position: CGPoint(x: 100, y: 100), visible: true)
        let cursorB = RemoteCursorState(position: CGPoint(x: 240, y: 160), visible: true)
        view.setRemoteCursor(cursorA, drawsOverlay: true)
        #expect(view.cursorApplyCount == 2)

        view.setRemoteCursor(cursorA, drawsOverlay: true)
        #expect(view.cursorApplyCount == 2)

        view.setRemoteCursor(cursorB, drawsOverlay: true)
        #expect(view.cursorApplyCount == 3)

        view.setFramePixels(CGSize(width: 1920, height: 1080))
        view.layout()
        #expect(view.layoutApplyCount == 2)
    }
}
