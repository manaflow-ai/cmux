import AppKit
@testable import CmuxNextRemoteView
import CmuxNextTestSupport
import Testing

@MainActor
@Suite(.closesItsWindows) struct RemoteInputWindowFocusTests {
    // Do not order a real window front or depend on application activation.
    private final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    @Test func detachedCaptureCannotActivateInput() {
        let capture = RemoteInputCaptureView(frame: .zero)
        capture.controlMode = true
        #expect(capture.becomeFirstResponder())
        #expect(!capture.controller.isActive)
    }

    @Test func viewOnlyCaptureStaysInactive() {
        let capture = RemoteInputCaptureView(frame: .zero)
        #expect(capture.becomeFirstResponder())
        #expect(!capture.controller.isActive)
    }

    @Test func changingWindowsReleasesInputBeforeReacquiringFocus() throws {
        let bounds = NSRect(x: 0, y: 0, width: 320, height: 240)
        let first = KeyWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: true)
        defer { first.closeAfterTest() }
        let second = KeyWindow(contentRect: bounds, styleMask: [.titled], backing: .buffered, defer: true)
        defer { second.closeAfterTest() }
        let firstHost = NSView(frame: bounds)
        let secondHost = NSView(frame: bounds)
        first.contentView = firstHost
        second.contentView = secondHost
        let capture = RemoteInputCaptureView(frame: bounds)
        firstHost.addSubview(capture)
        capture.controlMode = true
        try #require(first.makeFirstResponder(capture))
        try #require(capture.controller.isActive)

        // Exercise the lifecycle boundary before the destination window can grant focus.
        capture.viewWillMove(toWindow: second)
        #expect(!capture.controller.isActive)
        capture.removeFromSuperview()
        secondHost.addSubview(capture)
        #expect(capture.controller.isActive == (second.firstResponder === capture))

        try #require(second.makeFirstResponder(capture))
        #expect(capture.controller.isActive)
        capture.removeFromSuperview()
        #expect(!capture.controller.isActive)
    }
}
