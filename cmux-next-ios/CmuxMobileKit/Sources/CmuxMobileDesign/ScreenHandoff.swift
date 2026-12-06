import Foundation

/// The motion of the root's change of screen (sign-in, sign-out, setup's end: `RootView.handOff()`), and
/// the work that waits for it.
///
/// Work that only prepares a later tap (New Message's views, the terminal engine) runs once that motion
/// has finished. Run as Home first appeared, it held the main thread for 60 to 200 ms while the screen
/// being left faded or slid away (T48: `SignInHandoffUITests`, the hand-off's main-thread stacks).
@MainActor
public enum ScreenHandoff {
    /// Moving parts of a screen change still playing (the leaving screen's fade, the sheet's slide).
    private static var playing = 0
    private static var waiting: [(name: String, work: @MainActor () -> Void)] = []

    /// A moving part of a screen change starts; call `finished()` on it when it ends.
    public static func started() -> Motion {
        playing += 1
        #if DEBUG
        observer?(.started)
        #endif
        return Motion()
    }

    /// Runs `work` now when no screen change is moving, else once the last moving part has finished.
    public static func whenStill(_ name: String, _ work: @escaping @MainActor () -> Void) {
        guard playing > 0 else {
            run(name, work)
            return
        }
        waiting.append((name, work))
    }

    /// One moving part of a screen change. `finished()` counts once, however often it is called.
    @MainActor
    public final class Motion {
        private var done = false

        public func finished() {
            guard !done else { return }
            done = true
            ScreenHandoff.playing -= 1
            guard ScreenHandoff.playing == 0 else { return }
            #if DEBUG
            ScreenHandoff.observer?(.still)
            #endif
            let ready = ScreenHandoff.waiting
            ScreenHandoff.waiting = []
            for item in ready { ScreenHandoff.run(item.name, item.work) }
        }
    }

    private static func run(_ name: String, _ work: @MainActor () -> Void) {
        #if DEBUG
        observer?(.ran(name))
        #endif
        work()
    }

    #if DEBUG
    public enum Event: Equatable, Sendable {
        case started, still, ran(String)
    }

    /// DEBUG: `HandoffMeter` times the motion's end and the waiting work against the frames it reads.
    public static var observer: (@MainActor (Event) -> Void)?
    #endif
}
