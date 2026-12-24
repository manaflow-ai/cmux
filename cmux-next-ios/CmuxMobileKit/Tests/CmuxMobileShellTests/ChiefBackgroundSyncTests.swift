#if os(iOS)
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
        while !sync.hasAnotherToRead { await Task.yield() }
        release.continuation.yield()
        #expect(await first.value == .news)
        for task in joined { #expect(await task.value == .news) }
        #expect(reads == 2)
        #expect(!sync.isRunning)
    }
}
#endif
