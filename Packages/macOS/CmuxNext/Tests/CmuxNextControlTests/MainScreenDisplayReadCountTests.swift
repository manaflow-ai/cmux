import AppKit
import CmuxNextWakeups
import Foundation
import QuartzCore
import Testing

/// A screen frame scheduler finds its display from what AppKit keeps in the app, and keeps its link while that
/// display stays.
///
/// `FrameScheduler.activate` read `NSScreen.main` on every activation while its link was paused, which is every
/// `FrameBatchQueue.enqueue` of an otherwise idle app. With two displays that read is a synchronous Window Server
/// round trip (`_NSApplicationWindowsAllowedOnSpace` -> `SLSWindowServerClientSpaceCopyOwners`): 57 of 3,133
/// main-thread samples and 11 stalls of 51 to 526 ms in a 1,451-workspace NIGHTLY (84804ba3201f, 2026-12-06).
/// ``MainScreenDisplay`` has no seam that asks the Window Server: these tests count what it does ask (the key
/// window's display, the connected displays) and the links made; none of them times anything.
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
        /// The connected displays, the primary first.
        var displays: [CGDirectDisplayID] = [1, 7, 9]
        var now: CFTimeInterval = 500
        private(set) var keyWindowAsks = 0
        private(set) var displayListAsks = 0
        /// RED BRANCH ONLY: reads of `NSScreen.main` (the base's behavior, behind a seam).
        private(set) var mainScreenAsks = 0
        private(set) var links: [Link] = []
        lazy var main = MainScreenDisplay(
            keyWindowDisplay: { [unowned self] in
                self.keyWindowAsks += 1
                return self.keyWindowDisplay
            },
            displays: { [unowned self] in
                self.displayListAsks += 1
                return self.displays
            },
            mainScreen: { [unowned self] in
                self.mainScreenAsks += 1
                return self.keyWindowDisplay ?? self.displays.first
            })
        lazy var scheduler = FrameScheduler.testing(mediaTime: { [unowned self] in self.now }, mainDisplay: main) { [unowned self] _ in
            let link = Link()
            self.links.append(link)
            return link
        }
        lazy var client = FrameClient(owner: "batch", on: scheduler) { _ in true }

        /// `count` activations of an idle scheduler: what each `FrameBatchQueue.enqueue` of an idle app does
        /// (activate, one frame, idle again with the link paused and kept).
        func bursts(_ count: Int) {
            for _ in 0..<count {
                client.activate()
                now += 1.0 / 120
                scheduler.frameDidFire(timestamp: now, refreshInterval: 1.0 / 120)
                client.deactivate()
            }
        }
    }

    @Test(arguments: [200, 2_000])
    func withAKeyWindowAnActivationReadsOnlyThatWindowsDisplay(activations: Int) {
        let world = World()
        world.keyWindowDisplay = 7
        world.bursts(activations)
        // One read of the key window's display per activation (a value kept on the window), and nothing else:
        // before, each activation after the first read `NSScreen.main`.
        #expect(world.mainScreenAsks == 0, "\(activations) activations read NSScreen.main \(world.mainScreenAsks) times")
        #expect(world.keyWindowAsks == activations, "\(world.keyWindowAsks) reads of the key window's display")
        #expect(world.displayListAsks == 0, "the display list is not read while a window is key: \(world.displayListAsks)")
        #expect(world.links.count == 1, "the paused link is kept: \(world.links.count) links made")
    }

    @Test(arguments: [200, 2_000])
    func inTheBackgroundTheLinkStaysOnTheDisplayOfTheLastKeyWindow(activations: Int) {
        let world = World()
        world.keyWindowDisplay = 9
        world.bursts(10)
        // The app goes to the background: no key window. The link stays where the app's window is.
        world.keyWindowDisplay = nil
        world.bursts(activations)
        #expect(world.main.id == 9)
        #expect(world.links.count == 1, "no link is made while the display stays: \(world.links.count)")
        #expect(world.displayListAsks == activations + 1, "one read of the display list per activation: \(world.displayListAsks)")
    }

    @Test func theLinkFollowsTheKeyWindowToAnotherDisplay() {
        let world = World()
        world.keyWindowDisplay = 7
        world.bursts(50)
        world.keyWindowDisplay = 9
        world.bursts(50)
        #expect(world.links.count == 2, "a link for the key window's new display: \(world.links.count)")
        #expect(world.links.first?.invalidated == true, "the old display's link is invalidated")
    }

    @Test func aDisconnectedDisplayIsLeftForTheFirstScreen() {
        let world = World()
        world.keyWindowDisplay = 9
        world.bursts(5)
        world.keyWindowDisplay = nil
        world.displays = [1, 7]
        world.bursts(5)
        #expect(world.main.id == 1, "the last key window's display is gone: the first screen")
        #expect(world.links.count == 2)
        #expect(world.links.first?.invalidated == true)
    }

    @Test func beforeAnyKeyWindowTheDisplayIsTheFirstScreen() {
        let world = World()
        #expect(world.main.id == 1)
        world.displays = []
        #expect(world.main.id == nil, "a headless launch has no display")
    }
}
