import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// In-tree hosting (fork API 39) of a page the fork refuses, without Chromium: a fake fork call and a run-loop turn the
/// test ends itself. A refused page retries once, then goes back to layer hosting (`fallBack`), so it never shows blank.
/// The retry used to wait for the next show of the page, which a host Chromium never shows again (a docked DevTools'
/// self-hosted view) never got: DevTools stayed blank in tree, never falling back (live step 0c505ae5 on a fleet host).
@MainActor
@Suite(.serialized, .inTreePagesHeld) struct CEFInTreeRefusalTests {
    /// Blocks waiting for the end of the run-loop turn.
    final class Turn {
        private var blocks: [@MainActor @Sendable () -> Void] = []
        var isEmpty: Bool { blocks.isEmpty }
        func add(_ block: @escaping @MainActor @Sendable () -> Void) { blocks.append(block) }
        func end() {
            let due = blocks
            blocks = []
            for block in due { block() }
        }
    }

    /// The fork side: refuses every request, or takes it from the `takeFrom`-th call on.
    final class FakeFork {
        var takeFrom = Int.max
        private(set) var requests = 0
        let page = NSView()
        var calls: CEFInTreeCalls {
            CEFInTreeCalls(setInTreeHosting: { [self] _, container in
                guard container != nil else { return nil }
                requests += 1
                return requests >= takeFrom ? page : nil
            }, contentView: { _ in nil })
        }
    }

    /// A shim at fork API 37 that has every symbol, the three in-tree ones too; every call answers 0 (a layer hosting
    /// request: refused).
    static func shimAtForkAPI37() throws -> CEFShimLibrary {
        let forkAPIVersion: @convention(c) () -> Int32 = { 37 }
        let nothing: @convention(c) () -> Int = { 0 }
        return try CEFShimLibrary.resolving { name in
            switch name {
            case "cmux_shim_fork_api_version": unsafeBitCast(forkAPIVersion, to: UnsafeMutableRawPointer.self)
            default: unsafeBitCast(nothing, to: UnsafeMutableRawPointer.self)
            }
        }
    }

    private func withInTreeOn(_ body: () throws -> Void) rethrows {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        try body()
    }

    @Test func aRefusedPageNoShowEverComesToFallsBackAfterTheNextTurn() {
        withInTreeOn {
            let turn = Turn()
            let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let hosting = CEFInTreeHosting(schedule: { turn.add($0) })
            hosting.view = host
            var fellBack = 0
            hosting.fallBack = { fellBack += 1 }
            let fork = FakeFork()

            #expect(hosting.pageWindowCreated(browser: 9, calls: fork.calls))
            turn.end()  // the creation stack returned: the first request, refused
            #expect(fork.requests == 1)
            #expect(fellBack == 0)
            // No show of this page ever comes (a docked DevTools' host). The next turn's retry, refused again, hands
            // the page back to layer hosting.
            turn.end()
            #expect(fork.requests == 2, "a refused page waited for a show that never comes")
            #expect(fellBack == 1, "a page refused twice did not go back to layer hosting: it shows blank")
            #expect(hosting.fellBack)
            #expect(!hosting.isInTree)
        }
    }

    @Test func aRefusedPageTakenOnTheRetryIsInTreeAndRetriesOnce() {
        withInTreeOn {
            let turn = Turn()
            let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let hosting = CEFInTreeHosting(schedule: { turn.add($0) })
            hosting.view = host
            var fellBack = 0
            hosting.fallBack = { fellBack += 1 }
            let fork = FakeFork()
            fork.takeFrom = 2

            #expect(hosting.pageWindowCreated(browser: 9, calls: fork.calls))
            turn.end()
            turn.end()
            #expect(hosting.isInTree)
            #expect(fellBack == 0)
            // A show after the page came into the tree asks nothing more.
            hosting.pageShown(browser: 9)
            turn.end()
            #expect(fork.requests == 2)
        }
    }

    @Test func aShowBeforeTheTurnEndsTakesTheOneRetry() {
        withInTreeOn {
            let turn = Turn()
            let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let hosting = CEFInTreeHosting(schedule: { turn.add($0) })
            hosting.view = host
            var fellBack = 0
            hosting.fallBack = { fellBack += 1 }
            let fork = FakeFork()

            #expect(hosting.pageWindowCreated(browser: 9, calls: fork.calls))
            turn.end()
            hosting.pageShown(browser: 9)  // the show retries first: refused again, back to layer hosting
            #expect(fork.requests == 2)
            #expect(fellBack == 1)
            turn.end()  // the turn's retry finds nothing armed
            #expect(fork.requests == 2, "the page asked a third time")
            #expect(fellBack == 1)
        }
    }

    /// A page Chromium makes itself (a docked DevTools, a window.open popup) stays on layer hosting: the fork attaches
    /// such a page in tree but it draws nothing (live step ff7bb179 on a fleet host, devtools.pixels 2 colours and
    /// popup.pixels blank in tree, 80 colours off). Its host never asks the fork.
    @Test func aPageNotAllowedInTreeNeverAsksTheFork() {
        withInTreeOn {
            let turn = Turn()
            let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let hosting = CEFInTreeHosting(schedule: { turn.add($0) })
            hosting.view = host
            hosting.isAllowed = false
            let fork = FakeFork()
            fork.takeFrom = 1

            #expect(!hosting.pageWindowCreated(browser: 9, calls: fork.calls), "a DevTools or popup page went in tree")
            turn.end()
            turn.end()
            #expect(fork.requests == 0)
            #expect(!hosting.isInTree)
        }
    }

    /// In-tree pages change nothing below fork API 39: with the switch off, or on with an engine at fork API 37 (it has
    /// the in-tree symbols, but its version says it cannot host in tree), a new page window over a host view goes to
    /// layer hosting with its fork, as it did before in-tree pages, and in-tree hosting takes no browser and makes no
    /// container.
    @Test(arguments: [true, false])
    func belowForkAPI39APageWindowGoesToLayerHostingWithItsFork(switchOn: Bool) throws {
        let shim = try Self.shimAtForkAPI37()
        #expect(shim.browserSetInTreeHosting != nil && shim.browserInTreeContentView != nil && shim.browserInTreeWidgetDrawing != nil,
                "SETUP: the stand-in engine lacks an in-tree symbol")
        InTreePages.shared.setForTesting(requested: switchOn, engine: CEFInTreeCalls.support(shim: shim, apiVersion: 37))
        defer { InTreePages.shared.setForTesting(requested: nil) }
        #expect(!InTreePages.shared.isActive, "SETUP: in-tree pages are active with a fork API 37 engine")
        let turn = Turn()
        let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        host.inTree.schedule = { turn.add($0) }
        host.layerHosting.schedule = { turn.add($0) }

        host.pageWindowCreated(browser: 9, shim: shim, apiVersion: 37)
        turn.end()  // the creation stack returned: layer hosting asks the fork

        #expect(host.layerHosting.browser == 9, "layer hosting did not get the page window")
        #expect(host.layerHosting.forkCalls == 1, "layer hosting got the page without its fork: nothing asked to host it")
        #expect(host.inTree.browser == nil, "in-tree hosting took the page window")
        #expect(!host.inTree.isInTree)
        #expect(host.inTree.container == nil, "in-tree hosting made a page container")
    }
}
