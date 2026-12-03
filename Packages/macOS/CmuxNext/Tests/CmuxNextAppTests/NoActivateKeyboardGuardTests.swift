import AppKit
@testable import CmuxNextFocusUI
import Testing

@MainActor @Suite(.serialized)
struct NoActivateKeyboardGuardTests {
    private final class Host: NoActivateKeyboardGuard.Host {
        var mouseButtonDown = false
        var commandHeld = false
        var isAppActive = true
        var now: ContinuousClock.Instant = .now
        var handedBackTo: NSRunningApplication?
        /// The last hand-back's check, as the AppKit host reads it when the hand-back runs.
        var handBackApplies: (@MainActor @Sendable () -> Bool)?
        var scheduled: [(delay: Duration, body: @MainActor @Sendable () -> Void)] = []

        func giveActivationBack(to app: NSRunningApplication?,
                                while applies: @escaping @MainActor @Sendable () -> Bool) {
            handedBackTo = app
            handBackApplies = applies
        }

        func schedule(after delay: Duration, _ body: @escaping @MainActor @Sendable () -> Void) {
            scheduled.append((delay, body))
        }

        /// Lets the waits run out: time passes, then every scheduled deadline fires.
        func elapse(_ duration: Duration) {
            now = now + duration
            let due = scheduled
            scheduled.removeAll()
            for entry in due { entry.body() }
        }
    }

    @Test func giveBackUsesTheAlreadyResolvedApplicationAndPid() {
        let host = Host()
        let application = NSRunningApplication.current
        let guardian = NoActivateKeyboardGuard(host: host, frontmost: application, frontmostPID: 4242)

        guardian.start()

        #expect(host.handedBackTo === application)
        #expect(guardian.giveBacks == [
            .init(trigger: .appActivated, cause: "no_user_input", restoredTo: 4242),
        ])
    }

    @Test func laterActivationReplacesTheResolvedTargetWithoutLookup() {
        let host = Host()
        let first = NSRunningApplication.current
        let second = NSRunningApplication.current
        let guardian = NoActivateKeyboardGuard(host: host, frontmost: first, frontmostPID: 11)

        guardian.otherAppActivated(second, processIdentifier: 22)
        guardian.start()

        #expect(host.handedBackTo === second)
        #expect(guardian.giveBacks.last?.restoredTo == 22)
    }

    @Test func anOlderBackgroundResolutionCannotReplaceTheNewestActivation() {
        let host = Host()
        let first = NSRunningApplication.current
        let second = NSRunningApplication.current
        let guardian = NoActivateKeyboardGuard(host: host, frontmost: nil)
        let firstSequence = guardian.beginOtherAppActivation()
        let secondSequence = guardian.beginOtherAppActivation()

        guardian.otherAppActivated(first, processIdentifier: 11, sequence: firstSequence)
        guardian.otherAppActivated(second, processIdentifier: 22, sequence: secondSequence)
        guardian.start()

        #expect(host.handedBackTo === second)
        #expect(guardian.giveBacks.last?.restoredTo == 22)
    }

    /// An update relaunch's startup: a click or Cmd-Tab that activated the app is the user
    /// choosing it (the startup ends), and a stopped guard gives nothing back.
    @Test func anActivationWithIntentReportsTheUserChoseAndAStoppedGuardStepsAside() {
        let host = Host()
        let guardian = NoActivateKeyboardGuard(host: host, frontmost: NSRunningApplication.current, frontmostPID: 7)
        var chose = 0
        guardian.onUserChose = { chose += 1 }
        host.commandHeld = true
        guardian.appDidBecomeActive()
        #expect(chose == 1)
        #expect(host.handedBackTo == nil)

        host.commandHeld = false
        guardian.isEnabled = false
        guardian.appDidBecomeActive()
        guardian.windowDidBecomeKey()
        #expect(host.handedBackTo == nil)
        #expect(guardian.giveBacks.isEmpty)
    }

    /// LaunchServices activates an update relaunch at launch while the user may hold Command or a
    /// mouse button in their own app: that is not intent, so the front goes back.
    @Test func heldInputRightAfterAnUpdateRelaunchIsNotIntent() {
        let host = Host()
        let guardian = NoActivateKeyboardGuard(host: host, frontmost: NSRunningApplication.current, frontmostPID: 7)
        var chose = 0
        guardian.onUserChose = { chose += 1 }
        guardian.ignoresHeldInputUntil = host.now + NoActivateKeyboardGuard.launchActivationGrace
        host.commandHeld = true
        guardian.start()
        #expect(chose == 0)
        #expect(guardian.giveBacks.count == 1)

        guardian.appDidResignActive()
        host.now = host.now + .seconds(3)
        guardian.appDidBecomeActive()
        #expect(chose == 1, "Cmd-Tab after the launch is the user's")
    }

    /// https://github.com/manaflow-ai/cmux/issues/34575: an agent-launched build (CMUX_NEXT_NO_ACTIVATE=1)
    /// that the person clicks. macOS activates the app (and makes its window key) before the click's
    /// mouse-down reaches it, after a quick click was already released: the front stays once the
    /// mouse-down arrives within the wait, instead of going back to the app the person came from.
    @Test func aClickWhoseMouseDownArrivesAfterTheActivationKeepsTheFront() {
        let host = Host()
        let guardian = NoActivateKeyboardGuard(host: host, frontmost: NSRunningApplication.current, frontmostPID: 7)
        guardian.appDidBecomeActive()
        guardian.windowDidBecomeKey()
        #expect(host.handedBackTo == nil, "nothing goes back before the click's input had its chance")
        #expect(host.scheduled.count == 1, "one wait for the activation's two notifications")
        #expect(host.scheduled.first?.delay == NoActivateKeyboardGuard.intentArrivalWindow)

        guardian.userInput()
        host.elapse(NoActivateKeyboardGuard.intentArrivalWindow)
        #expect(host.handedBackTo == nil)
        #expect(guardian.giveBacks.isEmpty)
    }

    /// A Dock click or the Tag Opener opening the running build reaches the app as a reopen, around
    /// its activation: before it or after it, the activation stays.
    @Test func aReopenAroundTheActivationKeepsTheFront() {
        let host = Host()
        let after = NoActivateKeyboardGuard(host: host, frontmost: NSRunningApplication.current, frontmostPID: 7)
        after.appDidBecomeActive()
        after.reopenRequested()
        host.elapse(NoActivateKeyboardGuard.intentArrivalWindow)
        #expect(after.giveBacks.isEmpty)

        let before = NoActivateKeyboardGuard(host: host, frontmost: NSRunningApplication.current, frontmostPID: 7)
        before.reopenRequested()
        before.appDidBecomeActive()
        #expect(host.scheduled.isEmpty, "a reopen just before is intent at once")
        #expect(before.giveBacks.isEmpty)
        #expect(host.handedBackTo == nil)
    }

    /// A key typed while an activation waits belongs to the app the person is in: it neither ends
    /// the wait nor keeps the front once the wait runs out. A key typed in cmux just before is intent.
    @Test func aKeyTypedDuringTheWaitIsNotIntent() {
        let host = Host()
        let previous = NSRunningApplication.current
        let guardian = NoActivateKeyboardGuard(host: host, frontmost: previous, frontmostPID: 7)
        guardian.appDidBecomeActive()
        host.now = host.now + .milliseconds(50)
        guardian.userInput(pointer: false)
        #expect(host.scheduled.count == 1, "the key does not end the wait")
        host.elapse(NoActivateKeyboardGuard.intentArrivalWindow)
        #expect(host.handedBackTo === previous)
        #expect(guardian.giveBacks.count == 1)

        guardian.appDidResignActive()
        host.handedBackTo = nil
        guardian.userInput(pointer: false)
        guardian.appDidBecomeActive()
        #expect(host.scheduled.isEmpty, "a key just before the activation is intent")
        #expect(host.handedBackTo == nil)
    }

    /// A reopen is intent only around its own activation: one that comes later goes back.
    @Test func anOldReopenIsNotIntent() {
        let host = Host()
        let guardian = NoActivateKeyboardGuard(host: host, frontmost: NSRunningApplication.current, frontmostPID: 7)
        guardian.reopenRequested()
        host.now = host.now + NoActivateKeyboardGuard.intentArrivalWindow + .milliseconds(100)
        guardian.appDidBecomeActive()
        host.elapse(NoActivateKeyboardGuard.intentArrivalWindow)
        #expect(guardian.giveBacks.count == 1)
    }

    /// An activation nothing the person did caused still goes back, once the wait ends, and only once
    /// for its two notifications; a wait whose activation already resigned gives nothing back.
    @Test func anActivationWithNoInputStillGoesBackAfterTheWait() {
        let host = Host()
        let previous = NSRunningApplication.current
        let guardian = NoActivateKeyboardGuard(host: host, frontmost: previous, frontmostPID: 7)
        guardian.appDidBecomeActive()
        guardian.windowDidBecomeKey()
        host.elapse(NoActivateKeyboardGuard.intentArrivalWindow + .seconds(1))
        #expect(host.handedBackTo === previous)
        #expect(guardian.giveBacks == [.init(trigger: .appActivated, cause: "no_user_input", restoredTo: 7)])

        guardian.appDidResignActive()
        host.handedBackTo = nil
        guardian.appDidBecomeActive()
        guardian.appDidResignActive()
        host.elapse(NoActivateKeyboardGuard.intentArrivalWindow)
        #expect(host.handedBackTo == nil)
        #expect(guardian.giveBacks.count == 1)
    }

    /// The launch check never waits, nor does an activation that arrives in the launch's grace
    /// (macOS activating the agent-launched app as it starts): both go back at once.
    @Test func launchActivationsGoBackWithoutWaiting() {
        let host = Host()
        let guardian = NoActivateKeyboardGuard(host: host, frontmost: NSRunningApplication.current, frontmostPID: 7)
        guardian.start()
        #expect(host.scheduled.isEmpty)
        #expect(guardian.giveBacks.count == 1)

        guardian.appDidResignActive()
        host.now = host.now + .milliseconds(500)
        guardian.appDidBecomeActive()
        #expect(host.scheduled.isEmpty)
        #expect(guardian.giveBacks.count == 2)

        guardian.appDidResignActive()
        host.now = host.now + NoActivateKeyboardGuard.launchActivationGrace
        guardian.appDidBecomeActive()
        #expect(host.scheduled.count == 1, "after the launch an activation waits for its click")
    }
    /// The person switches Spaces with Control-Left or Control-Right (or a swipe, or Mission
    /// Control) onto an agent-launched build's full-screen window: macOS activates it with no click
    /// and no held Command. Before, the guard handed the front back after its wait and macOS slid the
    /// person back to the app they left (cmux NIGHTLY). A Space change just before or just after the
    /// activation keeps the front.
    @Test func aSpaceSwitchAroundTheActivationKeepsTheFront() {
        let host = Host()
        let after = NoActivateKeyboardGuard(host: host, frontmost: NSRunningApplication.current, frontmostPID: 7)
        var chose = 0
        after.onUserChose = { chose += 1 }
        after.appDidBecomeActive()
        after.activeSpaceChanged()
        host.elapse(NoActivateKeyboardGuard.intentArrivalWindow)
        #expect(after.giveBacks.isEmpty)
        #expect(host.handedBackTo == nil)
        #expect(chose == 1)

        let before = NoActivateKeyboardGuard(host: host, frontmost: NSRunningApplication.current, frontmostPID: 7)
        before.activeSpaceChanged()
        host.now = host.now + .milliseconds(120)
        before.appDidBecomeActive()
        #expect(host.scheduled.isEmpty, "a Space switch just before is intent at once")
        #expect(before.giveBacks.isEmpty)
        #expect(host.handedBackTo == nil)
    }

    /// Once the person chose the app, a window of it that becomes key later in the same activation
    /// (seen 14 s after a Space switch on Aziz's Mac) stays; after the app resigns, a new activation
    /// with no intent goes back again.
    @Test func aChosenActivationKeepsLaterKeyWindows() {
        let host = Host()
        let previous = NSRunningApplication.current
        let guardian = NoActivateKeyboardGuard(host: host, frontmost: previous, frontmostPID: 7)
        guardian.activeSpaceChanged()
        guardian.appDidBecomeActive()
        host.now = host.now + .seconds(14)
        guardian.windowDidBecomeKey()
        host.elapse(NoActivateKeyboardGuard.intentArrivalWindow)
        #expect(guardian.giveBacks.isEmpty)

        guardian.appDidResignActive()
        guardian.appDidBecomeActive()
        host.elapse(NoActivateKeyboardGuard.intentArrivalWindow)
        #expect(host.handedBackTo === previous)
        #expect(guardian.giveBacks.count == 1)
    }

    /// A Space change is intent only around its own activation, and never in the launch's grace
    /// (macOS leaves a full-screen Space by itself to show a new app's first window).
    @Test func anOldOrLaunchSpaceSwitchIsNotIntent() {
        let host = Host()
        let old = NoActivateKeyboardGuard(host: host, frontmost: NSRunningApplication.current, frontmostPID: 7)
        old.activeSpaceChanged()
        host.now = host.now + NoActivateKeyboardGuard.intentArrivalWindow + .milliseconds(100)
        old.appDidBecomeActive()
        host.elapse(NoActivateKeyboardGuard.intentArrivalWindow)
        #expect(old.giveBacks.count == 1)

        let launching = NoActivateKeyboardGuard(host: host, frontmost: NSRunningApplication.current, frontmostPID: 7)
        host.isAppActive = false
        launching.start()
        launching.activeSpaceChanged()
        host.isAppActive = true
        launching.appDidBecomeActive()
        #expect(launching.giveBacks.count == 1, "the launch's activation still goes back at once")
    }

    /// The app in front before cmux was an agent with no window on screen (UniversalControl, 2026-11-30): handing the
    /// keyboard back to it left no key window anywhere, and the system gave the front straight back to cmux. It goes to
    /// the frontmost app that has a window, else Finder. A regular app, or an agent with a window on screen, keeps
    /// getting it back.
    @Test func anAgentWithNoWindowOnScreenGivesWayToTheFrontmostAppWithAWindowElseFinder() {
        let me: pid_t = 100, finder: pid_t = 3, universalControl: pid_t = 1448
        let target = NoActivateGiveBackTarget(me: me)
        // Owners of the on-screen normal windows, front to back: cmux, Safari (9), Terminal (7).
        let windows: [pid_t] = [me, 9, 7]
        #expect(target.choose(previous: 7, previousIsRegular: true, windowOwners: windows, finder: finder) == 7,
                "a regular app with a window gets the keyboard back")
        #expect(target.choose(previous: universalControl, previousIsRegular: false, windowOwners: windows,
                              finder: finder) == 9,
                "an agent with no window on screen gives way to the frontmost app with a window that is not cmux")
        #expect(target.choose(previous: universalControl, previousIsRegular: false, windowOwners: [me],
                              finder: finder) == finder, "only cmux has a window: Finder")
        #expect(target.choose(previous: universalControl, previousIsRegular: false, windowOwners: [],
                              finder: finder) == finder)
        #expect(target.choose(previous: 50, previousIsRegular: false, windowOwners: [me, 50, 9], finder: finder) == 50,
                "an agent with a window on screen gets the keyboard back")
        // Review at f061534e: a regular app whose windows are on another Space, in full screen or minimized has
        // none on cmux's Space, and still gets the keyboard back (it keeps the front with its menu bar).
        #expect(target.choose(previous: 7, previousIsRegular: true, windowOwners: [me, 9], finder: finder) == 7,
                "a regular app with no window here gave the keyboard to the app in front here")
        // Review at 56c2935b: an agent's window that is ordered out, minimized or on another Space is not on
        // screen, so it does not keep the agent (it would leave no key window).
        #expect(target.choose(previous: universalControl, previousIsRegular: false, windowOwners: [me, 9],
                              finder: finder) == 9)
    }

    /// Review at 9f037de7: a transparent or sliver window at the app layer (an agent's helper) is no window to give
    /// the keyboard to, and neither is a window above the app layer.
    @Test func onlyADrawnAppLayerWindowLargerThanASliverIsAnAppsWindow() {
        let target = NoActivateGiveBackTarget(me: 100)
        func window(_ pid: pid_t, layer: Int = 0, alpha: Double = 1, side: CGFloat = 400) -> [String: Any] {
            let bounds = CGRect(x: 0, y: 0, width: side, height: side).dictionaryRepresentation as NSDictionary
            return [kCGWindowOwnerPID as String: NSNumber(value: pid), kCGWindowLayer as String: NSNumber(value: layer),
                    kCGWindowAlpha as String: NSNumber(value: alpha), kCGWindowBounds as String: bounds]
        }
        let owners = target.windowOwners(in: [window(50, alpha: 0), window(60, side: 1), window(70, layer: 25),
                                              window(9), window(7)])
        #expect(owners == [9, 7], "front to back, only the drawn app-layer windows larger than a sliver")
        #expect(target.choose(previous: 50, previousIsRegular: false, windowOwners: owners, finder: 3) == 9,
                "an agent whose only window is transparent gives way to the frontmost app with a real window")
    }

    /// Review at 56c2935b: the hand-back is dropped only when the person chose an app while its target was looked
    /// up. A click, or a Command-Tab that ended (Command released), is a choice. Shift or another modifier while
    /// typing is not, and neither is a Command-Tab still on its way (its pick activates when it ends).
    @Test func onlyAClickOrAnEndedCommandTabDuringTheLookupDropsTheHandBack() {
        let target = NoActivateGiveBackTarget(me: 100)
        #expect(!target.personChose(clicked: false, commandHeldAtStart: false, commandHeldAtEnd: false),
                "Shift (or Option, Caps Lock, Fn) while typing chooses no app")
        #expect(target.personChose(clicked: true, commandHeldAtStart: false, commandHeldAtEnd: false),
                "a click activates what it lands on")
        #expect(target.personChose(clicked: false, commandHeldAtStart: true, commandHeldAtEnd: false),
                "a Command-Tab that ended activated its pick")
        #expect(!target.personChose(clicked: false, commandHeldAtStart: false, commandHeldAtEnd: true),
                "a Command-Tab that began activates its pick after the hand-back")
        #expect(!target.personChose(clicked: false, commandHeldAtStart: true, commandHeldAtEnd: true))
    }

    /// Review at f061534e: the hand-back resolves its target off the main actor, so a click on cmux can land
    /// before it runs. A hand-back resolved across the person's choice of the app does nothing, and so does one
    /// resolved after the guard stopped.
    @Test func aHandBackStillOnItsWayDoesNothingOnceThePersonChoseTheApp() throws {
        let host = Host()
        let guardian = NoActivateKeyboardGuard(host: host, frontmost: NSRunningApplication.current, frontmostPID: 7)
        guardian.start() // the launch's activation goes back at once
        let applies = try #require(host.handBackApplies)
        #expect(applies(), "a hand-back with nothing after it was dropped")

        guardian.appDidResignActive()
        host.mouseButtonDown = true // a click on cmux while the hand-back's lookup runs
        host.now = host.now + .seconds(3)
        guardian.appDidBecomeActive()
        #expect(!applies(), "the hand-back resolved after the click took the app away from the person")

        let stopping = Host()
        let stopped = NoActivateKeyboardGuard(host: stopping, frontmost: NSRunningApplication.current, frontmostPID: 7)
        stopped.start()
        let late = try #require(stopping.handBackApplies)
        stopped.isEnabled = false
        #expect(!late(), "a hand-back resolved after the guard stopped still ran")
    }
}
