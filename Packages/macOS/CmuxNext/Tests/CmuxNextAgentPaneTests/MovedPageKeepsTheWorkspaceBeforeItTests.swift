#if DEBUG
import AppKit
import CmuxNextDesign
import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A film of 2026-12-09, a held New Workspace key: the content area showed nothing for 85 and then 30 frames in a row.
/// A workspace built on its key sends its New Tab page out of the window until its frame at the pane's size, and the
/// window's hold on the workspace before it ended at the pane's layout, in the turn it began: the pane showed its bare
/// ground until that frame. The hold lasts until the page is in its pane.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct MovedPageKeepsTheWorkspaceBeforeItTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// A Chromium page that painted, parked at 800 x 600 out of any window, laid out there as a Chromium page.
    private func paintedParkedPage() async throws -> AgentPaneView {
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file), pageHost: true, testRoot: true,
                                              chromium: hosting))
        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.layoutSubtreeIfNeeded()
        let deadline = Date().addingTimeInterval(5)
        while !view.debugShowsChromium, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(view.debugShowsChromium)
        view.layoutSubtreeIfNeeded()
        view.model.markPainted()
        return view
    }

    /// A pane that can draw a picture under its page, as the app's pane does.
    private final class Pane: NSView, AgentPaneMoveCoverHost {
        var launchImageView: NSView?
        var launchImageInvokesResizeCallback = true
        var onLaunchImageCleared: (() -> Void)?
        func showLaunchImage(_ image: NSImage, at _: CGRect?, limit _: Duration) {
            let cover = NSImageView(frame: bounds)
            cover.image = image
            addSubview(cover)
            launchImageView = cover
        }

        func clearLaunchImage(ifShowing image: NSView) {
            guard launchImageView === image else { return }
            image.removeFromSuperview()
            launchImageView = nil
            onLaunchImageCleared?()
        }
    }

    /// A window whose content view stands for a workspace's view, with one pane that fills it.
    private func workspace(_ size: NSSize) throws -> (window: NSWindow, root: NSView, pane: Pane) {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSView(frame: NSRect(origin: .zero, size: size))
        let root = try #require(window.contentView)
        let pane = Pane(frame: root.bounds)
        root.addSubview(pane)
        return (window, root, pane)
    }

    @Test func theWorkspaceBeforeStaysUntilAPageSentOutForItsFrameIsInItsPane() async throws {
        let view = try await paintedParkedPage()
        // As a workspace built on its key does for its New Tab page.
        view.placeMovedChromiumPage(requiringFrame: true)
        let (window, root, pane) = try workspace(NSSize(width: 800, height: 600))
        defer { window.close() }
        pane.addSubview(view)
        view.frame = pane.bounds
        #expect(view.needsRevealRedraw, "a painted page that its next layout sends out of the window counts as in its pane")
        #expect(WorkspaceFirstFrame(of: root).hasChildMismatchOrPendingReveal(targetSize: root.bounds.size),
                "a workspace whose page is out of its pane shows at once, at the size it was built for")

        var ready = 0
        var awayWhenReady: Bool?
        WorkspaceFirstFrame(of: root).whenReady {
            ready += 1
            awayWhenReady = view.holdsPageAway
        }
        view.layoutSubtreeIfNeeded()
        #expect(view.holdsPageAway, "the page that must draw a frame here showed in its first layout")
        #expect(ready == 0, "the window's hold ended in the layout that sent the page out: an empty pane")

        let deadline = Date().addingTimeInterval(5)
        while ready == 0, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(ready == 1)
        #expect(awayWhenReady == false, "the workspace showed while its page was outside the window: an empty pane")
        #expect(!view.needsRevealRedraw)
    }

    @Test func aPageThatLandsInItsLayoutKeepsTheSwapInTheKeysTurn() async throws {
        let view = try await paintedParkedPage()
        view.placeMovedChromiumPage()
        let (window, root, pane) = try workspace(NSSize(width: 800, height: 600))
        defer { window.close() }
        pane.addSubview(view)
        view.frame = pane.bounds

        var ready = 0
        WorkspaceFirstFrame(of: root).whenReady { ready += 1 }
        view.layoutSubtreeIfNeeded()
        #expect(!view.holdsPageAway)
        #expect(ready == 1, "a page that shows in the layout it lands in kept the workspace before it past that layout")
        #expect(!view.needsRevealRedraw)
    }

    @Test func aPageWithItsPictureUnderThePaneKeepsNoWorkspace() async throws {
        let view = try await paintedParkedPage()
        view.placeMovedChromiumPage(requiringFrame: true)
        let size = NSSize(width: 800, height: 600)
        let (window, _, pane) = try workspace(size)
        defer { window.close() }
        pane.addSubview(view)
        view.frame = pane.bounds
        #expect(view.needsRevealRedraw)
        pane.showLaunchImage(NSImage(size: size), at: nil, limit: .seconds(3))
        #expect(!view.needsRevealRedraw, "a pane that draws its page's picture kept the workspace before it")
    }
}
#endif
