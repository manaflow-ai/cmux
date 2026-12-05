import AppKit
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane

/// A saved transcript stays until the live page reports its drawn frame, then goes in that turn,
/// with no fade in either engine: a fade draws the chat again over itself, OLD text crossing the
/// already-drawn NEW page (Chromium's child window ignores its native parent's alpha, so there for
/// the whole fade). This checks the real paint/reveal callbacks, not pixels.
@MainActor @Suite(.serialized, .closesItsWindows)
struct AgentPaneSavedCoverRevealTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private final class SavedCoverHost: NSView, AgentPaneSavedCoverHost {
        var launchImageView: NSView?
        var launchImageMayClear: (() -> Bool)?
        var onLaunchImageCleared: (() -> Void)?
        var clears = 0

        func clearLaunchImage(ifShowing image: NSView) {
            guard launchImageView === image else { return }
            launchImageView = nil
            clears += 1
            let cleared = onLaunchImageCleared
            onLaunchImageCleared = nil
            cleared?()
        }

        func raiseLaunchImage(ifShowing image: NSView) {}
    }

    private func waitUntil(_ limit: Duration, _ done: () -> Bool) async throws {
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: limit)
        while !done(), clock.now < end { try await Task.sleep(for: .milliseconds(10)) }
    }

    private func pane(chromium: Bool) async throws -> (AgentPaneView, NSWindow, NSView) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file),
                                              pageHost: chromium, testRoot: true, chromium: hosting))
        if chromium {
            let page = try #require(view.page)
            await page.chromiumStart?.value
            #expect(view.pageDrawsOverCovers)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: window.contentLayoutRect)
        window.contentView = host
        view.frame = host.bounds
        let saved = NSTextField(labelWithString: "OLD saved transcript")
        saved.frame = host.bounds
        host.addSubview(saved)
        host.addSubview(view)
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        // AgentTabContent.drawLastPage hides this cover while its saved transcript is underneath.
        view.showsLoadingState = false
        view.loadingView.whenRevealed { [weak saved] in saved?.removeFromSuperview() }
        return (view, window, saved)
    }

    private func revealed(_ view: AgentPaneView) async -> Bool {
        let (stream, continuation) = AsyncStream<Bool>.makeStream()
        view.loadingView.whenRevealed {
            continuation.yield(true)
            continuation.finish()
        }
        for await revealed in stream {
            if revealed { return true }
        }
        return false
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aSavedTranscriptStaysUntilItsPageReportsPaintThenHandsOff(chromium: Bool) async throws {
        let (view, window, saved) = try await pane(chromium: chromium)
        defer { view.page?.close(); window.close() }
        var reveals = 0
        view.loadingView.whenRevealed { reveals += 1 }
        #expect(!view.model.hasPainted)
        #expect(saved.superview != nil)
        #expect(reveals == 0, "the saved transcript must not disappear before the page's paint report")

        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))

        #expect(view.model.hasPainted)
        // Either engine: the saved transcript already shows the chat where it belongs, so a fade
        // would draw it again over itself (Chromium's child window ignores its parent's alpha).
        #expect(view.pageContent.alphaValue == 1)
        #expect(view.loadingView.leftFading == false, "the page faded in over a saved transcript of itself")
        #expect(saved.superview == nil, "the saved transcript remained beneath the live page's frame")
        #expect(reveals == 1, "the cover handoff must complete on the paint-report turn")
        #expect(await revealed(view))
        #expect(view.pageContent.alphaValue == 1)
        #expect(saved.superview == nil)
        #expect(reveals == 1)
        // A duplicate paint acknowledgement cannot start another reveal.
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))
        #expect(reveals == 1)
    }

    @Test(.timeLimit(.minutes(1))) func theWatchdogStillUsesItsExistingRevealWithoutAPageReport() async throws {
        let (view, window, saved) = try await pane(chromium: true)
        defer { view.page?.close(); window.close() }
        #expect(saved.superview != nil)
        // This is the existing loading watchdog's path, not evidence that a new frame drew.
        view.model.markPainted()
        #expect(view.loadingView.leftFading == true, "do not accelerate an unpainted watchdog reveal")
        #expect(await revealed(view))
        #expect(saved.superview == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func savedCoverDeadlineWaitsForPaintAndLeavesAReplacementAlone(replaced: Bool) async throws {
        let (view, window, saved) = try await pane(chromium: true)
        defer { view.page?.close(); window.close() }
        let host = SavedCoverHost()
        host.launchImageView = saved
        view.holdSavedCover(in: host, rebuilt: false, limit: .seconds(3))
        #expect(host.launchImageMayClear?() == false)
        #expect(host.clears == 0)
        let replacement = NSView()
        if replaced { host.launchImageView = replacement }

        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))
        // The cover goes once the window shows the page in place, not at the paint report (cmux#68720).
        try await waitUntil(.seconds(10)) { host.launchImageMayClear?() == true }

        #expect(host.launchImageMayClear?() == true)
        #expect(host.clears == (replaced ? 0 : 1))
        #expect(replaced ? host.launchImageView === replacement : host.launchImageView == nil)
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))
        #expect(host.clears == (replaced ? 0 : 1), "duplicate paint callbacks must not clear twice")
    }
}
