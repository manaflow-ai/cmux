import AppKit
@testable import CmuxNextMacScreen
import Testing

@MainActor @Suite struct MacScreenTabViewCacheTests {
    @Test func skipsDetachingAlreadyMountedContentAndReparentsWhenContentChanges() {
        _ = NSApplication.shared
        let tabView = MacScreenTabView()
        tabView.frame = NSRect(x: 0, y: 0, width: 640, height: 480)

        final class TrackingContentView: NSView {
            var superviewMoveCount = 0
            override func viewDidMoveToSuperview() {
                super.viewDidMoveToSuperview()
                superviewMoveCount += 1
            }
        }

        let contentA = TrackingContentView(frame: .zero)
        tabView.fill(with: contentA, focus: { contentA })
        #expect(tabView.reparentCount == 1)
        let movesAfterMount = contentA.superviewMoveCount

        // Refilling with the same already-mounted view skips removeFromSuperview/addSubview churn.
        tabView.fill(with: contentA, focus: { contentA })
        tabView.fill(with: contentA, focus: { contentA })
        #expect(tabView.reparentCount == 1)
        #expect(contentA.superviewMoveCount == movesAfterMount)
        #expect(contentA.frame == tabView.bounds)

        // Swapping to a new view detaches the old one and mounts the new one.
        let contentB = TrackingContentView(frame: .zero)
        tabView.fill(with: contentB, focus: { contentB })
        #expect(tabView.reparentCount == 2)
        #expect(contentA.superview == nil)
        #expect(contentB.superview === tabView)
    }
}
