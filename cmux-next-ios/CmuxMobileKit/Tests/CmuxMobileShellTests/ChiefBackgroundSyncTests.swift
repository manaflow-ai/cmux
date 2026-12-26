#if os(iOS)
import CmuxMobileLive
import CmuxMobileNotifications
import Foundation
import Testing
@testable import CmuxMobileShell

@MainActor @Suite(.timeLimit(.minutes(1))) struct ChiefBackgroundSyncTests {
    /// The app reads a push's kind before anything opened it: a sealed one has it in the clear.
    @Test func onlyAChiefMessageWakesTheRead() {
        let sealed: [AnyHashable: Any] = ["aps": ["content-available": 1], "cmuxMobile": ["v": 3, "kind": "chief", "box": "x", "sig": "y"]]
        #expect(ChiefBackgroundSync.isChiefMessage(sealed))
        #expect(ChiefBackgroundSync.isChiefMessage(PushPayload(mac: "m", kind: .chief).userInfo))
        #expect(!ChiefBackgroundSync.isChiefMessage(PushPayload(mac: "m", kind: .completed).userInfo))
        #expect(!ChiefBackgroundSync.isChiefMessage(["aps": ["content-available": 1]]))
    }

    /// Pushes that come together share one read, and one more read follows for those that came
    /// while it ran (it may have missed their messages).
    @Test func pushesThatOverlapReadTwiceAtMost() async {
        let sync = ChiefBackgroundSync()
        sync.kept = nil
        let started = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        var reads = 0
        sync.read = {
            reads += 1
            if reads == 1 {
                started.continuation.yield()
                var gate = release.stream.makeAsyncIterator()
                await gate.next()
            }
            return reads == 1 ? .current : .news
        }
        let first = Task { await sync.run(.push) }
        var begun = started.stream.makeAsyncIterator()
        await begun.next()
        #expect(sync.isRunning)
        let joined = (0..<5).map { _ in Task { await sync.run(.push) } }
        while !sync.again { await Task.yield() }
        release.continuation.yield()
        #expect(await first.value == .news)
        for task in joined { #expect(await task.value == .news) }
        #expect(reads == 2)
        #expect(!sync.isRunning)
    }

    private final class Coordinator: Sendable {}

    /// A cold wake whose account never finishes loading ends by its deadline, and the coordinator
    /// that comes after it is let go without a read.
    @Test func aColdLaunchThatNeverGetsReadyEndsByTheDeadline() async {
        let session = HeadlessPushSession<Coordinator>()
        let release = AsyncStream<Void>.makeStream()
        var reads = 0, stopped = 0
        let result = await ChiefBackgroundSync.refresh(until: .now + .milliseconds(200), on: { deliver in
            await session.withCoordinator(create: {
                var gate = release.stream.makeAsyncIterator()
                await gate.next()
                return Coordinator()
            }, stop: { _ in stopped += 1 }, deliver: deliver)
        }) { (_: Coordinator, _: Duration) in
            reads += 1
            return .current(news: true)
        }
        #expect(result == .unreachable)
        #expect(session.running, "it is still being made")
        release.continuation.yield()
        #expect(await ObservationWait({ !session.running }, budget: .seconds(20)).value)
        #expect(reads == 0)
        #expect(stopped == 1)
    }

    /// The read gets what making the coordinator left of the wake.
    @Test func theReadGetsWhatIsLeftOfTheWake() async {
        let session = HeadlessPushSession<Coordinator>()
        let deadline = ContinuousClock.now + .seconds(20)
        var given: Duration?, atMost: Duration?
        let result = await ChiefBackgroundSync.refresh(until: deadline, on: { deliver in
            await session.withCoordinator(create: {
                await Task.yield()
                atMost = deadline - .now
                return Coordinator()
            }, stop: { _ in }, deliver: deliver)
        }) { (_: Coordinator, left: Duration) in
            given = left
            return .current(news: false)
        }
        #expect(result == .current(news: false))
        if let given, let atMost { #expect(given <= atMost) } else { Issue.record("it was not read") }
    }
}
#endif
