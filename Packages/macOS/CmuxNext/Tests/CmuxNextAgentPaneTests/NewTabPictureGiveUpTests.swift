#if DEBUG
import AppKit
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A New Tab page that never draws, over the picture of a New Tab page that works (a cold Cmd-T whose page stands over
/// its picture: ``AgentPaneView/standOverPicture()``). The give-up of its first frame (``AgentPaneView/armPaintGiveUp()``,
/// about 8 s in sight) kept the cover and waited for a document paint that never came, and the picture stayed with it:
/// a composer and chips that took clicks and keys for nothing, with no end (2026-12-04 review). At the give-up the
/// picture goes and the pane shows the loading state.
@Suite(.serialized, .closesItsWindows, .timeLimit(.minutes(1)))
@MainActor
struct NewTabPictureGiveUpTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// Resumes the wait once: at the clear, or at the failure deadline.
    @MainActor private final class Once {
        var gone: CheckedContinuation<Bool, Never>?
        func finish(_ value: Bool) {
            gone?.resume(returning: value)
            gone = nil
        }
    }

    /// A New Tab page whose composer never reports (its report waits for the composer, a stalled font or script keeps
    /// it from coming), long before its give-up: its picture goes at ``AgentPaneView/newTabPictureLimit`` and the pane
    /// shows the loading state.
    @Test func aNewTabPictureOverAPageThatNeverReportsGoesAtItsLimit() async throws {
        let (view, window, page) = try Self.unpaintedPane()
        defer {
            page.close()
            window.close()
        }
        view.loadingView.paintCheckInterval = .seconds(600) // no give-up in this row
        view.standOverPicture()
        let once = Once()
        let start = ContinuousClock.now
        let cleared = await withCheckedContinuation { (gone: CheckedContinuation<Bool, Never>) in
            once.gone = gone
            _ = view.clearPictureWhenShown(limit: .seconds(30)) { once.finish(true) }
            Task { @MainActor in
                try? await Task.sleep(for: AgentPaneView.newTabPictureLimit + .seconds(3)) // test-wait: the failure deadline only
                once.finish(false)
            }
        }
        let waited = ContinuousClock.now - start
        #expect(cleared, "the New Tab picture stayed over a page that never reported its composer")
        #expect(waited >= AgentPaneView.newTabPictureLimit, "the picture went after \(waited), before its limit")
        #expect(view.showsLoadingState, "the picture went and the pane shows neither the loading state nor a page")
    }

    /// A pane in a window with a New Tab page whose document never loads, its loading state up.
    private static func unpaintedPane() throws -> (AgentPaneView, NSWindow, PageWebView) {
        _ = NSApplication.shared
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
                                              source: .bundled(URL(filePath: "/dev/null/none.html")), pageHost: true, testRoot: true, chromium: nil))
        let page = try #require(view.page)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 480, height: 360)
        window.contentView = view
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        if !view.loadingView.awaitsGiveUp { view.beginLoadingState() }
        try #require(view.loadingView.awaitsGiveUp, "setup: the unpainted page arms no give-up")
        return (view, window, page)
    }

    @Test func aPageThatGivesUpOnItsFirstFrameTakesThePictureUnderItAway() async throws {
        _ = NSApplication.shared
        // A document that never loads (no file there) never draws: the give-up keeps the cover.
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
                                              source: .bundled(URL(filePath: "/dev/null/none.html")), pageHost: true, testRoot: true, chromium: nil))
        let page = try #require(view.page)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 360), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            page.close()
            window.close()
        }
        view.frame = NSRect(x: 0, y: 0, width: 480, height: 360)
        window.contentView = view
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        if !view.loadingView.awaitsGiveUp { view.beginLoadingState() }
        try #require(view.loadingView.awaitsGiveUp, "setup: the unpainted page arms no give-up")
        view.standOverPicture() // what the app does for a New Tab page with its picture under it
        view.loadingView.paintCheckInterval = .milliseconds(40)
        // The picture's clear, as the pane registers it; a failure deadline of 5 s (the give-up comes after 2 checks, 80 ms).
        let once = Once()
        let cleared = await withCheckedContinuation { (gone: CheckedContinuation<Bool, Never>) in
            once.gone = gone
            _ = view.clearPictureWhenShown(limit: .seconds(30)) { once.finish(true) }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5)) // test-wait: the failure deadline only
                once.finish(false)
            }
        }
        #expect(cleared, "the page gave up on its first frame and the picture of a working New Tab page stayed over it")
        #expect(!view.model.hasPainted, "setup: the page painted")
        #expect(view.showsLoadingState, "the picture went and the pane shows neither the loading state nor a page")
    }
}
#endif
