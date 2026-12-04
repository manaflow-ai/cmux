import Foundation
import Testing
@testable import CmuxMobileLive
#if os(iOS)
import UIKit
#endif

/// The frame the live lists and the Feed gather their changes for (`WorkspaceSync.publish`,
/// `FeedStore.derivedScheduler`, `MacSession.schedulePendingSync`): its work runs once, after
/// the caller, and never waits on a display link that does not tick. Each caller schedules only
/// when none of its frames waits, so one frame stuck on a stopped link would hold every later
/// change (agent states, chat asks, the Feed's lists) while the phone is locked.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct NextDisplayFrameTests {
    #if os(iOS)
    /// Each test's own scheduler and notification center: no other suite's frames, and no other
    /// suite's app-state posts.
    static func scheduler(background: Bool = false) -> (NextDisplayFrame.Scheduler, NotificationCenter) {
        let center = NotificationCenter()
        return (NextDisplayFrame.Scheduler(center: center) { background }, center)
    }

    /// In the background (or on a locked screen) a display link never ticks, and the link to the
    /// Mac stays up there: the work runs at the next main-actor turn, with no link left waiting
    /// for a tick that would come only once the app is active again.
    /// It still runs after the caller, which goes on gathering until then: run inside `schedule`,
    /// each caller would publish once per event in the background.
    @Test func inTheBackgroundTheWorkRunsWithoutALink() async throws {
        let (frames, _) = Self.scheduler(background: true)
        var returned = false
        var ranBeforeReturn: Bool?
        let (ran, continuation) = AsyncStream<Void>.makeStream()
        frames.schedule {
            ranBeforeReturn = !returned
            continuation.yield(())
            continuation.finish()
        }
        returned = true
        #expect(frames.waitingCount == 0, "a frame scheduled in the background waits for a display link")
        var runs = ran.makeAsyncIterator()
        #expect(await runs.next() != nil, "the background frame never ran")
        #expect(ranBeforeReturn == false, "the background frame ran inside schedule, before its caller went on")
    }

    /// The app's scheduler follows UIKit's own app-state posts, on the default center (each test
    /// here posts on its own). Its background check reads `UIApplication`, which a test host
    /// without an app cannot set: that one is the app's constant.
    @Test func theAppsSchedulerFollowsUIKitsPosts() {
        #expect(NextDisplayFrame.Scheduler.shared.center === NotificationCenter.default)
    }

    /// A frame scheduled in the foreground waits for its link. The app leaving the foreground
    /// (UIKit's own notification, posted as UIKit posts it) runs it then, before its link stops:
    /// at `willResignActive` (the first step of a lock or the app switcher), and at
    /// `didEnterBackground` for a frame scheduled after that.
    @Test(arguments: [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification])
    func leavingTheForegroundRunsTheWaitingFrames(_ notification: Notification.Name) {
        let (frames, center) = Self.scheduler()
        var ran: [Int] = []
        frames.schedule { ran.append(1) }
        frames.schedule { ran.append(2) }
        #expect(ran.isEmpty, "the work ran before its frame")
        #expect(frames.waitingCount == 2)
        center.post(name: notification, object: nil)
        #expect(ran == [1, 2], "\(notification.rawValue) left frames waiting for links that stop ticking: ran \(ran)")
        #expect(frames.waitingCount == 0)
        center.post(name: notification, object: nil)
        #expect(ran == [1, 2], "a frame ran twice")
    }

    #else
    /// A host without a display (macOS `swift test`): the work runs at the next main-actor turn,
    /// after the caller, which goes on gathering until then.
    @Test func withoutADisplayTheWorkRunsAfterTheCaller() async {
        var returned = false
        var ranBeforeReturn: Bool?
        let (ran, continuation) = AsyncStream<Void>.makeStream()
        NextDisplayFrame.schedule {
            ranBeforeReturn = !returned
            continuation.yield(())
            continuation.finish()
        }
        returned = true
        var runs = ran.makeAsyncIterator()
        #expect(await runs.next() != nil, "the frame never ran")
        #expect(ranBeforeReturn == false, "the frame ran inside schedule, before its caller went on")
    }
    #endif
}
