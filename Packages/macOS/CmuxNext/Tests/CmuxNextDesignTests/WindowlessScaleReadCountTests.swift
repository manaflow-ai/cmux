import AppKit
import CmuxNextDesign
import Testing

/// A view in no window gets its scale from what AppKit keeps in the app, never from `NSScreen.main`.
///
/// `window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor` was read by labels, glyphs, toolbars and pane
/// overlays while they were measured before they had a window, and by every emoji tab icon. With two displays each
/// `NSScreen.main` is a synchronous Window Server round trip (`_NSApplicationWindowsAllowedOnSpace`): 31
/// main-thread samples in a launch-time sample of a 1,451-workspace session (NIGHTLY 84804ba3201f, 2026-12-06).
/// ``WindowlessScale`` has no seam that asks the Window Server: these tests count what it does ask.
@MainActor @Suite(.timeLimit(.minutes(1))) struct WindowlessScaleReadCountTests {
    @MainActor
    private final class World {
        /// The scale of the key window's screen; nil: the app has no key window.
        var keyWindowScale: CGFloat?
        /// The scale of the first screen; nil: no screen.
        var firstScreenScale: CGFloat? = 1
        private(set) var keyWindowAsks = 0
        private(set) var firstScreenAsks = 0
        /// RED BRANCH ONLY: reads of `NSScreen.main` (the base's behavior, behind a seam).
        private(set) var mainScreenAsks = 0
        lazy var scale = WindowlessScale(
            keyWindowScale: { [unowned self] in
                self.keyWindowAsks += 1
                return self.keyWindowScale
            },
            firstScreenScale: { [unowned self] in
                self.firstScreenAsks += 1
                return self.firstScreenScale
            },
            mainScreenScale: { [unowned self] in
                self.mainScreenAsks += 1
                return self.keyWindowScale ?? self.firstScreenScale
            })
    }

    /// `views` views measured before they have a window: a session's rows, labels and tab icons.
    @Test(arguments: [200, 2_000])
    func viewsWithNoWindowReadTheKeyWindowsScreen(views: Int) {
        let world = World()
        world.keyWindowScale = 2
        for _ in 0..<views { #expect(world.scale.value == 2) }
        // One read of a value kept on the key window per view, and nothing else: before, one `NSScreen.main` each.
        #expect(world.mainScreenAsks == 0, "\(views) views with no window read NSScreen.main \(world.mainScreenAsks) times")
        #expect(world.keyWindowAsks == views, "\(world.keyWindowAsks) reads of the key window's screen for \(views) views")
        #expect(world.firstScreenAsks == 0, "the first screen is not read while a window is key: \(world.firstScreenAsks)")
    }

    @Test(arguments: [200, 2_000])
    func withNoKeyWindowTheFirstScreenAnswers(views: Int) {
        let world = World()
        for _ in 0..<views { #expect(world.scale.value == 1) }
        #expect(world.firstScreenAsks == views, "\(world.firstScreenAsks) reads of the first screen for \(views) views")
    }

    @Test func theKeyWindowsScreenWinsOverTheFirstScreen() {
        let world = World()
        world.keyWindowScale = 2
        world.firstScreenScale = 1
        #expect(world.scale.value == 2, "a new view is most likely shown where the key window is")
    }

    @Test func noScreenLeavesTheCallersDefault() {
        let world = World()
        world.firstScreenScale = nil
        #expect(world.scale.value == nil, "a headless launch: the caller's `?? 2` stands")
    }
}
