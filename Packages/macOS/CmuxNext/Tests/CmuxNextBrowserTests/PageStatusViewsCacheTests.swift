import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import Testing

@MainActor
struct PageStatusViewsCacheTests {
    @Test func cachesStatusViewUpdatesAcrossRepeatedRendersAndInvalidatesOnChange() {
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let content = NSView(frame: parent.bounds)
        parent.addSubview(content)

        let status = PageStatusViews()
        status.install(in: parent, over: content) { nil }

        let error = BrowserLoadError(domain: "NSURLErrorDomain", code: -1009, message: "Offline")
        let failed = BrowserTabState(phase: .failed(error))
        status.render(failed)
        #expect(status.errorShowCount == 1)
        #expect(status.errorViewIfMade?.isHidden == false)

        // Repeat render with identical error hits cache.
        status.render(failed)
        #expect(status.errorShowCount == 1)

        // External hide forces re-show on next render.
        status.errorViewIfMade?.isHidden = true
        status.render(failed)
        #expect(status.errorShowCount == 2)
        #expect(status.errorViewIfMade?.isHidden == false)

        // Distinct error invalidates cache.
        let otherError = BrowserLoadError(domain: "NSURLErrorDomain", code: -1001, message: "Timed out")
        status.render(BrowserTabState(phase: .failed(otherError)))
        #expect(status.errorShowCount == 3)

        // Process exit renders once across repeated ticks.
        let exit = BrowserProcessExit(reason: .crashed, code: 11)
        let crashed = BrowserTabState(processExit: exit, isUnresponsive: true)
        status.render(crashed)
        #expect(status.goneShowCount == 1)
        #expect(status.unresponsiveToggleCount == 1)

        status.render(crashed)
        #expect(status.goneShowCount == 1)
        #expect(status.unresponsiveToggleCount == 1)

        // Clearing exit and unresponsive hides views once.
        status.render(BrowserTabState(phase: .finished))
        #expect(status.goneViewIfMade?.isHidden == true)
        #expect(status.unresponsiveViewIfMade?.isHidden == true)
        #expect(status.unresponsiveToggleCount == 2)

        status.render(BrowserTabState(phase: .finished))
        #expect(status.unresponsiveToggleCount == 2)
    }
}
