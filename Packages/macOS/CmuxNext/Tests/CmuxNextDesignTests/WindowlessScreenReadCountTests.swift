import AppKit
import CmuxNextDesign
import Testing

/// A recurring read of the app's screen with no window to ask goes to the key window's screen, never to
/// `NSScreen.main`.
///
/// Three such reads recur while the app runs: the display rate of an agent pane in no window (each time its page
/// asks for frame pacing), the rate of a paint hold whose view has no window screen, and the desktop wallpaper
/// watch's main screen (every 5 s while a window shows the desktop, and on each space or display change). With two
/// displays `NSScreen.main` is a synchronous Window Server round trip on the main thread (cmux#76382).
/// ``WindowlessScreen`` has no seam that asks the Window Server: these tests count what it does ask.
@MainActor @Suite(.timeLimit(.minutes(1))) struct WindowlessScreenReadCountTests {
    @MainActor
    private final class World {
        /// The display rate of the key window's screen; nil: the app has no key window.
        var keyWindowRate: Int?
        /// The display rate of the first screen; nil: no screen.
        var firstScreenRate: Int? = 60
        private(set) var keyWindowAsks = 0
        private(set) var firstScreenAsks = 0
        /// RED BRANCH ONLY: reads of `NSScreen.main` (the base's behavior, behind a seam).
        private(set) var mainScreenAsks = 0
        lazy var rate = WindowlessScreen<Int>(
            keyWindowValue: { [unowned self] in
                self.keyWindowAsks += 1
                return self.keyWindowRate
            },
            firstScreenValue: { [unowned self] in
                self.firstScreenAsks += 1
                return self.firstScreenRate
            },
            mainScreenValue: { [unowned self] in
                self.mainScreenAsks += 1
                return self.keyWindowRate ?? self.firstScreenRate
            })
    }

    /// `asks` frame-pacing requests of panes in no window: one per hidden agent chat's page.
    @Test(arguments: [200, 2_000])
    func readsWithNoWindowGoToTheKeyWindowsScreen(asks: Int) {
        let world = World()
        world.keyWindowRate = 120
        for _ in 0..<asks { #expect(world.rate.value == 120) }
        // One read of a value kept on the key window per ask, and nothing else: before, one `NSScreen.main` each.
        #expect(world.mainScreenAsks == 0, "\(asks) asks with no window read NSScreen.main \(world.mainScreenAsks) times")
        #expect(world.keyWindowAsks == asks, "\(world.keyWindowAsks) reads of the key window's screen for \(asks) asks")
        #expect(world.firstScreenAsks == 0, "the first screen is not read while a window is key: \(world.firstScreenAsks)")
    }

    @Test(arguments: [200, 2_000])
    func withNoKeyWindowTheFirstScreenAnswers(asks: Int) {
        let world = World()
        for _ in 0..<asks { #expect(world.rate.value == 60) }
        #expect(world.firstScreenAsks == asks, "\(world.firstScreenAsks) reads of the first screen for \(asks) asks")
    }

    @Test func noScreenLeavesTheCallersDefault() {
        let world = World()
        world.firstScreenRate = nil
        #expect(world.rate.value == nil, "a headless launch: the caller's `?? 60` stands")
    }
}
