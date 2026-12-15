import Foundation

/// The motion of the root's change of screen (sign-in, sign-out, setup's end: `RootView.handOff()`), and
/// the work that waits for it.
///
/// Work that only prepares a later tap (New Message's views, the terminal engine) runs once that motion
/// has finished, each piece in its own main-thread turn. Run as Home first appeared, the two held the
/// main thread about 75 to 100 ms in all while the screen being left faded or slid away, in frames the
/// hand-off meter read as gaps of 80 to 200 ms (T48: `SignInHandoffUITests`, the main thread's stacks).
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
    /// Work already waiting under the same name is replaced: it runs once.
    public static func whenStill(_ name: String, _ work: @escaping @MainActor () -> Void) {
        guard playing > 0 else {
            run(name, work)
            return
        }
        waiting.removeAll { $0.name == name }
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
            // Each in a turn of its own, after the motion's completion: one hold at a time.
            ScreenHandoff.due += ScreenHandoff.waiting
            for _ in ScreenHandoff.waiting {
                DispatchQueue.main.async { MainActor.assumeIsolated { ScreenHandoff.runDue() } }
            }
            ScreenHandoff.waiting = []
        }
    }

    /// Work whose motion has ended, run one per main-thread turn (`runDue`).
    private static var due: [(name: String, work: @MainActor () -> Void)] = []

    private static func runDue() {
        guard !due.isEmpty else { return }
        let item = due.removeFirst()
        run(item.name, item.work)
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
