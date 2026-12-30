import AppKit
@testable import CmuxNextRemoteView
import Testing

@MainActor
@Suite struct RemoteInputCaptureFastPathTests {
    @Test func markedTextLifecycleAndMetalBackingScaleGuard() {
        let capture = RemoteInputCaptureView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        #expect(!capture.hasMarkedText())
        #expect(capture.markedRange().location == NSNotFound)

        // Setting and unmarking IME text updates marked state cleanly.
        capture.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(capture.hasMarkedText())
        #expect(capture.markedRange() == NSRange(location: 0, length: 2))

        capture.unmarkText()
        #expect(!capture.hasMarkedText())
        // Repeated unmarkText / insertText without marked text stays clean.
        capture.unmarkText()
        capture.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!capture.hasMarkedText())

        if let presenter = MetalFramePresenter() {
            presenter.setBackingScale(2)
            #expect(presenter.layer.contentsScale == 2)
            presenter.setBackingScale(2)
            #expect(presenter.layer.contentsScale == 2)
            presenter.setBackingScale(1)
            #expect(presenter.layer.contentsScale == 1)
        }
    }
}
