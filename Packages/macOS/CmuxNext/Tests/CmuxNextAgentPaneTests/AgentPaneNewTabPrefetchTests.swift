import AppKit
import CmuxNextPages
import Testing
@testable import CmuxNextAgentPane

/// The split spare's lifecycle must restore the full pane whenever its context becomes stale.
@MainActor
struct AgentPaneNewTabPrefetchTests {
    private let full = CGSize(width: 1000, height: 800)
    private let split = CGSize(width: 500, height: 800)

    #if DEBUG
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }
    #endif

    @Test func cancellationWhileAdoptingDoesNotRenderTheNextSize() {
        #expect(AgentPaneNewTabPrefetch.step(index: 1, plan: [split, full], valid: false) == .restore)
    }

    @Test func generationOrAppearanceChangeRestoresTheParkedFullSize() {
        #expect(AgentPaneNewTabPrefetch.step(index: 0, plan: [split, full], valid: false) == .restore)
    }

    @Test func timeoutPathRestoresTheFullPaneAfterAStalledFrame() {
        #expect(AgentPaneNewTabPrefetch.step(index: 0, plan: [split, full], valid: true, timedOut: true) == .restore)
        #expect(AgentPaneNewTabPrefetch.step(index: 2, plan: [split, full], valid: true) == .finished)
        #expect(AgentPaneNewTabPrefetch.step(index: 0, plan: [split, full], valid: true) == .render(split))
    }

    #if DEBUG
    /// Prefetching split sizes on a secondary spare must never resize `parking` or the primary `Cmd-T` spare.
    @Test func prefetchOnSecondarySpareDoesNotResizePrimarySpare() throws {
        let file = try #require(AgentPageTestRoot.page)
        let primary = try #require(AgentPaneView(
            model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
            source: .bundled(file), pageHost: false, testRoot: true))
        let secondary = try #require(AgentPaneView(
            model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
            source: .bundled(file), pageHost: false, testRoot: true))
        defer { primary.close(); secondary.close() }

        let window = NSWindow(contentRect: NSRect(origin: .zero, size: full), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = NSView(frame: NSRect(origin: .zero, size: full))
        window.contentView = content

        let parking = PageOffscreenParking()
        content.addSubview(parking)
        parking.fit(to: full)
        for view in [primary, secondary] {
            view.frame = parking.bounds
            view.autoresizingMask = [.width, .height]
            parking.addSubview(view)
        }

        let prefetch = AgentPaneNewTabPrefetch()
        let frames = AgentPaneNewTabFrame()
        prefetch.start(
            view: secondary,
            parking: parking,
            covers: AgentPaneSpareCovers(),
            frames: frames,
            appearance: secondary.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]),
            generation: frames.generation,
            full: full,
            plan: [split, full],
            valid: { true },
            finished: {}
        )
        #expect(secondary.frame.size == split, "secondary spare should render at split size")
        #expect(primary.frame.size == full, "primary Cmd-T spare must never be resized by split prefetch")
        #expect(parking.bounds.size == full, "shared parking container must stay at full size")

        prefetch.cancel()
        #expect(secondary.frame.size == full, "cancel must restore secondary spare to full size")
        #expect(secondary.autoresizingMask == [.width, .height])
        #expect(primary.frame.size == full)

        // Handing out the prefetching secondary spare for a split cancels prefetch without bouncing its split frame back to full.
        prefetch.start(
            view: secondary,
            parking: parking,
            covers: AgentPaneSpareCovers(),
            frames: frames,
            appearance: secondary.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]),
            generation: frames.generation,
            full: full,
            plan: [split, full],
            valid: { true },
            finished: {}
        )
        #expect(secondary.frame.size == split)
        prefetch.cancel(excluding: secondary)
        #expect(secondary.frame.size == split, "handed-out split spare must keep its split frame without a split->full->split bounce")
        #expect(secondary.autoresizingMask == [.width, .height])
        #expect(primary.frame.size == full)
    }
    #endif
}
