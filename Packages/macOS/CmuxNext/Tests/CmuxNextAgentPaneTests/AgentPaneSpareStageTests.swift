import AppKit
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane
@testable import CmuxNextPages

/// The New Tab spare staged in its pane's content host for Cmd-T (tabs-keep-speed, cmux#71602) waits as it does in
/// the parking view: far outside the host, out of accessibility, parked away to its pacer and liveness; handed out,
/// it is an ordinary page again, and unstaged it is back in the parking view.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPaneSpareStageTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private static let size = NSRect(x: 0, y: 0, width: 800, height: 600)

    /// A painted spare in a parking view of a window whose content view also holds `host`, a pane's content host.
    private func spare() async throws -> (AgentPaneView, PageOffscreenParking, NSView, NSWindow) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let hosting = FakeChromiumHosting()
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file),
                                              pageHost: true, chromium: hosting))
        await view.page?.chromiumStart?.value
        let window = NSWindow(contentRect: Self.size, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: Self.size), host = NSView(frame: Self.size), parking = PageOffscreenParking()
        window.contentView = content
        content.addSubview(host)
        content.addSubview(parking, positioned: .below, relativeTo: nil)
        parking.frame = PageOffscreenParking.frame(in: content.bounds, size: Self.size.size)
        view.frame = parking.bounds
        parking.addSubview(view)
        view.model.markPainted()
        return (view, parking, host, window)
    }

    @Test func offStagesNothing() async throws {
        let (view, parking, host, window) = try await spare()
        defer { view.page?.close(); window.close() }
        let stage = AgentPaneSpareStage()
        stage.stage(view, in: host, when: true)
        #expect(view.superview === parking && !stage.holds(view))
    }

    @Test func aStagedSpareWaitsOutOfSightAndComesBack() async throws {
        let (view, parking, host, window) = try await spare()
        defer { view.page?.close(); window.close() }
        let stage = AgentPaneSpareStage()
        stage.isOn = true
        stage.stage(view, in: host, when: false)
        #expect(view.superview === parking, "a spare not ready yet staged")
        stage.stage(view, in: host, when: true)
        #expect(view.superview === host && stage.holds(view, in: host))
        #expect(!view.frame.intersects(host.bounds), "a staged spare is inside its pane's bounds")
        #expect(view.frame.size == Self.size.size)
        #expect(view.isAccessibilityHidden() && view.isStagedAway)
        #expect(AgentPaneFramePacer.parkedAway(view) && !view.showsInAPane)

        stage.recall(unless: host, still: true, into: parking)
        #expect(stage.holds(view, in: host), "a spare still prepared for its pane was recalled")
        stage.recall(unless: host, still: false, into: parking)
        #expect(view.superview === parking && !stage.holds(view))
        #expect(!view.isAccessibilityHidden() && !view.isStagedAway && view.frame == parking.bounds)
    }

    @Test func aHandedOutSpareIsAnOrdinaryPage() async throws {
        let (view, parking, host, window) = try await spare()
        defer { view.page?.close(); window.close() }
        view.identifier = NSUserInterfaceItemIdentifier("own")
        let stage = AgentPaneSpareStage()
        stage.isOn = true
        stage.stage(view, in: host, when: true)
        stage.handOut(view)
        #expect(view.superview === host && !stage.holds(view))
        #expect(view.identifier?.rawValue == "own" && !view.isAccessibilityHidden())
        view.frame = host.bounds
        #expect(!AgentPaneFramePacer.parkedAway(view) && view.showsInAPane)
        stage.unstage(into: parking)
        #expect(view.superview === host, "unstaging moved a page a tab holds")
    }

    @Test func aClosingPaneGivesItsStagedSpareBackAtOnce() async throws {
        let (view, parking, host, window) = try await spare()
        defer { view.page?.close(); window.close() }
        let other = NSView(frame: Self.size)
        window.contentView?.addSubview(other)
        let stage = AgentPaneSpareStage()
        stage.isOn = true
        stage.stage(view, in: host, when: true)
        stage.release(other)
        #expect(stage.holds(view, in: host), "another pane's close took the spare")
        stage.release(host)
        #expect(view.superview === parking && !stage.holds(view))
        #expect(!view.isAccessibilityHidden() && !view.isStagedAway && view.frame == parking.bounds)
        host.removeFromSuperview()
        #expect(view.window === window, "the spare left the window with its closed pane")
    }
}
