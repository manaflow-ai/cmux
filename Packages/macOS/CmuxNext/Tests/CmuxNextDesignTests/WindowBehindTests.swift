import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
import CmuxNextTestSupport
import Testing

/// ``NSWindow/isBehindOtherWindows`` over a stand-in window list: it must hold only when nothing of the window shows,
/// since what reads it stops drawing.
@MainActor @Suite(.closesItsWindows) struct WindowBehindTests {
    let window: NSWindow
    let frame: CGRect

    init() {
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1100, height: 720), styleMask: [.borderless],
                          backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false // ARC owns it
        frame = BackdropVideoView.screenFrame(window.frame)
    }

    @Test func nothingInFrontOrAStripShowingIsNotBehind() {
        defer { window.closeAfterTest() }
        #expect(!window.isBehind([]))
        // The browser window that overlapped cmux when macOS called it covered: a strip on the right still showed.
        let browser = CGRect(x: frame.minX - 370, y: frame.minY - 10, width: 1280, height: 800)
        #expect(!window.isBehind([.init(bounds: browser)]))
    }

    @Test func aWindowOverAllOfItAtAnyLevelIs() {
        defer { window.closeAfterTest() }
        #expect(window.isBehind([.init(bounds: frame)]))
        #expect(window.isBehind([.init(bounds: frame.insetBy(dx: -20, dy: -20), layer: 3)]))
    }

    @Test func twoWindowsThatCoverItTogetherDo() {
        defer { window.closeAfterTest() }
        let (left, right) = frame.divided(atDistance: 500, from: .minXEdge)
        #expect(!window.isBehind([.init(bounds: left)]))
        #expect(window.isBehind([.init(bounds: left), .init(bounds: right)]))
    }

    @Test func seeThroughWindowsAndSystemChromeDoNot() {
        defer { window.closeAfterTest() }
        // A helper's own window stands in front of cmux at alpha 0; the Dock's covers the whole display, clear.
        #expect(!window.isBehind([.init(bounds: frame, alpha: 0), .init(bounds: frame, owner: "Dock", layer: 20)]))
    }
}
