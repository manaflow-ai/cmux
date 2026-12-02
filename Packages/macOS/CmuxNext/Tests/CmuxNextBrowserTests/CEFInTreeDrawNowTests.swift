import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Testing

/// Page catch-up lever 1 (fork API 40, `cmux_browser_in_tree_draw_now`): when a resize step gives an in-tree page its
/// new size, the step asks the page's compositor for its frame at that size right then, instead of leaving it to the
/// next BeginFrame, which waits behind the rest of the step and the steps after it. On the other Mac a window-edge
/// drag's page frame came 46 ms after its pane at p50 and 169 ms at p95, against a divider drag's much smaller lag (the
/// user on try3: "pages catch up much more slowly on a window resize than on a pane resize").
///
/// The call never waits: the fork declines (0) while a frame is unacked, as with the GPU process stopped, and the step
/// goes on; nothing retries it or waits for a frame. An engine below fork API 40 has no call, and a step goes on as
/// before.
@MainActor
@Suite(.serialized, .closesItsWindows) struct CEFInTreeDrawNowTests {
    final class Fork {
        /// What each draw-now call saw: the browser, the page container's size then, and its place among the fork
        /// calls.
        private(set) var draws: [(browser: Int32, containerSize: CGSize, order: Int, mainThread: Bool)] = []
        private(set) var fenceOrders: [Int] = []
        private var order = 0
        var drawResult: Int32 = 1
        let page = NSView()
        weak var container: NSView?

        /// - Parameters:
        ///   - fence: The engine has the resize fence (on only with `CMUX_CEF_RESIZE_FENCE=1`).
        ///   - drawNow: The engine has the draw-now call (fork API 40); nil below it.
        func calls(fence: Bool, drawNow: Bool = true) -> CEFInTreeCalls {
            CEFInTreeCalls(setInTreeHosting: { [self] _, container in
                               self.container = container
                               return container == nil ? nil : page
                           },
                           contentView: { [self] _ in page },
                           resizeFence: fence ? { [self] _, _, _, done in
                               order += 1
                               fenceOrders.append(order)
                               done(true)
                               return true
                           } : nil,
                           drawNow: drawNow ? { [self] browser in
                               order += 1
                               draws.append((browser, container?.frame.size ?? .zero, order, Thread.isMainThread))
                               return drawResult
                           } : nil)
        }
    }

    let fork = Fork()

    func withInTreeOn(_ body: () throws -> Void) rethrows {
        InTreePages.shared.setForTesting(requested: true, engine: .supported)
        defer { InTreePages.shared.setForTesting(requested: nil) }
        try body()
    }

    /// A borderless window off screen with a host view whose own in-tree hosting holds a page (browser 6).
    func makeHost(drawNow: Bool = true) -> (CEFHostView, NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView?.addSubview(host)
        host.inTree.pageWindowCreated(browser: 6, calls: fork.calls(fence: false, drawNow: drawNow))
        CFRunLoopRunInMode(.defaultMode, 0.01, false)  // the request runs at the end of the turn
        #expect(host.inTree.isInTree)
        return (host, window)
    }

    /// The host's resize (a window step or a divider step) asks for the page's frame in the same call, after the page's
    /// view took the new size: the frame it starts is at the size the step gave.
    @Test func aResizeStepAsksForThePagesFrameAfterTheNewSizeWentOut() {
        withInTreeOn {
            let (host, window) = makeHost()
            defer { window.close() }
            host.setFrameSize(NSSize(width: 361.5, height: 250))
            #expect(fork.draws.count == 1, "the step left the page's frame to its next BeginFrame (no draw-now call)")
            #expect(fork.draws.first?.browser == 6)
            let first = String(describing: fork.draws.first)
            #expect(fork.draws.first?.containerSize == CGSize(width: 361, height: 250),
                    "the draw-now call came before the page's view took the step's size: \(first)")
            // Out of #expect: its expansion of a rethrows call with a key path argument does not compile.
            let onMain = fork.draws.allSatisfy(\.mainThread)
            #expect(onMain, "a draw-now call ran off the main thread")
        }
    }

    /// With the GPU process stopped the fork declines every call after the first (a frame unacked): each step still
    /// asks once, in its own call, and nothing retries, schedules or waits for the frame.
    @Test func aDeclinedDrawNowIsNeitherRetriedNorWaitedFor() {
        withInTreeOn {
            let (host, window) = makeHost()
            defer { window.close() }
            fork.drawResult = 0
            for width in [380.0, 360, 340] {
                host.setFrameSize(NSSize(width: width, height: 300))
            }
            #expect(fork.draws.count == 3, "each resize step asks once: \(fork.draws.count) calls for 3 steps")
            CFRunLoopRunInMode(.defaultMode, 0.05, false)
            #expect(fork.draws.count == 3,
                    "a declined draw-now was asked again after its step: \(fork.draws.count) calls")
        }
    }

    /// A host view in a borderless window off screen whose in-tree hosting (browser 7) has the given engine calls.
    func makeHosting(_ calls: CEFInTreeCalls) -> (CEFInTreeHosting, NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 400, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        let host = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView?.addSubview(host)
        let hosting = CEFInTreeHosting(schedule: { $0() }, resizeFences: CEFResizeFences(makePort: { _ in
            var name = mach_port_t(MACH_PORT_NULL)
            guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &name) == KERN_SUCCESS,
                  mach_port_insert_right(mach_task_self_, name, name, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND))
                  == KERN_SUCCESS else { return nil }
            return name
        }))
        hosting.view = host
        #expect(hosting.pageWindowCreated(browser: 7, calls: calls))
        return (hosting, window)
    }

    /// A page that joins its window's resize fence joins it before its frame starts, so the frame the call starts is
    /// the one the fence waits for (the fence is set on the page's first frame at the new size).
    @Test func thePageJoinsTheResizeFenceBeforeItsFrameStarts() {
        withInTreeOn {
            let (hosting, window) = makeHosting(fork.calls(fence: true))
            defer { window.close() }
            hosting.pageViewResized()
            #expect(fork.fenceOrders.count == 1)
            #expect(fork.draws.count == 1, "the resized page's frame was left to its next BeginFrame")
            let orders = fork.draws.map(\.order)
            #expect(fork.draws.first.map { $0.order > (fork.fenceOrders.first ?? .max) } == true,
                    "the frame started before the page joined the fence: fence \(fork.fenceOrders), draws \(orders)")
        }
    }

    /// The fence is off by default (no `CMUX_CEF_RESIZE_FENCE=1`: the engine's fence call is nil): the step still asks
    /// for the page's frame at its new size.
    @Test func withTheFenceOffAResizeStepStillAsksForThePagesFrame() {
        withInTreeOn {
            let (hosting, window) = makeHosting(fork.calls(fence: false))
            defer { window.close() }
            hosting.pageViewResized()
            #expect(fork.fenceOrders.isEmpty)
            #expect(fork.draws.map(\.browser) == [7], "with no fence the step left the page's frame to its next BeginFrame")
        }
    }

    /// Below fork API 40 the engine has no draw-now call (``CEFInTreeCalls/drawNow`` is nil): a resize step goes on as
    /// before, the fence join included, and nothing asks for a frame.
    @Test func anEngineWithoutDrawNowResizesAsBefore() {
        withInTreeOn {
            let (hosting, window) = makeHosting(fork.calls(fence: true, drawNow: false))
            defer { window.close() }
            hosting.pageViewResized()
            hosting.pageViewResized()
            #expect(fork.fenceOrders.count == 2, "a resize step without draw-now no longer joined the fence")
            #expect(fork.draws.isEmpty)
        }
        withInTreeOn {
            let (host, window) = makeHost(drawNow: false)
            defer { window.close() }
            host.setFrameSize(NSSize(width: 361.5, height: 250))
            #expect(fork.draws.isEmpty)
            #expect(host.inTree.isInTree)
        }
    }

    /// The fork API the draw-now call needs, and the one the in-tree calls need below it.
    @Test func drawNowNeedsForkAPI40() {
        #expect(CEFInTreeCalls.drawNowForkAPI == 40)
        #expect(CEFInTreeCalls.forkAPI < CEFInTreeCalls.drawNowForkAPI)
    }
}
