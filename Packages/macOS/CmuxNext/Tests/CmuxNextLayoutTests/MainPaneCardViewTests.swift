import AppKit
@testable import CmuxNextLayout
import Testing

@MainActor
@Suite(.closesItsWindows) struct MainPaneCardViewTests {
    @Test func mainPaneCardSkipsUnchangedFrameAndCornerCallbacks() {
        let card = MainPaneCardView(frame: NSRect(x: 10, y: 20, width: 300, height: 200))
        var frameCalls = 0
        var clipCalls = 0
        card.onFrameChange = { frameCalls += 1 }
        card.onClipChange = { clipCalls += 1 }

        // Setting the exact same origin/size does not fire onFrameChange.
        card.setFrameOrigin(NSPoint(x: 10, y: 20))
        card.setFrameSize(NSSize(width: 300, height: 200))
        #expect(frameCalls == 0)

        card.setFrameOrigin(NSPoint(x: 12, y: 20))
        card.setFrameSize(NSSize(width: 320, height: 200))
        #expect(frameCalls == 2)

        // Setting cornerRadius from 0 -> 12 toggles masksToBounds once and fires onClipChange once.
        #expect(card.setCornerRadius(12))
        #expect(card.layer?.cornerRadius == 12)
        #expect(card.layer?.masksToBounds == true)
        #expect(clipCalls == 1)

        // Repeating the same cornerRadius or clipsSlidingDock is a no-op.
        #expect(!card.setCornerRadius(12))
        card.clipsSlidingDock = false
        #expect(clipCalls == 1)

        // Back to 0 clears masksToBounds and fires onClipChange once.
        #expect(card.setCornerRadius(0))
        #expect(card.layer?.masksToBounds == false)
        #expect(clipCalls == 2)
    }
}
