import Foundation
#if os(iOS)
import QuartzCore
import UIKit
#endif

/// Runs work at the next display frame: live input that arrives between two frames is applied
/// once, at the frame, instead of once per event (a busy Mac sends hundreds of events a second;
/// the screen can show at most one state per refresh). A one-shot display link on iOS; on a host
/// without a display (macOS `swift test`), the next main-actor turn.
@MainActor
final class NextDisplayFrame: NSObject {
    /// Schedules `work` for the next frame. Callers coalesce: they schedule once and gather
    /// what arrives until it runs, so a frame that never ran would hold everything after it.
    static func schedule(_ work: @escaping @MainActor () -> Void) {
        #if os(iOS)
        Scheduler.shared.schedule(work)
        #else
        Task { @MainActor in work() }
        #endif
    }

    private var work: (@MainActor () -> Void)?

    private init(_ work: @escaping @MainActor () -> Void) {
        self.work = work
    }

    #if os(iOS)
    /// The frames scheduled and not yet run, and the app state they follow. The app has one
    /// (`shared`, on the default notification center); a test makes its own.
    ///
    /// A display link stops ticking in the background, and the app gives no promise for the
    /// steps on the way there (inactive: the app switcher, Control Center, a call banner, a lock
    /// starting). So in the background the work runs at the next main-actor turn, and the frames
    /// still waiting when the app starts to leave the foreground run then: at `willResignActive`,
    /// and again at `didEnterBackground` for any scheduled in between. A frame never waits on a
    /// link longer than the app stays active.
    @MainActor
    final class Scheduler {
        static let shared = Scheduler(center: .default) { UIApplication.shared.applicationState == .background }

        /// Where the app-state posts come from (`shared`: the default center, UIKit's).
        let center: NotificationCenter
        private let isInBackground: @MainActor () -> Bool
        private var waiting: [NextDisplayFrame] = []
        private var observers: [any NSObjectProtocol] = []

        init(center: NotificationCenter, isInBackground: @escaping @MainActor () -> Bool) {
            self.center = center
            self.isInBackground = isInBackground
        }

        /// Frames scheduled and not yet run.
        var waitingCount: Int { waiting.count }

        func schedule(_ work: @escaping @MainActor () -> Void) {
            // A display link does not tick in the background or on a locked screen; a link to the
            // Mac stays up there, so its updates go on at the next main-actor turn.
            guard !isInBackground() else {
                Task { @MainActor in work() }
                return
            }
            let frame = NextDisplayFrame(work)
            let link = CADisplayLink(target: frame, selector: #selector(NextDisplayFrame.tick(_:)))
            frame.link = link
            frame.scheduler = self
            waiting.append(frame)
            observeLeavingTheForeground()
            link.add(to: .main, forMode: .common)
        }

        private func observeLeavingTheForeground() {
            guard observers.isEmpty else { return }
            // On the main queue: a post from the main thread (UIKit's) runs the frames before it
            // returns, and one from another thread hops to main instead of trapping.
            for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
                observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.runWaiting() }
                })
            }
        }

        /// Runs every frame still waiting for its link, now.
        private func runWaiting() {
            let frames = waiting
            for frame in frames { frame.run() }
        }

        fileprivate func remove(_ frame: NextDisplayFrame) {
            waiting.removeAll { $0 === frame }
        }
    }

    private var link: CADisplayLink?
    private weak var scheduler: Scheduler?

    /// The link holds its target until invalidated: one tick, then both go.
    @objc private func tick(_ link: CADisplayLink) {
        run()
    }

    private func run() {
        link?.invalidate()
        link = nil
        scheduler?.remove(self)
        let work = work
        self.work = nil
        work?()
    }
    #endif
}
