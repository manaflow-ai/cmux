import Foundation
import Testing
@testable import CmuxMobileTerminal

/// The phone's warm ahead (Aziz, 2026-12-02: "reduce flicker and the time it takes the user to see
/// the content of the visible tabs ... make sure memory isn't overwhelmed"): a finger on a row or
/// a card starts that tab's Mac attach before its page exists. These hold the bounds: one attach
/// per tab, at most `limit`, each let go after its grace untaken, none under a memory warning.
@MainActor @Suite struct TerminalAttachAheadTests {
    /// A session that records what the pool did to it.
    @MainActor final class AheadSession: TerminalAttachAheadSession {
        let programName = "zsh"
        var isAlternateScreen: Bool { false }
        var connectionState: TerminalConnectionState { .connecting(mac: nil) }
        var aheadStarts = 0
        var stops = 0
        var spoil: (@MainActor () -> Void)?
        func startAhead(spoiled: @escaping @MainActor () -> Void) -> Bool {
            aheadStarts += 1
            spoil = spoiled
            return true
        }
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() { stops += 1 }
    }

    /// Deadlines the test fires itself (no clock, no waiting).
    @MainActor final class Deadlines {
        private var next = 0
        private(set) var pending: [(id: Int, delay: Duration, work: @MainActor () -> Void)] = []
        var run: TerminalAheadSchedule.Run {
            // Strong: a test may pass `Deadlines().run` and keep no other reference.
            { delay, work in
                self.next += 1
                let id = self.next
                self.pending.append((id, delay, work))
                return { [weak self] in self?.pending.removeAll { $0.id == id } }
            }
        }

        /// Fires every deadline of `delay` that is still pending.
        func fire(_ delay: Duration) {
            let due = pending.filter { $0.delay == delay }
            pending.removeAll { $0.delay == delay }
            for entry in due { entry.work() }
        }
    }

    static let limits = TerminalAttachAhead<String>.Limits(limit: 3, grace: .seconds(20), holdAfterWarning: .seconds(60))

    @Test func aTouchStartsOneAttachAndThePageAdoptsIt() {
        let deadlines = Deadlines()
        let pool = TerminalAttachAhead<String>(limits: Self.limits, schedule: deadlines.run)
        var made: [AheadSession] = []
        let make = { () -> (any TerminalSession)? in
            let session = AheadSession()
            made.append(session)
            return session
        }
        #expect(pool.warm("t1", make: make))
        // The same finger again (a lift after the touch, a swipe's next frame): no second attach.
        #expect(pool.warm("t1", make: make))
        #expect(made.count == 1)
        #expect(made[0].aheadStarts == 1)
        // The page adopts it: the same session, still running, its grace cancelled.
        let taken = pool.take("t1")
        #expect(taken === made[0])
        #expect(made[0].stops == 0)
        #expect(deadlines.pending.isEmpty, "an adopted attach kept its grace deadline")
        #expect(pool.take("t1") == nil, "an attach was adopted twice")
        #expect(pool.started == 1 && pool.taken == 1)
    }

    @Test func aTouchThatBecomesAScrollLetsGo() {
        let pool = TerminalAttachAhead<String>(limits: Self.limits, schedule: Deadlines().run)
        let session = AheadSession()
        pool.warm("t1") { session }
        pool.letGo { _ in true }
        #expect(session.stops == 1)
        #expect(pool.count == 0)
        #expect(pool.take("t1") == nil, "the page adopted an attach the scroll let go")
    }

    @Test func untakenAttachesGoAfterTheirGrace() {
        let deadlines = Deadlines()
        let pool = TerminalAttachAhead<String>(limits: Self.limits, schedule: deadlines.run)
        let session = AheadSession()
        pool.warm("t1") { session }
        #expect(deadlines.pending.map(\.delay) == [.seconds(20)])
        deadlines.fire(.seconds(20))
        #expect(session.stops == 1)
        #expect(pool.count == 0)
    }

    @Test func aStaleGraceNeverDropsANewerAttachForTheSameTab() {
        let deadlines = Deadlines()
        let pool = TerminalAttachAhead<String>(limits: Self.limits, schedule: deadlines.run)
        let first = AheadSession()
        pool.warm("t1") { first }
        guard let spoilFirst = first.spoil else {
            Issue.record("the pool gave the session no spoil callback")
            return
        }
        pool.letGo("t1")
        let second = AheadSession()
        pool.warm("t1") { second }
        // The first one's late spoil callback must not touch the second.
        spoilFirst()
        #expect(second.stops == 0)
        #expect(pool.contains("t1"))
    }

    @Test func atMostLimitWaitAndTheOldestGoesFirst() {
        let pool = TerminalAttachAhead<String>(limits: Self.limits, schedule: Deadlines().run)
        let sessions = (0..<5).map { _ in AheadSession() }
        for (index, session) in sessions.enumerated() { pool.warm("t\(index)") { session } }
        #expect(pool.count == 3)
        #expect(sessions.map(\.stops) == [1, 1, 0, 0, 0])
        #expect(pool.contains("t2") && pool.contains("t3") && pool.contains("t4"))
    }

    @Test func aMemoryWarningDropsEveryAttachAndHoldsNewOnesOff() {
        let deadlines = Deadlines()
        let pool = TerminalAttachAhead<String>(limits: Self.limits, schedule: deadlines.run)
        let sessions = (0..<3).map { _ in AheadSession() }
        for (index, session) in sessions.enumerated() { pool.warm("t\(index)") { session } }
        pool.relieve()
        #expect(sessions.allSatisfy { $0.stops == 1 })
        #expect(pool.count == 0)
        #expect(pool.isHeld)
        var asked = 0
        #expect(!pool.warm("t9") { asked += 1; return AheadSession() })
        #expect(asked == 0, "a session was made under a memory warning")
        deadlines.fire(.seconds(60))
        #expect(!pool.isHeld)
        #expect(pool.warm("t9") { AheadSession() })
    }

    @Test func nothingStartsWhileMemoryIsShort() {
        @MainActor final class Low { var value = true }
        let low = Low()
        let pool = TerminalAttachAhead<String>(limits: Self.limits, memoryLow: { low.value }, schedule: Deadlines().run)
        var asked = 0
        #expect(!pool.warm("t1") { asked += 1; return AheadSession() })
        #expect(asked == 0)
        low.value = false
        #expect(pool.warm("t1") { AheadSession() })
    }

    @Test func aSpoiledAttachIsLetGo() {
        let pool = TerminalAttachAhead<String>(limits: Self.limits, schedule: Deadlines().run)
        let session = AheadSession()
        pool.warm("t1") { session }
        session.spoil?()
        #expect(session.stops == 1)
        #expect(pool.take("t1") == nil)
    }

    @Test func aSessionThatCannotAttachAheadIsStoppedNotKept() {
        @MainActor final class Plain: TerminalSession {
            let programName = "zsh"
            var isAlternateScreen: Bool { false }
            var connectionState: TerminalConnectionState { .connecting(mac: nil) }
            var stops = 0
            func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {}
            func send(_ bytes: Data) {}
            func resize(columns: Int, rows: Int) {}
            func stop() { stops += 1 }
        }
        let pool = TerminalAttachAhead<String>(limits: Self.limits, schedule: Deadlines().run)
        let plain = Plain()
        #expect(!pool.warm("t1") { plain })
        #expect(plain.stops == 1)
        #expect(pool.count == 0)
    }

    @Test func keptEventsAreBoundedAndSpoilOnce() {
        var kept = TerminalAheadEvents(byteLimit: 10)
        let first = kept.append(.connection(.connecting(mac: nil)))
        let second = kept.append(.output(Data("12345".utf8)))
        #expect(!first && !second)
        #expect(kept.events.count == 2)
        let third = kept.append(.output(Data("678901".utf8)))
        #expect(third, "11 bytes past a 10 byte bound did not spoil")
        #expect(kept.spoiled)
        #expect(kept.events.isEmpty, "a spoiled buffer kept its bytes")
        let fourth = kept.append(.output(Data("x".utf8)))
        #expect(!fourth, "spoiled twice")
        #expect(kept.events.isEmpty)
    }
}
