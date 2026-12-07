import AppKit
import CmuxNextWakeups
import Foundation
import QuartzCore
import Testing

/// A screen frame scheduler does not ask the Window Server for the main screen on every client activation.
///
/// `NSScreen.main` is a synchronous Window Server round trip (`_NSApplicationWindowsAllowedOnSpace` ->
/// `SLSWindowServerClientSpaceCopyOwners`). `FrameScheduler.activate` read it on every activation while its link was
/// paused, which is every `FrameBatchQueue.enqueue` of an otherwise idle app: 57 of 3,133 main-thread samples and
/// 11 stalls of 51 to 526 ms in a 1,451-workspace NIGHTLY (84804ba3201f, 2026-12-06). These tests count the reads
/// through ``MainScreenDisplay``'s `read` seam; none of them times anything.
@MainActor @Suite(.timeLimit(.minutes(1))) struct MainScreenDisplayReadCountTests {
    @MainActor
    private final class Link: FrameLink {
        var isPaused = false
        private(set) var invalidated = false
        func invalidate() { invalidated = true }
    }

    @MainActor
    private final class World {
        /// The display of the key window's screen; nil: the app has no key window.
        var keyWindowDisplay: CGDirectDisplayID?
        /// What `NSScreen.main` answers.
        var mainScreen: CGDirectDisplayID? = 7
        var now: CFTimeInterval = 500
        private(set) var links: [Link] = []
        lazy var main = MainScreenDisplay(keyWindowDisplay: { [unowned self] in self.keyWindowDisplay },
                                          mediaTime: { [unowned self] in self.now }, read: { [unowned self] in self.mainScreen })
        lazy var scheduler = FrameScheduler.testing(mediaTime: { [unowned self] in self.now }, mainDisplay: main) { [unowned self] _ in
            let link = Link()
            self.links.append(link)
            return link
        }
        lazy var client = FrameClient(owner: "batch", on: scheduler) { _ in true }

        /// `count` activations of an idle scheduler, `step` seconds apart: what each `FrameBatchQueue.enqueue` of an
        /// idle app does (activate, one frame, idle again with the link paused and kept).
        func bursts(_ count: Int, step: CFTimeInterval = 1e-6) {
            for _ in 0..<count {
                client.activate()
                now += step
                scheduler.frameDidFire(timestamp: now, refreshInterval: 1.0 / 120)
                client.deactivate()
            }
        }
    }

    @Test(arguments: [200, 2_000])
    func withAKeyWindowNoActivationAsksTheWindowServer(activations: Int) {
        let world = World()
        world.keyWindowDisplay = 7
        world.bursts(activations)
        // Before: one `NSScreen.main` read per activation after the first (`activations - 1`).
        #expect(world.main.reads == 0, "\(activations) activations read NSScreen.main \(world.main.reads) times")
        #expect(world.links.count == 1, "the paused link is kept: \(world.links.count) links made")
    }

    @Test(arguments: [200, 2_000])
    func withNoKeyWindowActivationsAskOncePerAgeLimit(activations: Int) {
        let world = World()
        world.bursts(activations)
        #expect(world.main.reads == 1, "\(activations) activations inside the age limit read NSScreen.main \(world.main.reads) times")
        // One read per age limit however many activations fall in it: 3 more limits are 2 or 3 more reads (each
        // read comes with the first activation past the limit, so the third can fall just after the last one).
        world.bursts(activations, step: 3 * MainScreenDisplay.agelessLimit / Double(activations))
        #expect((2...3).contains(world.main.reads - 1), "3 age limits of activations: \(world.main.reads - 1) more reads")
        #expect(world.links.count == 1, "the main screen stayed: \(world.links.count) links made")
    }

    @Test func theLinkFollowsTheKeyWindowToAnotherDisplay() {
        let world = World()
        world.keyWindowDisplay = 7
        world.bursts(50)
        world.keyWindowDisplay = 9
        world.bursts(50)
        #expect(world.links.count == 2, "a link for the key window's new display: \(world.links.count)")
        #expect(world.links.first?.invalidated == true, "the old display's link is invalidated")
        #expect(world.main.reads == 0)
    }

    @Test func theLinkFollowsTheMainScreenOfABackgroundApp() {
        let world = World()
        world.bursts(50)
        // The person moves to another display in another app: nothing is posted here; the age limit finds it.
        world.mainScreen = 9
        world.bursts(50)
        #expect(world.links.count == 1, "inside the age limit the kept answer stands")
        world.now += MainScreenDisplay.agelessLimit
        world.bursts(50)
        #expect(world.links.count == 2, "a link for the new main display: \(world.links.count)")
        #expect(world.main.reads == 2)
    }

    @Test func noScreenIsKeptToo() {
        let world = World()
        world.mainScreen = nil
        for _ in 0..<100 { #expect(world.main.id == nil) }
        #expect(world.main.reads == 1, "a headless launch does not ask on every read: \(world.main.reads)")
    }
}
